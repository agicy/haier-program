#!/usr/bin/env bash
# Host-side launcher for the package stage.
#
# Runs update-android-zone2.sh, make-rootfs.sh and make-deploy.sh inside the
# unified hvisor-builder container, so the host only needs Docker (no host
# debugfs/e2fsprogs/fdtput/7z/python scripts).
set -euo pipefail

PROG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROG_ROOT="$(cd "$PROG_DIR/.." && pwd)"
HAIER_DIR="$(cd "$PROG_DIR/../.." && pwd)"
HAIER="${HAIER:-$HAIER_DIR}"
SDK="${SDK:-$HAIER/linux61_sdk}"
ANDROID_SDK="${ANDROID_SDK:-$HAIER/android14_sdk}"
HV="${HV:-$HAIER/hvisor}"
OUT="${OUT:-$HAIER/out}"
ANDROID_OUT="${ANDROID_OUT:-$HAIER/android-out}"
SDK_ORIGIN="${SDK_ORIGIN:-$HAIER/sdk_origin}"
D="${D:-$HAIER/deploy}"
IMAGE="${IMAGE:-hvisor-builder:22.04}"
ARCHIVE="${ARCHIVE:-$SDK_ORIGIN/linux61/rootfs/Debian12-Xfce_rootfs_v1.2-73_20260130.7z}"
UID_HOST="$(id -u)"
GID_HOST="$(id -g)"

die() { echo "package: $*" >&2; exit 1; }

command -v docker >/dev/null || die "docker not found"
for d in "$PROG_ROOT" "$SDK" "$ANDROID_SDK" "$HV" "$OUT" "$ANDROID_OUT"; do
    [ -d "$d" ] || die "missing directory: $d"
done
[ -f "$ARCHIVE" ] || die "missing Debian base archive: $ARCHIVE (set ARCHIVE=)"
mkdir -p "$D"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker build \
        --build-arg UID="$UID_HOST" \
        --build-arg GID="$GID_HOST" \
        -t "$IMAGE" "$PROG_DIR"
fi

extra_mounts=()
case "$ARCHIVE" in
    "$SDK_ORIGIN"/*)
        archive_rel="${ARCHIVE#"$SDK_ORIGIN"/}"
        archive_ctr="/haier/sdk_origin/$archive_rel"
        extra_mounts+=(-v "$SDK_ORIGIN:/haier/sdk_origin:ro")
        ;;
    *)
        archive_dir="$(cd "$(dirname "$ARCHIVE")" && pwd)"
        archive_ctr="/haier/archive/$(basename "$ARCHIVE")"
        extra_mounts+=(-v "$archive_dir:/haier/archive:ro")
        ;;
esac

docker run --rm -i \
    --user "$UID_HOST:$GID_HOST" \
    -e HOME=/tmp \
    -e HAIER=/haier \
    -e PROG=/haier/program \
    -e OUT=/haier/out \
    -e HV=/haier/hvisor \
    -e ANDROID_OUT=/haier/android-out \
    -e ANDROID_SDK=/haier/android14_sdk \
    -e LINUX_SDK=/haier/linux61_sdk \
    -e D=/haier/deploy \
    -e ARCHIVE="$archive_ctr" \
    -v "$PROG_ROOT:/haier/program:ro" \
    -v "$SDK:/haier/linux61_sdk:ro" \
    -v "$ANDROID_SDK:/haier/android14_sdk:ro" \
    -v "$HV:/haier/hvisor:ro" \
    -v "$OUT:/haier/out:rw" \
    -v "$ANDROID_OUT:/haier/android-out:rw" \
    -v "$D:/haier/deploy:rw" \
    "${extra_mounts[@]}" \
    -v "$PROG_DIR/package-in-container.sh:/usr/local/bin/package-in-container.sh:ro" \
    --entrypoint /bin/bash \
    "$IMAGE" /usr/local/bin/package-in-container.sh
