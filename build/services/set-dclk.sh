#!/bin/sh
# Retry until the root dclk_vop3 reaches 62,526,316 Hz.  hvisor.ko's
# SCMI clock provider may still be initializing when this unit starts.
mount -t debugfs none /sys/kernel/debug 2>/dev/null
for i in $(seq 1 120); do
    rate=$(cat /sys/kernel/debug/clk/dclk_vop3/clk_rate 2>/dev/null)
    [ "$rate" = "62526316" ] && exit 0
    /opt/hvisor/clkset 17 62526316 >/dev/null 2>&1
    sleep 1
done
exit 1
