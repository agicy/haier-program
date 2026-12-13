#!/usr/bin/env bash
# Runs inside the container as the unprivileged builder user.
# SDK is the host-side overlay merged directory; hvisor is the monorepo.
set -euo pipefail

[ "$(id -u)" -ne 0 ] || { echo "refusing to build as root" >&2; exit 1; }

SDK="${SDK:-/sdk}"
HV="${HV:-/src/hvisor}"
OUT="${OUT:-/out}"
JOBS="${JOBS:-$(nproc)}"
BOARD="${BOARD:-aarch64/sysoul_x3300}"

rm -rf "$OUT/boot"
mkdir -p "$OUT"/{boot,hvisor-tool,model,network}

# The SDK is an overlay: lower is read-only, writes go to the host upper.
# Build in-source; there is no separate /work build directory.
KERNEL_SRC="$SDK/kernel-6.1"
UBOOT_SRC="$SDK/u-boot"

GCC_DIR="$(find "$SDK/prebuilts/gcc/linux-x86/aarch64" -maxdepth 1 -type d -name 'gcc-arm-*' | head -1)"
if [ -n "$GCC_DIR" ]; then
    export CROSS_COMPILE="$GCC_DIR/bin/aarch64-none-linux-gnu-"
    export PATH="$GCC_DIR/bin:$PATH"
fi

# hvisor monorepo (hvisor-tool is inside it, not a separate repo).
cd "$HV"
# cJSON is already present in the workspace image; only fetch submodules
# when it is actually missing (the build may be offline).
if [ ! -d "$HV/hvisor-tool/common/third_party/cJSON" ]; then
    git submodule update --init --recursive
fi
# hvisor platform.mk expects target/ under the source tree.
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HV/target}"
# Force the selected board; .config may still point at an older BID.
rm -f .config
make BID="$BOARD" defconfig
make all BID="$BOARD"

# Linux kernel, out-of-tree. hvisor-tool's kernel module uses this build tree.
make -C "$KERNEL_SRC" ARCH=arm64 sysoul_x3300_defconfig
# zone0/zone1 initramfs are external: zone0 is loaded by boot.scr at
# 0x24000000 and zone1 by hvisor-tool at 0x34000000. Do not bake the old
# shared zone0/zone1/QEMU init script into the kernel Image.
"$KERNEL_SRC/scripts/config" --file "$KERNEL_SRC/.config" \
    --set-str CONFIG_INITRAMFS_SOURCE "" \
    --enable CONFIG_OVERLAY_FS
make -C "$KERNEL_SRC" ARCH=arm64 olddefconfig
rm -f "$KERNEL_SRC"/usr/initramfs_data.cpio*
make -C "$KERNEL_SRC" ARCH=arm64 \
    Image dtbs modules -j"$JOBS"

# hvisor-tool: build both the user-space tool and hvisor.ko.
make -C "$HV/hvisor-tool" all \
    ARCH=arm64 LOG=LOG_INFO \
    KDIR="$KERNEL_SRC" \
    VIRTIO_SCMI=y \
    OUTPUT_DIR="$OUT/hvisor-tool"

make -C "$HV/platform/aarch64/sysoul_x3300/image/dts"

make -C "$UBOOT_SRC" sysoul_x3300_defconfig
if [ -f "$UBOOT_SRC/configs/rk-amp.config" ]; then
    cat "$UBOOT_SRC/configs/rk-amp.config" >> "$UBOOT_SRC/.config"
    make -C "$UBOOT_SRC" olddefconfig
fi
# Standard Rockchip full U-Boot FIT needs BL31 + OP-TEE input.
cp -f "$SDK/rkbin/bin/rk35/rk3588_bl31_v1.51.elf" "$UBOOT_SRC/bl31.elf"
cp -f "$SDK/rkbin/bin/rk35/rk3588_bl32_v1.20.bin" "$UBOOT_SRC/tee.bin"
make -C "$UBOOT_SRC" -j"$JOBS"
COMPRESSION=gzip make -C "$UBOOT_SRC" u-boot.itb

# hvisor boot payload.
HVISOR_BIN="$(find "$HV/target" "$CARGO_TARGET_DIR" -path '*/release/hvisor.bin' -type f 2>/dev/null | head -1 || true)"
[ -n "$HVISOR_BIN" ] || { echo "hvisor.bin not found" >&2; exit 1; }
install -m 0644 "$HVISOR_BIN" "$OUT/boot/hvisor.bin"
install -m 0644 "$KERNEL_SRC/arch/arm64/boot/Image" "$OUT/boot/Image"

