#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# guest-init.sh - PID 1 of the test VM. The root file system is the host's
# /, read-only over 9p; /mnt/out is a writable 9p share for the results.
# Kernel command line:
#
#   ucsimod=PATH   ucsi_mock.ko built for the running kernel
#   ucsiscen=LIST  scenarios to run, comma separated (default 0,A,B,C,D,E,G,F)
#
# Suspend is `echo freeze > /sys/power/state` with pm_test=devices: the
# freezer and the devices' .suspend/.resume run for real, then the
# system waits 3 s instead of entering s2idle. (A real s2idle entry with
# rtcwake -m freeze never woke up in QEMU 11.1.2.)
#
# Every scenario loads ucsi_mock afresh, so a stuck EVENT_PENDING does not
# leak into the next one. The suspending shell runs SCHED_FIFO: the
# per-CPU kworker that would run a queued connector change on the old
# kernel cannot preempt it, so a change queued in .suspend is still
# pending when ucsi_suspend() runs, every time.
#
#   0  baseline: psu, suspend, none, hub
#   A  a connector change (psu -> none) is queued in .suspend right before
#      ucsi_suspend(); after resume, plug in the hub
#   B  the change (psu -> none) is signalled after ucsi_suspend(), while
#      the firmware is down; after resume, plug in the hub
#   C  plug in the hub 0.3 s before suspend, so the ucsi_check_connection()
#      partner task (1 s delay, on con->wq) is due while suspended
#   D  the PPM is not ready: the first 5 GET_CAPABILITY commands report
#      zero connectors (ucsi_mock cap_fail=5), so ucsi_init_work() retries
#      every 100 ms for about 0.5 s (it gives up after 10 retries);
#      suspend after the first failure, while a retry is queued or
#      running. After resume, wait 5 s for port0, then plug in the hub
#   E  plug in the hub 0.3 s before suspend, so a partner task is queued on
#      con->wq; .suspend calls ucsi_unregister() while the workqueues are
#      frozen
#   G  a swap (psu -> hub) is queued in .suspend right before
#      ucsi_suspend(), and nothing changes after resume. The partner is
#      connected before and after, so ucsi_check_connection() does not
#      notice the swap; only the connector change does
#   F  a USB PD partner is connected at load, and the last command of
#      ucsi_init() blocks until .suspend (ucsi_mock init_hang=1), then
#      fails. ucsi_init() unregisters the port while a partner task is
#      queued and the workqueues are frozen, and ucsi_suspend() waits for
#      ucsi_init(). Keep it last: on failure, the VM hangs
#
# PASS (0 to D, G): no firmware access while suspended, EVENT_PENDING clear at the
# end, port0 registered, and the hub registered as partner with data
# role host.
# PASS (E): ucsi_unregister() returns within 8 s, before the thaw.
# PASS (F): the suspend returns. If not, run.sh times out and reports FAIL.
# If the init work is freezable, the freezer waits for ucsi_init() and aborts
# the suspend after 20 s, before .suspend. The hang cannot happen then, so
# that is a PASS, too.

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null
for d in /tmp /run /var/tmp /var/run /var/log; do
	mount -t tmpfs tmpfs "$d" 2>/dev/null
done
mount -t debugfs debugfs /sys/kernel/debug
mount -t tmpfs tmpfs /mnt && mkdir /mnt/out
mount -t 9p -o trans=virtio,version=9p2000.L,cache=none out /mnt/out

