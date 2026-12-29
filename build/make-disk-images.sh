#!/usr/bin/env bash
# Create the blank/data partition disks and the nested zone2 Android GPT from
# scratch, so a fresh out/ can be packaged without a seed image from an old
# build.  Runs inside hvisor-builder:22.04 as part of package-in-container.sh.
set -euo pipefail

HAIER="${HAIER:-/haier}"
OUT="${OUT:-$HAIER/out}"

mkdir -p "$OUT/rootfs" "$OUT/android" "$OUT/final/direct"

make_ext4_data() {
    local img="$1" size="$2" label="$3"
    if [ ! -f "$img" ]; then
        truncate -s "$size" "$img"
        mkfs.ext4 -q -F -L "$label" -m 0 "$img"
        echo "created $img (${size}, ext4 label ${label})"
    fi
    ln -f "$img" "$OUT/final/direct/$(basename "$img")"
}

make_ext4_data "$OUT/rootfs/zone0_data.img" 8G zone0_data
make_ext4_data "$OUT/rootfs/zone1_data.img" 16G zone1_data

# zone2 data disk: 8 GiB GPT with one empty "userdata" partition.  Android
# formats /data on first boot, so do not pre-format the partition here.
Z2_DATA="$OUT/android/zone2_data.img"
if [ ! -f "$Z2_DATA" ]; then
    truncate -s 8G "$Z2_DATA"
    sgdisk --clear --set-alignment=2 \
        --new=1:34:16777182 \
        --typecode=1:0700 \
        --change-name=1:userdata \
        "$Z2_DATA" >/dev/null
    echo "created $Z2_DATA (8G GPT, partition 1 userdata)"
fi
ln -f "$Z2_DATA" "$OUT/final/direct/zone2_data.img"

# zone2 system disk: 8 GiB nested GPT.  Partition offsets are the ones
# update-android-zone2.sh writes to (all in MiB): misc@16, dtbo@21,
# vbmeta@26, boot@28, recovery@93, backup@190, cache@575, metadata@960,
# frp@977, baseparamer@979, super@981, init_boot@4100, vendor_boot@4105.
# There is deliberately no userdata partition; it lives on zone2_data.img.
Z2="$OUT/android/zone2_android.img"
if [ ! -f "$Z2" ]; then
    truncate -s 8G "$Z2"
    sgdisk --clear \
        --new=1:32768:40960     --typecode=1:0700  --change-name=1:misc \
        --new=2:43008:51200     --typecode=2:0700  --change-name=2:dtbo \
        --new=3:53248:55296     --typecode=3:0700  --change-name=3:vbmeta \
        --new=4:57344:188416    --typecode=4:0700  --change-name=4:boot \
        --new=5:190464:387072   --typecode=5:0700  --change-name=5:recovery \
        --new=6:389120:1175552  --typecode=6:0700  --change-name=6:backup \
        --new=7:1177600:1964032 --typecode=7:0700  --change-name=7:cache \
        --new=8:1966080:1998848 --typecode=8:0700  --change-name=8:metadata \
        --new=9:2000896:2002944 --typecode=9:0700  --change-name=9:frp \
        --new=10:2004992:2007040 --typecode=10:0700 --change-name=10:baseparamer \
        --new=11:2009088:8382464 --typecode=11:0700 --change-name=11:super \
        --new=12:8396800:8404992 --typecode=12:0700 --change-name=12:init_boot \
        --new=13:8407040:8472576 --typecode=13:0700 --change-name=13:vendor_boot \
        "$Z2" >/dev/null
    echo "created $Z2 (8G nested GPT)"
fi
ln -f "$Z2" "$OUT/final/direct/zone2_android.img"
