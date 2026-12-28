#!/usr/bin/env bash
# Android 14 build inside the SAME hvisor-builder image.
# The SDK is a read-only overlay lower; all source writes go to the overlay
# upper. The container sees the merged mount; out/ is mounted separately.
set -euo pipefail

PROG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HAIER_DIR="$(cd "$PROG_DIR/../.." && pwd)"
SDK="${ANDROID_SDK:-$HAIER_DIR/android14_sdk}"
OUT="${ANDROID_OUT:-$HAIER_DIR/android-out}"
IMAGE="${IMAGE:-hvisor-builder:22.04}"
OVL="$OUT/overlay"
UPPER="$OVL/upper"
WORK="$OVL/work"
MERGED="$OVL/merged"
UID_HOST="$(id -u)"
GID_HOST="$(id -g)"

[ -d "$SDK" ] || { echo "Android SDK not found: $SDK" >&2; exit 1; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
    echo "missing $IMAGE; run program/build/extract-sdks.sh, program/build/run.sh or docker build" >&2
    exit 1
}
mkdir -p "$OUT/out" "$UPPER" "$WORK" "$MERGED"

mounted=0
pid=""
cleanup() {
    if [ "$mounted" = 1 ]; then
        fusermount3 -u "$MERGED" 2>/dev/null || true
    fi
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT


if ! mountpoint -q "$MERGED"; then
    fuse-overlayfs \
        -o "lowerdir=$SDK,upperdir=$UPPER,workdir=$WORK,allow_other" \
        "$MERGED" &
    pid=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        mountpoint -q "$MERGED" && break
        sleep 0.3
    done
    mountpoint -q "$MERGED" || {
        echo "fuse-overlayfs mount failed; check user_allow_other in /etc/fuse.conf" >&2
        exit 1
    }
    mounted=1
fi

# Ensure the /android-sdk/out bind-mount target exists inside the overlay.
# On a freshly extracted SDK there is no out/ directory yet; letting runc
# create it on the fuse-overlayfs mount fails with EPERM.
mkdir -p "$MERGED/out"

docker run --rm -i \
    --user "$UID_HOST:$GID_HOST" \
    -v "$MERGED:/android-sdk:rw" \
    -v "$OUT/out:/android-sdk/out:rw" \
    -v "$OUT:/android-out:rw" \
    -v "$PROG_DIR/build-in-container.sh:/usr/local/bin/build-in-container.sh:ro" \
    -v "$PROG_DIR/vendor_ramdisk_modules.zone2.load:/usr/local/share/vendor_ramdisk_modules.zone2.load:ro" \
    -v "$PROG_DIR/vendor_modules.zone2.load:/usr/local/share/vendor_modules.zone2.load:ro" \
    -e ANDROID_SDK=/android-sdk \
    -e ANDROID_OUT=/android-out \
    -e ANDROID_BUILD_ARGS="${ANDROID_BUILD_ARGS:-}" \
    --entrypoint /bin/bash \
    "$IMAGE" /usr/local/bin/build-in-container.sh android

# Copy final images out of the overlay upper into the extra output dir.
mkdir -p "$OUT/rockdev" "$OUT/Image"
[ -d "$MERGED/rockdev" ] && cp -a "$MERGED/rockdev/." "$OUT/rockdev/" || true
[ -d "$MERGED/Image" ] && cp -a "$MERGED/Image/." "$OUT/Image/" || true
