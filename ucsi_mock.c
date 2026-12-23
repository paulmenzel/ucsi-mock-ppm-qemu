// SPDX-License-Identifier: GPL-2.0
/*
 * ucsi_mock - a software UCSI 1.2 PPM with one connector, to test the
 * UCSI core across system suspend without Type-C hardware.
 *
 * The glue mirrors ucsi_acpi: .suspend calls ucsi_suspend(), .resume
 * calls ucsi_resume(), and notifications go through ucsi_notify_common().
 * Between .suspend and .resume the "firmware" is down, like the ACPI EC
 * after it is stopped: every PPM access fails with -EIO and is counted
 * and logged.
 *
 * debugfs (/sys/kernel/debug/ucsi_mock/):
 *   partner  write "none", "psu" or "hub": the partner changes, the PPM
 *            sets Connect Change and raises a notification
 *   status   read key=value lines, see mock_status_show()
 *
 * Module parameter inject= (one-shot, reset after use), applied in
 * .suspend: "pending" changes the partner to inject_partner= and notifies
 * before ucsi_suspend() (a connector change queued when suspend starts);
 * "late" does the same after ucsi_suspend(), while the firmware is down
 * (a notification during device suspend). "unregister" calls
 * ucsi_unregister() from another task instead of ucsi_suspend(), as if the
 * PPM went away during suspend, and waits up to 8 s for it.
 *
 * Module parameter cap_fail=N: the first N GET_CAPABILITY commands
 * complete with zero connectors, so ucsi_init() fails with -EAGAIN
 * (-ENODEV before Linux b8320a8b5650) and ucsi_init_work() retries every
 * 100 ms, like a PPM that is not ready yet during boot. It gives up after
 * 10 retries, so N has to be at most 10 for the init to succeed.
 *
 * Module parameter init_hang=1: start with a USB PD partner, and block the
 * last command of ucsi_init(), SET_NOTIFICATION_ENABLE, until .suspend.
 * There it fails, so ucsi_init() unregisters the ports while the partner
 * tasks are queued and the workqueues are frozen.
 *
 * Module parameter pdos=: the Power Data Objects GET_PDOS reports for
 * the connector itself. "none" reports none and clears the USB PD
 * attribute, "good" a vSafe5V Fixed Supply, and "broken" the single
 * object 0x912c2aa8 a Dell XPS 13 9310 reports, which decodes as a
 * Variable Supply of 38.9 V to 13.7 V.
 */

#include <linux/completion.h>
#include <linux/debugfs.h>
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/sched.h>
#include <linux/seq_file.h>
#include <linux/spinlock.h>
#include <linux/workqueue.h>

#include "ucsi.h"

enum mock_partner { PARTNER_NONE, PARTNER_PSU, PARTNER_HUB, PARTNER_PD };
static const char * const partner_names[] = { "none", "psu", "hub", "pd" };

static char inject[16] = "none";
module_param_string(inject, inject, sizeof(inject), 0644);
MODULE_PARM_DESC(inject, "none, pending, late or unregister (one-shot, applied in .suspend)");

static char inject_partner[8] = "none";
module_param_string(inject_partner, inject_partner, sizeof(inject_partner), 0644);
MODULE_PARM_DESC(inject_partner, "partner set by inject: none, psu, hub or pd");

static unsigned int cap_fail;
module_param(cap_fail, uint, 0444);
MODULE_PARM_DESC(cap_fail, "number of GET_CAPABILITY commands that report zero connectors");

static bool init_hang;
module_param(init_hang, bool, 0444);
MODULE_PARM_DESC(init_hang, "block the last command of ucsi_init() until .suspend, then fail it");

static char pdos[8] = "good";
module_param_string(pdos, pdos, sizeof(pdos), 0444);
MODULE_PARM_DESC(pdos, "Power Data Objects of the connector: none, good or broken");

/* Fixed Supply, 5 V, 3 A; and 9 V, 3 A */
#define PDO_FIXED_5V_3A		0x0001912c
#define PDO_FIXED_9V_3A		0x0002d12c
/* The object a Dell XPS 13 9310 reports: Variable Supply, 38.9 V to 13.7 V */
#define PDO_XPS_13_9310_SOURCE	0x912c2aa8

