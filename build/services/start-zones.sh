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

# zone1's /data disk is the raw ext4 partition zone1_data (virtio-blk vdb).
# After an unclean shutdown (hard reset, killed zone) it carries
# needs_recovery; mounting it in zone1 replays the journal over virtio-blk,
# which is very slow (tens of seconds on this board).  Repair it offline
# here, before zone1 is started and while nothing mounts it, so the next
# mount is fast.  zone1_rootfs is read-only (no needs_recovery) and
# zone0_data is mounted by zone0 itself, so only zone1_data is checked.
repair_zone1_data() {
    dev=/dev/disk/by-partlabel/zone1_data
    [ -b "$dev" ] || return 0
    if ! command -v e2fsck >/dev/null 2>&1; then
        echo "hvisor start-zones: e2fsck not found; skipping $dev repair" >&2
        return 0
    fi
    echo "hvisor start-zones: e2fsck -p $dev"
    rc=0
    e2fsck -p "$dev" 2>&1 || rc=$?
    if [ "$rc" -le 1 ]; then
        return 0
    fi
    echo "hvisor start-zones: e2fsck -p exited $rc; running e2fsck -fy $dev" >&2
    rc=0
    e2fsck -fy "$dev" 2>&1 || rc=$?
    if [ "$rc" -gt 1 ]; then
        echo "hvisor start-zones: e2fsck -fy exited $rc (continuing)" >&2
    fi
    return 0
}

zones=$(/opt/hvisor/hvisor zone list 2>/dev/null || true)

case "$zones" in
    *zone1-npu*) ;;
    *)
        repair_zone1_data
        /opt/hvisor/hvisor zone start /opt/hvisor/configs/zone1-linux-npu.json
        ;;
esac

case "$zones" in
    *zone2-android*) ;;
    *) /opt/hvisor/hvisor zone start /opt/hvisor/configs/zone2-android.json ;;
esac
