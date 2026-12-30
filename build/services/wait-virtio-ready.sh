#!/bin/sh
# hvisor-tool's `virtio start` runs as a daemon and initializes the virtio
# devices asynchronously.  Wait for the devices, start one reader per guest
# console, then expose the readiness marker consumed by start-zones.sh.
#
# The guest console TX path is: guest virtqueue -> hvisor-tool -> pty slave.
# If nobody reads the pty, the queue fills up and the guest console blocks
# (Android init is especially sensitive while booting).  Keep one `cat`
# reader per console alive for the lifetime of the daemon.
set -eu

rm -f /run/hvisor-virtio.ready
sleep 10

# The backend logs one "char device redirected to /dev/pts/N" line per
# virtio-console in zone/device order.  Dedupe repeated messages and take
# the last two: the newest daemon start creates zone1 then zone2.
ptys=$(journalctl -b -u hvisor-virtio --no-pager 2>/dev/null \
       | grep -oE '/dev/pts/[0-9]+' | awk '!seen[$0]++' | tail -2)
z1=$(echo "$ptys" | sed -n 1p)
z2=$(echo "$ptys" | sed -n 2p)

mkdir -p /var/log/hvisor
if [ -n "$z1" ]; then
    echo "$z1" > /run/hvisor-zone1.pty
    setsid cat "$z1" > /var/log/hvisor/zone1-console.log 2>&1 < /dev/null &
else
    echo "wait-virtio-ready: zone1 console pty not found" >&2
fi
if [ -n "$z2" ]; then
    echo "$z2" > /run/hvisor-zone2.pty
    setsid cat "$z2" > /var/log/hvisor/zone2-console.log 2>&1 < /dev/null &
else
    echo "wait-virtio-ready: zone2 console pty not found" >&2
fi

# Only now let start-zones.sh proceed: readers are already draining.
touch /run/hvisor-virtio.ready
