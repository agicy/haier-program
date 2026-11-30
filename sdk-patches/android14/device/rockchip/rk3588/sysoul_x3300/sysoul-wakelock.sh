#!/system/bin/sh
# Keep the zone2 display awake and apply the demo display settings.  The
# SettingsProvider defaults already set timeout/rotation, but the shared
# rk3588 overlay pins brightness to 120, so enforce 255 here as well.
echo dbgkeep > /sys/power/wake_lock
settings put system screen_brightness_mode 0 2>/dev/null || true
settings put system screen_brightness 255 2>/dev/null || true
settings put system screen_off_timeout 2147483647 2>/dev/null || true
settings put system accelerometer_rotation 0 2>/dev/null || true
settings put system user_rotation 3 2>/dev/null || true
