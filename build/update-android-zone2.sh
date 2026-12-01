#!/usr/bin/env bash
# Refresh the zone2 Android artifacts from the completed Android build.
#
# GKI zone2: boot.img (kernel), init_boot.img (generic ramdisk) and
# vendor_boot.img (vendor ramdisk/modules).  Both ramdisks are loaded by
# hvisor-tool at separate addresses; the vendor ramdisk carries the
# first_stage_ramdisk overlay.
# - copy/unpack boot.img, init_boot.img, vendor_boot.img
# - update zone2-android14-Image/ramdisk/vendor-ramdisk in the boot tree
# - update the runtime copies in the zone0 rootfs (/opt/hvisor)
# - update the nested GPT zone2_android.img partitions
set -euo pipefail

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
ANDROID_OUT="${ANDROID_OUT:-$HAIER/android-out}"
TREE="${TREE:-$OUT/hvisor_boot-tree}"
ROOTFS_IMG="${ROOTFS_IMG:-$OUT/rootfs/zone0_rootfs.img}"
AIMG="$ANDROID_OUT/out/target/product/sysoul_x3300"
ROCKDEV="$ANDROID_OUT/rockdev/Image-sysoul_x3300"
UNPACK="${UNPACK:-$HAIER/android14_sdk/mkcombinedroot/bin/unpack_bootimg}"
Z2="$OUT/android/zone2_android.img"

[ -x "$UNPACK" ] || { echo "missing unpack_bootimg: $UNPACK" >&2; exit 1; }
[ -f "$AIMG/boot.img" ] || { echo "missing new boot.img" >&2; exit 1; }
[ -f "$AIMG/init_boot.img" ] || { echo "missing new init_boot.img" >&2; exit 1; }
[ -f "$AIMG/vendor_boot.img" ] || { echo "missing new vendor_boot.img" >&2; exit 1; }
[ -f "$AIMG/super.img" ] || { echo "missing new super.img" >&2; exit 1; }
[ -f "$Z2" ] || { echo "missing zone2_android.img" >&2; exit 1; }

mkdir -p "$OUT/android"
for f in boot.img init_boot.img vendor_boot.img dtbo.img vbmeta.img \
         baseparameter.img super.img resource.img parameter.txt update.img; do
    src="$AIMG/$f"
    [ -f "$src" ] || src="$ROCKDEV/$f"
    [ -f "$src" ] || { echo "missing $f in Android output" >&2; exit 1; }
    install -m 0644 "$src" "$OUT/android/$f"
done

rm -rf "$OUT/android/boot-unpacked" "$OUT/android/init_boot-unpacked" \
       "$OUT/android/vendor_boot-unpacked"
mkdir -p "$OUT/android/boot-unpacked" "$OUT/android/init_boot-unpacked" \
         "$OUT/android/vendor_boot-unpacked"
"$UNPACK" --boot_img "$OUT/android/boot.img" --out "$OUT/android/boot-unpacked"
"$UNPACK" --boot_img "$OUT/android/init_boot.img" --out "$OUT/android/init_boot-unpacked"
"$UNPACK" --boot_img "$OUT/android/vendor_boot.img" --out "$OUT/android/vendor_boot-unpacked"

# hvisor-tool loads the vendor kernel Image built from kernel-6.1
# (PRODUCT_OUT/kernel), the generic init_boot ramdisk and the vendor_boot
# ramdisk (which contains first_stage_ramdisk/fstab and vendor modules).
KERNEL_IMG="$AIMG/kernel"
[ -f "$KERNEL_IMG" ] || KERNEL_IMG="$OUT/android/boot-unpacked/kernel"
install -m 0644 "$KERNEL_IMG" "$TREE/zone2-android14-Image"
install -m 0644 "$OUT/android/init_boot-unpacked/ramdisk" \
    "$TREE/zone2-android14-ramdisk"
install -m 0644 "$OUT/android/vendor_boot-unpacked/vendor_ramdisk00" \
    "$TREE/zone2-android14-vendor-ramdisk"

# Runtime copies used by hvisor-tool in zone0.
debugfs_put() {
    local src="$1" dst="$2"
    debugfs -w -R "rm $dst" "$ROOTFS_IMG" >/dev/null 2>&1 || true
    debugfs -w -R "write $src $dst" "$ROOTFS_IMG" >/dev/null
}
debugfs_put "$TREE/zone2-android14-Image" /opt/hvisor/zone2-android14-Image
debugfs_put "$TREE/zone2-android14-ramdisk" /opt/hvisor/zone2-android14-ramdisk
debugfs_put "$TREE/zone2-android14-vendor-ramdisk" \
    /opt/hvisor/zone2-android14-vendor-ramdisk

# Nested GPT offsets (1 MiB units) from the existing zone2 system disk.
dd if="$OUT/android/dtbo.img"          of="$Z2" bs=1M seek=21   conv=notrunc status=none
dd if="$OUT/android/vbmeta.img"        of="$Z2" bs=1M seek=26   conv=notrunc status=none
dd if="$OUT/android/boot.img"          of="$Z2" bs=1M seek=28   conv=notrunc status=none
dd if="$OUT/android/baseparameter.img" of="$Z2" bs=1M seek=979  conv=notrunc status=none
# The Android build emits a sparse super.img (magic 0xed26ff3a).
# The guest fs_mgr expects the raw LP super, so convert before writing.
SIMG2IMG="${SIMG2IMG:-$ANDROID_OUT/out/host/linux-x86/bin/simg2img}"
SUPER_IMG="$OUT/android/super.img"
if file "$SUPER_IMG" | grep -q 'Android sparse image'; then
    SUPER_RAW="$OUT/android/super.raw.img"
    "$SIMG2IMG" "$SUPER_IMG" "$SUPER_RAW"
    SUPER_IMG="$SUPER_RAW"
fi
dd if="$SUPER_IMG"                      of="$Z2" bs=1M seek=981  conv=notrunc status=none
dd if="$OUT/android/init_boot.img"     of="$Z2" bs=1M seek=4100 conv=notrunc status=none
dd if="$OUT/android/vendor_boot.img"   of="$Z2" bs=1M seek=4105 conv=notrunc status=none
# zone2 misc must stay a zero BCB, and metadata must start clean so a stale
# RescueParty boot reason does not send the next boot to recovery.
dd if=/dev/zero of="$Z2" bs=1M seek=16 count=4 conv=notrunc status=none
dd if=/dev/zero of="$Z2" bs=1M seek=960 count=16 conv=notrunc status=none

# out/final/direct/zone2_android.img is a hardlink to out/android/zone2_android.img;
# the dd writes above update the shared inode, so no copy is needed.

echo "zone2 Android artifacts refreshed:"
stat -c '%n %s bytes' "$TREE/zone2-android14-Image" \
    "$TREE/zone2-android14-ramdisk" "$TREE/zone2-android14-vendor-ramdisk" \
    "$Z2" "$OUT/final/direct/zone2_android.img"
