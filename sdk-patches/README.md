# sysoul_x3300 SDK board-support files

These files carry the board-specific changes that the build needs on top of
the original Linux 6.1 and Android 14 SDKs.  They are full copies (not diff
patches), so `apply.sh` is deterministic for the SDK revisions used by this
project.

## Apply

```bash
LINUX_SDK=~/data/haier/linux61_sdk \
ANDROID_SDK=~/data/haier/android14_sdk \
program/sdk-patches/apply.sh
```

The script copies every file under `linux61/` and `android14/` over the
matching path in the SDK.  It overwrites existing files; keep the SDKs under
git or re-extract them when the base SDK is upgraded.

## Linux SDK (`linux61_sdk`)

```text
kernel-6.1/arch/arm64/boot/dts/rockchip/Makefile
kernel-6.1/arch/arm64/boot/dts/rockchip/rk3588-sysoul_x3300.dts
kernel-6.1/arch/arm64/configs/sysoul_x3300_defconfig
kernel-6.1/drivers/Makefile
u-boot/arch/arm/dts/rk3588-sysoul_x3300.dts
u-boot/configs/sysoul_x3300_defconfig
u-boot/include/configs/rk3588_common.h
```

`drivers/Makefile` disables the unused Hailo PCIe driver; the U-Boot header
moves `scriptaddr` to `0x00300000` so it does not collide with the hvisor
load address.

## Android SDK (`android14_sdk`)

```text
kernel-6.1/arch/arm64/boot/dts/rockchip/Makefile
kernel-6.1/arch/arm64/boot/dts/rockchip/rk3588-sysoul_x3300.dts
kernel-6.1/arch/arm64/configs/sysoul_x3300.config
kernel-6.1/kernel/configs/sysoul_x3300.config
device/rockchip/rk3588/AndroidProducts.mk
device/rockchip/rk3588/sysoul_x3300/
device/rockchip/common/build/rockchip/RebuildFstab.mk
device/rockchip/common/build/rockchip/build.sh
device/rockchip/common/modules/kernel_config.mk
device/rockchip/common/rootdir/init.rk30board.rc
```

The product directory contains the GKI BoardConfig/product makefiles (with
non-A/B overrides), fstab, recovery fstab, dtbo template, SCMI/virtio kernel
fragment, WiFi/BT permission overrides, the SettingsProvider screen defaults,
and the `sysoul-wakelock` init service/script.  `AndroidProducts.mk` registers
the `sysoul_x3300-userdebug` / `sysoul_x3300-user` lunch choices.
`device/rockchip/common/rootdir/init.rk30board.rc` adds
`import /vendor/etc/init/hw/init.sysoul.rc` so the wakelock service is
actually loaded by init; without the import the rc file is never parsed.
`RebuildFstab.mk` adds the product-selectable `BOARD_USE_EXT4_METADATA` path;
`sysoul_x3300` uses it because its fixed 16 MiB metadata partition is smaller
than F2FS's 9-segment minimum.  `build.sh` gates the external WiFi driver build
on `BOARD_WIFI_SUPPORT`, and `kernel_config.mk` appends the product-specific
`PRODUCT_KERNEL_CONFIG_EXTRA` kernel fragment.

## Not included

- `hvisor/` source and its `platform/aarch64/sysoul_x3300` DTS/configs:
  separate git repository (`luanlai/haier`).
- Original SDK archives/trees and the prebuilt Debian rootfs: documented in
  `../inputs.md`.
