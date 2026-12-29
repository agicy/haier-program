#!/usr/bin/env bash
# Package stage inside the container: refresh the zone2 Android artifacts,
# rebuild the zone0/zone1 rootfs + hvisor_boot.ext4, and assemble update.img.
set -euo pipefail

[ "$(id -u)" -ne 0 ] || { echo "refusing to package as root" >&2; exit 1; }

HAIER="${HAIER:-/haier}"
PROG="${PROG:-$HAIER/program}"
OUT="${OUT:-$HAIER/out}"
HV="${HV:-$HAIER/hvisor}"
ANDROID_OUT="${ANDROID_OUT:-$HAIER/android-out}"
ANDROID_SDK="${ANDROID_SDK:-$HAIER/android14_sdk}"
LINUX_SDK="${LINUX_SDK:-${SDK:-$HAIER/linux61_sdk}}"
D="${D:-$HAIER/deploy}"
ARCHIVE="${ARCHIVE:-$HAIER/sdk_origin/linux61/rootfs/Debian12-Xfce_rootfs_v1.2-73_20260130.7z}"

die() { echo "package: $*" >&2; exit 1; }

[ -d "$PROG/build" ] || die "missing program scripts: $PROG/build"
[ -d "$OUT" ] || die "missing out directory: $OUT"
[ -d "$HV" ] || die "missing hvisor repo: $HV"
[ -d "$ANDROID_SDK" ] || die "missing Android SDK: $ANDROID_SDK"
[ -d "$ANDROID_OUT" ] || die "missing android-out: $ANDROID_OUT"
[ -f "$ARCHIVE" ] || die "missing Debian base archive: $ARCHIVE"

mkdir -p "$OUT" "$D" "$OUT/rootfs" "$OUT/android" "$OUT/hvisor_boot-tree" "$OUT/final/direct"

export HAIER PROG OUT HV ANDROID_OUT ANDROID_SDK D ARCHIVE
export RKIMAGE="${RKIMAGE:-$ANDROID_SDK/RKTools/linux/Linux_Pack_Firmware/rockdev/rkImageMaker}"

if [ -z "${CLKSET_CC:-}" ]; then
    CLKSET_CC="$(find "$LINUX_SDK/prebuilts/gcc/linux-x86/aarch64" \
        -maxdepth 4 -type f -name aarch64-none-linux-gnu-gcc 2>/dev/null | head -1 || true)"
fi
export CLKSET_CC
[ -x "$CLKSET_CC" ] || die "missing aarch64 compiler under $LINUX_SDK/prebuilts/gcc"

# make-rootfs.sh uses SDK to mean sdk_origin/linux61; do not leak the
# extracted SDK path into it.
unset SDK

# If the compile stage did not build AMP, build it now from Linux SDK sources.
if [ ! -f "$OUT/final/Image/amp.img" ]; then
    [ -f "$PROG/build/make-amp.sh" ] || die "missing $PROG/build/make-amp.sh"
    SDK="$LINUX_SDK" OUT="$OUT" sh "$PROG/build/make-amp.sh"
fi

# Create blank data disks and the nested zone2 GPT from scratch when this is
# a clean build (existing images are reused).
bash "$PROG/build/make-disk-images.sh"

bash "$PROG/build/update-android-zone2.sh"
bash "$PROG/build/make-rootfs.sh"
bash "$PROG/build/make-deploy.sh"

echo "package stage complete: $D/update.img"
