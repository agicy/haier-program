#!/bin/sh
# Populate out/ with the large/prebuilt inputs that are not kept in git.
#
# Local sources take precedence.  For a fresh machine set the matching *_URL
# variable (curl is used); otherwise copy the files manually from the paths
# documented in program/inputs.md.
set -eu

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
MODEL_NAME="${MODEL_NAME:-MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm}"
MODEL_SRC="${MODEL_SRC:-$HOME/workspace/rkllm-deploy/models/$MODEL_NAME}"
RKLLM_SRC="${RKLLM_SRC:-$HOME/workspace/rkllm-deploy/zone1-bundle/demo_Linux_aarch64/lib/librkllmrt.so}"
MINILOADER_SRC="${MINILOADER_SRC:-$OUT/final/Image/MiniLoaderAll.bin}"
TRUST_SRC="${TRUST_SRC:-$HAIER/linux61_sdk/rkbin/trust.img}"

mkdir -p "$OUT/model" "$OUT/rkllm" "$OUT/final/Image"

copy_or_download() {
    src="$1"; url="$2"; dst="$3"; what="$4"
    mkdir -p "$(dirname "$dst")"
    if [ -n "$src" ] && [ -f "$src" ]; then
        [ "$src" -ef "$dst" ] || install -m 0644 "$src" "$dst"
        echo "$what: $dst"
        return 0
    fi
    if [ -n "$url" ]; then
        tmp="$dst.download"
        curl -fL --retry 3 --connect-timeout 20 -o "$tmp" "$url"
        install -m 0644 "$tmp" "$dst"
        rm -f "$tmp"
        echo "$what: downloaded $dst"
        return 0
    fi
    echo "missing $what; set its source path or URL (see program/inputs.md)" >&2
    return 1
}

copy_or_download "$MODEL_SRC" "${MODEL_URL:-}" \
    "$OUT/model/$MODEL_NAME" "RKLLM model"
copy_or_download "$RKLLM_SRC" "${RKLLM_URL:-}" \
    "$OUT/rkllm/librkllmrt.so" "RKLLM runtime"

# The AMP FIT image: use the lab build or set AMP_REBUILD=1/AMP_BUILD_DIR.
"$HAIER/program/build/make-amp.sh"

# zone1 pure-Python payload; PY_REFRESH=1 forces a fresh pip install.
"$HAIER/program/build/make-zone1-python.sh"

copy_or_download "$TRUST_SRC" "${TRUST_URL:-}" \
    "$OUT/final/Image/trust.img" "BL31/OP-TEE trust image"

# MiniLoaderAll is produced by the Linux SDK's loader build
# (device/rockchip/common/scripts/mk-loader.sh).  Keep a known-good copy in
# out/final/Image or provide MINILOADER_SRC/MINILOADER_URL.
copy_or_download "$MINILOADER_SRC" "${MINILOADER_URL:-}" \
    "$OUT/final/Image/MiniLoaderAll.bin" "MiniLoaderAll.bin"

# Canonical board partition table.
install -m 0644 "$HAIER/program/inputs/parameter.txt" \
    "$OUT/final/Image/parameter.txt"
install -m 0644 "$HAIER/program/inputs/parameter.txt" \
    "$OUT/final/parameter.txt"
echo "parameter.txt: $OUT/final/parameter.txt"

echo "inputs ready under $OUT"
