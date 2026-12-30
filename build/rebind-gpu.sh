#!/usr/bin/env bash
# rebind-gpu.sh — Android GPU rebind workaround for the zone2 guest
#
# On this deploy the zone2 kernel's first GPU probe fails at boot
# (soft-reset timeout / IRQ validation / -22), leaving SurfaceFlinger in a
# crash loop.  Re-binding the Mali platform driver later powers the GPU power
# domain again and the probe succeeds; Android then completes boot.
#
# This script runs on the host PC, injects the rebind command into the zone2
# Android console (root Linux's /dev/pts/1) over SSH, and verifies the result.
#
# Usage:
#   ./rebind-gpu.sh [firefly@192.168.255.2]
#
# Environment overrides:
#   ROOTLINUX_HOST (default firefly@192.168.255.2)
#   ROOTLINUX_PASS (default firefly)
#
# Prerequisite: root Linux (zone0) is reachable over SSH and sshpass is
# installed (sudo apt install sshpass).  If zone0 has no management IP yet,
# run on the root Linux UART2 console (CP2104, 1500000 8N1):
#   ip link set br0 up; ip addr replace 192.168.255.2/24 dev br0
set -u

case "${1:-}" in
  -h|--help)
    awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
    exit 0
    ;;
esac

command -v sshpass >/dev/null 2>&1 || {
  echo "ERROR: sshpass not found (install it: sudo apt install sshpass, or set ROOTLINUX_PASS and use ssh manually)." >&2
  exit 1
}

HOST="${1:-${ROOTLINUX_HOST:-firefly@192.168.255.2}}"
PASS="${ROOTLINUX_PASS:-firefly}"
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)

ssh_root() {
  sshpass -p "$PASS" ssh "${SSH_OPTS[@]}" "$HOST" "$@"
}

if ! ssh_root true; then
  echo "ERROR: cannot SSH to $HOST." >&2
  echo "On root Linux UART2 console run:" >&2
  echo "  ip link set br0 up; ip addr replace 192.168.255.2/24 dev br0" >&2
  echo "then retry (override user/host/password with ROOTLINUX_HOST / ROOTLINUX_PASS)." >&2
  exit 1
fi

# 1. Cancel any pending input on the zone2 console (Ctrl-C).
ssh_root "sudo sh -c \"printf '\\003' > /dev/pts/1\"" || exit 1
sleep 0.5

# 2. Inject the rebind command into the zone2 console.
#    The zone2 console shell is unprivileged (uid shell), so use `su 0`;
#    /system/xbin/su is available on this Android image.
CMD="su 0 sh -c 'echo fb000000.gpu > /sys/bus/platform/drivers/mali/bind'"
B64=$(printf '%s\r' "$CMD" | base64 -w0)
ssh_root "sudo sh -c 'echo $B64 | base64 -d > /dev/pts/1'" || exit 1

sleep 6

# 3. Verify from the zone2 console log and host genpd summary.
echo "=== zone2 log ==="
ssh_root "sudo sh -c \"tail -c 400000 /var/log/hvisor/zone2-console.log | tr -d '\\000' | grep -a -E 'Probed as mali0|probe of fb000000.gpu failed|Failed to soft-reset' | tail -8\""
echo "=== host GPU genpd ==="
ssh_root "sudo sh -c \"cat /sys/kernel/debug/pm_genpd/pm_genpd_summary | grep -E '^gpu |genpd:3:hvisor-pd'\""
echo
echo "If the log shows 'Probed as mali0' and host gpu is 'on' / 'active', the rebind succeeded."
echo "Android usually sets sys.boot_completed=1 about a minute later."
echo "To check from the host, inject:"
echo "  B64=\$(printf 'echo BC=\$(getprop sys.boot_completed)\\r' | base64 -w0)"
echo "  sshpass -p <pass> ssh ${SSH_OPTS[*]} $HOST \"sudo sh -c 'echo \$B64 | base64 -d > /dev/pts/1'\""
echo "  sshpass -p <pass> ssh ${SSH_OPTS[*]} $HOST \"sudo grep -a 'BC=' /var/log/hvisor/zone2-console.log | tail -1\""
