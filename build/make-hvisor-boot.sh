#!/usr/bin/env bash
# Rebuild the hvisor_boot staging tree and ext4 image from the build outputs.
#
# Responsibilities:
#   * build the external zone0/zone1 initramfs from program/initramfs/
#   * copy the current out/boot artifacts into the hvisor_boot tree
#   * write linux,initrd-start/end into the zone0 and zone1 DTBs
#   * refresh the zone1 initramfs/DTB/configs in the zone0 rootfs image
#   * verify boot.scr and mkfs.ext4
set -euo pipefail

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
TREE="${TREE:-$OUT/hvisor_boot-tree}"
IMG="${IMG:-$OUT/hvisor_boot.ext4}"
SIZE="${SIZE:-512M}"
LABEL="${LABEL:-hvisor_boot}"
HV="${HV:-$HAIER/hvisor}"
ROOTFS_IMG="${ROOTFS_IMG:-$OUT/rootfs/zone0_rootfs.img}"
CONFIGS="$HV/platform/aarch64/sysoul_x3300/configs"

ZONE0_INITRD_ADDR=$((0x24000000))
ZONE1_INITRD_ADDR=$((0x34000000))
ZONE1_DTB_NAME="sysoul_x3300_zone1-linux-npu.dtb"

[ -d "$TREE" ] || { echo "missing hvisor_boot tree: $TREE" >&2; exit 1; }
mkdir -p "$OUT/hvisor-tool/rootfs-configs" "$TREE/configs"
[ -f "$OUT/boot/boot.cmd" ] && [ -f "$OUT/boot/boot.scr" ] || {
    echo "missing $OUT/boot/boot.cmd or boot.scr; run build-in-container.sh first" >&2
    exit 1
}
[ -f "$OUT/boot/zone0.dtb" ] || { echo "missing $OUT/boot/zone0.dtb" >&2; exit 1; }
[ -f "$OUT/rootfs/zone0_rootfs.img" ] || { echo "missing $OUT/rootfs/zone0_rootfs.img" >&2; exit 1; }

# 1. External initramfs images (from program/initramfs, not from the kernel).
"$HAIER/program/build/make-initramfs.sh"

# 2. Copy the current build outputs into the boot tree.
for f in boot.cmd boot.scr hvisor.bin Image zone0.dtb zone1-linux-npu.dtb \
         zone2-android.dtb sysoul_iron.dtb zone0-initramfs.cpio.gz \
         zone1-initramfs.cpio.gz; do
    [ -f "$OUT/boot/$f" ] || { echo "missing $OUT/boot/$f" >&2; exit 1; }
    install -m 0644 "$OUT/boot/$f" "$TREE/$f"
done

# 3. Patch initrd windows into the DTBs. hvisor-tool uses the 202609 name for
#    zone1; both the boot tree and the zone0 rootfs need the same DTB.
patch_initrd() {
    local dtb="$1" addr="$2" size="$3"
    local end=$((addr + size))
    fdtput -t x "$dtb" /chosen linux,initrd-start "$(printf '0x%x' "$addr")"
    fdtput -t x "$dtb" /chosen linux,initrd-end   "$(printf '0x%x' "$end")"
}

z0_size=$(stat -c '%s' "$OUT/boot/zone0-initramfs.cpio.gz")
z1_size=$(stat -c '%s' "$OUT/boot/zone1-initramfs.cpio.gz")

patch_initrd "$OUT/boot/zone0.dtb" "$ZONE0_INITRD_ADDR" "$z0_size"
patch_initrd "$TREE/zone0.dtb" "$ZONE0_INITRD_ADDR" "$z0_size"

patch_initrd "$OUT/boot/zone1-linux-npu.dtb" "$ZONE1_INITRD_ADDR" "$z1_size"
patch_initrd "$TREE/zone1-linux-npu.dtb" "$ZONE1_INITRD_ADDR" "$z1_size"
install -m 0644 "$OUT/boot/zone1-linux-npu.dtb" "$TREE/$ZONE1_DTB_NAME"
patch_initrd "$TREE/$ZONE1_DTB_NAME" "$ZONE1_INITRD_ADDR" "$z1_size"
# Drop the old date-prefixed runtime copy from earlier images.
rm -f "$TREE/202609-sysoul_x3300_zone1-linux-npu.dtb"

# zone2 Android (GKI): hvisor-tool loads the vendor ramdisk first, then the
# init_boot generic ramdisk immediately after the 512-byte aligned vendor
# ramdisk.  The DTB window must cover both.
z2_vendor_size=$(stat -c '%s' "$TREE/zone2-android14-vendor-ramdisk")
z2_init_size=$(stat -c '%s' "$TREE/zone2-android14-ramdisk")
z2_vendor_aligned=$(( (z2_vendor_size + 511) / 512 * 512 ))
z2_start=$((0x5b000000))
z2_init_addr=$(printf '0x%x' $((z2_start + z2_vendor_aligned)))
z2_size=$((z2_vendor_aligned + z2_init_size))
patch_initrd "$OUT/boot/zone2-android.dtb" "$z2_start" "$z2_size"
patch_initrd "$TREE/zone2-android.dtb" "$z2_start" "$z2_size"
# zone2-android14.dtb is installed from the patched $OUT/boot copy below.