static const u32 pdos_source_good[] = { PDO_FIXED_5V_3A };
static const u32 pdos_source_broken[] = { PDO_XPS_13_9310_SOURCE };
static const u32 pdos_sink[] = { PDO_FIXED_5V_3A, PDO_FIXED_9V_3A };

struct ucsi_mock {
	struct ucsi *ucsi;
	struct dentry *dir;
	struct work_struct unreg_work;
	struct completion unreg_done;
	bool unregistered;		/* ucsi_unregister() started in .suspend */
	int unreg_ms;			/* -1 not run, -2 stuck, else duration */
	struct completion init_go;
	int init_blocked;		/* init_hang: 1 waiting, 2 failed */
	int tasks_at_suspend;		/* partner tasks queued in .suspend */
	spinlock_t lock;		/* protects everything below */

	u32 cci;			/* CCI of the last command */
	u8 msg_in[16];
	enum mock_partner partner;
	u16 change;			/* unacknowledged connector change bits */
	bool fw_down;
	unsigned int cap_fail_left;	/* GET_CAPABILITY failures still to come */

	unsigned int cmds;
	unsigned int down_accesses;
	u64 last_down_cmd;
	unsigned int notifies;
	unsigned int notifies_dropped;	/* raised while EVENT_PENDING was set */
	unsigned int conn_acks;
	unsigned int status_reads;
	int suspend_pending_before;	/* con->work pending before ucsi_suspend() */
	int suspend_pending_after;
	unsigned int cap_fails;		/* GET_CAPABILITY answered with 0 connectors */
	int init_busy_before;		/* work_busy(ucsi->work) before ucsi_suspend() */
	int init_pending_after;
	int init_retries_at_suspend;	/* ucsi->work_count */
	int initialized_at_suspend;	/* ucsi->connector set */
};

static struct platform_device *mock_pdev;

static void set_bits(u8 *buf, unsigned int off, unsigned int len, u32 val)
{
	unsigned int i;

	for (i = 0; i < len; i++)
		if (val & BIT(i))
			buf[(off + i) / 8] |= BIT((off + i) % 8);
}

/* GET_CONNECTOR_STATUS data, UCSI 1.2 layout */
static void mock_fill_status(struct ucsi_mock *m, u8 *buf)
{
	memset(buf, 0, 16);
	set_bits(buf, 0, 16, m->change);
	switch (m->partner) {
	case PARTNER_NONE:
		break;
	case PARTNER_PSU:
		set_bits(buf, 16, 3, UCSI_CONSTAT_PWR_OPMODE_TYPEC3_0);
		set_bits(buf, 19, 1, 1);			/* connected */
		set_bits(buf, 20, 1, 0);			/* we are sink */
		set_bits(buf, 29, 3, UCSI_CONSTAT_PARTNER_TYPE_DFP);
		break;
	case PARTNER_PD:
		set_bits(buf, 16, 3, UCSI_CONSTAT_PWR_OPMODE_PD);
		set_bits(buf, 19, 1, 1);			/* connected */
		set_bits(buf, 29, 3, UCSI_CONSTAT_PARTNER_TYPE_DFP);
		break;
	case PARTNER_HUB:
		set_bits(buf, 16, 3, UCSI_CONSTAT_PWR_OPMODE_DEFAULT);
		set_bits(buf, 19, 1, 1);			/* connected */
		set_bits(buf, 20, 1, 1);			/* we are source */
		set_bits(buf, 21, 1, 1);			/* USB */
		set_bits(buf, 29, 3, UCSI_CONSTAT_PARTNER_TYPE_UFP);
		break;
	}
}

/*
 * The Power Data Objects of one GET_PDOS target, or NULL. Only the
 * connector itself has any; there is no partner with a power contract.
 */
static const u32 *mock_pdos(bool partner, bool source, unsigned int *count)
{
	*count = 0;

	if (partner || !strcmp(pdos, "none"))
		return NULL;

	if (source) {
		if (!strcmp(pdos, "broken")) {
			*count = ARRAY_SIZE(pdos_source_broken);
			return pdos_source_broken;
		}
		*count = ARRAY_SIZE(pdos_source_good);
		return pdos_source_good;
	}

	*count = ARRAY_SIZE(pdos_sink);
	return pdos_sink;
}

