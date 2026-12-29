#!/usr/bin/env bash
# Unpack the Linux 6.1 and Android 14 SDK release archives inside a
# container.  Runs as the invoking UID/GID; the host-side launcher
# (extract-sdks.sh) mounts sdk_origin read-only and the two destination
# trees read-write.  Python 2.7 is needed by the legacy Firefly repo tool.
set -euo pipefail

[ "$(id -u)" -ne 0 ] || { echo "refusing to extract as root" >&2; exit 1; }

SDK_ORIGIN="${SDK_ORIGIN:-/sdk-origin}"
SDK="${SDK:-/sdk}"
ANDROID_SDK="${ANDROID_SDK:-/android-sdk}"

for tool in python2.7 python3 7z git tar gzip md5sum tr; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "extract-sdks: missing required tool: $tool" >&2
        exit 1
    }
done

die() { echo "extract-sdks: $*" >&2; exit 1; }

LINUX_BASE="$SDK_ORIGIN/linux61/base-v1.1.1e"
LINUX_BUNDLE="$SDK_ORIGIN/linux61/bundle"
LINUX_SPLIT="$LINUX_BASE/linux_sdk_tar/rk3588_linux6.1_release_20250513_v1.1.1e.sdk.split"
LINUX_BUNDLES=(
    rk3588-v1.1.1e-to-v1.3.0b
    rk3588-v1.3.0b-to-v1.3.0c
    rk3588-v1.3.0c-to-v1.3.0d
    rk3588-v1.3.0d-to-v1.3.0e
)
ANDROID_DIR="$SDK_ORIGIN/android14"
ANDROID_PREFIX="Rockchip_Android14.0_SDK_RELEASE.tar.gz"

check_empty_dest() {
    local d="$1"
    if [ -d "$d" ] && [ -n "$(ls -A "$d" 2>/dev/null)" ]; then
        die "destination is not empty: $d (remove it or choose a fresh path)"
    fi
    mkdir -p "$d"
}

# --- Linux 6.1 SDK ---------------------------------------------------------
[ -f "$LINUX_BASE/md5sum.txt" ] || die "missing $LINUX_BASE/md5sum.txt"
for i in 00 01 02 03 04; do
    [ -f "$LINUX_SPLIT$i" ] || die "missing $LINUX_SPLIT$i"
done
for b in "${LINUX_BUNDLES[@]}"; do
    [ -f "$LINUX_BUNDLE/$b.7z" ] || die "missing bundle $LINUX_BUNDLE/$b.7z"
done
check_empty_dest "$SDK"

echo "==> Linux 6.1 SDK: checking md5"
(cd "$LINUX_BASE" && md5sum -c md5sum.txt)

echo "==> Linux 6.1 SDK: unpacking .repo splits"
cat "$LINUX_SPLIT"{00..04} | tar -x -C "$SDK"

echo "==> Linux 6.1 SDK: local repo sync"
cd "$SDK"
python2.7 .repo/repo/repo sync -l
python2.7 .repo/repo/repo start firefly --all

echo "==> Linux 6.1 SDK: applying update bundles"
for b in "${LINUX_BUNDLES[@]}"; do
    echo "    - $b"
    7z x -y -o"$PWD" "$LINUX_BUNDLE/$b.7z" >/dev/null
    bash "./$b/bundle_update.sh"
done

ln -sfn .chips/rk3588 "$SDK/device/rockchip/.chip"
ln -sfn .chips/rk3588 "$SDK/device/rockchip/rk3588"
echo "==> Linux 6.1 SDK ready: $(git -C "$SDK/kernel-6.1" describe --tags)"

# --- Android 14 SDK --------------------------------------------------------
ANDROID_MD5="$ANDROID_DIR/$ANDROID_PREFIX.md5sum.txt"
[ -f "$ANDROID_MD5" ] || die "missing $ANDROID_MD5"
for i in {00..20}; do
    [ -f "$ANDROID_DIR/$ANDROID_PREFIX$i" ] || die "missing $ANDROID_DIR/$ANDROID_PREFIX$i"
done
check_empty_dest "$ANDROID_SDK"

echo "==> Android 14 SDK: checking md5"
(cd "$ANDROID_DIR" && tr -d '\r' < "$ANDROID_MD5" | md5sum -c -)

echo "==> Android 14 SDK: unpacking splits"
cat "$ANDROID_DIR/$ANDROID_PREFIX"{00..20} | tar -xz -C "$ANDROID_SDK"

echo "==> Android 14 SDK: local repo sync"
cd "$ANDROID_SDK"
# Android 14's repo tool (2.17) requires Python 3.5+; only the older Linux
# 6.1 SDK repo (1.23) needs Python 2.7.
python3 .repo/repo/repo sync -l

# The source working trees are complete after sync; .repo only duplicates
# git object stores (~86 GiB) and is not used by the build scripts.  Drop it
# to keep a clean rebuild within disk budget unless KEEP_REPO=1 is set.
if [ "${KEEP_REPO:-0}" != "1" ]; then
    rm -rf "$ANDROID_SDK/.repo"
    echo "==> Android 14 SDK: pruned .repo metadata (KEEP_REPO=1 keeps it)"
fi

echo "==> all SDKs extracted"
