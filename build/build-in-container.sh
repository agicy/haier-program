#!/usr/bin/env bash
# Runs inside the container as the unprivileged builder user.
# Usage: build-in-container.sh [linux|android]
#   linux   - hvisor, Linux kernel, hvisor-tool, DTBs, U-Boot, AMP
#   android - Android 14 (GKI) images
set -euo pipefail

[ "$(id -u)" -ne 0 ] || { echo "refusing to build as root" >&2; exit 1; }

TARGET="${1:-${BUILD_TARGET:-linux}}"

build_linux() {
    local SDK="${SDK:-/sdk}"
    local HV="${HV:-/src/hvisor}"
    local OUT="${OUT:-/out}"
    local PROG="${PROG:-/program}"
    local JOBS="${JOBS:-$(nproc)}"
    local BOARD="${BOARD:-aarch64/sysoul_x3300}"

    rm -rf "$OUT/boot"
    mkdir -p "$OUT"/{boot,hvisor-tool,model,network}
    mkdir -p "$OUT/final/Image"

    # The SDK is an overlay: lower is read-only, writes go to the host upper.
    # Build in-source; there is no separate /work build directory.
    local KERNEL_SRC="$SDK/kernel-6.1"
    local UBOOT_SRC="$SDK/u-boot"

    local GCC_DIR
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

    # Linux kernel, in-source in the overlay. hvisor-tool's kernel module
    # uses this build tree.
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
    local HVISOR_BIN
    HVISOR_BIN="$(find "$HV/target" "$CARGO_TARGET_DIR" -path '*/release/hvisor.bin' -type f 2>/dev/null | head -1 || true)"
    [ -n "$HVISOR_BIN" ] || { echo "hvisor.bin not found" >&2; exit 1; }
    install -m 0644 "$HVISOR_BIN" "$OUT/boot/hvisor.bin"
    install -m 0644 "$KERNEL_SRC/arch/arm64/boot/Image" "$OUT/boot/Image"

    # Only the board-relevant DTBs; do not copy every RK3588 DTB.
    local dtb
    for dtb in sysoul_iron.dtb zone0.dtb zone1-linux-npu.dtb zone2-android.dtb; do
        [ -f "$HV/platform/aarch64/sysoul_x3300/image/dts/$dtb" ] && \
            install -m 0644 "$HV/platform/aarch64/sysoul_x3300/image/dts/$dtb" "$OUT/boot/"
    done
    install -m 0644 "$KERNEL_SRC/arch/arm64/boot/dts/rockchip/rk3588-sysoul_x3300.dtb" "$OUT/boot/"
    [ -f "$UBOOT_SRC/u-boot.bin" ] && install -m 0644 "$UBOOT_SRC/u-boot.bin" "$OUT/boot/"

    # Standard Rockchip U-Boot FIT: ATF/OP-TEE/U-Boot/FDT.
    # SPL scans primary at sector 0x4000 and backup at 0x5000.
    if [ -f "$UBOOT_SRC/u-boot.itb" ]; then
        local FIT_SIZE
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

    # Generate trust.img (BL31 + OP-TEE) from the SDK's tracked rkbin inputs.
    local TRUST_WORK="$OUT/rkbin-trust"
    rm -rf "$TRUST_WORK"
    mkdir -p "$TRUST_WORK/RKTRUST" "$TRUST_WORK/tools"
    ln -s "$SDK/rkbin/bin" "$TRUST_WORK/bin"
    install -m 0755 "$SDK/rkbin/tools/trust_merger" "$TRUST_WORK/tools/trust_merger"
    cp -f "$SDK/rkbin/RKTRUST/RK3588TRUST.ini" "$TRUST_WORK/RKTRUST/"
    (cd "$TRUST_WORK" && ./tools/trust_merger RKTRUST/RK3588TRUST.ini)
    [ -f "$TRUST_WORK/trust.img" ] || {
        echo "trust.img generation failed" >&2
        exit 1
    }
    install -m 0644 "$TRUST_WORK/trust.img" "$OUT/final/Image/trust.img"

    # Generate MiniLoaderAll.bin (rkbin DDR init + USB plug + this tree's SPL)
    # with the SDK's rkbin recipe and the U-Boot just built.
    # Do NOT pass --tpl: on this U-Boot tpl/u-boot-tpl.bin is only the ~1 KiB
    # tiny TPL framework, and spl.sh would replace the rkbin FlashData DDR init
    # blob with it, producing a loader that cannot bring up DRAM.  The SDK's
    # own mk-loader.sh uses `make.sh ... --spl` (no --tpl) for RK3588.
    local LOADER_WORK="$OUT/rkbin-loader"
    rm -rf "$LOADER_WORK"
    mkdir -p "$LOADER_WORK/tools" "$LOADER_WORK/scripts" "$LOADER_WORK/spl"
    ln -s "$SDK/rkbin/bin" "$LOADER_WORK/bin"
    install -m 0755 "$SDK/rkbin/tools/boot_merger" "$LOADER_WORK/tools/boot_merger"
    cp -f "$SDK/rkbin/RKBOOT/RK3588MINIALL.ini" "$LOADER_WORK/"
    cp -f "$UBOOT_SRC/scripts/spl.sh" "$LOADER_WORK/scripts/"
    cp -f "$UBOOT_SRC/spl/u-boot-spl.bin" "$LOADER_WORK/spl/"
    (cd "$LOADER_WORK" && bash scripts/spl.sh \
        --ini RK3588MINIALL.ini \
        --spl spl/u-boot-spl.bin)
    local LOADER_IMG
    LOADER_IMG="$(find "$LOADER_WORK" -maxdepth 1 -type f -name '*loader*.bin' | head -1 || true)"
    [ -n "$LOADER_IMG" ] || {
        echo "MiniLoaderAll generation failed" >&2
        exit 1
    }
    if [ "$(stat -c '%s' "$LOADER_IMG")" -lt 400000 ] || \
       ! grep -aq 'ddr-v1\.' "$LOADER_IMG"; then
        echo "MiniLoaderAll looks incomplete (DDR init firmware missing): $LOADER_IMG" >&2
        exit 1
    fi
    install -m 0644 "$LOADER_IMG" "$OUT/final/Image/MiniLoaderAll.bin"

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
    local MKIMAGE="$UBOOT_SRC/tools/mkimage"
    [ -x "$MKIMAGE" ] || { echo "missing U-Boot mkimage: $MKIMAGE" >&2; exit 1; }
    "$MKIMAGE" -A arm64 -T script -C none -n "hvisor boot" \
        -d "$OUT/boot/boot.cmd" "$OUT/boot/boot.scr"
    [ "$(od -An -tx1 -j 68 -N 4 "$OUT/boot/boot.scr" | tr -d ' \n')" = "ffffffff" ] || {
        echo "boot.scr script-table terminator is not 0xffffffff (wrong mkimage?)" >&2
        exit 1
    }

    # NPU-zone model and the three-zone network scripts are staged as-is.
    find /input/model -maxdepth 1 -name '*.rkllm' -exec cp -f {} "$OUT/model/" \; 2>/dev/null || true
    cp -f /opt/network/*.sh "$OUT/network/"

    # AMP MCU firmware is compiled from the Linux SDK's RT-Thread sources
    # (the image has arm-none-eabi GCC and scons installed).
    [ -f "$PROG/build/make-amp.sh" ] || {
        echo "missing $PROG/build/make-amp.sh (mount the program repo at /program)" >&2
        exit 1
    }
    SDK="$SDK" OUT="$OUT" sh "$PROG/build/make-amp.sh"

    echo "linux build artifacts staged in $OUT"
}

build_android() {
    local SDK="${ANDROID_SDK:-/android-sdk}"
    local OUT="${ANDROID_OUT:-/android-out}"
    export OUT_DIR=out
    export OUT_DIR_COMMON_BASE=out

    # This product is a single-slot Android 14 vendor build; its BoringSSL
    # libcrypto ABI differs from the AOSP VNDK 34 reference dump.  Skip VNDK
    # header-ABI checks unless explicitly re-enabled.
    export SKIP_ABI_CHECKS="${SKIP_ABI_CHECKS:-true}"

    # Product-specific module lists.  The stock Rockchip lists assume a non-GKI
    # kernel with core subsystems built in; this product is BOARD_BUILD_GKI=true,
    # so the vendor ramdisk and vendor_dlkm lists must carry the provider modules
    # and in dependency order.  They also drop zone2-problematic drivers (FIQ
    # debugger, cpufreq, timer, RGA, rk_vcodec).
    local MODSRC=/usr/local/share
    install -m 0644 "$MODSRC/vendor_ramdisk_modules.zone2.load" \
        "$SDK/mkcombinedroot/res/vendor_ramdisk_modules.load"
    install -m 0644 "$MODSRC/vendor_modules.zone2.load" \
        "$SDK/mkcombinedroot/res/vendor_modules.load"

    cd "$SDK"
    # AOSP envsetup is not nounset-safe.
    set +u
    source build/envsetup.sh
    lunch sysoul_x3300-userdebug
    set -u
    export OUT_DIR=out
    export OUT_DIR_COMMON_BASE=out

    # The Android build copies the prebuilt kernel to PRODUCT_OUT and builds
    # boot.img from it.  When the kernel Image was refreshed separately, a
    # stale boot.img can survive; remove it so the image is always packed from
    # the current kernel-6.1 Image.
    rm -f out/target/product/sysoul_x3300/boot.img

    # The vendor ramdisk/dlkm staging directories are populated incrementally;
    # stale modules from an older load list would otherwise remain in the packed
    # images.  Remove them so the images contain exactly the current lists.
    rm -rf out/target/product/sysoul_x3300/vendor_ramdisk \
           out/target/product/sysoul_x3300/vendor_dlkm \
           out/target/product/sysoul_x3300/system_dlkm
    rm -f out/target/product/sysoul_x3300/vendor_boot.img \
          out/target/product/sysoul_x3300/vendor_boot-debug.img \
          out/target/product/sysoul_x3300/init_boot.img \
          out/target/product/sysoul_x3300/vendor_dlkm.img \
          out/target/product/sysoul_x3300/system_dlkm.img

    # -u (Rockchip update.img) is intentionally omitted: this project packs its
    # own update.img from Linux U-Boot/MiniLoaderAll in the package stage, and
    # the Android build has no u-boot/ MiniLoaderAll to satisfy Rockchip's
    # mkupdate.sh.  Keep stdin closed so a failed prompt cannot hang.
    local BUILD_ARGS="${ANDROID_BUILD_ARGS:--AKC}"
    # shellcheck disable=SC2086
    bash ./build.sh $BUILD_ARGS -d rk3588-sysoul_x3300 -J"$(nproc)" < /dev/null

    # No Bluetooth hardware: the product disables BOARD_BLUETOOTH_SUPPORT, so no
    # BT feature XML may survive.  WiFi has no hardware either, but system_server
    # needs both wifi features declared together.
    local PERM=out/target/product/sysoul_x3300/vendor/etc/permissions
    if ls "$PERM"/*bluetooth*.xml >/dev/null 2>&1; then
        echo "error: Bluetooth feature XML still installed under $PERM" >&2
        ls "$PERM"/*bluetooth*.xml >&2
        exit 1
    fi
    if ! grep -q 'android.hardware.wifi' "$PERM/android.hardware.wifi.direct.xml" 2>/dev/null; then
        echo "error: missing WiFi feature XML in $PERM" >&2
        exit 1
    fi
    if [ ! -f out/target/product/sysoul_x3300/vendor/bin/sysoul-wakelock.sh ] || \
       [ ! -f out/target/product/sysoul_x3300/vendor/etc/init/hw/init.sysoul.rc ]; then
        echo "error: sysoul wakelock service missing from vendor staging" >&2
        exit 1
    fi
    if ! grep -Eq '^[[:space:]]*import[[:space:]]+/vendor/etc/init/hw/init\.sysoul\.rc[[:space:]]*$' \
        out/target/product/sysoul_x3300/vendor/etc/init/hw/init.rk30board.rc 2>/dev/null; then
        echo "error: init.rk30board.rc does not import init.sysoul.rc" >&2
        exit 1
    fi

    echo "android build finished under $SDK/out"
    : "$OUT"
}

case "$TARGET" in
    linux) build_linux ;;
    android) build_android ;;
    *)
        echo "usage: $0 [linux|android]" >&2
        exit 2
        ;;
esac
