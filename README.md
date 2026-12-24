# ucsi-mock-ppm-qemu

Test the Linux USB Type-C UCSI core across system suspend, without Type-C hardware.

`ucsi_mock.c` is a software UCSI 1.2 PPM with one connector. Its glue is wired like `ucsi_acpi`: `.suspend` calls `ucsi_suspend()`, `.resume` calls `ucsi_resume()`, and notifications go through `ucsi_notify_common()`. Between `.suspend` and `.resume` its "firmware" is down, like a stopped ACPI EC: every PPM access fails with `-EIO` and is logged. The test kernel boots in QEMU, and the guest suspends with `pm_test=devices`, so the freezer and the device callbacks run for real.

## Requirements

- A Linux git tree, and what it needs to build an x86_64 kernel
- QEMU with the `virtio-9p-pci` property `x-pcie-pm-no-soft-reset` (11.1.2 works, 7.2 does not have it), and KVM
- On the host: bash, kmod (`insmod`, `rmmod`), util-linux (`chrt`) and coreutils. The guest uses the host's `/` as its read-only root file system over 9p, so `guest-init.sh` runs with the host's tools.

## Usage

Build the kernel to test, and optionally a second one with a candidate fix applied:

    ./build.sh ~/src/linux BASE [FIX]

This writes `out/base.tar.zst` (and `out/fix.tar.zst`), made with `make tarzst-pkg`, with `ucsi_mock.ko` built in-tree. `WORKDIR` (default `${TMPDIR:-/tmp}`) holds the sources and objects, about 3 GB. A tmpfs like `/dev/shm` makes the build faster. `OUT` and `JOBS` set the output directory and the number of make jobs.

On an MXQ cluster (the batch system of the MPI for Molecular Genetics), `./build.sh --mxq ~/src/linux BASE [FIX]` submits the build as a job that blocks a whole node and builds in `/dev/shm`, and returns. The log goes to `OUT/build-DATE.log`. The node has to see the Linux tree, `OUT` and the harness under the same paths, so they cannot be on node-local storage. `MXQ_OPTS` replaces the default resource options `-m 956G -t 90m --processors=256`.

Run the scenarios:

    ./run.sh out/base.tar.zst [OUTDIR] [-- extra kernel parameters]

`QEMU`, `SCEN` (default `0,A,B,C,D,E,G,F`; F is last because it can hang the VM), `SMP` and `TIMEOUT` can be set in the environment. Each scenario prints one `RESULT` line. The exit status is 0 if all pass, 1 if any fails, and 2 otherwise. `OUTDIR` keeps the serial console log, `dmesg`, and the mock's state after each scenario (`status.<scenario>`).

## Scenarios

| | What happens |
|-|-|
| 0 | Baseline: power supply, suspend, unplug, hub |
| A | A connector change is queued in `.suspend` right before `ucsi_suspend()`. After resume, the hub is plugged in |
| B | A connector change is signalled after `ucsi_suspend()`, while the firmware is down. After resume, the hub is plugged in |
| C | The hub is plugged in 0.3 s before suspend, so the `ucsi_check_connection()` partner task (1 s delay) is due while suspended |
| D | The first 5 GET_CAPABILITY commands report zero connectors, so `ucsi_init_work()` retries (it gives up after 10 retries). The system suspends during the retries. After resume, `port0` must appear |
| E | The hub is plugged in 0.3 s before suspend, so a partner task is queued. `.suspend` calls `ucsi_unregister()` instead of `ucsi_suspend()`, while the workqueues are frozen |
| F | A USB PD partner is connected when the driver loads, and the last command of `ucsi_init()` blocks until `.suspend`, then fails. So `ucsi_init()` unregisters the port while a partner task is queued and the workqueues are frozen, and `ucsi_suspend()` waits for it |
| G | A swap from a charger to the hub is queued in `.suspend` right before `ucsi_suspend()`. Nothing changes after resume |

0 to D and G pass if the firmware was not accessed while suspended, `EVENT_PENDING` is clear at the end, and the hub is registered as partner with data role host. If the race a scenario needs did not happen, it reports `NOVERDICT`. E passes if `ucsi_unregister()` returns within 8 s, before the workqueues thaw. F passes if the suspend returns. If the init work is on a freezable workqueue, the freezer waits for `ucsi_init()` and aborts the suspend after 20 s, before `.suspend`. The hang cannot happen then, so that is also a `PASS`, and the result line says so. If the suspend does not return, the VM hangs until `TIMEOUT`, and `run.sh` reports `FAIL`.

