#!/usr/bin/env bash
# Build the zone0/zone1 rootfs images from the Debian 12 base archive in
# sdk_origin, then overlay the hvisor-tool, zone1 RKLLM web app and the
# boot-time services.  The base image is reused (not regenerated from a
# running board), so a fresh checkout only needs:
#   sdk_origin/linux61/rootfs/Debian12-Xfce_rootfs_v1.2-73_20260130.7z
#   the built outputs in out/ (hvisor-tool, boot, model, zone1-python)
#
# The base tree keeps its original ownership.  Only the added trees are
# written with explicit uid/gid via rootfs-overlay.py and debugfs, so the
# script runs entirely as the invoking user.
set -euo pipefail

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
HV="${HV:-$HAIER/hvisor}"
PROG="${PROG:-$HAIER/program}"
SDK="${SDK:-$HAIER/sdk_origin/linux61}"
ARCHIVE="${ARCHIVE:-$SDK/rootfs/Debian12-Xfce_rootfs_v1.2-73_20260130.7z}"
BASE_NAME="Debian12-Xfce_rootfs_v1.2-73_20260130.img"
WORK="${WORK:-$OUT/rootfs/work}"
BASE_IMG="$WORK/$BASE_NAME"
Z0="$OUT/rootfs/zone0_rootfs.img"
Z1="$OUT/rootfs/zone1_rootfs.img"
SIZE_Z0="${SIZE_Z0:-8G}"
SIZE_Z1="${SIZE_Z1:-12G}"
BOOT_TREE="$OUT/hvisor_boot-tree"
CONFIGS="$HV/platform/aarch64/sysoul_x3300/configs"
MODEL_FILE="${MODEL_FILE:-$OUT/model/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm}"
PY_PAYLOAD="${PY_PAYLOAD:-$OUT/rootfs/zone1-python}"
RKLLM_DEPLOY="${RKLLM_DEPLOY:-$HOME/workspace/rkllm-deploy}"
RKLLM_LIB="${RKLLM_LIB:-$RKLLM_DEPLOY/zone1-bundle/demo_Linux_aarch64/lib/librkllmrt.so}"
CLKSET_CC="${CLKSET_CC:-$HOME/data/Linux6.1_SDK/Firefly_SDK/prebuilts/gcc/linux-x86/aarch64/gcc-arm-10.3-2021.07-x86_64-aarch64-none-linux-gnu/bin/aarch64-none-linux-gnu-gcc}"
# fetch-inputs.sh stages the runtime under out/rkllm; prefer it when present.
[ -f "$RKLLM_LIB" ] || [ ! -f "$OUT/rkllm/librkllmrt.so" ] || \
    RKLLM_LIB="$OUT/rkllm/librkllmrt.so"
OVERLAY="$PROG/build/rootfs-overlay.py"
SVC="$PROG/build/services"
NET="$PROG/build/network"

die() { echo "make-rootfs: $*" >&2; exit 1; }

[ -f "$ARCHIVE" ] || die "missing Debian base archive: $ARCHIVE"
[ -f "$OVERLAY" ] || die "missing overlay helper: $OVERLAY"
[ -f "$OUT/hvisor-tool/hvisor" ] || die "missing $OUT/hvisor-tool/hvisor"
[ -f "$OUT/hvisor-tool/hvisor.ko" ] || die "missing $OUT/hvisor-tool/hvisor.ko"
[ -f "$OUT/boot/Image" ] || die "missing $OUT/boot/Image"
[ -f "$OUT/boot/zone1-linux-npu.dtb" ] || die "missing zone1 DTB"
[ -f "$OUT/boot/zone2-android.dtb" ] || die "missing zone2 DTB"
[ -f "$CONFIGS/zone1-linux-npu.json" ] || die "missing zone1 config"
[ -f "$CONFIGS/zone2-android.json" ] || die "missing zone2 config"
[ -f "$CONFIGS/zones-npu-android.json" ] || die "missing virtio config"
[ -f "$SVC/start-zones.sh" ] || die "missing start-zones.sh"
[ -f "$SVC/wait-virtio-ready.sh" ] || die "missing wait-virtio-ready.sh"
[ -f "$SVC/rkllm-web.service" ] || die "missing rkllm-web.service"
[ -d "$PROG/zone1-http" ] || die "missing $PROG/zone1-http"
[ -f "$MODEL_FILE" ] || die "missing model: $MODEL_FILE (set MODEL_FILE)"
[ -f "$RKLLM_LIB" ] || die "missing librkllmrt.so: $RKLLM_LIB (set RKLLM_LIB)"
[ -d "$PY_PAYLOAD" ] || die "missing zone1 python payload: $PY_PAYLOAD"
[ -f "$BOOT_TREE/zone2-android14-Image" ] || die "missing zone2 Android Image; run update-android-zone2.sh first"
[ -f "$BOOT_TREE/zone2-android14-ramdisk" ] || die "missing zone2 init ramdisk"
[ -f "$BOOT_TREE/zone2-android14-vendor-ramdisk" ] || die "missing zone2 vendor ramdisk"

