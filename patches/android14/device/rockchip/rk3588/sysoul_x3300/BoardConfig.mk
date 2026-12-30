#
# Copyright 2014 The Android Open-Source Project
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
BUILD_WITH_GO_OPT := false
# GKI: use the Rockchip reference split boot (boot.img + init_boot.img +
# vendor_boot.img) and the GKI module lists under program/build.
BOARD_BUILD_GKI := true

BOARD_GRAVITY_SENSOR_SUPPORT := true
BOARD_COMPASS_SENSOR_SUPPORT := true
BOARD_SENSOR_COMPASS_AK8963-64 := true
BOARD_GYROSCOPE_SENSOR_SUPPORT := true
BOARD_PROXIMITY_SENSOR_SUPPORT := true
BOARD_LIGHT_SENSOR_SUPPORT := true

PRODUCT_KERNEL_DTS := rk3588-sysoul_x3300
BOARD_GSENSOR_MXC6655XA_SUPPORT := true
BOARD_CAMERA_SUPPORT_EXT := true
BOARD_HS_ETHERNET := true
include device/rockchip/rk3588/BoardConfig.mk

# Override after the rk3588 parent BoardConfig, otherwise fe2e0000.mmc wins.
# hvisor exposes zone2 storage as virtio-mmio.  Android's DeviceHandler creates
# /dev/block/by-name/* only for devices named in androidboot.boot_devices, and
# Linux names these platform devices <reg>.<node>, not vda/vdb.
PRODUCT_BOOT_DEVICE := ffa70000.virtio_mmio,ffa90000.virtio_mmio
# Single-slot zone2 Android.  common/BoardConfig.mk forces A/B when
# BOARD_BUILD_GKI=true and includes BoardConfig_AB.mk, so override both the
# image flags and the AB_OTA variables after that include.
BOARD_USES_AB_IMAGE := false
BOARD_ROCKCHIP_VIRTUAL_AB_ENABLE := false
BOARD_ROCKCHIP_VIRTUAL_AB_COMPRESSION := false
AB_OTA_UPDATER := false
AB_OTA_PARTITIONS :=
TARGET_RECOVERY_FSTAB := device/rockchip/rk3588/sysoul_x3300/recovery.fstab

# sysoul_x3300 uses virtio-net only; no WiFi/BT hardware in this product.
BOARD_WIFI_SUPPORT := false
# No Bluetooth hardware: do not install the BT HAL/feature XML, otherwise
# system_server's BluetoothManagerService aborts without a HAL.
BOARD_BLUETOOTH_SUPPORT := false
# The zone2 metadata partition is only 16 MiB.  F2FS needs at least 9
# segments (F2FS_MIN_SEGMENTS), so make_f2fs cannot format it on first boot.
# Use a preformatted ext4 metadata partition instead.
BOARD_USE_EXT4_METADATA := true

# Product-specific kernel config fragment, applied by common kernel_config.mk.
PRODUCT_KERNEL_CONFIG_EXTRA := sysoul_x3300.config
