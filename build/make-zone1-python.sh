#!/bin/sh
# Build the pure-Python Flask/gunicorn payload for the zone1 rootfs.
#
# Normally called inside hvisor-builder:22.04 by fetch-inputs.sh, so python3
# and pip come from the image.  Uses an explicit manylinux2014_aarch64 target
# so MarkupSafe's native extension is the ARM64 build, not the host's x86_64.
set -eu

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
PY_PAYLOAD="${PY_PAYLOAD:-$OUT/rootfs/zone1-python}"
REQ="$HAIER/program/zone1-http/requirements.txt"

if [ -n "${PY_SRC:-}" ] && [ -d "$PY_SRC" ]; then
    python3 - "$PY_SRC" "$PY_PAYLOAD" <<'PY'
import shutil, sys
shutil.copytree(sys.argv[1], sys.argv[2], dirs_exist_ok=True)
PY
    echo "copied zone1 python payload from $PY_SRC"
    exit 0
fi

if [ "${PY_REFRESH:-0}" != "1" ] && [ -x "$PY_PAYLOAD/bin/gunicorn" ]; then
    echo "zone1 python payload already present: $PY_PAYLOAD"
    exit 0
fi

python3 - "$PY_PAYLOAD" <<'PY'
import shutil, sys
shutil.rmtree(sys.argv[1], ignore_errors=True)
PY
mkdir -p "$PY_PAYLOAD"
python3 -m pip install --target "$PY_PAYLOAD" --upgrade --no-compile \
    --no-warn-script-location \
    --platform manylinux2014_aarch64 --python-version 3.11 \
    --implementation cp --abi cp311 --only-binary=:all: \
    -r "$REQ"

[ -x "$PY_PAYLOAD/bin/gunicorn" ] || {
    echo "gunicorn entry point missing from $PY_PAYLOAD" >&2
    exit 1
}
echo "built zone1 python payload: $PY_PAYLOAD"
