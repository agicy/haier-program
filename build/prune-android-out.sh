#!/usr/bin/env bash
# Prune ~/data/haier/android-out to the minimal set required by package.sh,
# update-android-zone2.sh and preflight.py.
#
# Kept under ANDROID_OUT:
#   out/target/product/sysoul_x3300/{boot.img,init_boot.img,vendor_boot.img,
#                                    super.img,parameter.txt,kernel,vendor/}
#   rockdev/Image-sysoul_x3300/{dtbo,vbmeta,baseparameter,resource}.img
#   out/host/linux-x86/bin/{mkbootimg,lpdump,simg2img}
#   out/host/linux-x86/lib64/*.so required by lpdump and simg2img
# Everything else (out/soong, symbols, obj, overlay, the rest of the host
# toolchain, rockdev duplicates, ...) is removed; on a full build that is
# ~121 GiB out of ~124 GiB.
#
# The vendor/ staging tree is kept small (~288 MiB) and provides the init rc,
# permission and fstab files that preflight.py and update-android-zone2.sh
# read directly.
#
# NOTE: this discards all incremental Android build state.  package.sh stays
# runnable, but a later Android rebuild will be a full build instead of a
# short incremental one.
#
# Usage:
#   program/build/prune-android-out.sh            # dry-run (default, no deletes)
#   program/build/prune-android-out.sh --apply    # actually delete
#   ANDROID_OUT=/path/to/android-out program/build/prune-android-out.sh
set -euo pipefail

MODE=dry
case "${1:-}" in
    ""|--dry-run|-n) ;;
    --apply|-y) MODE=apply ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "usage: $0 [--dry-run|--apply]" >&2; exit 2 ;;
esac
[ $# -le 1 ] || { echo "usage: $0 [--dry-run|--apply]" >&2; exit 2; }

die() { echo "prune-android-out: $*" >&2; exit 1; }

ANDROID_OUT="${ANDROID_OUT:-$HOME/data/haier/android-out}"
[ -d "$ANDROID_OUT" ] || die "missing android-out: $ANDROID_OUT"
A="$(cd "$ANDROID_OUT" && pwd -P)"
[ "$A" != "/" ] || die "refusing to prune $A"

AIMG="out/target/product/sysoul_x3300"
ROCKDEV="rockdev/Image-sysoul_x3300"
BIN="out/host/linux-x86/bin"
LIB64="out/host/linux-x86/lib64"

KEEP_FILES=(
    "$AIMG/boot.img"
    "$AIMG/init_boot.img"
    "$AIMG/vendor_boot.img"
    "$AIMG/super.img"
    "$AIMG/parameter.txt"
    "$AIMG/kernel"
    "$ROCKDEV/dtbo.img"
    "$ROCKDEV/vbmeta.img"
    "$ROCKDEV/baseparameter.img"
    "$ROCKDEV/resource.img"
    "$BIN/mkbootimg"
    "$BIN/lpdump"
    "$BIN/simg2img"
    # Runtime shared libraries of lpdump and simg2img (RUNPATH is
    # $ORIGIN/../lib64).  mkbootimg only needs system libs.
    "$LIB64/libbase.so"
    "$LIB64/libc++.so"
    "$LIB64/libcrypto-host.so"
    "$LIB64/libcrypto_utils.so"
    "$LIB64/libext4_utils.so"
    "$LIB64/liblog.so"
    "$LIB64/liblp.so"
    "$LIB64/liblpdump.so"
    "$LIB64/libprotobuf-cpp-full.so"
    "$LIB64/libsparse-host.so"
    "$LIB64/libz-host.so"
)
# Kept as a whole tree; preflight.py and update-android-zone2.sh read the
# Android vendor init rc, permission and fstab files from it.
KEEP_TREES=("$AIMG/vendor")

# --- sanity: every kept path must already exist -----------------------------
for p in "${KEEP_FILES[@]}"; do
    [ -f "$A/$p" ] && [ ! -L "$A/$p" ] || die "required file missing: $A/$p"
done
for p in "${KEEP_TREES[@]}"; do
    [ -d "$A/$p" ] || die "required directory missing: $A/$p"
done
for p in "$AIMG/vendor/etc/fstab.rk30board" \
         "$AIMG/vendor/etc/init/hw/init.sysoul.rc" \
         "$AIMG/vendor/bin/sysoul-wakelock.sh" \
         "$AIMG/vendor/etc/permissions/android.hardware.wifi.direct.xml"; do
    [ -f "$A/$p" ] || die "required Android vendor file missing: $A/$p"
done
grep -Eq '^[[:space:]]*import[[:space:]]+/vendor/etc/init/hw/init\.sysoul\.rc[[:space:]]*$' \
    "$A/$AIMG/vendor/etc/init/hw/init.rk30board.rc" || \
    die "vendor init.rk30board.rc does not import init.sysoul.rc (Android build predates the program update?)"

# --- sanity: kept host tools must resolve their shared libraries ------------
if command -v ldd >/dev/null 2>&1; then
    for t in lpdump mkbootimg simg2img; do
        missing="$(ldd "$A/$BIN/$t" 2>/dev/null | awk '/not found/ { print $1 }' | tr '\n' ' ')"
        [ -z "$missing" ] || die "$t has unresolved shared libraries: $missing"
    done
fi

# --- sanity: no mounted filesystem under android-out (overlay/merged, ...) --
if awk -v a="$A" '$2 == a || index($2, a "/") == 1 { found=1 } END { exit !found }' /proc/mounts; then
    die "a filesystem is mounted under $A; unmount it first (run-android.sh cleanup)"
fi

# --- keep map ----------------------------------------------------------------
declare -A keep_file=() keep_dir=() keep_tree=()
add_ancestors() {
    local d
    d="$(dirname "$1")"
    while [ "$d" != "." ]; do
        keep_dir["$d"]=1
        d="$(dirname "$d")"
    done
}
for p in "${KEEP_FILES[@]}"; do
    keep_file["$p"]=1
    add_ancestors "$p"
done
for p in "${KEEP_TREES[@]}"; do
    keep_tree["$p"]=1
    add_ancestors "$p"
done

du_bytes() { du -s -B1 -- "$1" 2>/dev/null | awk '{print $1}'; }
human() {
    awk -v b="$1" 'BEGIN {
        if (b >= 1073741824) printf "%.1f GiB", b / 1073741824;
        else if (b >= 1048576) printf "%.1f MiB", b / 1048576;
        else if (b >= 1024) printf "%.1f KiB", b / 1024;
        else printf "%d B", b;
    }'
}