/* Execute one command, called with m->lock held; returns the CCI. */
static u32 mock_exec(struct ucsi_mock *m, u64 command)
{
	struct ucsi_capability cap = {};
	u32 len = 0;

	memset(m->msg_in, 0, sizeof(m->msg_in));

	switch (UCSI_COMMAND(command)) {
	case UCSI_PPM_RESET:
		m->change = 0;
		return UCSI_CCI_RESET_COMPLETE;
	case UCSI_ACK_CC_CI:
		if (command & UCSI_ACK_CONNECTOR_CHANGE) {
			m->change = 0;
			m->conn_acks++;
		}
		return UCSI_CCI_ACK_COMPLETE;
	case UCSI_GET_CAPABILITY:
		cap.attributes = UCSI_CAP_ATTR_TYPEC_CURRENT;
		if (strcmp(pdos, "none")) {
			cap.attributes |= UCSI_CAP_ATTR_USB_PD;
			cap.features = UCSI_CAP_PDO_DETAILS;
		}
		cap.num_connectors = 1;
		if (m->cap_fail_left) {
			m->cap_fail_left--;
			m->cap_fails++;
			cap.num_connectors = 0;
		}
		cap.bc_version = 0x0120;
		cap.pd_version = 0x0300;
		cap.typec_version = 0x0200;
		memcpy(m->msg_in, &cap, sizeof(cap));
		len = sizeof(cap);
		break;
	case UCSI_GET_CONNECTOR_CAPABILITY:
		/* DRP, USB 2, provider and consumer */
		set_bits(m->msg_in, 2, 1, 1);
		set_bits(m->msg_in, 5, 1, 1);
		set_bits(m->msg_in, 8, 2, 3);
		len = 4;
		break;
	case UCSI_GET_CONNECTOR_STATUS:
		mock_fill_status(m, m->msg_in);
		m->status_reads++;
		len = 9;
		break;
	case UCSI_GET_PDOS: {
		unsigned int offset = (command >> 24) & 0xff;
		unsigned int num = ((command >> 32) & 0x3) + 1;
		bool partner = command & UCSI_GET_PDOS_PARTNER_PDO(1);
		bool source = command & UCSI_GET_PDOS_SRC_PDOS;
		unsigned int count, i;
		const u32 *list;

		list = mock_pdos(partner, source, &count);
		for (i = 0; list && i < num && offset + i < count; i++) {
			u32 pdo = list[offset + i];

			memcpy(m->msg_in + len, &pdo, sizeof(pdo));
			len += sizeof(pdo);
		}
		break;
	}
	default:
		/* SET_NOTIFICATION_ENABLE, ...: complete, no data */
		break;
	}

	return UCSI_CCI_COMMAND_COMPLETE | UCSI_SET_CCI_LENGTH(len);
}

static bool mock_down(struct ucsi_mock *m, u64 command)
{
	struct work_struct *w;

	m->cmds++;
	if (!m->fw_down)
		return false;

	m->down_accesses++;
	m->last_down_cmd = command;
	w = current_work();
	pr_warn("ucsi_mock: firmware access while suspended: command %#llx from %s (%ps)\n",
		command, current->comm, w ? w->func : NULL);
	return true;
}

static int mock_read_version(struct ucsi *ucsi, u16 *version)
{
	*version = UCSI_VERSION_1_2;
	return 0;
}

static int mock_read_cci(struct ucsi *ucsi, u32 *cci)
{
	struct ucsi_mock *m = ucsi_get_drvdata(ucsi);

	spin_lock(&m->lock);
	*cci = m->cci;
	spin_unlock(&m->lock);
	return 0;
}

static int mock_read_message_in(struct ucsi *ucsi, void *val, size_t val_len)
{
	struct ucsi_mock *m = ucsi_get_drvdata(ucsi);

	spin_lock(&m->lock);
	memcpy(val, m->msg_in, min(val_len, sizeof(m->msg_in)));
	spin_unlock(&m->lock);
	return 0;
}

static int mock_async_control(struct ucsi *ucsi, u64 command)
{
	struct ucsi_mock *m = ucsi_get_drvdata(ucsi);
	int ret = 0;

	spin_lock(&m->lock);
	if (mock_down(m, command))
		ret = -EIO;
	else
		m->cci = mock_exec(m, command);
	spin_unlock(&m->lock);
	return ret;
}