mkdir -p "$WORK" "$OUT/rootfs" "$OUT/final/direct"

# 1. Extract the Debian base image once.
if [ ! -f "$BASE_IMG" ]; then
    echo "extracting $ARCHIVE"
    7z x -y -o"$WORK" "$ARCHIVE"
fi
[ -f "$BASE_IMG" ] || die "base image not found after extraction: $BASE_IMG"

# 2. Build the external initramfs (zone0 and zone1) and stage the zone0
#    hvisor-tool runtime.
"$PROG/build/make-initramfs.sh"

S0="$WORK/rootfs-zone0"
S1="$WORK/rootfs-zone1"
rm -rf "$S0" "$S1"
mkdir -p "$S0/opt/hvisor/configs" "$S0/opt/hvisor/network"
install -m 0755 "$OUT/hvisor-tool/hvisor" "$S0/opt/hvisor/hvisor"
install -m 0644 "$OUT/hvisor-tool/hvisor.ko" "$S0/opt/hvisor/hvisor.ko"
install -m 0644 "$OUT/boot/Image" "$S0/opt/hvisor/zone1-linux-Image"
install -m 0644 "$OUT/boot/zone1-initramfs.cpio.gz" \
    "$S0/opt/hvisor/zone1-initramfs.cpio.gz"
install -m 0644 "$OUT/boot/zone1-linux-npu.dtb" \
    "$S0/opt/hvisor/sysoul_x3300_zone1-linux-npu.dtb"
install -m 0644 "$OUT/boot/zone2-android.dtb" \
    "$S0/opt/hvisor/zone2-android14.dtb"
install -m 0644 "$BOOT_TREE/zone2-android14-Image" \
    "$S0/opt/hvisor/zone2-android14-Image"
install -m 0644 "$BOOT_TREE/zone2-android14-ramdisk" \
    "$S0/opt/hvisor/zone2-android14-ramdisk"
install -m 0644 "$BOOT_TREE/zone2-android14-vendor-ramdisk" \
    "$S0/opt/hvisor/zone2-android14-vendor-ramdisk"
for cfg in zone1-linux-npu.json zone2-android.json zones-npu-android.json; do
    install -m 0644 "$CONFIGS/$cfg" "$S0/opt/hvisor/configs/$cfg"
done
install -m 0755 "$SVC/start-zones.sh" "$S0/opt/hvisor/start-zones.sh"
install -m 0755 "$SVC/wait-virtio-ready.sh" "$S0/opt/hvisor/wait-virtio-ready.sh"
for z in zone0 zone1 zone2; do
    install -m 0755 "$NET/$z-net.sh" "$S0/opt/hvisor/network/$z-net.sh"
done

# 3. Stage the zone1 rootfs: RKLLM web app, vendor runtime, model and the
#    pure-Python gunicorn/flask payload.
mkdir -p "$S1/opt/rkllm-web/public" "$S1/opt/rkllm-web/lib" \
         "$S1/opt/rkllm-web/models"
install -m 0644 "$PROG/zone1-http/flask_server.py" \
    "$S1/opt/rkllm-web/flask_server.py"
