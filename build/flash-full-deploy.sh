#!/usr/bin/env bash
# flash-full-deploy.sh — flash RK3588 sysoul_x3300 haier-deploy images (direct)
#
# Writes the 11 partitions listed in deploy/parameter.txt by LBA and then
# writes the loader to eMMC.  This is the "direct" path: it includes the six
# large image disks (zone0/zone1 rootfs+data, zone2_android, zone2_data).
# For the small boot-chain-only update.img use flash-update-img.sh.
#
# Usage:
#   ./flash-full-deploy.sh [--dry-run] [--loader PATH]
#                          [--allow-unknown-loader] [--verify-checksums]
#                          [--skip-loader] [--write-parameter]
#
# Environment overrides:
#   HAIER         default ~/data/haier
#   DEPLOY_DIR    default $HAIER/deploy
#   UPGRADE_TOOL  default: upgrade_tool from PATH, else the Linux SDK's
#                 Linux_Upgrade_Tool v2.44
#   LOADER        default $DEPLOY_DIR/bootloader/MiniLoaderAll.bin
#
# Board modes (upgrade_tool LD):
#   Loader  - already in Loader mode: write partitions directly.
#   Maskrom - download the validated loader to RAM with DB first, then write.
# From a running root Linux, enter Loader mode with `reboot loader` on the
# UART2 console (CP2104, 1500000 8N1), wait a few seconds, then run this.
#
# Loader safety: the Dec 29 2026 loader (358,848 B, md5 db001f9a...) had no
# rkbin DDR init firmware ("ddr-v1.") and cold-booted into Maskrom.  A loader
# must be >= 400000 bytes and contain "ddr-v1."; the broken md5 is always
# rejected (see preflight.py).
#
# GPT note: the WL offsets below assume the eMMC already has the GPT from
# deploy/parameter.txt (written by update.img or a previous deploy).  On a
# fresh/mismatched GPT pass --write-parameter (runs `DI -p parameter.txt`),
# or flash update.img first.
set -u

die() { echo "ERROR: $*" >&2; exit 1; }

HAIER="${HAIER:-$HOME/data/haier}"
D="${DEPLOY_DIR:-$HAIER/deploy}"
BROKEN_LOADER_MD5="db001f9a4f71b0cfb32b501892940630"

DRY_RUN=0
ALLOW_UNKNOWN_LOADER=0
VERIFY_CHECKSUMS=0
SKIP_LOADER=0
WRITE_PARAMETER=0
LOADER_ARG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --loader)
      [ $# -ge 2 ] || die "--loader needs a path"
      LOADER_ARG="$2"; shift 2 ;;
    --allow-unknown-loader) ALLOW_UNKNOWN_LOADER=1; shift ;;
    --verify-checksums) VERIFY_CHECKSUMS=1; shift ;;
    --skip-loader) SKIP_LOADER=1; shift ;;
    --write-parameter) WRITE_PARAMETER=1; shift ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

find_upgrade_tool() {
  local t
  if [ -n "${UPGRADE_TOOL:-}" ]; then
    [ -x "$UPGRADE_TOOL" ] && { echo "$UPGRADE_TOOL"; return 0; }
    return 1
  fi
  if command -v upgrade_tool >/dev/null 2>&1; then
    command -v upgrade_tool
    return 0
  fi
  for t in \
    "$HAIER/linux61_sdk/tools/linux/Linux_Upgrade_Tool/Linux_Upgrade_Tool/upgrade_tool" \
    "$HAIER/linux61_sdk/rtos/bsp/rockchip/tools/upgrade/upgrade_tool" \
    "$HAIER/linux61_sdk/rkbin/tools/upgrade_tool"; do
    if [ -x "$t" ]; then echo "$t"; return 0; fi
  done
  return 1
}

TOOL="$(find_upgrade_tool)" || die "upgrade_tool not found (set UPGRADE_TOOL=/path/to/upgrade_tool)"
[ -x "$TOOL" ] || die "upgrade_tool not executable: $TOOL"

LOADER="${LOADER_ARG:-${LOADER:-}}"
if [ -z "$LOADER" ]; then
  LOADER="$D/bootloader/MiniLoaderAll.bin"
fi
[ -f "$LOADER" ] || die "loader not found: $LOADER"
LMD5="$(md5sum "$LOADER" | awk '{print $1}')"
LSIZE="$(stat -c %s "$LOADER")"
echo "loader: $LOADER ($LSIZE bytes, md5 $LMD5)"
if [ "$LMD5" = "$BROKEN_LOADER_MD5" ]; then
  die "refusing broken Dec 29 loader (358848 B, md5 $LMD5; cold boot -> Maskrom)"
fi
if [ "$ALLOW_UNKNOWN_LOADER" -ne 1 ]; then
  if [ "$LSIZE" -lt 400000 ] || ! grep -aq 'ddr-v1\.' "$LOADER"; then
    die "loader $LOADER looks incomplete ($LSIZE bytes, no rkbin DDR init firmware); refusing (use --allow-unknown-loader to bypass)"
  fi
