#!/usr/bin/env bash
# Android 14 build inside the SAME hvisor-builder image.
# SDK is mounted read-only; out/rockdev/Image and kernel/U-Boot copies are
# mounted from the extra output directory.
set -euo pipefail

[ "$(id -u)" -ne 0 ] || { echo "refusing to build as root" >&2; exit 1; }

SDK="${ANDROID_SDK:-/android-sdk}"
OUT="${ANDROID_OUT:-/android-out}"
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
MODSRC=/usr/local/share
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

BUILD_ARGS="${ANDROID_BUILD_ARGS:--AKCu}"
# shellcheck disable=SC2086
./build.sh $BUILD_ARGS -d rk3588-sysoul_x3300 -J"$(nproc)"

# No Bluetooth hardware: the product disables BOARD_BLUETOOTH_SUPPORT, so no
# BT feature XML may survive.  WiFi has no hardware either, but system_server
# needs both wifi features declared together.
PERM=out/target/product/sysoul_x3300/vendor/etc/permissions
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
