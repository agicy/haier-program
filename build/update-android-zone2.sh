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
[ -f "$Z2" ] || { echo "missing zone2_android.img (run package.sh to create it)" >&2; exit 1; }
mkdir -p "$OUT/android" "$TREE" "$OUT/final/direct"

# Patch the metadata filesystem type in both copies of the Android fstab.
# The source tree also has BOARD_USE_EXT4_METADATA, but deployment must work
# with an already-built Android output as well: rebuilding the whole vendor
# image just for one word is unnecessary.
patch_fstab_metadata_ext4() {
    local f="$1"
    [ -f "$f" ] || return 0
    sed -i -E 's#(/dev/block/by-name/metadata[[:space:]]+/metadata[[:space:]]+)f2fs#\1ext4#' "$f"
}

patch_vendor_ramdisk_fstab() {
    local img="$1"
    local work="$OUT/android/vendor_ramdisk_fstab"
    local raw="$work/ramdisk.cpio"
    rm -rf "$work"
    mkdir -p "$work"
    lz4 -d -c "$img" > "$raw"
    # The vendor ramdisk is one or more concatenated newc archives (vendor
    # ramdisk + vendor_dlkm).  Do not extract/repackage it: cpio deduplicates
    # paths across archives and drops hardlink/module entries.  Replace the
    # four bytes inside the uncompressed stream instead; f2fs and ext4 are
    # the same length, so every cpio record stays byte-for-byte intact.
    python3 -c '
import sys
p = sys.argv[1]
data = open(p, "rb").read()
old = b"/dev/block/by-name/metadata /metadata f2fs"
new = b"/dev/block/by-name/metadata /metadata ext4"
if old in data:
    data = data.replace(old, new)
elif new not in data:
    raise SystemExit("metadata fstab entry not found in vendor ramdisk")
open(p, "wb").write(data)
' "$raw"
    lz4 -l -9 -f -c "$raw" > "$work/vendor_ramdisk00"
    install -m 0644 "$work/vendor_ramdisk00" "$img"
}

repack_vendor_boot() {
    local work="$OUT/android/vendor_boot-unpacked"
    local src="$OUT/android/vendor_boot-repack-src"
    local mkbootimg="${MKBOOTIMG:-$ANDROID_OUT/out/host/linux-x86/bin/mkbootimg}"
    local out="$OUT/android/vendor_boot.patched.img"
    local -a args
    local i
    [ -x "$mkbootimg" ] || mkbootimg="$ANDROID_OUT/mkcombinedroot/bin/mkbootimg"
    if [ ! -x "$mkbootimg" ]; then
        echo "warning: mkbootimg missing; zone2 vendor_boot keeps the old fstab" >&2
        return 0
    fi
    rm -rf "$src"
    mkdir -p "$src"
    mapfile -d '' -t args < <("$UNPACK" --boot_img "$OUT/android/vendor_boot.img" \
        --out "$src" --format=mkbootimg -0)
    # Point the repack at the already-patched ramdisk.  unpack_bootimg emits
    # a fragment record; a single vendor ramdisk is the same image but avoids
    # mkbootimg's --ramdisk_name requirement.
    for i in "${!args[@]}"; do
        if [ "${args[$i]}" = "$src/vendor_ramdisk00" ]; then
            args[$i]="$work/vendor_ramdisk00"
        fi
        if [ "${args[$i]}" = "--vendor_ramdisk_fragment" ]; then
            args[$i]="--vendor_ramdisk"
        fi
    done
    "$mkbootimg" "${args[@]}" --vendor_boot "$out"
    install -m 0644 "$out" "$OUT/android/vendor_boot.img"
}

