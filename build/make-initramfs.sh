#!/usr/bin/env bash
# Build the zone0 and zone1 initramfs images from the tracked sources in
# program/initramfs/. Both are external to the kernel Image:
#   zone0: loaded by boot.scr at 0x24000000, window in zone0.dtb
#   zone1: loaded by hvisor-tool at 0x34000000, window in the zone1 DTB
# The kernel Image must be built with CONFIG_INITRAMFS_SOURCE="".
set -euo pipefail

HAIER="${HAIER:-$HOME/data/haier}"
OUT="${OUT:-$HAIER/out}"
SRC="${SRC:-$HAIER/program/initramfs}"

[ -d "$SRC/bin" ] && [ -x "$SRC/bin/busybox" ] || {
    echo "missing initramfs busybox: $SRC/bin/busybox" >&2
    exit 1
}
[ -x "$SRC/lib/ld-linux-aarch64.so.1" ] || {
    echo "missing aarch64 dynamic loader in $SRC/lib" >&2
    exit 1
}
mkdir -p "$OUT/boot"

for zone in zone0 zone1; do
    [ -f "$SRC/$zone/init" ] || { echo "missing $SRC/$zone/init" >&2; exit 1; }

    stage="$OUT/.initramfs-$zone"
    rm -rf "$stage"
    mkdir -p "$stage"/{bin,lib,usr,dev,proc,sys,newroot}

    cp -a "$SRC/bin/." "$stage/bin/"
    cp -a "$SRC/lib/." "$stage/lib/"
    cp -a "$SRC/usr/." "$stage/usr/"
    install -m 0755 "$SRC/$zone/init" "$stage/init"

    # The initramfs uses a dynamically linked aarch64 busybox, so the loader,
    # libc, libm and libresolv come from program/initramfs/lib. The kernel
    # decompresses this gzip-compressed newc cpio from the DTB initrd window.
    (cd "$stage" && find . -print0 |
        cpio --null -o -H newc --owner root:root 2>/dev/null |
        gzip -9) > "$OUT/boot/$zone-initramfs.cpio.gz"

    rm -rf "$stage"
    echo "built $OUT/boot/$zone-initramfs.cpio.gz ($(stat -c '%s' "$OUT/boot/$zone-initramfs.cpio.gz") bytes)"
done
