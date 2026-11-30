#!/bin/sh
# Idempotent zone start for the split systemd units. The hvisor virtio
# backend and the hvisor module are handled by hvisor-virtio.service; this
# script waits for that backend's readiness marker and only creates
# zone1/zone2 if they are not already present.
set -eu

i=0
while [ "$i" -lt 100 ] && [ ! -e /run/hvisor-virtio.ready ]; do
    /bin/sh -c 'sleep 0.1' 2>/dev/null || sleep 1
    i=$((i + 1))
done
[ -e /run/hvisor-virtio.ready ] || {
    echo "hvisor virtio backend is not ready" >&2
    exit 1
}

zones=$(/opt/hvisor/hvisor zone list 2>/dev/null || true)

case "$zones" in
    *zone1-npu*) ;;
    *) /opt/hvisor/hvisor zone start /opt/hvisor/configs/zone1-linux-npu.json ;;
esac

case "$zones" in
    *zone2-android*) ;;
    *) /opt/hvisor/hvisor zone start /opt/hvisor/configs/zone2-android.json ;;
esac