install -m 0644 "$PROG/zone1-http/README.md" "$S1/opt/rkllm-web/README.md"
install -m 0644 "$PROG/zone1-http/requirements.txt" \
    "$S1/opt/rkllm-web/requirements.txt"
cp -a "$PROG/zone1-http/public/." "$S1/opt/rkllm-web/public/"
install -m 0755 "$RKLLM_LIB" "$S1/opt/rkllm-web/lib/librkllmrt.so"
install -m 0644 "$MODEL_FILE" \
    "$S1/opt/rkllm-web/models/$(basename "$MODEL_FILE")"

mkdir -p "$S1/usr/lib/python3/dist-packages" "$S1/usr/local/bin"
for entry in "$PY_PAYLOAD"/*; do
    name=$(basename "$entry")
    if [ "$name" = "bin" ]; then
        cp -a "$entry/." "$S1/usr/local/bin/"
    else
        cp -a "$entry" "$S1/usr/lib/python3/dist-packages/"
    fi
done

# 4. Create the zone0/zone1 images from the base, grow them to the final
#    partition sizes, then overlay only the added trees.  The tmp+mv keeps
#    the existing out/final/direct hardlinks from seeing a partially written
#    image.
build_image() {
    local img="$1" size="$2"
    local tmp="$img.tmp"
    rm -f "$tmp"
    cp --sparse=always "$BASE_IMG" "$tmp"
    truncate -s "$size" "$tmp"
    local rc=0
    e2fsck -f -y "$tmp" >/dev/null 2>&1 || rc=$?
    [ "$rc" -le 1 ] || die "e2fsck failed on $tmp (status $rc)"
    resize2fs "$tmp" >/dev/null
    mv -f "$tmp" "$img"
    echo "created $img ($(stat -c '%s' "$img") bytes, fs grown to $size)"
}

build_image "$Z0" "$SIZE_Z0"
build_image "$Z1" "$SIZE_Z1"

python3 "$OVERLAY" --image "$Z0" --source "$S0/opt/hvisor" \
    --target /opt/hvisor --uid 0 --gid 0
python3 "$OVERLAY" --image "$Z1" --source "$S1/opt/rkllm-web" \
    --target /opt/rkllm-web --uid 1001 --gid 1001 \
    --override lib:0:0 --override models:0:0
python3 "$OVERLAY" --image "$Z1" --source "$S1/usr/lib/python3/dist-packages" \
    --target /usr/lib/python3/dist-packages --uid 1001 --gid 1001
python3 "$OVERLAY" --image "$Z1" --source "$S1/usr/local/bin" \
    --target /usr/local/bin --uid 0 --gid 0

# 5. Build the static SCMI clock helper used by hvisor-dclk.service, then
#    install the split systemd services, zone0 bridge/taps and zone1 DHCP +
#    RKLLM web service, and refresh the boot tree/zone0 initrd windows.
[ -x "$CLKSET_CC" ] || die "missing aarch64 compiler: $CLKSET_CC"
"$CLKSET_CC" -static -O2 -s -o "$OUT/hvisor-tool/clkset" \
    "$PROG/build/services/clkset.c"
ROOTFS_IMG="$Z0" ZONE1_ROOTFS_IMG="$Z1" \
    "$PROG/build/setup-zone-services.sh"
# The Debian vendor first-boot path installs the GPU/NPU userspace and then
# reboots.  A non-root hvisor zone has no supervisor to restart it, so keep
# the first boot in place and mark the rootfs already resized.
"$PROG/build/patch-rootfs-firstboot.sh" "$Z0" "$Z1"
ROOTFS_IMG="$Z0" "$PROG/build/make-hvisor-boot.sh"

# Keep the final direct images in sync with the newly built rootfs.
ln -f "$Z0" "$OUT/final/direct/zone0_rootfs.img"
ln -f "$Z1" "$OUT/final/direct/zone1_rootfs.img"

echo "rootfs complete:"
stat -c '%n %s bytes' "$Z0" "$Z1" "$OUT/hvisor_boot.ext4"