out=/mnt/out
scen=0,A,B,C,D,E,G,F
for arg in $(cat /proc/cmdline); do
	case "$arg" in
	ucsimod=*) mod=${arg#ucsimod=} ;;
	ucsiscen=*) scen=${arg#ucsiscen=} ;;
	esac
done

D=/sys/kernel/debug/ucsi_mock
P=/sys/module/ucsi_mock/parameters
log() { echo "guest-init: $*" > /dev/kmsg; echo "guest-init: $*"; }
st() { sed -n "s/^$1=//p" $D/status; }
role() { sed 's/.*\[\(.*\)\].*/\1/' /sys/class/typec/port0/data_role 2>/dev/null; }
partner() { echo "$1" > $D/partner; }

load() {
	insmod "$mod" || return 1
	for i in $(seq 50); do
		[ -e /sys/class/typec/port0 ] && [ -e $D/status ] && return 0
		sleep 0.1
	done
	log "port0 did not appear"
	return 1
}

# load_retrying N: insmod with the first N GET_CAPABILITY commands failing;
# return once ucsi_init_work() failed at least once and queued a retry
load_retrying() {
	insmod "$mod" cap_fail="$1" || return 1
	for i in $(seq 100); do
		if [ -e $D/status ] && [ "$(st cap_fails)" -ge 1 ] &&
		   [ "$(st init_pending)" = 1 ]; then
			return 0
		fi
		sleep 0.01
	done
	log "ucsi_init_work() did not fail and retry"
	return 1
}

# wait_port0 SECONDS: wait for the connector to be registered
wait_port0() {
	for i in $(seq $(( $1 * 10 ))); do
		[ -e /sys/class/typec/port0 ] && return 0
		sleep 0.1
	done
	return 1
}

# load_init_hang: insmod, return once the last command of ucsi_init() blocks
load_init_hang() {
	insmod "$mod" init_hang=1 || return 1
	for i in $(seq 50); do
		[ "$(st init_blocked)" = 1 ] && return 0
		sleep 0.1
	done
	log "ucsi_init() did not reach its last command"
	return 1
}

unload() {
	rmmod ucsi_mock
}

do_suspend() {
	chrt -f 50 sh -c 'echo freeze > /sys/power/state' && return 0
	log "suspend failed ($?)"
	return 1
}

# verdict SCENARIO: PASS/FAIL from the state now; NOVERDICT if not armed
verdict() {
	local s=$1 why= r
	local down=$(st down_accesses) ev=$(st event_pending)
	[ "$down" = 0 ] || why="$why down_accesses=$down(last cmd $(st last_down_cmd))"
	[ "$ev" = 0 ] || why="$why event_pending=$ev"
	if [ ! -e /sys/class/typec/port0 ]; then
		why="$why no-port0(init_retries=$(st init_retries),init_pending=$(st init_pending),cap_fails=$(st cap_fails))"
	elif [ ! -e /sys/class/typec/port0-partner ]; then
		why="$why no-port0-partner"
	elif [ "$(role)" != host ]; then
		why="$why data_role=$(role)"
	fi
	if [ -n "$armed_fail" ]; then
		r="NOVERDICT ($armed_fail)"
	elif [ -n "$why" ]; then
		r="FAIL:$why"
	else
		r=PASS
	fi
	echo "RESULT $s $r | partner=$(st partner) role=$(role) notifies=$(st notifies) dropped=$(st notifies_dropped) conn_acks=$(st conn_acks) pending_before=$(st suspend_pending_before) pending_after=$(st suspend_pending_after) init_retries_at_suspend=$(st init_retries_at_suspend) init_busy_before=$(st init_busy_before) init_pending_after=$(st init_pending_after)" |
		tee -a $out/results > /dev/kmsg
	cp $D/status $out/status.$s
}

# result SCENARIO TEXT: record a result that does not come from verdict()
result() {
	echo "RESULT $1 $2" | tee -a $out/results > /dev/kmsg
	cp $D/status $out/status.$1
}

log "kernel $(uname -r), scenarios $scen"
echo devices > /sys/power/pm_test
echo 3 > /sys/module/suspend/parameters/pm_test_delay
: > $out/results

for s in ${scen//,/ }; do
	log "scenario $s"
	armed_fail=
	case "$s" in
	D) load_retrying 5 ;;
	F) load_init_hang ;;
	*) load ;;
	esac || { echo "RESULT $s NOVERDICT (load failed)" >> $out/results; unload 2>/dev/null; continue; }
	case "$s" in
	0)
		partner psu; sleep 1
		do_suspend; sleep 2
		partner none; sleep 1
		partner hub; sleep 2
		;;
	A)
		partner psu; sleep 1
		echo pending > $P/inject; echo none > $P/inject_partner
		do_suspend; sleep 2
		[ "$(st suspend_pending_before)" = 1 ] ||
			armed_fail="con->work not pending before ucsi_suspend()"
		partner hub; sleep 2
		;;
	B)
		partner psu; sleep 1
		echo late > $P/inject; echo none > $P/inject_partner
		do_suspend; sleep 2
		partner hub; sleep 2
		;;
	C)
		partner hub; sleep 0.3
		do_suspend; sleep 2
		;;
	D)
		do_suspend
		[ "$(st initialized_at_suspend)" = 0 ] ||
			armed_fail="UCSI already initialized at ucsi_suspend()"
		[ "$(st init_busy_before)" -gt 0 ] ||
			armed_fail="${armed_fail:+$armed_fail, }init work neither pending nor running at ucsi_suspend()"
		wait_port0 5 && { partner hub; sleep 2; }
		;;
	E)
		partner hub; sleep 0.3
		echo unregister > $P/inject
		do_suspend; sleep 2
		ms=$(st unreg_ms)
		if [ "$(st tasks_at_suspend)" != 1 ]; then
			r="NOVERDICT (no partner task queued in .suspend)"
		elif [ "$ms" -ge 0 ]; then
			r=PASS
		else
			r="FAIL: ucsi_unregister() stuck for 8 s"
		fi
		result E "$r | unreg_ms=$ms"
		unload
		continue
		;;
	G)
		partner psu; sleep 1
		echo pending > $P/inject; echo hub > $P/inject_partner
		do_suspend || armed_fail="suspend failed"
		sleep 3
		[ "$(st suspend_pending_before)" = 1 ] ||
			armed_fail="${armed_fail:+$armed_fail, }con->work not pending before ucsi_suspend()"
		;;
	F)
		# run.sh turns this into a FAIL if the VM does not come back
		echo F > $out/hung; sync
		suspended=1
		do_suspend || suspended=0
		rm $out/hung
		if [ $suspended = 0 ] && [ "$(st init_blocked)" = 1 ] &&
		   dmesg | grep -q 'in-flight:.*ucsi_init_work'; then
			r="PASS (suspend aborted, the freezer waited for ucsi_init())"
		elif [ "$(st tasks_at_suspend)" = 1 ] && [ "$(st init_blocked)" = 2 ]; then
			r=PASS
		else
			r="NOVERDICT (no partner task queued or ucsi_init() not failed in .suspend)"
		fi
		result F "$r | tasks_at_suspend=$(st tasks_at_suspend) init_blocked=$(st init_blocked)"
		unload
		continue
		;;
	esac
	verdict "$s"
	unload
done

log "done"
dmesg > $out/dmesg
sync
poweroff -f
