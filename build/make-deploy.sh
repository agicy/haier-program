#!/usr/bin/env bash
# Assemble the board deployment package from already-built outputs.
# It deliberately consumes out/boot/uboot.img (FIT), never raw u-boot.bin.
set -euo pipefail

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
D="${D:-$HAIER/deploy}"
PACK="${PACK:-$HAIER/android14_sdk/RKTools/linux/Linux_Pack_Firmware/rockdev}"
IMAGE="$D/Image"

[ -f "$OUT/final/Image/trust.img" ] || { echo "missing trust.img" >&2; exit 1; }
[ -f "$OUT/hvisor_boot.ext4" ] || { echo "missing hvisor_boot.ext4" >&2; exit 1; }
[ -f "$OUT/final/Image/MiniLoaderAll.bin" ] || { echo "missing MiniLoaderAll.bin" >&2; exit 1; }

mkdir -p "$D"/{bootloader,boot,direct,Image}
rm -f "$D/update.img" "$D/update.img.md5"

# 1. U-Boot must be a FIT. Prefer the build-stage output; fall back to final.
UBOOT_FIT="$OUT/boot/uboot.img"
[ -f "$UBOOT_FIT" ] || UBOOT_FIT="$OUT/final/Image/uboot.img"
[ -f "$UBOOT_FIT" ] || { echo "missing U-Boot FIT (uboot.img)" >&2; exit 1; }
if ! mkimage -l "$UBOOT_FIT" | grep -q 'FIT description'; then
    echo "uboot.img is not a FIT image" >&2
    exit 1
fi
[ "$(stat -c '%s' "$UBOOT_FIT")" -eq 4194304 ] || {
    echo "uboot.img must be the 4 MiB dual-copy FIT partition image" >&2
    exit 1
}
install -m 0644 "$UBOOT_FIT" "$D/bootloader/uboot.img"
install -m 0644 "$UBOOT_FIT" "$IMAGE/uboot.img"

# 2. Small boot pieces.
install -m 0644 "$OUT/final/Image/MiniLoaderAll.bin" "$D/bootloader/MiniLoaderAll.bin"
install -m 0644 "$OUT/final/Image/MiniLoaderAll.bin" "$D/MiniLoaderAll.bin"
install -m 0644 "$OUT/final/Image/trust.img" "$D/bootloader/trust.img"
install -m 0644 "$OUT/final/Image/trust.img" "$IMAGE/trust.img"
install -m 0644 "$OUT/hvisor_boot.ext4" "$D/boot/hvisor_boot.ext4"
install -m 0644 "$OUT/hvisor_boot.ext4" "$IMAGE/hvisor_boot.ext4"
# The 512 MiB hvisor_boot.ext4 is stored at the AFPTool package root (the
# pack tool does not preserve the Image/ prefix for this large raw image).
# Keep a root copy and refer to it in package-file so pack/unpack agree.
install -m 0644 "$OUT/hvisor_boot.ext4" "$D/hvisor_boot.ext4"
install -m 0644 "$OUT/final/Image/amp.img" "$D/boot/amp.img"
install -m 0644 "$OUT/final/Image/amp.img" "$IMAGE/amp.img"
# misc must be a full 4 MiB zeroed BCB.
truncate -s 4M "$D/bootloader/misc.img"
dd if=/dev/zero of="$D/bootloader/misc.img" bs=1M count=4 conv=notrunc status=none
install -m 0644 "$D/bootloader/misc.img" "$IMAGE/misc.img"

# 3. Update package.
PARAMETER_FILE="${PARAMETER_FILE:-$OUT/final/parameter.txt}"
[ -f "$PARAMETER_FILE" ] || PARAMETER_FILE="$HAIER/program/inputs/parameter.txt"
[ -f "$PARAMETER_FILE" ] || { echo "missing parameter.txt" >&2; exit 1; }
install -m 0644 "$PARAMETER_FILE" "$D/parameter.txt"
install -m 0644 "$PARAMETER_FILE" "$IMAGE/parameter.txt"
cat > "$D/package-file" <<'EOF'
package-file    package-file
bootloader      MiniLoaderAll.bin
parameter       parameter.txt
trust           Image/trust.img
uboot           Image/uboot.img
misc            Image/misc.img
hvisor_boot     hvisor_boot.ext4
amp             Image/amp.img
EOF
cp -f "$D/package-file" "$IMAGE/package-file"
cd "$D"
"$PACK/afptool" -pack . update.tmp.img >make-deploy-afptool.log 2>&1
"$PACK/rkImageMaker" -RK3588 MiniLoaderAll.bin update.tmp.img update.img \
    -os_type:androidos -storage:emmc >make-deploy-rkimagemaker.log 2>&1
rm -f update.tmp.img
md5sum update.img > update.img.md5

# 4. Direct partition images.
for f in "$OUT/final/direct"/*.img; do
    ln -f "$f" "$D/direct/$(basename "$f")" 2>/dev/null || cp --sparse=always "$f" "$D/direct/"
done

# 5. Checksums and static preflight.
( cd "$D" && sha256sum update.img bootloader/* boot/* > checksums.sha256 )
( cd "$D" && sha256sum direct/*.img > direct-checksums.sha256 )
( cd "$D" && cat checksums.sha256 direct-checksums.sha256 > checksums.all.sha256 )
( cd "$D" && stat -c '%n %s bytes' direct/* > direct-sizes.txt )
if [ -f "$HAIER/program/build/preflight.py" ]; then
    cp -f "$D/update.img" "$OUT/final/update.img"
    python3 "$HAIER/program/build/preflight.py" > "$D/preflight.log" 2>&1 || true
fi
echo "deploy package staged in $D"
