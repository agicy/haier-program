#!/usr/bin/env bash
# Host-side launcher for staging the large/prebuilt inputs into out/.
# The actual unzip/copy/curl/pip work runs inside hvisor-builder:22.04 so the
# host only needs Docker (no host python/unzip/pip toolchain).
set -euo pipefail

PROG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROG_ROOT="$(cd "$PROG_DIR/.." && pwd)"
HAIER_DIR="$(cd "$PROG_DIR/../.." && pwd)"
HAIER="${HAIER:-$HAIER_DIR}"
OUT="${OUT:-$HAIER/out}"
PREBUILT_ZIP="${PREBUILT_ZIP:-$HAIER/sdk_origin/prebuilt-inputs.zip}"
IMAGE="${IMAGE:-hvisor-builder:22.04}"
UID_HOST="$(id -u)"
GID_HOST="$(id -g)"

command -v docker >/dev/null || { echo "docker not found" >&2; exit 1; }
mkdir -p "$OUT"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker build \
        --build-arg UID="$UID_HOST" \
        --build-arg GID="$GID_HOST" \
        -t "$IMAGE" "$PROG_DIR"
fi

extra_mounts=()
zip_ctr="$PREBUILT_ZIP"
case "$PREBUILT_ZIP" in
    "$HAIER/sdk_origin"/*)
        rel="${PREBUILT_ZIP#"$HAIER/sdk_origin"/}"
        extra_mounts+=(-v "$HAIER/sdk_origin:/haier/sdk_origin:ro")
        zip_ctr="/haier/sdk_origin/$rel"
        ;;
    *)
        if [ -f "$PREBUILT_ZIP" ]; then
            zip_dir="$(cd "$(dirname "$PREBUILT_ZIP")" && pwd)"
            extra_mounts+=(-v "$zip_dir:/haier/prebuilt:ro")
            zip_ctr="/haier/prebuilt/$(basename "$PREBUILT_ZIP")"
        fi
        ;;
esac

env_args=(
    -e HOME=/tmp
    -e HAIER=/haier
    -e OUT=/haier/out
    -e MODEL_NAME="${MODEL_NAME:-MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm}"
    -e PREBUILT_ZIP="$zip_ctr"
)
for var in MODEL_SRC RKLLM_SRC MODEL_URL RKLLM_URL PY_SRC PY_PAYLOAD PY_REFRESH; do
    if [ -n "${!var+x}" ]; then
        env_args+=(-e "$var=${!var}")
    fi
done

docker run --rm -i \
    --user "$UID_HOST:$GID_HOST" \
    "${env_args[@]}" \
    -v "$PROG_ROOT:/haier/program:ro" \
    -v "$OUT:/haier/out:rw" \
    "${extra_mounts[@]}" \
    -v "$PROG_DIR/fetch-inputs-in-container.sh:/usr/local/bin/fetch-inputs-in-container.sh:ro" \
    --entrypoint /bin/bash \
    "$IMAGE" /usr/local/bin/fetch-inputs-in-container.sh
