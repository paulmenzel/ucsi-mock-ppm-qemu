#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# run.sh - test the UCSI core across system suspend with a mock PPM
# (ucsi_mock.c) in a QEMU VM; see guest-init.sh for the scenarios.
#
# Usage: run.sh TARBALL [OUTDIR] [-- extra kernel parameters]
#   TARBALL  out/{base,fix}.tar.zst from build.sh (`make tarzst-pkg`
#            with ucsi_mock.ko built in-tree)
#   OUTDIR   default ${TMPDIR:-/tmp}/ucsi-mock-ppm-qemu/run-DATE
# Environment: QEMU (default qemu-system-x86_64), SCEN (default
# 0,A,B,C,D,E,G,F), SMP (default 2), TIMEOUT (default 120 s).
#
# The guest needs KVM, and it boots with the host's / as its read-only
# root file system, so guest-init.sh runs with the host's bash, insmod,
# chrt and coreutils.
#
# The 9p devices sit behind PCIe root ports with No_Soft_Reset: otherwise
# virtio_pci_suspend() resets them, virtio-9p has no .restore, and the
# root file system is gone after resume. QEMU 7.2 does not have the
# x-pcie-pm-no-soft-reset property, QEMU 11.1.2 does.
#
# Results in OUTDIR: results (one RESULT line per scenario), console,
# dmesg, status.<scenario>. Exit status: 0 all PASS, 1 any FAIL, 2 else.

set -u

here=$(cd "$(dirname "$0")" && pwd)
QEMU=${QEMU:-qemu-system-x86_64}

if ! "$QEMU" -device virtio-9p-pci,help 2>/dev/null | grep -q x-pcie-pm-no-soft-reset; then
	echo "run.sh: $QEMU lacks the virtio-9p-pci property x-pcie-pm-no-soft-reset; set QEMU to a newer QEMU"
	exit 2
fi

tarball=$(readlink -f "${1:?usage: run.sh TARBALL [OUTDIR] [-- kernel params]}")
shift
out=${1:-${TMPDIR:-/tmp}/ucsi-mock-ppm-qemu/run-$(date +%Y%m%d-%H%M%S)}
[ $# -gt 0 ] && shift
[ "${1:-}" = -- ] && shift
mkdir -p "$out/share" "$out/kernel"
out=$(cd "$out" && pwd)

tar -x -C "$out/kernel" -f "$tarball" || exit 2
kernel=$(ls "$out"/kernel/boot/vmlinuz-* | head -1)
mod=$(find "$out/kernel" -type f -name 'ucsi_mock.ko*' | head -1)
[ -n "$kernel" ] && [ -n "$mod" ] || { echo "run.sh: no kernel or ucsi_mock.ko in $tarball"; exit 2; }
# The guest mounts over /dev, /tmp and others, so OUTDIR may be hidden there.
# The share is always visible.
cp "$mod" "$out/share/" || exit 2
mod=$(basename "$mod")

timeout ${TIMEOUT:-120} "$QEMU" -name ucsi-mock -enable-kvm -cpu host \
	-smp "${SMP:-2}" -m 1G -machine q35 -display none -no-reboot -nic none \
	-serial "file:$out/console" \
	-kernel "$kernel" \
	-append "console=ttyS0,115200 root=root rootfstype=9p rootflags=trans=virtio,version=9p2000.L,cache=none ro init=$here/guest-init.sh ucsimod=/mnt/out/$mod ucsiscen=${SCEN:-0,A,B,C,D,E,G,F} $*" \
	-fsdev local,id=root,path=/,security_model=none,readonly=on,multidevs=remap \
	-device pcie-root-port,id=rp1,bus=pcie.0,chassis=1 \
	-device pcie-root-port,id=rp2,bus=pcie.0,chassis=2 \
	-device virtio-9p-pci,fsdev=root,mount_tag=root,bus=rp1,x-pcie-pm-no-soft-reset=on \
	-fsdev local,id=out,path="$out/share",security_model=none,multidevs=remap \
	-device virtio-9p-pci,fsdev=out,mount_tag=out,bus=rp2,x-pcie-pm-no-soft-reset=on \
	> "$out/qemu.log" 2>&1
rc=$?
[ $rc = 124 ] && echo "run.sh: VM timed out after ${TIMEOUT:-120} s"
rm -f "$out/share/$mod"
cp "$out"/share/* "$out"/ 2>/dev/null
[ $rc = 124 ] && [ -s "$out/hung" ] &&
	echo "RESULT $(cat "$out/hung") FAIL: suspend did not return (VM hung)" >> "$out/results"

echo "run.sh: $(grep -a -m1 'Linux version' "$out/console" | sed 's/.*Linux version \([^ ]*\).*/\1/'), results in $out"
grep -a -E 'ucsi_mock|ucsi|WARNING|BUG|lockdep|possible .* deadlock|Freezing|blocked for more' "$out/console" |
	grep -v -E 'guest-init: scenario|RESULT' | sed 's/^/  /' | head -60
cat "$out/results" 2>/dev/null
n=$(grep -c '^RESULT' "$out/results" 2>/dev/null)
[ "${n:-0}" -gt 0 ] || { echo "run.sh: no results"; exit 2; }
grep -q '^RESULT [^ ]* FAIL' "$out/results" && exit 1
grep -q '^RESULT [^ ]* NOVERDICT' "$out/results" && exit 2
exit 0