declare -a DELETE=() KEPT_SHOWN=()
collect() {
    local rel="$1" dir="$A${1:+/$1}" entry name child
    while IFS= read -r -d '' entry; do
        name="${entry##*/}"
        child="${rel:+$rel/}$name"
        if [ -n "${keep_file[$child]:-}" ]; then
            [ -f "$entry" ] && [ ! -L "$entry" ] || die "kept path is not a regular file: $entry"
            KEPT_SHOWN+=("$child")
        elif [ -n "${keep_tree[$child]:-}" ]; then
            [ -d "$entry" ] || die "kept tree is not a directory: $entry"
            KEPT_SHOWN+=("$child/")
        elif [ -n "${keep_dir[$child]:-}" ]; then
            [ -d "$entry" ] || die "expected directory: $entry"
            collect "$child"
        else
            DELETE+=("$entry")
        fi
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
}
collect ""

echo "prune-android-out: $([ "$MODE" = apply ] && echo 'APPLY (deleting)' || echo 'DRY-RUN (nothing deleted; pass --apply to delete)')"
echo "android-out: $A"
echo
echo "KEEP (${#KEPT_SHOWN[@]} entries):"
keep_total=0
for p in "${KEPT_SHOWN[@]}"; do
    sz="$(du_bytes "$A/${p%/}")"
    keep_total=$((keep_total + sz))
    printf '  %9s  %s\n' "$(human "$sz")" "$p"
done
echo "  kept total: $(human "$keep_total")"
echo
echo "DELETE (${#DELETE[@]} top-level entries):"
delete_total=0
for e in "${DELETE[@]}"; do
    sz="$(du_bytes "$e")"
    delete_total=$((delete_total + sz))
    printf '  %9s  %s\n' "$(human "$sz")" "${e#"$A"/}"
done
echo "  delete total: $(human "$delete_total")"
echo

if [ "$MODE" != apply ]; then
    echo "dry-run only: nothing was deleted."
    exit 0
fi

free_before="$(df -B1 --output=avail "$A" | tail -1)"
for e in "${DELETE[@]}"; do
    rm -rf -- "$e"
done
free_after="$(df -B1 --output=avail "$A" | tail -1)"

for p in "${KEEP_FILES[@]}" "${KEEP_TREES[@]}"; do
    [ -e "$A/$p" ] || die "kept path disappeared during prune: $A/$p"
done

echo "deleted ${#DELETE[@]} entries; free space: $(human "$free_before") -> $(human "$free_after")"