fi

LBAS=(0x4000 0x6000 0x8000 0xa000 0x10a000 0x112000 0x1112000 0x2112000 0x3912000 0x5912000 0x6912000)
FILES=(bootloader/uboot.img bootloader/trust.img bootloader/misc.img boot/hvisor_boot.ext4 boot/amp.img direct/zone0_rootfs.img direct/zone0_data.img direct/zone1_rootfs.img direct/zone1_data.img direct/zone2_android.img direct/zone2_data.img)
LABELS=(uboot trust misc hvisor_boot amp zone0_rootfs zone0_data zone1_rootfs zone1_data zone2_android zone2_data)

for f in "${FILES[@]}"; do
  [ -f "$D/$f" ] || die "missing $D/$f"
done
if [ "$WRITE_PARAMETER" -eq 1 ]; then
  [ -f "$D/parameter.txt" ] || die "missing $D/parameter.txt (needed for --write-parameter)"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo "=== DRY RUN ==="
  echo "+ $TOOL LD"
  echo "  (if Mode=Maskrom: + $TOOL DB $LOADER)"
  if [ "$WRITE_PARAMETER" -eq 1 ]; then
    echo "+ $TOOL DI -p $D/parameter.txt   # GPT/parameter (fresh eMMC)"
  fi
  for i in "${!LBAS[@]}"; do
    echo "+ $TOOL WL ${LBAS[$i]} $D/${FILES[$i]}   # ${LABELS[$i]}"
  done
  if [ "$SKIP_LOADER" -eq 0 ]; then
    echo "+ $TOOL UL $LOADER"
  fi
  echo "+ $TOOL RD"
  exit 0
fi

if [ "$VERIFY_CHECKSUMS" -eq 1 ]; then
  echo "=== sha256sum -c checksums.all.sha256 ==="
  ( cd "$D" && sha256sum -c checksums.all.sha256 ) || die "checksum verification failed"
fi

LOG="$D/flash-full-deploy-$(date +%Y%m%dT%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1
echo "LOG=$LOG"
echo "loader=$LOADER ($LSIZE bytes, md5 $LMD5)"

echo "=== LD (list rockusb devices) ==="
LD_OUT="$("$TOOL" LD 2>&1)"
echo "$LD_OUT"
MODE="$(printf '%s\n' "$LD_OUT" | sed -n 's/.*Mode=\([^[:space:]]*\).*/\1/p' | head -1)"
echo "mode=$MODE"

case "$MODE" in
  Loader)
    echo "already in Loader mode; skipping DB"
    ;;
  Maskrom)
    echo "=== Maskrom: downloading loader to RAM (DB) ==="
    if ! "$TOOL" DB "$LOADER"; then
      echo "ERROR: DB failed." >&2
      echo "If the error mentions 'check ddr' or 'check usb': power off the board ~30s, power on again," >&2
      echo "and rerun this script." >&2
      echo "If it mentions 'Creating Comm Object failed': grant USB access (udev rule MODE=0666 for VID 2207), see manual §7.2." >&2
      exit 1
    fi
    echo "DB ok; re-checking mode"
    sleep 1
    "$TOOL" LD 2>&1 || true
    ;;
  *)
    die "board is not in Loader or Maskrom mode (LD output above). From root Linux run 'reboot loader' on UART2, or check the USB OTG cable."
    ;;
esac

if [ "$WRITE_PARAMETER" -eq 1 ]; then
  echo "=== DI -p parameter.txt (GPT/parameter) ==="
  if ! "$TOOL" DI -p "$D/parameter.txt"; then
    echo "ERROR: parameter/GPT write failed" >&2
    exit 1
  fi
fi

for i in "${!LBAS[@]}"; do
  echo "=== WL ${LABELS[$i]} @ ${LBAS[$i]}: ${FILES[$i]} ==="
  if ! "$TOOL" WL "${LBAS[$i]}" "$D/${FILES[$i]}"; then
    echo "ERROR: write failed for ${LABELS[$i]}" >&2
    exit 1
  fi
done

if [ "$SKIP_LOADER" -eq 0 ]; then
  echo "=== UL loader to eMMC ==="
  if ! "$TOOL" UL "$LOADER"; then
    echo "ERROR: UL failed." >&2
    echo "If it fails at 'Test Device' from the DB/USB-MSC state: power-cycle the board" >&2
    echo "to BootROM Maskrom (off ~30s, then on), then run:" >&2
    echo "  $TOOL UL $LOADER" >&2
    exit 1
  fi
fi

echo "=== RD (reset) ==="
"$TOOL" RD || echo "WARN: RD failed/timed out after loader reset (often normal)"
echo "FLASH FULL DEPLOY DONE; log=$LOG"
