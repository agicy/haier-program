#!/bin/sh
# Build (or copy) the RK3588 MCU AMP image consumed by make-deploy.sh.
#
# Default: use the already-built lab artifact at ~/workspace/amp-build/amp.img.
# Set AMP_REBUILD=1 to rebuild from the RT-Thread rk3588-mcu sources; that
# needs the material tarball, arm-none-eabi GCC and scons (see
# ~/workspace/amp-build/README.md).
set -eu

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
AMP_BUILD_DIR="${AMP_BUILD_DIR:-$HOME/workspace/amp-build}"
DEST="$OUT/final/Image/amp.img"

mkdir -p "$OUT/final/Image"

if [ "${AMP_REBUILD:-0}" != "1" ] && [ -f "$AMP_BUILD_DIR/amp.img" ]; then
    install -m 0644 "$AMP_BUILD_DIR/amp.img" "$DEST"
    echo "copied $DEST from $AMP_BUILD_DIR/amp.img"
    exit 0
fi

SDK="${SDK:-$HAIER/linux61_sdk}"
RTOS_TAR="${RTOS_TAR:-$HOME/materials-rtos/rk3588-mcu.tar}"
EABI="${ARM_NONE_EABI:-/tmp/arm-none-eabi}"
WORK="${AMP_WORK:-$OUT/amp-build}"
MKDIR="$SDK/rtos/bsp/rockchip/tools/mkimage"

[ -f "$RTOS_TAR" ] || { echo "missing RT-Thread tarball: $RTOS_TAR" >&2; exit 1; }
[ -x "$EABI/bin/arm-none-eabi-gcc" ] || { echo "missing arm-none-eabi GCC under $EABI" >&2; exit 1; }
command -v scons >/dev/null || { echo "missing scons (pip install --user scons)" >&2; exit 1; }
[ -x "$MKDIR" ] || { echo "missing mkimage: $MKDIR" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$WORK/src"
tar -xf "$RTOS_TAR" -C "$WORK/src" --strip-components=1

cp -a "$SDK/rtos/bsp/rockchip/common" "$WORK/common"
ln -s "$SDK/hal" "$WORK/common/hal"

cd "$WORK/src"
RTT_ROOT="$SDK/rtos" \
RTT_EXEC_PATH="$EABI/bin" \
ROOT_PART_OFFSET=0 ROOT_PART_SIZE=0 \
PATH="$HOME/.local/bin:$PATH" \
scons -j"${JOBS:-8}"

cp -f rtthread.bin Image/rtt.bin
cp -f "$HAIER/program/build/amp/amp.its" Image/amp.its
cd Image
"$MKDIR" -f amp.its -E -p 0xe00 amp.img
install -m 0644 amp.img "$DEST"
echo "built $DEST"
