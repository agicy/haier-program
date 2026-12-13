#!/usr/bin/env bash
# Make the Rockchip Debian rootfs safe to boot as an hvisor guest zone.
#
# The vendor /etc/init.d/rockchip.sh provisions the rootfs on the first boot:
# it apt-installs the GPU/NPU .debs into the writable overlay upper, then runs
# `shutdown -r now` so the new userspace is picked up by a second boot.  A
# root zone can reboot the board, but a non-root zone (zone1) has no supervisor
# to restart it; hvisor leaves the zone stopped and the console appears hung.
#
# Replace that one reboot with a comment.  The packages are installed before
# sysinit/multi-user continue, so the zone reaches graphical.target in the
# same boot.  Also drop a /.resized marker: resize-all.service otherwise runs
# resize2fs on the read-only lower filesystem while it is mounted through
# overlayfs.  Both images are already built at their final partition size.
set -euo pipefail

die() { echo "patch-rootfs-firstboot: $*" >&2; exit 1; }

[ "$#" -gt 0 ] || die "usage: $0 <rootfs.img>..."

tmp_script=$(mktemp)
tmp_marker=$(mktemp)
trap 'rm -f "$tmp_script" "$tmp_marker"' EXIT
printf 'hvisor zone rootfs; resize-all.service skipped\n' > "$tmp_marker"

for img in "$@"; do
    [ -f "$img" ] || die "missing image: $img"

    debugfs -R "dump /etc/init.d/rockchip.sh $tmp_script" "$img" \
        >/dev/null 2>&1 || die "cannot read /etc/init.d/rockchip.sh from $img"

    if grep -qE '^[[:space:]]*shutdown[[:space:]]+-r[[:space:]]+now' "$tmp_script"; then
        sed -i -E \
            's|^([[:space:]]*)shutdown[[:space:]]+-r[[:space:]]+now[[:space:]]*$|\1# hvisor zone: do not reset the guest during first-boot provisioning|' \
            "$tmp_script"
        debugfs -w -R "rm /etc/init.d/rockchip.sh" "$img" >/dev/null 2>&1 || true
        debugfs -w -R "write $tmp_script /etc/init.d/rockchip.sh" "$img" >/dev/null
        debugfs -w -R "sif /etc/init.d/rockchip.sh mode 0100755" "$img" >/dev/null
        debugfs -w -R "sif /etc/init.d/rockchip.sh uid 0" "$img" >/dev/null
        debugfs -w -R "sif /etc/init.d/rockchip.sh gid 0" "$img" >/dev/null
        echo "patched first-boot reboot in $img"
    else
        echo "first-boot reboot already absent in $img"
    fi

    debugfs -w -R "rm /.resized" "$img" >/dev/null 2>&1 || true
    debugfs -w -R "write $tmp_marker /.resized" "$img" >/dev/null
    debugfs -w -R "sif /.resized mode 0100644" "$img" >/dev/null
    debugfs -w -R "sif /.resized uid 0" "$img" >/dev/null
    debugfs -w -R "sif /.resized gid 0" "$img" >/dev/null

    # Fail closed if a future image layout moved the script or the edit did
    # not stick; preflight checks this again on the final artifacts.
    debugfs -R "cat /etc/init.d/rockchip.sh" "$img" 2>/dev/null \
        | grep -qE '^[[:space:]]*shutdown[[:space:]]+-r[[:space:]]+now' \
        && die "active shutdown -r now still present in $img"
    debugfs -R "stat /.resized" "$img" 2>/dev/null | grep -q 'Type:' \
        || die "/.resized marker missing from $img"
done
