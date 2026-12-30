#!/usr/bin/env bash
# Host-side launcher for the extract stage: unpack the Linux 6.1 and
# Android 14 SDK archives inside the unified hvisor-builder container, which
# carries Python 2.7 (legacy Linux repo) and Python 3 (Android repo).
set -euo pipefail

PROG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HAIER_DIR="$(cd "$PROG_DIR/../.." && pwd)"
HAIER="${HAIER:-$HAIER_DIR}"
SDK="${SDK:-$HAIER/linux61_sdk}"
ANDROID_SDK="${ANDROID_SDK:-$HAIER/android14_sdk}"
SDK_ORIGIN="${SDK_ORIGIN:-$HAIER/sdk_origin}"
IMAGE="${IMAGE:-hvisor-builder:22.04}"
APPLY="${APPLY:-1}"
UID_HOST="$(id -u)"
GID_HOST="$(id -g)"

command -v docker >/dev/null || { echo "docker not found" >&2; exit 1; }
[ -d "$SDK_ORIGIN/linux61" ] || { echo "missing $SDK_ORIGIN/linux61" >&2; exit 1; }
[ -d "$SDK_ORIGIN/android14" ] || { echo "missing $SDK_ORIGIN/android14" >&2; exit 1; }

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker build \
        --build-arg UID="$UID_HOST" \
        --build-arg GID="$GID_HOST" \
        -t "$IMAGE" "$PROG_DIR"
fi

for d in "$SDK" "$ANDROID_SDK"; do
    if [ -d "$d" ] && [ -n "$(ls -A "$d" 2>/dev/null)" ]; then
        echo "destination is not empty: $d" >&2
        echo "remove it first, or set SDK=/ANDROID_SDK= to fresh paths" >&2
        exit 1
    fi
    mkdir -p "$d"
done

docker run --rm -i \
    --user "$UID_HOST:$GID_HOST" \
    -e HOME=/tmp \
    -e SDK_ORIGIN=/sdk-origin \
    -e SDK=/sdk \
    -e ANDROID_SDK=/android-sdk \
    -e KEEP_REPO="${KEEP_REPO:-0}" \
    -v "$SDK_ORIGIN:/sdk-origin:ro" \
    -v "$SDK:/sdk:rw" \
    -v "$ANDROID_SDK:/android-sdk:rw" \
    -v "$PROG_DIR/extract-sdks-in-container.sh:/usr/local/bin/extract-sdks-in-container.sh:ro" \
    --entrypoint /bin/bash \
    "$IMAGE" /usr/local/bin/extract-sdks-in-container.sh

if [ "$APPLY" = "1" ]; then
    LINUX_SDK="$SDK" ANDROID_SDK="$ANDROID_SDK" \
        "$PROG_DIR/../sdk-patches/apply.sh"
fi
