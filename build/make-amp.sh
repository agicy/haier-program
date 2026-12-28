#!/bin/sh
# Build the RK3588 MCU AMP image from the RT-Thread sources in the Linux SDK.
#
# Inputs: $SDK/rtos/bsp/rockchip/rk3588-mcu + $SDK/rtos/bsp/rockchip/common +
# $SDK/hal, bare-metal arm-none-eabi GCC (default $HAIER/toolchains/arm-none-eabi
# or /tmp/arm-none-eabi, override with ARM_NONE_EABI) and scons
# (python3 -m pip install --user scons).
#
# AMP_PREBUILT=1 copies $AMP_BUILD_DIR/amp.img instead (legacy fallback).
set -eu

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
DEST="$OUT/final/Image/amp.img"
WORK="${AMP_WORK:-$OUT/amp-build}"

mkdir -p "$OUT/final/Image"

AMP_BUILD_DIR="${AMP_BUILD_DIR:-$HOME/workspace/amp-build}"
if [ "${AMP_PREBUILT:-0}" = "1" ] && [ -f "$AMP_BUILD_DIR/amp.img" ]; then
    install -m 0644 "$AMP_BUILD_DIR/amp.img" "$DEST"
    echo "copied $DEST from $AMP_BUILD_DIR/amp.img"
    exit 0
fi

SDK="${SDK:-$HAIER/linux61_sdk}"
RTT_BSP="$SDK/rtos/bsp/rockchip"
MKDIR="$RTT_BSP/tools/mkimage"

if [ -z "${ARM_NONE_EABI:-}" ]; then
    for d in "$HAIER/toolchains/arm-none-eabi" "/tmp/arm-none-eabi"; do
        if [ -x "$d/bin/arm-none-eabi-gcc" ]; then
            ARM_NONE_EABI="$d"
            break
        fi
    done
fi
EABI="${ARM_NONE_EABI:-}"

[ -d "$RTT_BSP/rk3588-mcu" ] || { echo "missing SDK RT-Thread project: $RTT_BSP/rk3588-mcu" >&2; exit 1; }
[ -d "$RTT_BSP/common" ] || { echo "missing SDK RT-Thread common: $RTT_BSP/common" >&2; exit 1; }
[ -d "$SDK/hal" ] || { echo "missing SDK HAL: $SDK/hal" >&2; exit 1; }
[ -n "$EABI" ] && [ -x "$EABI/bin/arm-none-eabi-gcc" ] || {
    echo "missing arm-none-eabi GCC (set ARM_NONE_EABI=/path/to/arm-none-eabi)" >&2
    exit 1
}
command -v scons >/dev/null || { echo "missing scons (python3 -m pip install --user scons)" >&2; exit 1; }
[ -x "$MKDIR" ] || { echo "missing mkimage: $MKDIR" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$WORK"
cp -a "$RTT_BSP/rk3588-mcu" "$WORK/rk3588-mcu"
cp -a "$RTT_BSP/common" "$WORK/common"
ln -s "$SDK/hal" "$WORK/common/hal"
ln -s "$RTT_BSP/tools" "$WORK/tools"

cd "$WORK/rk3588-mcu"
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
