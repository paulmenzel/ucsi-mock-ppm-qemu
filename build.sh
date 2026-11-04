#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# build.sh - build test kernels with ucsi_mock.ko for run.sh
#
# Usage: build.sh [--mxq] LINUX BASE [FIX]
#   --mxq  do not build here, submit this build as a job to an MXQ
#          cluster (mxqsub) and return; see below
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
#
# With --mxq, the job blocks a whole node and builds in WORKDIR (default
# /dev/shm there). MXQ_OPTS replaces the default mxqsub resource options
# "-m 956G -t 90m --processors=256". The node must see LINUX, OUT and
# this script under the same paths, so they cannot be on node-local
# storage. The build log goes to OUT/build-DATE.log.

set -euo pipefail

usage() { echo "usage: build.sh [--mxq] LINUX BASE [FIX]" >&2; exit 2; }
mxq=
if [ "${1:-}" = --mxq ]; then
	mxq=1
	shift
fi
[ $# -ge 2 ] && [ $# -le 3 ] || usage
GIT=$1
BASE=$2
FIX=${3:-}
STAGE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$STAGE/out}

if [ -n "$mxq" ]; then
	command -v mxqsub > /dev/null || { echo "build.sh: --mxq needs mxqsub" >&2; exit 2; }
	git -C "$GIT" rev-parse -q --verify "$BASE^{commit}" > /dev/null &&
		{ [ -z "$FIX" ] || git -C "$GIT" rev-parse -q --verify "$FIX^{commit}" > /dev/null; } ||
		{ echo "build.sh: unknown commit in $GIT" >&2; exit 2; }
	mkdir -p "$OUT"
	GIT=$(cd "$GIT" && pwd)
	OUT=$(cd "$OUT" && pwd)
	case "$OUT" in
	/tmp|/tmp/*|/dev/shm|/dev/shm/*|/run/*)
		echo "build.sh: OUT=$OUT is local to this machine; the MXQ node cannot write to it" >&2
		exit 2
		;;
	esac
	log=$OUT/build-$(date +%Y%m%d-%H%M%S).log
	# shellcheck disable=SC2086 # MXQ_OPTS is a list of options
	mxqsub -N ucsi-mock-ppm-qemu ${MXQ_OPTS:--m 956G -t 90m --processors=256} -o "$log" \
		env WORKDIR="${WORKDIR:-/dev/shm}" OUT="$OUT" ${JOBS:+JOBS="$JOBS"} \
		"$STAGE/build.sh" "$GIT" "$BASE" ${FIX:+"$FIX"} || exit
	echo "build.sh: submitted, log in $log"
	exit 0
fi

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
