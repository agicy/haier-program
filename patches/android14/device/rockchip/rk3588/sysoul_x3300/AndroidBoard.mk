# generate fstab file for device
-include device/rockchip/common/build/rockchip/RebuildFstab.mk

# generate dtbo image for device
-include device/rockchip/common/build/rockchip/RebuildDtboImg.mk
# generate parameter.txt for device
-include device/rockchip/common/build/rockchip/RebuildParameter.mk

# GKI zone2 boots with androidboot.force_normal_boot=1, which makes init
# switch its root to /first_stage_ramdisk before first-stage mount.
# RebuildFstab.mk installs the generated fstab only at the ramdisk root, which
# is no longer visible after that switch, so install it in first_stage_ramdisk
# as well.  Non-GKI has a single boot ramdisk and does not need this.
ifeq ($(strip $(BOARD_BUILD_GKI)), true)
INSTALLED_RK_VENDOR_RAMDISK_FIRST_STAGE_FSTAB := \
    $(PRODUCT_OUT)/$(TARGET_COPY_OUT_VENDOR_RAMDISK)/first_stage_ramdisk/$(notdir $(rebuild_fstab))
$(INSTALLED_RK_VENDOR_RAMDISK_FIRST_STAGE_FSTAB): $(rebuild_fstab)
	$(call copy-file-to-new-target-with-cp)
ALL_DEFAULT_INSTALLED_MODULES += $(INSTALLED_RK_VENDOR_RAMDISK_FIRST_STAGE_FSTAB)
endif
