#!/bin/sh
# Apply the sysoul_x3300 board-support files to freshly extracted SDKs.
#
# Usage:
#   LINUX_SDK=~/data/haier/linux61_sdk \
#   ANDROID_SDK=~/data/haier/android14_sdk \
#   ./program/sdk-patches/apply.sh
#
# The files here are full copies, not patches: they replace the SDK's
# Makefile/config/DTS/product files with the versions this project builds.
# Run this once after extracting the SDKs (and after an SDK update), before
# program/build/run.sh or program/build/run-android.sh.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
LINUX=${LINUX_SDK:-$HOME/data/haier/linux61_sdk}
ANDROID=${ANDROID_SDK:-$HOME/data/haier/android14_sdk}

[ -d "$LINUX/kernel-6.1" ] || {
    echo "missing Linux SDK: $LINUX" >&2
    exit 1
}
[ -d "$ANDROID/kernel-6.1" ] || {
    echo "missing Android SDK: $ANDROID" >&2
    exit 1
}

cp -a "$HERE/linux61/." "$LINUX/"
cp -a "$HERE/android14/." "$ANDROID/"

echo "applied sysoul_x3300 SDK files to:"
echo "  $LINUX"
echo "  $ANDROID"
