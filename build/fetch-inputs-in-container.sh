#!/usr/bin/env bash
# Populate out/ with the large/prebuilt inputs that are not kept in git.
# Runs inside hvisor-builder:22.04 as the invoking UID/GID, so unzip, curl,
# python3 and pip come from the image rather than the host.
set -euo pipefail

[ "$(id -u)" -ne 0 ] || { echo "refusing to run as root" >&2; exit 1; }

HAIER="${HAIER:-/haier}"
OUT="${OUT:-$HAIER/out}"
MODEL_NAME="${MODEL_NAME:-MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm}"
MODEL_SRC="${MODEL_SRC:-}"
RKLLM_SRC="${RKLLM_SRC:-}"
PREBUILT_ZIP="${PREBUILT_ZIP:-$HAIER/sdk_origin/prebuilt-inputs.zip}"

mkdir -p "$OUT/model" "$OUT/rkllm" "$OUT/final/Image"

ZIP_TMP=""
cleanup() {
    if [ -n "$ZIP_TMP" ]; then
        rm -rf "$ZIP_TMP"
    fi
}
trap cleanup EXIT

# Optional convenience bundle: sdk_origin/prebuilt-inputs.zip containing
# librkllmrt.so, the .rkllm model and zone1-python/.  Individual source paths
# take precedence when present.  trust.img, MiniLoaderAll.bin and amp.img are
# generated from the SDK during the compile stage, not packaged here.
need_zip=0
if [ -z "$MODEL_SRC" ] || [ ! -f "$MODEL_SRC" ]; then
    [ -n "${MODEL_URL:-}" ] || [ -f "$OUT/model/$MODEL_NAME" ] || need_zip=1
fi
if [ -z "$RKLLM_SRC" ] || [ ! -f "$RKLLM_SRC" ]; then
    [ -n "${RKLLM_URL:-}" ] || [ -f "$OUT/rkllm/librkllmrt.so" ] || need_zip=1
fi
if [ -z "${PY_SRC:-}" ] || [ ! -d "${PY_SRC:-}" ]; then
    [ -x "${PY_PAYLOAD:-$OUT/rootfs/zone1-python}/bin/gunicorn" ] || need_zip=1
fi
if [ "$need_zip" = 1 ] && [ -f "$PREBUILT_ZIP" ]; then
    command -v unzip >/dev/null 2>&1 || {
        echo "missing unzip; needed to extract $PREBUILT_ZIP" >&2
        exit 1
    }
    ZIP_TMP="$(mktemp -d "$OUT/.prebuilt-inputs.XXXXXX")"
    unzip -q -o "$PREBUILT_ZIP" -d "$ZIP_TMP"
    if { [ -z "$MODEL_SRC" ] || [ ! -f "$MODEL_SRC" ]; } &&        [ ! -f "$OUT/model/$MODEL_NAME" ] &&        [ -f "$ZIP_TMP/$MODEL_NAME" ]; then
        MODEL_SRC="$ZIP_TMP/$MODEL_NAME"
    fi
    if { [ -z "$RKLLM_SRC" ] || [ ! -f "$RKLLM_SRC" ]; } &&        [ ! -f "$OUT/rkllm/librkllmrt.so" ] &&        [ -f "$ZIP_TMP/librkllmrt.so" ]; then
        RKLLM_SRC="$ZIP_TMP/librkllmrt.so"
    fi
    if { [ -z "${PY_SRC:-}" ] || [ ! -d "${PY_SRC:-}" ]; } &&        [ ! -x "${PY_PAYLOAD:-$OUT/rootfs/zone1-python}/bin/gunicorn" ] &&        [ -d "$ZIP_TMP/zone1-python" ]; then
        PY_SRC="$ZIP_TMP/zone1-python"
        export PY_SRC
    fi
fi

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
    if [ -f "$dst" ]; then
        echo "$what: $dst (exists)"
        return 0
    fi
    echo "missing $what; set its source path or URL (see program/inputs.md)" >&2
    return 1
}

copy_or_download "$MODEL_SRC" "${MODEL_URL:-}" \
    "$OUT/model/$MODEL_NAME" "RKLLM model"
copy_or_download "$RKLLM_SRC" "${RKLLM_URL:-}" \
    "$OUT/rkllm/librkllmrt.so" "RKLLM runtime"

# trust.img, MiniLoaderAll.bin and amp.img are produced by the compile stage
# (build-in-container.sh) from the Linux SDK's tracked rkbin inputs, the built
# U-Boot TPL/SPL and its RT-Thread sources.

# zone1 pure-Python payload; PY_REFRESH=1 forces a fresh pip install.
HAIER="$HAIER" OUT="$OUT" "$HAIER/program/build/make-zone1-python.sh"

# Canonical board partition table.
install -m 0644 "$HAIER/program/inputs/parameter.txt" \
    "$OUT/final/Image/parameter.txt"
install -m 0644 "$HAIER/program/inputs/parameter.txt" \
    "$OUT/final/parameter.txt"
echo "parameter.txt: $OUT/final/parameter.txt"

echo "inputs ready under $OUT"