patch_zone2_cfg() {
    python3 - "$1" "$z2_init_addr" <<'PY'
import json, sys

path, addr = sys.argv[1], sys.argv[2]
with open(path) as f:
    cfg = json.load(f)
for module in cfg.get("modules", []):
    if module.get("name") == "ramdisk":
        module["load_paddr"] = addr
with open(path, "w") as f:
    json.dump(cfg, f, indent=4)
    f.write("\n")
PY
}

# 4. Refresh the runtime copies in the zone0 rootfs:
#    - zone1 initramfs (hvisor-tool loads it from /opt/hvisor)
#    - zone1 DTB with the matching initrd window
#    - hvisor-tool configs (zone2 no longer owns the eMMC IRQ)
debugfs_put() {
    local src="$1" dst="$2"
    debugfs -w -R "rm $dst" "$ROOTFS_IMG" >/dev/null 2>&1 || true
    debugfs -w -R "write $src $dst" "$ROOTFS_IMG" >/dev/null
}

# The hvisor-tool binary and kernel module are rebuilt by the container;
# refresh them in the zone0 rootfs as well.  debugfs "write" creates 0644,
# so restore the executable bit on the tool.
debugfs_put "$OUT/hvisor-tool/hvisor" /opt/hvisor/hvisor
debugfs_put "$OUT/hvisor-tool/hvisor.ko" /opt/hvisor/hvisor.ko
debugfs -w -R "sif /opt/hvisor/hvisor mode 0100755" "$ROOTFS_IMG" >/dev/null
debugfs -w -R "sif /opt/hvisor/hvisor.ko mode 0100644" "$ROOTFS_IMG" >/dev/null

debugfs_put "$OUT/boot/zone1-initramfs.cpio.gz" /opt/hvisor/zone1-initramfs.cpio.gz
debugfs_put "$OUT/boot/zone1-linux-npu.dtb" "/opt/hvisor/$ZONE1_DTB_NAME"
debugfs -w -R "rm /opt/hvisor/202609-sysoul_x3300_zone1-linux-npu.dtb" \
    "$ROOTFS_IMG" >/dev/null 2>&1 || true

# zone1 uses the same no-embedded kernel Image as zone0; its initramfs is
# external and loaded by hvisor-tool through the zone1 config modules.
install -m 0644 "$OUT/boot/Image" "$TREE/zone1-linux-Image"
rm -f "$TREE/202605-Image"
debugfs_put "$OUT/boot/Image" /opt/hvisor/zone1-linux-Image
debugfs -w -R "rm /opt/hvisor/202605-Image" "$ROOTFS_IMG" >/dev/null 2>&1 || true

# hvisor-tool's zone2 config points at zone2-android14.dtb; keep it in sync
# with the zone2 DTB built by the container.
install -m 0644 "$OUT/boot/zone2-android.dtb" "$TREE/zone2-android14.dtb"
debugfs_put "$OUT/boot/zone2-android.dtb" /opt/hvisor/zone2-android14.dtb

for cfg in zone1-linux-npu.json zone2-android.json zones-npu-android.json; do
    [ -f "$CONFIGS/$cfg" ] || continue
    install -m 0644 "$CONFIGS/$cfg" "$TREE/configs/$cfg"
    install -m 0644 "$CONFIGS/$cfg" "$OUT/hvisor-tool/rootfs-configs/$cfg"
    debugfs_put "$CONFIGS/$cfg" "/opt/hvisor/configs/$cfg"
done

# Keep the runtime config in sync with the vendor ramdisk written above.
patch_zone2_cfg "$OUT/hvisor-tool/rootfs-configs/zone2-android.json"
install -m 0644 "$OUT/hvisor-tool/rootfs-configs/zone2-android.json" \
    "$TREE/configs/zone2-android.json"
debugfs_put "$OUT/hvisor-tool/rootfs-configs/zone2-android.json" \
    /opt/hvisor/configs/zone2-android.json

# Split hvisor-tool.service into virtio/zones services and enable the zone0
# bridge/tap setup at boot. This also removes the old combined service.
"$HAIER/program/build/setup-zone-services.sh"

# 5. Verify that the rootfs image's zone1 initramfs and DTB match the boot tree.
debugfs -R "stat /opt/hvisor/zone1-initramfs.cpio.gz" "$ROOTFS_IMG" 2>/dev/null |
    grep -q "Size: $z1_size" || {
    echo "rootfs zone1-initramfs size mismatch" >&2
    exit 1
}

# 6. boot.scr must be the SDK mkimage uImage (0xffffffff table terminator).
term="$(od -An -tx1 -j 68 -N 4 "$TREE/boot.scr" | tr -d ' \n')"
[ "$term" = "ffffffff" ] || {
    echo "bad boot.scr table terminator: $term (expected ffffffff)" >&2
    echo "regenerate boot.scr with the U-Boot tree's tools/mkimage" >&2
    exit 1
}

# 7. Kernel Image must not carry the old shared embedded initramfs.
if strings "$TREE/Image" | grep -q "Early userspace for the hvisor root zone"; then
    echo "kernel Image still contains the old embedded initramfs" >&2
    exit 1
fi

mkfs.ext4 -F -L "$LABEL" -d "$TREE" "$IMG" "$SIZE"
echo "rebuilt $IMG from $TREE"
echo "zone0 initrd: $((ZONE0_INITRD_ADDR))..$((ZONE0_INITRD_ADDR + z0_size))"
echo "zone1 initrd: $((ZONE1_INITRD_ADDR))..$((ZONE1_INITRD_ADDR + z1_size))"
