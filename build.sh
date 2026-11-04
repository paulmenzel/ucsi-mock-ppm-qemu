#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# build.sh - build test kernels with ucsi_mock.ko for run.sh
#
# Usage: build.sh LINUX BASE [FIX]
#   LINUX  a Linux git tree
#   BASE   the commit to test, built from `git archive`
#   FIX    optional second commit (a candidate fix): BASE plus
#          `git diff BASE FIX`, built incrementally in the same tree
#
# Environment:
#   OUT      where the tarballs go (default: out/ next to this script)
#   WORKDIR  scratch space for the sources and objects (default
#            ${TMPDIR:-/tmp}); a tmpfs like /dev/shm makes it faster
#   JOBS     parallel make jobs (default: nproc, capped by the open file
#            limit)
#
# Config: x86_64_defconfig + kvm_guest.config + kernel.config.
# ucsi_mock.c goes into drivers/usb/typec/ucsi/ of the build copy (never
# into the git tree), so `make tarzst-pkg` ships ucsi_mock.ko with its
# kernel. The tarballs land in OUT/base.tar.zst and OUT/fix.tar.zst.

set -euo pipefail

usage() { echo "usage: build.sh LINUX BASE [FIX]" >&2; exit 2; }
[ $# -ge 2 ] && [ $# -le 3 ] || usage
GIT=$1
BASE=$2
FIX=${3:-}
STAGE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$STAGE/out}

# Some systems cap open files at 4096; keep roughly 64 fds per make job.
ulimit -n "$(ulimit -Hn)" 2>/dev/null || true
FD_CAP=$(( $(ulimit -n) / 64 ))
JOBS=${JOBS:-$(( $(nproc) < FD_CAP ? $(nproc) : FD_CAP ))}

WORK=$(mktemp -d "${WORKDIR:-${TMPDIR:-/tmp}}/ucsi-mock-build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/src" "$WORK/obj" "$OUT"

echo "=== host:  $(hostname)"
echo "=== date:  $(date -Is)"
echo "=== base:  $(git -C "$GIT" log --oneline -1 "$BASE")"
[ -z "$FIX" ] || echo "=== fix:   $(git -C "$GIT" log --oneline -1 "$FIX")"
echo "=== work:  $WORK, -j $JOBS"

git -C "$GIT" archive "$BASE" | tar -x -C "$WORK/src"
[ -z "$FIX" ] || git -C "$GIT" diff "$BASE" "$FIX" > "$WORK/fix.diff"

cd "$WORK/src"
cp "$STAGE/ucsi_mock.c" drivers/usb/typec/ucsi/
cat >> drivers/usb/typec/ucsi/Kconfig <<'KCONFIG'

config TYPEC_UCSI_MOCK
	tristate "UCSI mock PPM for suspend tests (out of tree)"
	depends on TYPEC_UCSI
KCONFIG
echo 'obj-$(CONFIG_TYPEC_UCSI_MOCK) += ucsi_mock.o' >> drivers/usb/typec/ucsi/Makefile

make -s O="$WORK/obj" x86_64_defconfig kvm_guest.config
scripts/kconfig/merge_config.sh -m -O "$WORK/obj" "$WORK/obj/.config" "$STAGE/kernel.config"
make -s O="$WORK/obj" olddefconfig
bad=0
while IFS= read -r line; do
	grep -qxF "$line" "$WORK/obj/.config" || { echo "config mismatch: want '$line'"; bad=1; }
done < <(grep '^CONFIG_' "$STAGE/kernel.config")
[ "$bad" = 0 ] || exit 1

build() {
	local name=$1
	scripts/config --file "$WORK/obj/.config" --set-str LOCALVERSION "-ucsi-$name"
	make -s O="$WORK/obj" olddefconfig
	echo "=== building $name"
	time make -j"$JOBS" O="$WORK/obj" tarzst-pkg > "$WORK/build-$name.log" 2>&1 ||
		{ tail -50 "$WORK/build-$name.log"; exit 1; }
	grep -E 'warning:|error:' "$WORK/build-$name.log" || true
	cp -v "$WORK"/obj/linux-*-ucsi-"$name"*.tar.zst "$OUT/$name.tar.zst"
}

build base
if [ -n "$FIX" ]; then
	patch -p1 < "$WORK/fix.diff"
	build fix
fi

echo "=== work space used: $(du -sh "$WORK" | cut -f1)"
ls -lh "$OUT"
echo "=== BUILD SUCCEEDED ==="
