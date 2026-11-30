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

# First lunching is U, api_level is 34
PRODUCT_SHIPPING_API_LEVEL := 34
PRODUCT_DTBO_TEMPLATE := $(LOCAL_PATH)/dt-overlay.in
PRODUCT_FSTAB_TEMPLATE := $(LOCAL_PATH)/fstab.in

include device/rockchip/common/build/rockchip/DynamicPartitions.mk
include device/rockchip/rk3588/sysoul_x3300/BoardConfig.mk
include device/rockchip/common/BoardConfig.mk
$(call inherit-product, device/rockchip/rk3588/device.mk)
$(call inherit-product, device/rockchip/common/device.mk)
$(call inherit-product, frameworks/native/build/tablet-10in-xhdpi-2048-dalvik-heap.mk)

# Product-specific SettingsProvider defaults first: aapt2 gives earlier
# overlay entries precedence over the shared rk3588 overlay below.
DEVICE_PACKAGE_OVERLAYS += $(LOCAL_PATH)/overlay
DEVICE_PACKAGE_OVERLAYS += $(LOCAL_PATH)/../overlay

PRODUCT_CHARACTERISTICS := tablet

PRODUCT_NAME := sysoul_x3300
PRODUCT_DEVICE := sysoul_x3300
PRODUCT_BRAND := sysoul
PRODUCT_MODEL := sysoul_x3300
PRODUCT_MANUFACTURER := sysoul
PRODUCT_AAPT_PREF_CONFIG := mdpi
#
## add Rockchip properties
#
PRODUCT_PROPERTY_OVERRIDES += ro.sf.lcd_density=320
PRODUCT_PROPERTY_OVERRIDES += persist.bt.power.down=true
PRODUCT_PROPERTY_OVERRIDES += vendor.hwc.device.primary=DSI
PRODUCT_PROPERTY_OVERRIDES += vendor.hwc.device.extend=HDMI-A,eDP
# Single-slot zone2 Android: no virtual A/B.
PRODUCT_VIRTUAL_AB_OTA := false
PRODUCT_VIRTUAL_AB_COMPRESSION := false

# Android 14 init loads the APEX SEPolicy bundle from
# /system/etc/selinux/apex before apexd starts.  The Rockchip product does not
# pull the platform-generated bundle in, which leaves init without APEX
# sepolicy ("Failed to open package .../SEPolicy.zip").
PRODUCT_PACKAGES += \
    SEPolicy.zip \
    SEPolicy.zip.sig

# The signature is generated with the build's sepolicy test key; expose the
# matching certificate under the name init expects so verification succeeds
# on this userdebug image.
PRODUCT_COPY_FILES += \
    packages/modules/SEPolicy/apex/com.android.sepolicy.cert.der:system/etc/selinux/com.android.sepolicy.cert-release.der

# No WiFi hardware, but system_server requires both wifi features to be
# declared together; install them on the vendor partition.
PRODUCT_COPY_FILES += \
    $(LOCAL_PATH)/permissions/android.hardware.wifi.direct.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.wifi.direct.xml

# Keep the zone2 panel awake (the SettingsProvider defaults also disable
# screen-off).  The source is 0755, so PRODUCT_COPY_FILES keeps it runnable.
PRODUCT_COPY_FILES += \
    $(LOCAL_PATH)/sysoul-wakelock.sh:$(TARGET_COPY_OUT_VENDOR)/bin/sysoul-wakelock.sh \
    $(LOCAL_PATH)/init.sysoul.rc:$(TARGET_COPY_OUT_VENDOR)/etc/init/hw/init.sysoul.rc
