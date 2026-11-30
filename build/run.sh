#!/usr/bin/env bash
# Host-side launcher.
#
# Default mode mounts the Linux SDK read-only and builds out-of-tree.
# SDK_MODE=overlay mounts a host-side overlay first (for vendor scripts that
# insist on writing into the source tree).
#
# The container always runs as the invoking UID/GID (never root).
set -euo pipefail

PROG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HAIER_DIR="$(cd "$PROG_DIR/../.." && pwd)"
SDK="${SDK:-$HAIER_DIR/linux61_sdk}"
HV="${HV:-$HAIER_DIR/hvisor}"
OUT="${OUT:-$HAIER_DIR/out}"
MODEL_DIR="${MODEL_DIR:-/home/luanlai/workspace/rkllm-deploy/models}"
SDK_MODE="${SDK_MODE:-overlay}"
OVL="${OVL:-$PROG_DIR/overlay}"
UPPER="$OVL/upper"
WORK="$OVL/work"
MERGED="$OVL/merged"
IMAGE="${IMAGE:-hvisor-builder:22.04.5}"
DEPLOY="${DEPLOY:-1}"
UID_HOST="$(id -u)"
GID_HOST="$(id -g)"

command -v docker >/dev/null || { echo "docker not found" >&2; exit 1; }
[ -d "$SDK" ] || { echo "SDK not found: $SDK" >&2; exit 1; }
[ -d "$HV" ]  || { echo "hvisor repo not found: $HV" >&2; exit 1; }
mkdir -p "$OUT"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker build \
        --build-arg UID="$UID_HOST" \
        --build-arg GID="$GID_HOST" \
        -t "$IMAGE" "$PROG_DIR"
fi

mounted=0
overlay_pid=""
cleanup() {
    if [ "$mounted" = 1 ]; then
        sudo umount "$MERGED" 2>/dev/null || true
    fi
    if [ -n "$overlay_pid" ]; then
        fusermount3 -u "$MERGED" 2>/dev/null || kill "$overlay_pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT

SDK_HOST="$SDK"
SDK_MOUNT_MODE="ro"

if [ "$SDK_MODE" = "overlay" ]; then
    mkdir -p "$UPPER" "$WORK" "$MERGED"
    SDK_HOST="$MERGED"
    SDK_MOUNT_MODE="rw"
    if mountpoint -q "$MERGED"; then
        echo "overlay already mounted: $MERGED"
    else
        if [ "${FUSE_OVERLAY:-1}" = "1" ] && command -v fuse-overlayfs >/dev/null 2>&1; then
            fuse-overlayfs \
                -o "lowerdir=$SDK,upperdir=$UPPER,workdir=$WORK,allow_other" \
                "$MERGED" &
            overlay_pid=$!
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                mountpoint -q "$MERGED" && break
                sleep 0.3
            done
            mountpoint -q "$MERGED" || {
                echo "fuse-overlayfs mount failed; check user_allow_other in /etc/fuse.conf" >&2
                exit 1
            }
        else
            sudo mount -t overlay overlay \
                -o "lowerdir=$SDK,upperdir=$UPPER,workdir=$WORK" \
                "$MERGED"
            mounted=1
            sudo chown -R "$UID_HOST:$GID_HOST" "$UPPER" "$WORK"
            sudo chown "$UID_HOST:$GID_HOST" "$MERGED"
        fi
    fi
fi

if [ ! -d "$MODEL_DIR" ]; then
    echo "warning: model dir not found: $MODEL_DIR" >&2
fi

# The SDK overlay upper must not keep the old U-Boot image.c patch or the
# object built from it: the vendor lower defines boot_get_ffdisk, while the
# prebuilt common/image-ramdisk supplies boot_get_ramdisk. Keeping the old
# image.o link fails with multiple definition of boot_get_ramdisk.
rm -f "$UPPER/u-boot/common/image.c" \
      "$UPPER/u-boot/common/image.o" \
      "$UPPER/u-boot/common/built-in.o"

docker run --rm -i \
    --user "$UID_HOST:$GID_HOST" \
    -v "$SDK_HOST:/sdk:$SDK_MOUNT_MODE" \
    -v "$HV:/src/hvisor:rw" \
    -v "$PROG_DIR/build-in-container.sh:/usr/local/bin/build-in-container.sh:ro" \
    -v "$OUT:/out:rw" \
    -v "$MODEL_DIR:/input/model:ro" \
    -v "$PROG_DIR/network:/opt/network:ro" \
    -v "$HOME/.cargo:/home/builder/.cargo:rw" \
    -e SDK=/sdk \
    -e HV=/src/hvisor \
    -e OUT=/out \
    -e HOME=/home/builder \
    -e CARGO_HOME=/home/builder/.cargo \
    -e CARGO_NET_OFFLINE=true \
    "$IMAGE"

# Host-side packaging steps need fdtput/debugfs/mkfs.ext4 and the rootfs
# image. They also build the external zone0/zone1 initramfs from
# program/initramfs and patch the initrd windows into the DTBs.
export HAIER="$HAIER_DIR" OUT="$OUT" HV="$HV"
"$PROG_DIR/make-hvisor-boot.sh"

if [ "$DEPLOY" = "1" ]; then
    "$PROG_DIR/make-deploy.sh"
fi
