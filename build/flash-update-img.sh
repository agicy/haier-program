#!/usr/bin/env bash
# flash-update-img.sh — flash deploy/update.img to the RK3588 sysoul_x3300 eMMC
#
# update.img is the minimal Rockchip RKFW package built by make-deploy.sh:
#   MiniLoaderAll.bin + parameter.txt (GPT) + trust.img + uboot.img +
#   misc.img + hvisor_boot.ext4 + amp.img
# It does NOT touch the six large direct images (zone0/zone1 rootfs+data,
# zone2_android, zone2_data); flash those with flash-full-deploy.sh.
#
# Usage:
#   ./flash-update-img.sh [--dry-run] [--image PATH] [--loader PATH]
#                         [--allow-unknown-loader] [--no-md5] [--no-reset]
#
# Environment overrides:
#   HAIER         default ~/data/haier
#   DEPLOY_DIR    default $HAIER/deploy
#   UPGRADE_TOOL  default: upgrade_tool from PATH, else the Linux SDK's
#                 Linux_Upgrade_Tool v2.44
#   LOADER        loader downloaded to RAM with DB when the board is in
#                 Maskrom (default $DEPLOY_DIR/bootloader/MiniLoaderAll.bin)
#
# Board modes (upgrade_tool LD):
#   Loader  - already in Loader mode: run UF directly.
#   Maskrom - download the validated loader to RAM with DB, then UF.
# From a running root Linux, enter Loader mode with `reboot loader` on the
# UART2 console (CP2104, 1500000 8N1), wait a few seconds, then run this.
#
# Loader safety: the Dec 29 2026 loader (358,848 B, md5 db001f9a...) had no
# rkbin DDR init firmware ("ddr-v1.") and cold-booted into Maskrom.  A loader
# must be >= 400000 bytes and contain "ddr-v1."; the broken md5 is always
# rejected.  preflight.py checks the same on deploy/final images.
set -u

die() { echo "ERROR: $*" >&2; exit 1; }

HAIER="${HAIER:-$HOME/data/haier}"
D="${DEPLOY_DIR:-$HAIER/deploy}"
BROKEN_LOADER_MD5="db001f9a4f71b0cfb32b501892940630"

DRY_RUN=0
ALLOW_UNKNOWN_LOADER=0
NO_MD5=0
NO_RESET=0
IMAGE_ARG=""
LOADER_ARG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --image)
      [ $# -ge 2 ] || die "--image needs a path"
      IMAGE_ARG="$2"; shift 2 ;;
    --loader)
      [ $# -ge 2 ] || die "--loader needs a path"
      LOADER_ARG="$2"; shift 2 ;;
    --allow-unknown-loader) ALLOW_UNKNOWN_LOADER=1; shift ;;
    --no-md5) NO_MD5=1; shift ;;
    --no-reset) NO_RESET=1; shift ;;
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

IMG="${IMAGE_ARG:-$D/update.img}"
[ -f "$IMG" ] || die "update.img not found: $IMG"
IMG_DIR="$(cd "$(dirname "$IMG")" && pwd)"
IMG_BASE="$(basename "$IMG")"

# --- sanity: update.img md5 -------------------------------------------------
if [ "$NO_MD5" -eq 0 ] && [ -f "$IMG_DIR/$IMG_BASE.md5" ]; then
  want="$(awk '{print $1}' "$IMG_DIR/$IMG_BASE.md5")"
  got="$(md5sum "$IMG" | awk '{print $1}')"
  [ "$want" = "$got" ] || die "md5 mismatch for $IMG (expected $want, got $got)"
  echo "update.img md5 ok: $got"
fi

# --- sanity: loader (needed for DB when in Maskrom) --------------------------
LOADER="${LOADER_ARG:-${LOADER:-$D/bootloader/MiniLoaderAll.bin}}"
if [ -f "$LOADER" ]; then
  LMD5="$(md5sum "$LOADER" | awk '{print $1}')"
  LSIZE="$(stat -c %s "$LOADER")"
  if [ "$LMD5" = "$BROKEN_LOADER_MD5" ]; then
    die "refusing broken Dec 29 loader $LOADER (358848 B, md5 $LMD5; cold boot -> Maskrom)"
  fi
  if [ "$ALLOW_UNKNOWN_LOADER" -ne 1 ]; then
    if [ "$LSIZE" -lt 400000 ] || ! grep -aq 'ddr-v1\.' "$LOADER"; then
      die "loader $LOADER looks incomplete ($LSIZE bytes, no rkbin DDR init firmware); refusing (use --allow-unknown-loader to bypass)"
    fi
  fi
  echo "loader: $LOADER ($LSIZE bytes, md5 $LMD5)"
else
  echo "WARN: loader not found: $LOADER (only required when the board is in Maskrom)" >&2
  LOADER=""
fi

# --- sanity: RKFW entries present in update.img ------------------------------
if [ "$DRY_RUN" -eq 0 ]; then
  LOG="$IMG_DIR/flash-update-img-$(date +%Y%m%dT%H%M%S).log"
  exec > >(tee -a "$LOG") 2>&1
  echo "LOG=$LOG"
fi

echo "=== SFI (firmware info) ==="
SFI="$("$TOOL" SFI "$IMG" 2>&1)" || { echo "$SFI"; die "SFI failed for $IMG"; }
echo "$SFI"
for entry in package-file MiniLoaderAll.bin parameter.txt trust.img uboot.img misc.img hvisor_boot.ext4 amp.img; do
  printf '%s\n' "$SFI" | grep -q "file=$entry;" || die "$IMG has no '$entry' entry"
done

if [ "$DRY_RUN" -eq 1 ]; then
  echo "=== DRY RUN ==="
  echo "+ $TOOL LD"
  echo "  (if Mode=Maskrom: + $TOOL DB $LOADER)"
  echo "+ $TOOL UF $IMG"
  if [ "$NO_RESET" -eq 0 ]; then echo "+ $TOOL RD"; fi
  exit 0
fi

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
    [ -n "$LOADER" ] || die "board is in Maskrom but no loader found (set LOADER=/path or --loader PATH)"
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

echo "=== UF $IMG ==="
if [ "$NO_RESET" -eq 0 ]; then
  UF_OK=0; "$TOOL" UF "$IMG" && UF_OK=1
else
  UF_OK=0; "$TOOL" UF "$IMG" -noreset && UF_OK=1
fi
if [ "$UF_OK" -ne 1 ]; then
  echo "ERROR: UF failed." >&2
  echo "If the error mentions 'check ddr' or 'check usb': power off the board ~30s, power on again, rerun." >&2
  exit 1
fi

if [ "$NO_RESET" -eq 0 ]; then
  echo "=== RD (reset) ==="
  "$TOOL" RD || echo "WARN: RD failed/timed out after upgrade (often normal: UF resets the board itself)"
fi
echo "FLASH UPDATE.IMG DONE"