static int mock_sync_control(struct ucsi *ucsi, u64 command, u32 *cci,
			     void *data, size_t size, void *msg_out,
			     size_t msg_out_size)
{
	struct ucsi_mock *m = ucsi_get_drvdata(ucsi);

	/* ucsi->connector is set right before the last command of ucsi_init() */
	if (init_hang && !m->init_blocked && ucsi->connector &&
	    UCSI_COMMAND(command) == UCSI_SET_NOTIFICATION_ENABLE) {
		m->init_blocked = 1;
		/*
		 * Wait without ppm_lock. Otherwise, running partner tasks
		 * block on it, the freezer gives up after 20 s, and .suspend
		 * is never called.
		 */
		mutex_unlock(&ucsi->ppm_lock);
		wait_for_completion(&m->init_go);
		mutex_lock(&ucsi->ppm_lock);
		m->init_blocked = 2;
		return -EIO;
	}

	spin_lock(&m->lock);
	if (mock_down(m, command)) {
		spin_unlock(&m->lock);
		return -EIO;
	}
	m->cci = mock_exec(m, command);
	if (cci)
		*cci = m->cci;
	if (data && (m->cci & UCSI_CCI_COMMAND_COMPLETE))
		memcpy(data, m->msg_in, min(size, sizeof(m->msg_in)));
	spin_unlock(&m->lock);
	return 0;
}

static const struct ucsi_operations mock_ops = {
	.read_version = mock_read_version,
	.read_cci = mock_read_cci,
	.poll_cci = mock_read_cci,
	.read_message_in = mock_read_message_in,
	.sync_control = mock_sync_control,
	.async_control = mock_async_control,
};

/* The partner changes: set Connect Change and notify, like ucsi_acpi_notify(). */
static void mock_set_partner(struct ucsi_mock *m, enum mock_partner p)
{
	bool dropped;

	spin_lock(&m->lock);
	m->partner = p;
	m->change |= UCSI_CONSTAT_CONNECT_CHANGE;
	m->notifies++;
	dropped = test_bit(EVENT_PENDING, &m->ucsi->flags);
	if (dropped)
		m->notifies_dropped++;
	spin_unlock(&m->lock);

	pr_info("ucsi_mock: partner %s, notify%s\n", partner_names[p],
		dropped ? " (EVENT_PENDING set, will be dropped)" : "");
	/* CCI with Connector Change Indicator = 1 */
	ucsi_notify_common(m->ucsi, 1 << 1);
}

static int parse_partner(const char *s)
{
	return sysfs_match_string(partner_names, s);
}

static ssize_t mock_partner_write(struct file *file, const char __user *ubuf,
				  size_t count, loff_t *ppos)
{
	struct ucsi_mock *m = file_inode(file)->i_private;
	char buf[8] = {};
	int p;

	if (copy_from_user(buf, ubuf, min(count, sizeof(buf) - 1)))
		return -EFAULT;
	p = parse_partner(buf);
	if (p < 0)
		return p;
	mock_set_partner(m, p);
	return count;
}

static const struct file_operations mock_partner_fops = {
	.write = mock_partner_write,
	.llseek = noop_llseek,
};