patch_super_vendor_fstab() {
    local super="$1"
    local lpdump="$ANDROID_OUT/out/host/linux-x86/bin/lpdump"
    local work="$OUT/android/vendor_fstab_patch"
    local vendor="$work/vendor.img" fstab="$work/fstab.rk30board"
    local line start count
    [ -x "$lpdump" ] || { echo "warning: lpdump missing; vendor fstab not patched" >&2; return 0; }
    line=$("$lpdump" "$super" | awk '
        /^  Name: vendor$/ { part=1; next }
        part && /^  Extents:$/ { ext=1; next }
        ext && /linear super/ { print; exit }')
    [ -n "$line" ] || { echo "cannot find vendor extent in super" >&2; return 1; }
    start=$(echo "$line" | awk '{print $NF}')
    count=$(echo "$line" | awk '{print $3 - $1 + 1}')
    rm -rf "$work"
    mkdir -p "$work"
    dd if="$super" of="$vendor" bs=512 skip="$start" count="$count" status=none
    if [ -f "$AIMG/vendor/etc/fstab.rk30board" ]; then
        cp "$AIMG/vendor/etc/fstab.rk30board" "$fstab"
    else
        debugfs -R "dump /etc/fstab.rk30board $fstab" "$vendor" >/dev/null 2>&1
    fi
    patch_fstab_metadata_ext4 "$fstab"
    debugfs -w -R "rm /etc/fstab.rk30board" "$vendor" >/dev/null 2>&1 || true
    debugfs -w -R "write $fstab /etc/fstab.rk30board" "$vendor" >/dev/null
    debugfs -w -R "set_inode_field /etc/fstab.rk30board mode 0100644" "$vendor" >/dev/null 2>&1 || true
    set +e
    e2fsck -f -y "$vendor" >/dev/null 2>&1
    local rc=$?
    set -e
    [ "$rc" -le 2 ] || { echo "vendor image e2fsck failed (rc=$rc)" >&2; return 1; }
    dd if="$vendor" of="$super" bs=512 seek="$start" conv=notrunc status=none
}

# Patch the fstab copies in the build output so preflight and later runs see
# the same filesystem type that the deployed images use.
for f in "$AIMG/vendor/etc/fstab.rk30board" \
         "$AIMG/vendor_ramdisk/first_stage_ramdisk/fstab.rk30board" \
         "$AIMG/vendor_ramdisk/fstab.rk30board"; do
    patch_fstab_metadata_ext4 "$f"
done

mkdir -p "$OUT/android"
for f in boot.img init_boot.img vendor_boot.img dtbo.img vbmeta.img \
         baseparameter.img super.img resource.img parameter.txt; do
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
patch_vendor_ramdisk_fstab "$OUT/android/vendor_boot-unpacked/vendor_ramdisk00"
repack_vendor_boot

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
# On a clean build the rootfs has not been created yet; make-rootfs.sh stages
# these three files from $TREE into the new rootfs, and make-hvisor-boot.sh
# refreshes them again afterwards.
if [ -f "$ROOTFS_IMG" ]; then
    debugfs_put "$TREE/zone2-android14-Image" /opt/hvisor/zone2-android14-Image
    debugfs_put "$TREE/zone2-android14-ramdisk" /opt/hvisor/zone2-android14-ramdisk
    debugfs_put "$TREE/zone2-android14-vendor-ramdisk" \
        /opt/hvisor/zone2-android14-vendor-ramdisk
fi

# Nested GPT offsets (1 MiB units) from the existing zone2 system disk.
dd if="$OUT/android/dtbo.img"          of="$Z2" bs=1M seek=21   conv=notrunc status=none
dd if="$OUT/android/vbmeta.img"        of="$Z2" bs=1M seek=26   conv=notrunc status=none
dd if="$OUT/android/boot.img"          of="$Z2" bs=1M seek=28   conv=notrunc status=none
dd if="$OUT/android/baseparameter.img" of="$Z2" bs=1M seek=979  conv=notrunc status=none
# The Android build emits a sparse super.img (magic 0xed26ff3a).
# The guest fs_mgr expects the raw LP super, so convert before writing.
SIMG2IMG="${SIMG2IMG:-$ANDROID_OUT/out/host/linux-x86/bin/simg2img}"
MKE2FS="${MKE2FS:-mke2fs}"
META_IMG="$OUT/android/metadata.img"
SUPER_IMG="$OUT/android/super.img"
if file "$SUPER_IMG" | grep -q 'Android sparse image'; then
    SUPER_RAW="$OUT/android/super.raw.img"
    "$SIMG2IMG" "$SUPER_IMG" "$SUPER_RAW"
    SUPER_IMG="$SUPER_RAW"
fi
patch_super_vendor_fstab "$SUPER_IMG"
dd if="$SUPER_IMG"                      of="$Z2" bs=1M seek=981  conv=notrunc status=none
dd if="$OUT/android/init_boot.img"     of="$Z2" bs=1M seek=4100 conv=notrunc status=none
dd if="$OUT/android/vendor_boot.img"   of="$Z2" bs=1M seek=4105 conv=notrunc status=none
# zone2 misc must stay a zero BCB.  The 16 MiB metadata partition is too
# small for F2FS (F2FS_MIN_SEGMENTS=9), so preformat it ext4; both the vendor
# ramdisk first-stage fstab and /vendor/etc/fstab.rk30board use ext4 when
# BOARD_USE_EXT4_METADATA=true.
dd if=/dev/zero of="$Z2" bs=1M seek=16 count=4 conv=notrunc status=none
rm -f "$META_IMG"
truncate -s 16M "$META_IMG"
"$MKE2FS" -q -t ext4 -F -L metadata -m 0 -O ^has_journal "$META_IMG"
dd if="$META_IMG" of="$Z2" bs=1M seek=960 conv=notrunc status=none

# out/final/direct/zone2_android.img is a hardlink to out/android/zone2_android.img;
# the dd writes above update the shared inode, so no copy is needed.
ln -f "$Z2" "$OUT/final/direct/zone2_android.img"

echo "zone2 Android artifacts refreshed:"
stat -c '%n %s bytes' "$TREE/zone2-android14-Image" \
    "$TREE/zone2-android14-ramdisk" "$TREE/zone2-android14-vendor-ramdisk" \
    "$Z2" "$OUT/final/direct/zone2_android.img"
