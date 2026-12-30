#!/usr/bin/env bash
# Install the split hvisor systemd units and the boot-time zone0 network
# setup into the zone0 rootfs image. Idempotent: files are replaced and
# symlinks are recreated each run.
set -euo pipefail

HAIER="${HAIER:-$HOME/data/haier}"
ROOTFS_IMG="${ROOTFS_IMG:-$HAIER/out/rootfs/zone0_rootfs.img}"
ZONE1_ROOTFS_IMG="${ZONE1_ROOTFS_IMG:-$HAIER/out/rootfs/zone1_rootfs.img}"
SVC="${SVC:-$HAIER/program/build/services}"
NET="${NET:-$HAIER/program/build/network}"
CLKSET_BIN="${CLKSET_BIN:-$HAIER/out/hvisor-tool/clkset}"
CLKSET_CC="${CLKSET_CC:-}"
if [ ! -x "$CLKSET_BIN" ]; then
    [ -n "$CLKSET_CC" ] && [ -x "$CLKSET_CC" ] || {
        echo "missing aarch64 compiler: set CLKSET_CC or build clkset first" >&2
        exit 1
    }
    mkdir -p "$(dirname "$CLKSET_BIN")"
    "$CLKSET_CC" -static -O2 -s -o "$CLKSET_BIN" "$SVC/clkset.c"
fi

[ -f "$ROOTFS_IMG" ] || { echo "missing rootfs image: $ROOTFS_IMG" >&2; exit 1; }
[ -d "$SVC" ] || { echo "missing service dir: $SVC" >&2; exit 1; }
[ -d "$NET" ] || { echo "missing network dir: $NET" >&2; exit 1; }
[ -x "$CLKSET_BIN" ] || { echo "missing clkset binary: $CLKSET_BIN" >&2; exit 1; }

debugfs_put_img() {
    local img="$1" src="$2" dst="$3" mode="$4"
    debugfs -w -R "rm $dst" "$img" >/dev/null 2>&1 || true
    debugfs -w -R "write $src $dst" "$img" >/dev/null
    debugfs -w -R "sif $dst mode $mode" "$img" >/dev/null
}

debugfs_put() {
    debugfs_put_img "$ROOTFS_IMG" "$@"
}

# start-zones.sh is now zones-only; virtio/module are in hvisor-virtio.service.
debugfs_put "$SVC/start-zones.sh" /opt/hvisor/start-zones.sh 0100755
debugfs_put "$SVC/wait-virtio-ready.sh" /opt/hvisor/wait-virtio-ready.sh 0100755
debugfs_put "$SVC/set-dclk.sh" /opt/hvisor/set-dclk.sh 0100755
debugfs_put "$SVC/gpu-rebind.sh" /opt/hvisor/gpu-rebind.sh 0100755
debugfs_put "$CLKSET_BIN" /opt/hvisor/clkset 0100755

# Keep all three scripts in the rootfs; zone1/zone2 still need their own
# guest-side configuration, but zone0-net.sh is now run by zone0-net.service.
for z in zone0 zone1 zone2; do
    debugfs_put "$NET/$z-net.sh" "/opt/hvisor/network/$z-net.sh" 0100755
done

for unit in hvisor-virtio.service hvisor-dclk.service hvisor-zones.service hvisor-gpu-rebind.service zone0-net.service zone0-dhcp.service; do
    debugfs_put "$SVC/$unit" "/etc/systemd/system/$unit" 0100644
done

# Disable the old combined hvisor-tool.service; the split units replace it.
debugfs -w -R "rm /etc/systemd/system/multi-user.target.wants/hvisor-tool.service" \
    "$ROOTFS_IMG" >/dev/null 2>&1 || true
debugfs -w -R "rm /etc/systemd/system/hvisor-tool.service" \
    "$ROOTFS_IMG" >/dev/null 2>&1 || true

for unit in hvisor-virtio.service hvisor-dclk.service hvisor-zones.service hvisor-gpu-rebind.service zone0-net.service zone0-dhcp.service; do
    debugfs -w -R "rm /etc/systemd/system/multi-user.target.wants/$unit" \
        "$ROOTFS_IMG" >/dev/null 2>&1 || true
    debugfs -w -R "symlink /etc/systemd/system/multi-user.target.wants/$unit /etc/systemd/system/$unit" \
        "$ROOTFS_IMG" >/dev/null
done

# zone1 uses DHCP; dnsmasq on br0 pins it to 192.168.255.3 by MAC.
# The RKLLM web server is also enabled here so a rootfs assembled from the
# Debian base archive starts the AI demo at boot.
if [ -f "$ZONE1_ROOTFS_IMG" ]; then
    debugfs_put_img "$ZONE1_ROOTFS_IMG" "$SVC/eth0.nmconnection" \
        /etc/NetworkManager/system-connections/eth0.nmconnection 0100600
    debugfs_put_img "$ZONE1_ROOTFS_IMG" "$SVC/rkllm-web.service" \
        /etc/systemd/system/rkllm-web.service 0100644
    debugfs -w -R "rm /etc/systemd/system/multi-user.target.wants/rkllm-web.service" \
        "$ZONE1_ROOTFS_IMG" >/dev/null 2>&1 || true
    debugfs -w -R "symlink /etc/systemd/system/multi-user.target.wants/rkllm-web.service /etc/systemd/system/rkllm-web.service" \
        "$ZONE1_ROOTFS_IMG" >/dev/null
else
    echo "warning: zone1 rootfs missing: $ZONE1_ROOTFS_IMG; skipped eth0 DHCP connection" >&2
fi

# Fail early if the units or symlinks did not land.
for p in /opt/hvisor/start-zones.sh \
         /opt/hvisor/wait-virtio-ready.sh \
         /opt/hvisor/set-dclk.sh \
         /opt/hvisor/gpu-rebind.sh \
         /opt/hvisor/clkset \
         /opt/hvisor/network/zone0-net.sh \
         /etc/systemd/system/hvisor-virtio.service \
         /etc/systemd/system/hvisor-dclk.service \
         /etc/systemd/system/hvisor-zones.service \
         /etc/systemd/system/hvisor-gpu-rebind.service \
         /etc/systemd/system/zone0-net.service \
         /etc/systemd/system/zone0-dhcp.service \
         /etc/systemd/system/multi-user.target.wants/hvisor-virtio.service \
         /etc/systemd/system/multi-user.target.wants/hvisor-dclk.service \
         /etc/systemd/system/multi-user.target.wants/hvisor-zones.service \
         /etc/systemd/system/multi-user.target.wants/hvisor-gpu-rebind.service \
         /etc/systemd/system/multi-user.target.wants/zone0-net.service \
         /etc/systemd/system/multi-user.target.wants/zone0-dhcp.service; do
    debugfs -R "stat $p" "$ROOTFS_IMG" 2>/dev/null | grep -q "Type:" || {
        echo "missing in rootfs: $p" >&2
        exit 1
    }
done

if [ -f "$ZONE1_ROOTFS_IMG" ]; then
    for p in /etc/NetworkManager/system-connections/eth0.nmconnection \
             /etc/systemd/system/rkllm-web.service \
             /etc/systemd/system/multi-user.target.wants/rkllm-web.service; do
        debugfs -R "stat $p" "$ZONE1_ROOTFS_IMG" 2>/dev/null | grep -q "Type:" || {
            echo "missing zone1 path: $p" >&2
            exit 1
        }
    done
fi

echo "installed split hvisor services (incl. GPU rebind), zone0 DHCP and zone1 DHCP connection"