static int mock_status_show(struct seq_file *s, void *unused)
{
	struct ucsi_mock *m = s->private;
	struct ucsi_connector *con = m->unregistered ? NULL : m->ucsi->connector;

	spin_lock(&m->lock);
	seq_printf(s, "partner=%s\n", partner_names[m->partner]);
	seq_printf(s, "change=%#x\n", m->change);
	seq_printf(s, "fw_down=%d\n", m->fw_down);
	seq_printf(s, "event_pending=%d\n", test_bit(EVENT_PENDING, &m->ucsi->flags));
	seq_printf(s, "work_pending=%d\n", con ? work_pending(&con->work) : -1);
	seq_printf(s, "cmds=%u\n", m->cmds);
	seq_printf(s, "down_accesses=%u\n", m->down_accesses);
	seq_printf(s, "last_down_cmd=%#llx\n", m->last_down_cmd);
	seq_printf(s, "notifies=%u\n", m->notifies);
	seq_printf(s, "notifies_dropped=%u\n", m->notifies_dropped);
	seq_printf(s, "conn_acks=%u\n", m->conn_acks);
	seq_printf(s, "status_reads=%u\n", m->status_reads);
	seq_printf(s, "suspend_pending_before=%d\n", m->suspend_pending_before);
	seq_printf(s, "suspend_pending_after=%d\n", m->suspend_pending_after);
	seq_printf(s, "initialized=%d\n", !!con);
	seq_printf(s, "tasks_at_suspend=%d\n", m->tasks_at_suspend);
	seq_printf(s, "init_blocked=%d\n", m->init_blocked);
	seq_printf(s, "unreg_ms=%d\n", m->unreg_ms);
	seq_printf(s, "cap_fails=%u\n", m->cap_fails);
	seq_printf(s, "cap_fail_left=%u\n", m->cap_fail_left);
	seq_printf(s, "init_pending=%d\n", delayed_work_pending(&m->ucsi->work));
	seq_printf(s, "init_retries=%d\n", m->ucsi->work_count);
	seq_printf(s, "init_busy_before=%d\n", m->init_busy_before);
	seq_printf(s, "init_pending_after=%d\n", m->init_pending_after);
	seq_printf(s, "init_retries_at_suspend=%d\n", m->init_retries_at_suspend);
	seq_printf(s, "initialized_at_suspend=%d\n", m->initialized_at_suspend);
	spin_unlock(&m->lock);
	return 0;
}
DEFINE_SHOW_ATTRIBUTE(mock_status);

static int mock_inject_partner(void)
{
	int p = parse_partner(inject_partner);

	return p < 0 ? PARTNER_NONE : p;
}

static void mock_unreg_work(struct work_struct *work)
{
	struct ucsi_mock *m = container_of(work, struct ucsi_mock, unreg_work);

	ucsi_unregister(m->ucsi);
	complete_all(&m->unreg_done);
}

/* If it is stuck, ucsi_unregister() finishes after the workqueues thaw. */
static void mock_suspend_unregister(struct device *dev, struct ucsi_mock *m)
{
	ktime_t start = ktime_get();

	m->unregistered = true;
	queue_work(system_dfl_wq, &m->unreg_work);
	if (wait_for_completion_timeout(&m->unreg_done, 8 * HZ))
		m->unreg_ms = ktime_ms_delta(ktime_get(), start);
	else
		m->unreg_ms = -2;
	dev_info(dev, "suspend: partner tasks queued %d, ucsi_unregister() took %d ms (-2: stuck for 8 s)\n",
		 m->tasks_at_suspend, m->unreg_ms);
}

static int mock_suspend(struct device *dev)
{
	struct ucsi_mock *m = dev_get_drvdata(dev);
	struct ucsi_connector *con = m->ucsi->connector;
	bool pending = sysfs_streq(inject, "pending");
	bool late = sysfs_streq(inject, "late");
	bool unregister = sysfs_streq(inject, "unregister");
	int ret;

	strscpy(inject, "none");
	m->tasks_at_suspend = con ? !list_empty(&con->partner_tasks) : -1;

	if (unregister) {
		mock_suspend_unregister(dev, m);
		return 0;
	}

	if (init_hang) {
		dev_info(dev, "suspend: init_blocked %d, partner tasks queued %d, let ucsi_init() fail\n",
			 m->init_blocked, m->tasks_at_suspend);
		complete_all(&m->init_go);
		ret = ucsi_suspend(m->ucsi);
		dev_info(dev, "suspend: ucsi_suspend() returned, init_blocked %d\n",
			 m->init_blocked);
		return ret;
	}

	if (pending)
		mock_set_partner(m, mock_inject_partner());
	m->suspend_pending_before = con ? work_pending(&con->work) : -1;
	m->init_busy_before = work_busy(&m->ucsi->work.work);
	m->init_retries_at_suspend = m->ucsi->work_count;
	m->initialized_at_suspend = !!con;

	ret = ucsi_suspend(m->ucsi);

	m->suspend_pending_after = con ? work_pending(&con->work) : -1;
	m->init_pending_after = delayed_work_pending(&m->ucsi->work);
	spin_lock(&m->lock);
	m->fw_down = true;
	spin_unlock(&m->lock);

	if (late)
		mock_set_partner(m, mock_inject_partner());

	dev_info(dev, "suspend: inject=%s, con->work pending %d before / %d after ucsi_suspend(), EVENT_PENDING %d\n",
		 pending ? "pending" : late ? "late" : "none",
		 m->suspend_pending_before, m->suspend_pending_after,
		 test_bit(EVENT_PENDING, &m->ucsi->flags));
	if (!con)
		dev_info(dev, "suspend: UCSI not initialized, init work busy %#x (1 pending, 2 running) before / pending %d after ucsi_suspend(), %d retries, %u GET_CAPABILITY failures left\n",
			 m->init_busy_before, m->init_pending_after,
			 m->init_retries_at_suspend, m->cap_fail_left);
	return ret;
}