D needs a kernel that retries the init when the PPM is not ready (254261381538), and F one that sets `ucsi->connector` before it enables notifications (5b4b83c2ffe8). On v7.2, both report `NOVERDICT (load failed)`.

Results on next-20261221 (742bc5bf1c12), three runs each, and with two changes on top:

| | 0 | A | B | C | D | E | F | G |
|-|-|-|-|-|-|-|-|-|
| next-20261221 | PASS | FAIL | FAIL | FAIL | FAIL | PASS | PASS | FAIL |
| only the workqueues made freezable | PASS | PASS | PASS | PASS | FAIL | FAIL | FAIL | PASS |
| [series that also frees the canceled partner tasks](https://lore.kernel.org/all/cover.1798025836.git.tvlad744@gmail.com/) | PASS | PASS | PASS | PASS | FAIL | PASS | PASS | PASS |

The failures on next-20261221:

    RESULT A FAIL: event_pending=1 no-port0-partner
    RESULT B FAIL: down_accesses=1(last cmd 0x10012)
    RESULT C FAIL: down_accesses=1(last cmd 0x10012)
    RESULT D FAIL: no-port0(init_retries=1,init_pending=0,cap_fails=1)
    RESULT G FAIL: event_pending=1 data_role=device

- A: `ucsi_suspend()` cancels the pending connector work (since 7c4a234bd31a, "usb: typec: ucsi: cancel pending work on system suspend"). `EVENT_PENDING` stays set, so every later connector change is dropped.
- B, C: connector work or `ucsi_poll_worker()` runs after `ucsi_suspend()` and accesses the firmware.
- D: `ucsi_suspend()` cancels the init work, and `ucsi_resume()` does not requeue it while `ucsi->connector` is NULL.
- E, F: with a freezable `con->wq`, `destroy_workqueue()` in `ucsi_unregister_port()` waits for queued partner tasks that a frozen workqueue does not run. In F, `ucsi_suspend()` waits for the init work in turn, so the suspend never returns.
- G: as in A, the connector work is canceled. Clearing `EVENT_PENDING` for it is not enough: `ucsi_check_connection()` returns early if a partner was connected before and still is, so the data role stays device (`RESULT G FAIL: data_role=device`). The canceled change has to be handled after resume.

## Mock interface

debugfs, `/sys/kernel/debug/ucsi_mock/`:

- `partner`: write `none`, `psu`, `hub` or `pd` (a USB PD source). The partner changes, and the PPM sets Connect Change and notifies.
- `status`: the mock's state as `key=value` lines.

Module parameters:

- `inject=pending|late` (one-shot, applied in `.suspend`): change the partner to `inject_partner=` and notify, before (`pending`) or after (`late`) `ucsi_suspend()`.
- `inject=unregister` (one-shot, applied in `.suspend`): call `ucsi_unregister()` from another task instead of `ucsi_suspend()`, and wait up to 8 s for it.
- `init_hang=1`: start with the partner `pd`, block the last command of `ucsi_init()` until `.suspend`, then fail it.
- `cap_fail=N`: the first N GET_CAPABILITY commands report zero connectors. With N above 10, `ucsi_init_work()` gives up before the PPM is ready.

## Pitfalls

- Without No_Soft_Reset, `virtio_pci_suspend()` resets the virtio-9p devices. virtio-9p has no `.restore`, and QEMU's device reset drops all fids, so the 9p root hangs after resume. Hence the PCIe root ports with `x-pcie-pm-no-soft-reset=on`.
- A real s2idle entry (`rtcwake -m freeze`) never woke up in QEMU 11.1.2, so the guest uses `pm_test=devices`.
- The suspending shell runs `SCHED_FIFO`, so the per-CPU kworker cannot run work queued in `.suspend` before `ucsi_suspend()` runs.

## License

The scripts are licensed under the GNU General Public License, version 3 or later (`GPL-3.0-or-later`, see [LICENSE](LICENSE)). `ucsi_mock.c` is a Linux kernel module and is licensed under version 2 only (`GPL-2.0`, see [LICENSES/GPL-2.0](LICENSES/GPL-2.0)). Each file names its license in an SPDX identifier.