# Only the board-relevant DTBs; do not copy every RK3588 DTB.
for dtb in sysoul_iron.dtb zone0.dtb zone1-linux-npu.dtb zone2-android.dtb; do
    [ -f "$HV/platform/aarch64/sysoul_x3300/image/dts/$dtb" ] && \
        install -m 0644 "$HV/platform/aarch64/sysoul_x3300/image/dts/$dtb" "$OUT/boot/"
done
install -m 0644 "$KERNEL_SRC/arch/arm64/boot/dts/rockchip/rk3588-sysoul_x3300.dtb" "$OUT/boot/"
[ -f "$UBOOT_SRC/u-boot.bin" ] && install -m 0644 "$UBOOT_SRC/u-boot.bin" "$OUT/boot/"

# Standard Rockchip U-Boot FIT: ATF/OP-TEE/U-Boot/FDT.
# SPL scans primary at sector 0x4000 and backup at 0x5000.
if [ -f "$UBOOT_SRC/u-boot.itb" ]; then
    FIT_SIZE=$(stat -c '%s' "$UBOOT_SRC/u-boot.itb")
    [ "$FIT_SIZE" -le $((2*1024*1024)) ] || {
        echo "u-boot.itb too large for dual-copy 4MiB partition: $FIT_SIZE" >&2
        exit 1
    }
    truncate -s 4M "$OUT/boot/uboot.img"
    dd if="$UBOOT_SRC/u-boot.itb" of="$OUT/boot/uboot.img" bs=1M seek=0 conv=notrunc status=none
    dd if="$UBOOT_SRC/u-boot.itb" of="$OUT/boot/uboot.img" bs=1M seek=2 conv=notrunc status=none
    cp -f "$UBOOT_SRC/u-boot.itb" "$OUT/boot/uboot.itb"
else
    echo "u-boot.itb missing; standard full FIT was not generated" >&2
    exit 1
fi

# boot.scr: edit the partition number for the actual hvisor_boot GPT entry.
# zone0 initramfs is external (built by program/build/make-initramfs.sh) and
# its window is written into zone0.dtb by make-hvisor-boot.sh.
cat > "$OUT/boot/boot.cmd" <<'EOF'
ext4load mmc 0:5 0x500000 hvisor.bin
ext4load mmc 0:5 0x400000 sysoul_iron.dtb
ext4load mmc 0:5 0x21000000 zone0.dtb
ext4load mmc 0:5 0x21400000 Image
ext4load mmc 0:5 0x24000000 zone0-initramfs.cpio.gz
bootm 0x500000 - 0x400000
EOF

# Use the mkimage built from this U-Boot tree, not the host u-boot-tools.
# u-boot-tools 2022.01 writes a 0x00000000 script-table terminator; this
# U-Boot's cmd/source.c scans for IMAGE_PARAM_INVAL (0xffffffff), so the host
# tool makes U-Boot run past the table: "Unknown command '\n'" / SCRIPT FAILED.
MKIMAGE="$UBOOT_SRC/tools/mkimage"
[ -x "$MKIMAGE" ] || { echo "missing U-Boot mkimage: $MKIMAGE" >&2; exit 1; }
"$MKIMAGE" -A arm64 -T script -C none -n "hvisor boot" \
    -d "$OUT/boot/boot.cmd" "$OUT/boot/boot.scr"
[ "$(od -An -tx1 -j 68 -N 4 "$OUT/boot/boot.scr" | tr -d ' \n')" = "ffffffff" ] || {
    echo "boot.scr script-table terminator is not 0xffffffff (wrong mkimage?)" >&2
    exit 1
}

# This U-Boot's default bootcmd is RKIMG_BOOTCOMMAND, whose final fallback is
# distro_bootcmd. distro_bootcmd scans only GPT entries carrying the legacy
# BIOS bootable attribute, so hvisor_boot must stay marked bootable
# (sgdisk -A 5:set:2). See deploy/FLASH-CHECKLIST.md and deploy/README.md.

# NPU-zone model and the three-zone network scripts are staged as-is.
find /input/model -maxdepth 1 -name '*.rkllm' -exec cp -f {} "$OUT/model/" \; 2>/dev/null || true
cp -f /opt/network/*.sh "$OUT/network/"

# hvisor_boot.ext4 is assembled on the host from $OUT/hvisor_boot-tree with
# program/build/make-hvisor-boot.sh (it re-checks the boot.scr terminator).
# Rootfs/Android images are intentionally not built here yet; Android 14
# has its own source tree and build outputs and should stay a separate stage.
echo "build artifacts staged in $OUT"
