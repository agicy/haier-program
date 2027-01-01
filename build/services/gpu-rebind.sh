#!/bin/sh
# gpu-rebind.sh — rebind the zone2 Mali GPU after the early probe failure
#
# On the current zone2 kernel the first GPU probe fails at cold boot
# (soft-reset timeout / Late backend initialization error = -22), leaving
# SurfaceFlinger in a crash loop. Binding the platform device again later
# powers the GPU power domain back on and the probe succeeds
# ("mali fb000000.gpu: Probed as mali0"); Android then completes boot.
#
# This script runs in zone0 (from hvisor-gpu-rebind.service). It waits for
# the zone2 console log to show the probe failure, then injects
#   su 0 sh -c 'echo fb000000.gpu > /sys/bus/platform/drivers/mali/bind'
# into the zone2 console pty (base64 short line, CR terminated) until
# "Probed as mali0" appears in the log. If the GPU probes successfully on
# its own, it exits immediately without injecting anything.
set -eu

LOG=/var/log/hvisor/zone2-console.log
PTY_FILE=/run/hvisor-zone2.pty
MARK_OK='Probed as mali0'
MARK_FAIL='probe of fb000000.gpu failed'
WAIT_FAIL_SECS="${WAIT_FAIL_SECS:-120}"
REBIND_TRIES="${REBIND_TRIES:-30}"

CMD="su 0 sh -c 'echo fb000000.gpu > /sys/bus/platform/drivers/mali/bind'"
B64="$(printf '%s\r' "$CMD" | base64 -w0)"

log() { echo "hvisor-gpu-rebind: $*"; }

have_ok() { [ -f "$LOG" ] && grep -aq "$MARK_OK" "$LOG"; }
have_fail() { [ -f "$LOG" ] && grep -aq "$MARK_FAIL" "$LOG"; }

# 1. Wait for zone2's GPU probe result in the console log.
i=0
while [ "$i" -lt "$WAIT_FAIL_SECS" ]; do
    if have_ok; then
        log "zone2 GPU already probed (mali0); no rebind needed"
        exit 0
    fi
    if have_fail; then
        break
    fi
    sleep 1
    i=$((i + 1))
done
if [ "$i" -ge "$WAIT_FAIL_SECS" ]; then
    if have_ok; then
        log "zone2 GPU already probed (mali0); no rebind needed"
        exit 0
    fi
    log "zone2 GPU probe result not seen in $LOG after ${WAIT_FAIL_SECS}s" >&2
    exit 1
fi

# 2. Resolve the zone2 console pty (written by wait-virtio-ready.sh).
PTY=""
if [ -f "$PTY_FILE" ]; then
    PTY="$(cat "$PTY_FILE" 2>/dev/null || true)"
fi
if [ -z "$PTY" ] || [ ! -c "$PTY" ]; then
    PTY=/dev/pts/1
fi
log "zone2 GPU probe failed early; injecting rebind via $PTY"

# 3. Inject the rebind command until the driver reports mali0.
attempt=0
while [ "$attempt" -lt "$REBIND_TRIES" ]; do
    attempt=$((attempt + 1))
    # Cancel any pending console input, then write the base64 command.
    printf '\003' > "$PTY" 2>/dev/null || true
    sleep 0.3
    printf '%s' "$B64" | base64 -d > "$PTY" 2>/dev/null || true
    sleep 3
    if have_ok; then
        log "zone2 GPU rebind succeeded (attempt $attempt)"
        exit 0
    fi
done

if have_ok; then
    log "zone2 GPU rebind succeeded (attempt $attempt)"
    exit 0
fi
log "zone2 GPU rebind did not take effect after $attempt attempts" >&2
exit 1