static int mock_resume(struct device *dev)
{
	struct ucsi_mock *m = dev_get_drvdata(dev);

	if (m->unregistered || init_hang)
		return 0;

	spin_lock(&m->lock);
	m->fw_down = false;
	spin_unlock(&m->lock);
	dev_info(dev, "resume: con->work pending %d, EVENT_PENDING %d, initialized %d, init work pending %d\n",
		 m->ucsi->connector ? work_pending(&m->ucsi->connector->work) : -1,
		 test_bit(EVENT_PENDING, &m->ucsi->flags), !!m->ucsi->connector,
		 delayed_work_pending(&m->ucsi->work));
	return ucsi_resume(m->ucsi);
}

static DEFINE_SIMPLE_DEV_PM_OPS(mock_pm_ops, mock_suspend, mock_resume);

static int mock_probe(struct platform_device *pdev)
{
	struct ucsi_mock *m;
	int ret;

	m = devm_kzalloc(&pdev->dev, sizeof(*m), GFP_KERNEL);
	if (!m)
		return -ENOMEM;
	spin_lock_init(&m->lock);
	m->suspend_pending_before = m->suspend_pending_after = -1;
	m->init_busy_before = m->init_pending_after = -1;
	m->init_retries_at_suspend = m->initialized_at_suspend = -1;
	m->cap_fail_left = cap_fail;
	m->tasks_at_suspend = m->unreg_ms = -1;
	INIT_WORK(&m->unreg_work, mock_unreg_work);
	init_completion(&m->unreg_done);
	init_completion(&m->init_go);
	if (init_hang)
		m->partner = PARTNER_PD;

	m->ucsi = ucsi_create(&pdev->dev, &mock_ops);
	if (IS_ERR(m->ucsi))
		return PTR_ERR(m->ucsi);
	ucsi_set_drvdata(m->ucsi, m);
	platform_set_drvdata(pdev, m);

	ret = ucsi_register(m->ucsi);
	if (ret) {
		ucsi_destroy(m->ucsi);
		return ret;
	}

	m->dir = debugfs_create_dir("ucsi_mock", NULL);
	debugfs_create_file("partner", 0200, m->dir, m, &mock_partner_fops);
	debugfs_create_file("status", 0400, m->dir, m, &mock_status_fops);
	return 0;
}

static void mock_remove(struct platform_device *pdev)
{
	struct ucsi_mock *m = platform_get_drvdata(pdev);

	debugfs_remove_recursive(m->dir);
	complete_all(&m->init_go);
	flush_work(&m->unreg_work);
	if (!m->unregistered)
		ucsi_unregister(m->ucsi);
	ucsi_destroy(m->ucsi);
}

static struct platform_driver mock_driver = {
	.driver = {
		.name = "ucsi_mock",
		.pm = pm_sleep_ptr(&mock_pm_ops),
	},
	.probe = mock_probe,
	.remove = mock_remove,
};

static int __init mock_init(void)
{
	int ret = platform_driver_register(&mock_driver);

	if (ret)
		return ret;
	mock_pdev = platform_device_register_simple("ucsi_mock", -1, NULL, 0);
	if (IS_ERR(mock_pdev)) {
		platform_driver_unregister(&mock_driver);
		return PTR_ERR(mock_pdev);
	}
	return 0;
}
module_init(mock_init);

static void __exit mock_exit(void)
{
	platform_device_unregister(mock_pdev);
	platform_driver_unregister(&mock_driver);
}
module_exit(mock_exit);

MODULE_DESCRIPTION("Software UCSI PPM for suspend tests");
MODULE_LICENSE("GPL");
