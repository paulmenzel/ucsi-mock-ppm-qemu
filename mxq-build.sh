#!/bin/bash
#
# mxq-build.sh - build the test kernels for run.sh on an MXQ node:
#
#   mxqsub -N ucsi-freeze-test -m 956G -t 90m --processors=256 \
#     -o ~/src/dell-xps-13-9360/qemu-ucsi/logs/build.log \
#     ~/src/dell-xps-13-9360/qemu-ucsi/mxq-build.sh [BASE [FIX]]
#
# BASE (default 05441d697f7f9) is built from `git archive`; FIX (default
# 11dd12a720674) is BASE plus `git diff BASE FIX`, built incrementally in
# the same tree. Config: x86_64_defconfig + kvm_guest.config + kernel.config.
# ucsi_mock.c goes into drivers/usb/typec/ucsi/ of the copy in /dev/shm
# (never into the git tree), so `make tarzst-pkg` ships ucsi_mock.ko with
# its kernel. The tarballs land in out/{base,fix}.tar.zst.

set -euo pipefail

BASE=${1:-05441d697f7f9}
FIX=${2:-11dd12a720674}
STAGE=${STAGE:-$HOME/src/dell-xps-13-9360/qemu-ucsi}
GIT=$HOME/src/linux
OUT=$STAGE/out

# MarIuX caps open files at 4096; keep roughly 64 fds per parallel job.
ulimit -n "$(ulimit -Hn)" 2>/dev/null || true
FD_CAP=$(( $(ulimit -n) / 64 ))
JOBS=${JOBS:-$(( $(nproc) < FD_CAP ? $(nproc) : FD_CAP ))}

WORK=/dev/shm/ucsi-freeze-test.$$
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/src" "$WORK/obj" "$OUT"

echo "=== node:  $(hostname)"
echo "=== date:  $(date -Is)"
echo "=== base:  $(git -C "$GIT" log --oneline -1 "$BASE")"
echo "=== fix:   $(git -C "$GIT" log --oneline -1 "$FIX")"
echo "=== -j $JOBS"

git -C "$GIT" archive "$BASE" | tar -x -C "$WORK/src"
git -C "$GIT" diff "$BASE" "$FIX" > "$WORK/fix.diff"

cd "$WORK/src"
cp "$STAGE/ucsi_mock.c" drivers/usb/typec/ucsi/
cat >> drivers/usb/typec/ucsi/Kconfig <<'EOF'

config TYPEC_UCSI_MOCK
	tristate "UCSI mock PPM for suspend tests (out of tree)"
	depends on TYPEC_UCSI
EOF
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
patch -p1 < "$WORK/fix.diff"
build fix

ls -lh "$OUT"
echo "=== BUILD SUCCEEDED ==="
