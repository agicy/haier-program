#!/usr/bin/env python3
"""Static preflight checks for the sysoul_x3300 hvisor image set.

Run on the build host, before touching the board:
    python3 program/build/preflight.py

It intentionally checks the material in out/ only; it does not boot hardware.
"""
from __future__ import annotations

import json
import os
import re
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(os.environ.get("HAIER", Path.home() / "data/haier"))
OUT = Path(os.environ.get("OUT", ROOT / "out"))
FINAL = OUT / "final"
BOOT = OUT / "boot"
HB = OUT / "hvisor_boot-tree"
CONFIGS = OUT / "hvisor-tool" / "rootfs-configs"
DTC = os.environ.get("DTC", "dtc")
DEBUGFS = os.environ.get("DEBUGFS", "debugfs")
SGDISK = os.environ.get("SGDISK", "sgdisk")
RKIMAGE = os.environ.get("RKIMAGE", "")
if not RKIMAGE:
    for _base in (os.environ.get("HAIER"), os.environ.get("ANDROID_SDK")):
        if not _base:
            continue
        _candidate = Path(_base) / (
            "android14_sdk/RKTools/linux/Linux_Pack_Firmware/rockdev/rkImageMaker"
            if _base == os.environ.get("HAIER")
            else "RKTools/linux/Linux_Pack_Firmware/rockdev/rkImageMaker"
        )
        if _candidate.is_file():
            RKIMAGE = str(_candidate)
            break

failures: list[str] = []
warnings: list[str] = []
passed: list[str] = []


def ok(msg: str) -> None:
    passed.append(msg)


def fail(msg: str) -> None:
    failures.append(msg)


def warn(msg: str) -> None:
    warnings.append(msg)


def run(*args: str, check: bool = False) -> subprocess.CompletedProcess:
    return subprocess.run(args, text=True, capture_output=True, check=check)


def require(path: Path, what: str) -> bool:
    if path.is_file():
        ok(f"{what}: {path.relative_to(ROOT)}")
        return True
    fail(f"missing {what}: {path}")
    return False


def decompile(dtb: Path) -> str:
    p = run(DTC, "-I", "dtb", "-O", "dts", str(dtb))
    if p.returncode:
        fail(f"dtc failed for {dtb.name}: {p.stderr.strip()}")
        return ""
    return p.stdout


def debugfs_cat(img: Path, path: str) -> str:
    p = run(DEBUGFS, "-R", f"cat {path}", str(img))
    return p.stdout if p.returncode == 0 else ""


def debugfs_exists(img: Path, path: str) -> bool:
    p = run(DEBUGFS, "-R", f"stat {path}", str(img))
    output = p.stdout + p.stderr
    return p.returncode == 0 and "File not found" not in output


def get_fs_uuid(img: Path) -> str:
    p = run("dumpe2fs", "-h", str(img))
    m = re.search(r"Filesystem UUID:\s*([0-9a-f-]+)", p.stdout)
    return m.group(1) if m else ""


def check_miniloader() -> None:
    loader = FINAL / "Image" / "MiniLoaderAll.bin"
    if not require(loader, "MiniLoaderAll.bin"):
        return
    data = loader.read_bytes()
    if len(data) < 400000 or b"ddr-v1." not in data:
        fail("MiniLoaderAll.bin has no rkbin DDR init firmware (bad --tpl pack?)")
    else:
        ok(f"MiniLoaderAll.bin contains DDR init firmware ({len(data)} bytes)")


def check_update() -> None:
    img = FINAL / "update.img"
    if not require(img, "update.img"):
        return
    unpack = FINAL / "preflight-unpack"
    unpack.mkdir(exist_ok=True)
    p = run(RKIMAGE, "-unpack", str(img), str(unpack))
    if p.returncode == 0 or "Unpacking image success" in p.stdout:
        ok("update.img unpacks with rkImageMaker")
    else:
        warn("update.img unpack not verified (rkImageMaker path/tool)")
    if img.stat().st_size >= 4 * 1024**3:
        fail("update.img exceeds 4GiB; Rockchip update format is unsafe")
    else:
        ok(f"update.img size {img.stat().st_size/1024**2:.1f} MiB (< 4GiB)")


def check_boot_script() -> None:
    cmd = BOOT / "boot.cmd"
    if not require(cmd, "boot.cmd"):
        return
    s = cmd.read_text()
    expected = {
        "hvisor": "0x500000",
        "board_dtb": "0x400000",
        "zone0_dtb": "0x21000000",
        "Image": "0x21400000",
        "zone0_initramfs": "0x24000000",
    }
    for name, addr in expected.items():
        if addr in s:
            ok(f"boot.cmd {name} {addr}")
        else:
            fail(f"boot.cmd missing {name} {addr}")
    if "mmc 0:5" in s:
        ok("boot.cmd hvisor_boot is GPT partition 5")
    else:
        fail("boot.cmd does not load hvisor_boot from mmc 0:5")
    if "zone0-initramfs.cpio.gz" in s:
        ok("boot.cmd loads external zone0 initramfs")
    else:
        fail("boot.cmd does not load zone0-initramfs.cpio.gz")


def check_rootfs_uuid() -> None:
    img = OUT / "rootfs" / "zone0_rootfs.img"
    if not require(img, "zone0 rootfs"):
        return
    fs_uuid = get_fs_uuid(img)
    if not fs_uuid:
        fail("cannot read zone0 rootfs UUID")
        return
    dts = decompile(BOOT / "zone0.dtb")
    m = re.search(r'bootargs\s*=\s*"([^"]+)"', dts)
    if not m:
        fail("zone0 DTB has no bootargs")
        return
    args = m.group(1)
    if "root=PARTLABEL=zone0_rootfs" in args:
        ok("zone0 root=PARTLABEL=zone0_rootfs")
    elif f"root=UUID={fs_uuid}" in args:
        ok(f"zone0 root=UUID matches rootfs {fs_uuid}")
    else:
        fail(f"zone0 bootargs has neither PARTLABEL nor UUID root: {args[:180]}")


def check_zone2_initrd() -> None:
    ramdisk = HB / "zone2-android14-ramdisk"
    vendor = OUT / "android" / "vendor_boot-unpacked" / "vendor_ramdisk00"
    dtb = BOOT / "zone2-android.dtb"
    if not ramdisk.is_file() or not dtb.is_file():
        fail("zone2 ramdisk or DTB missing")
        return
    dts = decompile(dtb)
    start = re.search(r"linux,initrd-start\s*=\s*<([^>]+)>", dts)
    end = re.search(r"linux,initrd-end\s*=\s*<([^>]+)>", dts)
    if not start or not end:
        fail("zone2 DTB chosen has no initrd start/end")
        return
    def num(x: str) -> int:
        return int(x.strip().split()[-1], 16)
    size = num(end.group(1)) - num(start.group(1))
    actual = ramdisk.stat().st_size
    if vendor.is_file():
        v = vendor.stat().st_size
        aligned = (v + 511) // 512 * 512
        expected = aligned + actual
        if size == expected:
            ok(f"zone2 initrd window matches vendor({aligned:#x}) + init({actual})")
        else:
            fail(f"zone2 initrd window {size:#x} != vendor+init {expected:#x}")
    else:
        fail("zone2 vendor ramdisk is missing")


def check_zone2_boot_ramdisk() -> None:
    """GKI zone2 uses init_boot's generic ramdisk plus vendor_boot's vendor
    ramdisk, which carries the first_stage_ramdisk overlay."""
    def cpio_files(path: Path) -> set[str]:
        data = path.read_bytes()
        # Android boot ramdisks use the legacy LZ4 frame magic on some
        # builds, newer ones use the standard little-endian magic.
        if data[:4] in (b"\x04\x22\x4d\x18", b"\x02\x21\x4c\x18"):
            dec = subprocess.run(["lz4", "-dc"], input=data, capture_output=True)
        elif data[:2] == b"\x1f\x8b":
            dec = subprocess.run(["gzip", "-dc"], input=data, capture_output=True)
        else:
            dec = subprocess.CompletedProcess([], 0, data, b"")
        if dec.returncode != 0:
            return set()
        lst = subprocess.run(["cpio", "-it"], input=dec.stdout, capture_output=True)
        return set(lst.stdout.decode(errors="replace").splitlines())

    init_rd = OUT / "android" / "init_boot-unpacked" / "ramdisk"
    vend_rd = OUT / "android" / "vendor_boot-unpacked" / "vendor_ramdisk00"
    if not init_rd.is_file() or not vend_rd.is_file():
        fail("zone2 GKI init/vendor ramdisk missing")
        return
    init_files = cpio_files(init_rd)
    if "init" in init_files:
        ok("zone2 init_boot ramdisk has init")
    else:
        fail("zone2 init_boot ramdisk lacks init")
    vend_files = cpio_files(vend_rd)
    fstab = "first_stage_ramdisk/fstab.rk30board"
    if fstab in vend_files:
        ok(f"zone2 vendor ramdisk has {fstab}")
    else:
        fail(f"zone2 vendor ramdisk lacks {fstab}")
    vend_data = vend_rd.read_bytes()
    dec = subprocess.run(["lz4", "-dc"], input=vend_data, capture_output=True)
    ml = subprocess.run(["cpio", "-i", "--to-stdout", "lib/modules/modules.load"],
                        input=dec.stdout, capture_output=True)
    mods = [x.strip() for x in ml.stdout.decode(errors="replace").splitlines() if x.strip()]
    if not mods:
        fail("zone2 vendor ramdisk has no lib/modules/modules.load")
    else:
        missing = [m for m in mods if f"lib/modules/{m}" not in vend_files]
        if missing:
            fail(f"zone2 vendor ramdisk modules.load names missing files: {missing[:6]}")
        else:
            ok(f"zone2 vendor ramdisk modules.load files present ({len(mods)} modules)")
        forbidden = {"rk_vcodec.ko", "cpufreq-dt.ko", "timer-rockchip.ko",
                     "rga3.ko"}
        bad = sorted(forbidden & set(mods))
        if bad:
            fail(f"zone2 vendor ramdisk loads problematic modules: {bad}")
        else:
            ok("zone2 vendor ramdisk excludes zone2-problematic modules")
        if "phy-rockchip-inno-usb2.ko" in mods:
            ok("zone2 vendor ramdisk loads phy-rockchip-inno-usb2.ko")
        else:
            fail("zone2 vendor ramdisk does not load phy-rockchip-inno-usb2.ko")
    dts = decompile(BOOT / "zone2-android.dtb")
    if "androidboot.force_normal_boot=1" not in dts:
        fail("zone2 GKI DTB lacks force_normal_boot=1")
    else:
        ok("zone2 GKI DTB switches to /first_stage_ramdisk")
    pwm = re.search(r"pwm@fd8b0010\s*\{(.*?)\n\t\};", dts, re.S)
    if pwm and 'pinctrl-names = "active"' in pwm.group(1) \
            and "pinctrl-0 = <" in pwm.group(1):
        ok("zone2 DTB PWM1 has an active pinctrl state")
    else:
        fail("zone2 DTB PWM1 lacks pinctrl-names/pinctrl-0; backlight will defer")


def check_zone2_super_layout() -> None:
    """Validate the raw LP super against the first-stage fstab.

    AOSP's block-device layout reserves 4 KiB at the start of super:
      +0x0000 reserved (zero)
      +0x1000 primary geometry ("gDla")
      +0x2000 backup geometry
      +0x3000 metadata slot 0
    A sparse super.img therefore must be converted with simg2img before it is
    written to the partition.  The logical partition names must match the
    non-A/B entries in the new vendor_boot first-stage fstab; mixing an old
    A/B boot with this non-A/B super cannot work.
    """
    raw = OUT / "android" / "super.raw.img"
    vend = OUT / "android" / "vendor_boot-unpacked" / "vendor_ramdisk00"
    if not raw.is_file():
        fail("zone2 raw super missing (simg2img was not run?)")
        return
    with raw.open("rb") as f:
        f.seek(0x1000)
        geom = f.read(4)
        f.seek(0x2000)
        backup = f.read(4)
        f.seek(0x3000)
        meta = f.read(4)
    if geom == b"gDla" and backup == b"gDla" and meta == b"0PLA":
        ok("zone2 super uses AOSP block layout (geometry +0x1000, metadata +0x3000)")
    else:
        fail("zone2 super is not in AOSP block layout "
             f"(geometry={geom.hex()}, backup={backup.hex()}, metadata={meta.hex()})")

    lpdump = ROOT / "android-out/out/host/linux-x86/bin/lpdump"
    names: set[str] = set()
    if lpdump.is_file():
        p = run(str(lpdump), str(raw))
        if p.returncode == 0:
            names = set(re.findall(r"^\s+Name:\s+(\S+)$", p.stdout, re.M))
            if names:
                ok(f"lpdump parses zone2 super ({len(names)} logical partitions)")
            else:
                fail("lpdump produced no logical partitions")
            ab_names = sorted(n for n in names if n.endswith(("_a", "_b")))
            if ab_names:
                fail(f"zone2 super still has A/B partition names: {ab_names[:6]}")
            else:
                ok("zone2 super logical partitions are non-A/B")
        else:
            fail(f"lpdump cannot parse zone2 super: {p.stderr.strip()[:160]}")
    else:
        warn("lpdump missing; cannot parse zone2 super metadata")

    if not vend.is_file():
        fail("zone2 vendor ramdisk missing for fstab/super consistency check")
        return
    data = vend.read_bytes()
    if data[:4] in (b"\x04\x22\x4d\x18", b"\x02\x21\x4c\x18"):
        dec = subprocess.run(["lz4", "-dc"], input=data, capture_output=True)
    elif data[:2] == b"\x1f\x8b":
        dec = subprocess.run(["gzip", "-dc"], input=data, capture_output=True)
    else:
        dec = subprocess.CompletedProcess([], 0, data, b"")
    if dec.returncode != 0:
        fail("cannot decompress zone2 vendor ramdisk for fstab check")
        return
    fstab_p = subprocess.run(
        ["cpio", "-i", "--to-stdout", "first_stage_ramdisk/fstab.rk30board"],
        input=dec.stdout, capture_output=True)
    fstab = fstab_p.stdout.decode(errors="replace")
    if not fstab:
        fail("zone2 vendor fstab empty/unreadable")
        return
    if "slotselect" in fstab:
        fail("zone2 vendor fstab uses slotselect but super is non-A/B")
    else:
        ok("zone2 vendor fstab has no slotselect")
    logical = []
    for line in fstab.splitlines():
        cols = line.split()
        if len(cols) >= 5 and "logical" in cols[4]:
            logical.append(cols[0])
    ab_logical = [x for x in logical if x.endswith(("_a", "_b"))]
    if ab_logical:
        fail(f"zone2 vendor fstab references A/B logical names: {ab_logical[:6]}")
    else:
        ok(f"zone2 vendor fstab logical names are non-A/B ({len(logical)} entries)")
    if names:
        missing = sorted(set(logical) - names)
        if missing:
            fail(f"zone2 fstab references missing logical partitions: {missing}")
        else:
            ok("zone2 vendor fstab logical partitions exist in super")
    if re.search(r"/dev/block/by-name/metadata\s+/metadata\s+ext4\b", fstab):
        ok("zone2 vendor fstab mounts metadata as ext4")
    else:
        fail("zone2 vendor fstab does not use ext4 for /metadata")
    vendor_fstab = ROOT / "android-out/out/target/product/sysoul_x3300/vendor/etc/fstab.rk30board"
    if vendor_fstab.is_file():
        vf = vendor_fstab.read_text()
        if re.search(r"/dev/block/by-name/metadata\s+/metadata\s+ext4\b", vf):
            ok("zone2 /vendor/etc/fstab mounts metadata as ext4")
        else:
            fail("zone2 /vendor/etc/fstab does not use ext4 for /metadata")


def check_android_features() -> None:
    """Android zone2 must not advertise Bluetooth without hardware, and must
    declare both WiFi features for system_server.  Also verify the wakelock
    service shipped in the vendor image."""
    vend = ROOT / "android-out/out/target/product/sysoul_x3300/vendor"
    perms = vend / "etc/permissions"
    if not perms.is_dir():
        warn("Android vendor staging not found; feature check skipped")
        return
    bt = sorted(p.name for p in perms.glob("*bluetooth*.xml"))
    if bt:
        fail(f"Android vendor still declares Bluetooth: {bt}")
    else:
        ok("Android vendor has no Bluetooth feature XML")
    wifi = perms / "android.hardware.wifi.direct.xml"
    if wifi.is_file() and "android.hardware.wifi" in wifi.read_text() \
            and "android.hardware.wifi.direct" in wifi.read_text():
        ok("Android vendor declares both WiFi features")
    else:
        fail("Android vendor is missing the combined WiFi feature XML")
    wakelock = vend / "bin/sysoul-wakelock.sh"
    initrc = vend / "etc/init/hw/init.sysoul.rc"
    boardrc = vend / "etc/init/hw/init.rk30board.rc"
    if wakelock.is_file() and initrc.is_file():
        ok("Android vendor ships the sysoul wakelock service")
    else:
        fail("Android vendor is missing the sysoul wakelock service")
    if boardrc.is_file() and re.search(
            r"^\s*import\s+/vendor/etc/init/hw/init\.sysoul\.rc\s*$",
            boardrc.read_text(), re.M):
        ok("Android vendor init.rk30board.rc imports init.sysoul.rc")
    else:
        fail("Android vendor init.rk30board.rc does not import init.sysoul.rc")


def check_zone2_display_workaround() -> None:
    """zone2 must use the fake dclk (plus root-side hvisor-dclk.service)
    because virtio-SCMI exposes no clk_hw parent for the VOP dclk."""
    dtb = BOOT / "zone2-android.dtb"
    if not dtb.is_file():
        fail("zone2 DTB is missing")
        return
    dts = decompile(dtb)
    if "dclk-fake" not in dts or "dclk-parent" not in dts:
        fail("zone2 DTB lacks the fake dclk nodes")
    elif dts.count("clock-frequency = <0x3ba136c>") < 2:
        fail("zone2 DTB does not use 62,526,316 Hz for the fake dclk/panel")
    else:
        ok("zone2 DTB has the fake dclk and 62,526,316 Hz panel timing")


def check_zone2_kernel() -> None:
    # hvisor-tool loads the vendor Image built from kernel-6.1 (GKI config +
    # sysoul_x3300 fragment), not the prebuilt GKI boot.img kernel; the
    # virtio transports and SCMI virtio transport must be built in.
    img = HB / "zone2-android14-Image"
    if not img.is_file():
        warn("zone2 Android Image not staged")
        return
    p = run("strings", str(img))
    missing = [s for s in ("virtio_mmio", "virtio_blk", "virtio_console")
               if s not in p.stdout]
    if missing:
        fail(f"zone2 Android Image lacks {', '.join(missing)}")
    else:
        ok("zone2 Android Image has virtio-mmio/blk/console")
    extract = ROOT / "android14_sdk/kernel-6.1/scripts/extract-ikconfig"
    if extract.is_file():
        cfg = run(str(extract), str(img)).stdout
        missing = [x for x in (
            "CONFIG_DEVTMPFS=y", "CONFIG_DEVTMPFS_MOUNT=y",
            "CONFIG_ARM_SCMI_TRANSPORT_VIRTIO=y",
            "# CONFIG_FIQ_DEBUGGER is not set",
        ) if x not in cfg]
        if missing:
            fail(f"zone2 Android Image lacks {', '.join(missing)}")
        else:
            ok("zone2 Android Image config has virtio/SCMI/no FIQ debugger")


def check_initramfs() -> None:
    """External initramfs: zone0 via boot.scr/DTB, zone1/zone2 via modules."""
    img = BOOT / "Image"
    if img.is_file():
        p = run("strings", str(img))
        if "Early userspace for the hvisor root zone" in p.stdout:
            fail("kernel Image still contains the old embedded initramfs")
        else:
            ok("kernel Image has no old embedded initramfs")

    def window(dtb: Path) -> tuple[int, int] | None:
        dts = decompile(dtb)
        s = re.search(r"linux,initrd-start\s*=\s*<([^>]+)>", dts)
        e = re.search(r"linux,initrd-end\s*=\s*<([^>]+)>", dts)
        if not s or not e:
            return None
        return (
            int(s.group(1).strip().split()[-1], 16),
            int(e.group(1).strip().split()[-1], 16),
        )

    z0i = BOOT / "zone0-initramfs.cpio.gz"
    z0d = BOOT / "zone0.dtb"
    if z0i.is_file() and z0d.is_file():
        w = window(z0d)
        if w == (0x24000000, 0x24000000 + z0i.stat().st_size):
            ok("zone0 DTB initrd window matches external initramfs")
        else:
            fail(f"zone0 initrd window {w} != external {z0i.stat().st_size}")
    else:
        fail("zone0 external initramfs/DTB missing")

    z1i = BOOT / "zone1-initramfs.cpio.gz"
    z1d = BOOT / "zone1-linux-npu.dtb"
    if z1i.is_file() and z1d.is_file():
        w = window(z1d)
        if w == (0x34000000, 0x34000000 + z1i.stat().st_size):
            ok("zone1 DTB initrd window matches external initramfs")
        else:
            fail(f"zone1 initrd window {w} != external {z1i.stat().st_size}")
    else:
        fail("zone1 external initramfs/DTB missing")

    cfg = CONFIGS / "zone1-linux-npu.json"
    if cfg.is_file():
        mods = json.loads(cfg.read_text()).get("modules", [])
        m = next(
            (x for x in mods if x.get("filepath") == "./zone1-initramfs.cpio.gz"),
            None,
        )
        if m and int(m.get("load_paddr", "0"), 16) == 0x34000000:
            ok("zone1 config loads initramfs via hvisor-tool modules")
        else:
            fail("zone1 config missing initramfs module at 0x34000000")
    else:
        fail("zone1 config missing")

    cfg2 = CONFIGS / "zone2-android.json"
    if cfg2.is_file():
        mods = json.loads(cfg2.read_text()).get("modules", [])
        by_path = {
            x.get("filepath"): int(x.get("load_paddr", "0"), 16) for x in mods
        }
        vend = HB / "zone2-android14-vendor-ramdisk"
        aligned = ((vend.stat().st_size + 511) // 512 * 512) if vend.is_file() else 0
        if (
            by_path.get("./zone2-android14-vendor-ramdisk") == 0x5B000000
            and aligned
            and by_path.get("./zone2-android14-ramdisk") == 0x5B000000 + aligned
        ):
            ok("zone2 config loads vendor/init ramdisks via hvisor-tool modules")
        else:
            fail(f"zone2 module load addresses wrong: {by_path}")


def check_zone2_boot_devices() -> None:
    """Android only creates /dev/block/by-name/* for boot devices.

    virtio-mmio platform devices are named "<reg>.<node>" by Linux, e.g.
    0xffa70000 -> "ffa70000.virtio_mmio".  androidboot.boot_devices must use
    those names; "vda" leaves /dev/block/by-name/super absent and first-stage
    init reboots to the bootloader before super is read.
    """
    dtb = BOOT / "zone2-android.dtb"
    cfg = CONFIGS / "zones-npu-android.json"
    if not dtb.is_file() or not cfg.is_file():
        fail("zone2 DTB/config missing for boot_devices check")
        return
    dts = decompile(dtb)
    m = re.search(r'bootargs\s*=\s*"([^"]+)"', dts)
    bm = re.search(r"androidboot\.boot_devices=([^\s\"]+)", m.group(1)) if m else None
    if not bm:
        fail("zone2 DTB bootargs has no androidboot.boot_devices")
        return
    got = {x for x in bm.group(1).split(",") if x}
    data = json.loads(cfg.read_text())
    zone2 = next((z for z in data.get("zones", []) if z.get("id") == 2), None)
    if not zone2:
        fail("zone2 config has no zone id 2")
        return
    addrs = {int(d["addr"], 16) for d in zone2.get("devices", [])
             if d.get("type") == "blk"}
    if not addrs:
        fail("zone2 config has no blk devices")
        return
    expected = {f"{addr:x}.virtio_mmio" for addr in addrs}
    nodes = set(virtio_irqs(dts))
    missing_nodes = sorted(addrs - nodes)
    if missing_nodes:
        fail(f"zone2 DTB lacks virtio-mmio nodes for {missing_nodes}")
    if expected <= got and not (got & {"vda", "vdb"}):
        ok(f"zone2 boot_devices use virtio-mmio platform names: {sorted(got)}")
    else:
        fail(f"zone2 boot_devices {sorted(got)} do not match {sorted(expected)}; "
             "first-stage cannot create /dev/block/by-name/super")

    bc = ROOT / "android14_sdk/device/rockchip/rk3588/sysoul_x3300/BoardConfig.mk"
    if bc.is_file():
        bm = re.search(r"^PRODUCT_BOOT_DEVICE\s*:=\s*(\S+)", bc.read_text(), re.M)
        if bm:
            prod = {x for x in bm.group(1).split(",") if x}
            if prod == expected:
                ok("Android PRODUCT_BOOT_DEVICE matches zone2 virtio-mmio names")
            else:
                fail(f"Android PRODUCT_BOOT_DEVICE {sorted(prod)} != {sorted(expected)}")


def virtio_irqs(dts: str) -> dict[int, int]:
    out: dict[int, int] = {}
    for m in re.finditer(
        r"virtio_mmio@([0-9a-fA-F]+)\s*\{(.*?)\n\s*\};", dts, re.S
    ):
        addr = int(m.group(1), 16)
        im = re.search(r"interrupts\s*=\s*<0x0+\s+0x([0-9a-fA-F]+)\s+", m.group(2))
        if im:
            out[addr] = int(im.group(1), 16)
    return out


def check_blk_images() -> None:
    # hvisor-tool opens the blk "img" path directly.  On the board the disks
    # are eMMC partitions (the direct images), not files in /opt/hvisor, so
    # every blk image must be a /dev/disk/by-partlabel path whose label is
    # present in parameter.txt.
    pfile = FINAL / "parameter.txt"
    parts = set()
    if pfile.is_file():
        m = re.search(r"CMDLINE:mtdparts=[^:]+:(.+)", pfile.read_text())
        if m:
            for item in m.group(1).split(","):
                mm = re.match(r"0x[0-9a-f]+@0x[0-9a-f]+\(([^)]+)\)", item)
                if mm:
                    # Optional partition attributes follow a ':' (e.g. hvisor_boot:bootable).
                    parts.add(mm.group(1).split(":", 1)[0])
    for cfg_name in ("zones-npu-android.json", "zone2-android.json"):
        cfg = CONFIGS / cfg_name
        if not cfg.is_file():
            fail(f"missing config {cfg_name}")
            continue
        data = json.loads(cfg.read_text())
        devices = []
        if "zones" in data:
            for zone in data["zones"]:
                devices.extend(zone.get("devices", []))
        else:
            devices = data.get("devices", [])
        for dev in devices:
            if dev.get("type") != "blk":
                continue
            img = str(dev.get("img", ""))
            if not img.startswith("/dev/disk/by-partlabel/"):
                fail(f"{cfg_name}: blk img {img!r} is not a by-partlabel device")
                continue
            label = img.rsplit("/", 1)[-1]
            if label not in parts:
                fail(f"{cfg_name}: blk label {label} missing from parameter.txt")
            else:
                ok(f"{cfg_name}: blk {label} uses {img}")


def check_virtio_irqs() -> None:
    data = json.loads((CONFIGS / "zones-npu-android.json").read_text())
    zones = {z["id"]: z for z in data["zones"]}
    for zid, dtb in ((1, BOOT / "zone1-linux-npu.dtb"), (2, BOOT / "zone2-android.dtb")):
        dts = decompile(dtb)
        irqs = virtio_irqs(dts)
        dev_addrs = set()
        for dev in zones[zid].get("devices", []):
            if not str(dev.get("type", "")).startswith(("blk", "net", "console", "scmi")):
                continue
            addr = int(dev["addr"], 16)
            dev_addrs.add(addr)
            spi = irqs.get(addr)
            cfg = int(dev["irq"], 16)
            if spi is None:
                fail(f"zone{zid}: no virtio DTB node for {dev['type']} @ {dev['addr']}")
            elif cfg != spi + 0x20:
                fail(
                    f"zone{zid}: {dev['type']} {addr:#x} IRQ config {cfg:#x} "
                    f"!= DTB SPI {spi:#x} + 0x20"
                )
            else:
                ok(f"zone{zid}: {dev['type']} {addr:#x} IRQ {cfg:#x}")
        for addr in sorted(set(irqs) - dev_addrs):
            fail(f"zone{zid}: DTB virtio node {addr:#x} has no device in zones config")
        if not (set(irqs) - dev_addrs):
            ok(f"zone{zid}: every DTB virtio node has a zones device")


def check_kernel_fit() -> None:
    # A larger Image must not run into the external initramfs/ramdisk.  Check
    # the actual file sizes against the load addresses used by boot.scr and
    # the hvisor-tool zone configs.
    img = OUT / "boot" / "Image"
    if not img.is_file():
        fail("kernel Image missing for memory-fit check")
        return
    size = img.stat().st_size

    bootcmd = (BOOT / "boot.cmd").read_text()
    z0_k = re.search(r"ext4load\s+\S+\s+\S+\s+0x([0-9a-fA-F]+)\s+Image\b", bootcmd)
    z0_i = re.search(r"ext4load\s+\S+\s+\S+\s+0x([0-9a-fA-F]+)\s+zone0-initramfs", bootcmd)
    if z0_k and z0_i:
        start, init = int(z0_k.group(1), 16), int(z0_i.group(1), 16)
        if start + size <= init:
            ok(f"zone0 Image {start:#x}..{start+size:#x} below initramfs {init:#x} "
               f"({init-start-size} bytes free)")
        else:
            fail(f"zone0 Image {start:#x}..{start+size:#x} overlaps initramfs {init:#x}")

    def cfg(path):
        return json.loads((CONFIGS / path).read_text())

    z1 = cfg("zone1-linux-npu.json")
    z1_init = next((m.get("load_paddr") for m in z1.get("modules", [])
                    if m.get("name") == "ramdisk"), None)
    if z1_init:
        start, init = int(z1["kernel_load_paddr"], 16), int(z1_init, 16)
        if start + size <= init:
            ok(f"zone1 Image {start:#x}..{start+size:#x} below initramfs {init:#x} "
               f"({init-start-size} bytes free)")
        else:
            fail(f"zone1 Image {start:#x}..{start+size:#x} overlaps initramfs {init:#x}")

    z2 = cfg("zone2-android.json")
    z2img = HB / "zone2-android14-Image"
    z2_mods = {m.get("name"): m.get("load_paddr") for m in z2.get("modules", [])}
    if z2img.is_file() and z2_mods.get("vendor_ramdisk"):
        zsize = z2img.stat().st_size
        start = int(z2["kernel_load_paddr"], 16)
        vendor = int(z2_mods["vendor_ramdisk"], 16)
        if start + zsize <= vendor:
            ok(f"zone2 Image {start:#x}..{start+zsize:#x} below vendor ramdisk {vendor:#x} "
               f"({vendor-start-zsize} bytes free)")
        else:
            fail(f"zone2 Image {start:#x}..{start+zsize:#x} overlaps vendor ramdisk {vendor:#x}")
    if z2img.is_file() and z2_mods.get("vendor_ramdisk") and z2_mods.get("ramdisk"):
        vendor = int(z2_mods["vendor_ramdisk"], 16)
        init = int(z2_mods["ramdisk"], 16)
        vend_file = HB / "zone2-android14-vendor-ramdisk"
        vend_size = vend_file.stat().st_size if vend_file.is_file() else 0
        aligned = (vend_size + 511) // 512 * 512
        init_file = HB / "zone2-android14-ramdisk"
        init_size = init_file.stat().st_size if init_file.is_file() else 0
        if init != vendor + aligned:
            fail(f"zone2 init ramdisk load {init:#x} != vendor end {vendor+aligned:#x}")
        else:
            ok(f"zone2 init ramdisk starts at aligned vendor end {init:#x}")
        end = init + init_size
        ram_end = 0x58000000 + 0x80000000
        if end <= ram_end:
            ok(f"zone2 ramdisks end {end:#x} below RAM end {ram_end:#x}")
        else:
            fail(f"zone2 ramdisks end {end:#x} beyond RAM end {ram_end:#x}")
    # zone1 initramfs must stay inside the 0x30000000 RAM window.
    if z1_init:
        init = int(z1_init, 16)
        init_file = OUT / "boot" / "zone1-initramfs.cpio.gz"
        end = init + (init_file.stat().st_size if init_file.is_file() else 0)
        ram_end = 0x30000000 + 0x10000000
        if end <= ram_end:
            ok(f"zone1 initramfs end {end:#x} below RAM end {ram_end:#x}")
        else:
            fail(f"zone1 initramfs end {end:#x} beyond RAM end {ram_end:#x}")


def check_misc_and_fstab() -> None:
    host_misc = FINAL / "Image" / "misc.img"
    if host_misc.is_file():
        if any(host_misc.read_bytes()[:4096]):
            fail("host misc.img is not zero (recovery BCB)")
        else:
            ok("host misc.img BCB is zero")
    sysdisk = OUT / "android" / "zone2_android.img"
    data = OUT / "android" / "zone2_data.img"
    fstab = ROOT / "android-out/out/target/product/sysoul_x3300/vendor/etc/fstab.rk30board"
    if not sysdisk.is_file():
        fail("zone2_android.img missing")
        return
    with sysdisk.open("rb") as f:
        f.seek(16 * 1024**2)
        bcb = f.read(64)
    if any(bcb):
        fail(f"zone2 misc BCB is non-zero: {bcb!r}")
    else:
        ok("zone2 misc BCB is zero")
    sys_p = run(SGDISK, "-p", str(sysdisk))
    p = sys_p
    if re.search(r"\bbaseparamer\b", p.stdout):
        ok("zone2 system disk label baseparamer")
    else:
        fail("zone2 system disk has no baseparamer label")
    if re.search(r"\bsuper\b", p.stdout):
        ok("zone2 system disk super partition present")
    else:
        fail("zone2 system disk has no super label")
    # fsmgr/libdm expects a raw LP super, not a fastboot sparse image.
    with sysdisk.open("rb") as f:
        f.seek(2009088 * 512 + 4096)
        lp_magic = f.read(4)
        f.seek(1966080 * 512)
        metadata = f.read(4096)
    if lp_magic in (b"gDla", b"0PLA"):
        ok("zone2 super is raw LP metadata")
    else:
        fail(f"zone2 super is not raw LP (magic {lp_magic.hex()}); "
             "fs_mgr cannot mount a sparse super")
    # The 16 MiB metadata partition is intentionally preformatted ext4
    # (F2FS cannot create a 16 MiB filesystem).  Check the ext4 magic at
    # partition offset 1024+56 rather than expecting zeroes.
    with sysdisk.open("rb") as f:
        f.seek(1966080 * 512 + 1024 + 56)
        metadata_magic = f.read(2)
    if metadata_magic == b"\x53\xef":
        ok("zone2 metadata partition is preformatted ext4")
    else:
        fail(f"zone2 metadata partition is not ext4 (magic {metadata_magic.hex()})")
    if data.is_file():
        p = run(SGDISK, "-p", str(data))
        if "userdata" in p.stdout:
            ok("zone2 data disk has userdata")
        else:
            fail("zone2 data disk has no userdata")
    else:
        fail("zone2_data.img missing")
    if fstab.is_file():
        t = fstab.read_text()
        if "/dev/block/vdb1 /data" in t:
            ok("Android fstab /data is /dev/block/vdb1")
        else:
            fail("Android fstab does not use /dev/block/vdb1 /data")
        if "/dev/block/by-name/baseparamer" in t:
            ok("Android fstab baseparamer")
        else:
            warn("Android fstab does not reference baseparamer")
        for recovery_only in ("init_boot", "vendor_boot"):
            if f"/dev/block/by-name/{recovery_only}" in t:
                if recovery_only in sys_p.stdout:
                    ok(f"fstab {recovery_only} has a matching GPT label")
                else:
                    warn(f"fstab references {recovery_only} but vda has no such label")
    else:
        warn("built fstab.rk30board not found")


def check_kernel_filesystems() -> None:
    # The external zone0/zone1 initramfs mounts an overlay root (rootfs is
    # read-only lower, data partition is upper).  A kernel without
    # CONFIG_OVERLAY_FS drops to a shell with "mount: No such device".
    img = OUT / "boot" / "Image"
    extract = ROOT / "linux61_sdk/kernel-6.1/scripts/extract-ikconfig"
    if not img.is_file() or not extract.is_file():
        warn("kernel Image/extract-ikconfig missing; filesystem check skipped")
        return
    p = run(str(extract), str(img))
    cfg = p.stdout
    required = (
        "CONFIG_OVERLAY_FS=y",
        "CONFIG_TMPFS=y",
        "CONFIG_EXT4_FS=y",
        "CONFIG_DEVTMPFS=y",
        "CONFIG_PROC_FS=y",
        "CONFIG_SYSFS=y",
        "CONFIG_BLK_DEV_INITRD=y",
        "CONFIG_RD_GZIP=y",
    )
    missing = [x for x in required if x not in cfg]
    if missing:
        fail(f"kernel Image lacks initramfs filesystem(s): {', '.join(missing)}")
    else:
        ok("kernel Image has overlay/tmpfs/devtmpfs/ext4/initrd built in")


def check_rootfs_services() -> None:
    z0 = OUT / "rootfs" / "zone0_rootfs.img"
    z1 = OUT / "rootfs" / "zone1_rootfs.img"
    for path, what in (
        ((z0, "/opt/hvisor/hvisor"), "zone0 hvisor-tool"),
        ((z0, "/opt/hvisor/hvisor.ko"), "zone0 hvisor.ko"),
        ((z0, "/opt/hvisor/start-zones.sh"), "zone0 start-zones.sh"),
        ((z0, "/opt/hvisor/wait-virtio-ready.sh"), "zone0 virtio readiness helper"),
        ((z0, "/opt/hvisor/clkset"), "zone0 SCMI dclk helper"),
        ((z0, "/opt/hvisor/set-dclk.sh"), "zone0 dclk setup script"),
        ((z0, "/opt/hvisor/gpu-rebind.sh"), "zone0 GPU rebind script"),
        ((z0, "/etc/systemd/system/hvisor-virtio.service"), "zone0 virtio service"),
        ((z0, "/etc/systemd/system/hvisor-dclk.service"), "zone0 dclk service"),
        ((z0, "/etc/systemd/system/multi-user.target.wants/hvisor-dclk.service"),
         "zone0 dclk service enablement"),
        ((z0, "/etc/systemd/system/hvisor-gpu-rebind.service"),
         "zone0 GPU rebind service"),
        ((z0, "/etc/systemd/system/multi-user.target.wants/hvisor-gpu-rebind.service"),
         "zone0 GPU rebind service enablement"),
        ((z0, "/opt/hvisor/zone2-android14-ramdisk"), "zone0 zone2 init ramdisk"),
        ((z0, "/opt/hvisor/zone2-android14-vendor-ramdisk"), "zone0 zone2 vendor ramdisk"),
        ((z0, "/opt/hvisor/sysoul_x3300_zone1-linux-npu.dtb"), "zone1 NPU DTB"),
        ((z0, "/opt/hvisor/zone1-linux-Image"), "zone1 Linux kernel"),
        ((z1, "/opt/rkllm-web/flask_server.py"), "zone1 HTTP server"),
        ((z1, "/opt/rkllm-web/lib/librkllmrt.so"), "zone1 RKLLM runtime"),
        ((z1, "/etc/systemd/system/rkllm-web.service"), "zone1 RKLLM service"),
        ((z1, "/etc/systemd/system/multi-user.target.wants/rkllm-web.service"),
         "zone1 RKLLM service enablement"),
        ((z1, "/usr/lib/python3/dist-packages/flask/__init__.py"),
         "zone1 Flask package"),
    ):
        if debugfs_exists(path[0], path[1]):
            ok(what)
        else:
            fail(f"{what} missing from rootfs")
    old_z1_dtb = "/opt/hvisor/202609-sysoul_x3300_zone1-linux-npu.dtb"
    if debugfs_exists(z0, old_z1_dtb):
        fail(f"old dated zone1 DTB still present: {old_z1_dtb}")
    else:
        ok("rootfs has no old dated zone1 DTB")
    z1cfg = json.loads((CONFIGS / "zone1-linux-npu.json").read_text())
    if z1cfg.get("kernel_filepath") == "./zone1-linux-Image":
        ok("zone1 config uses zone1-linux-Image")
    else:
        fail(f"zone1 config kernel_filepath is {z1cfg.get('kernel_filepath')!r}")
    script = debugfs_cat(z0, "/opt/hvisor/start-zones.sh")
    if "zone list" in script and "zone1-npu" in script and "zone2-android" in script:
        ok("start-zones.sh uses idempotent zone list/start")
    else:
        warn("start-zones.sh is not the idempotent zone list/start variant")
    if "e2fsck" in script and "zone1_data" in script:
        ok("start-zones.sh repairs zone1_data (e2fsck) before zone1 start")
    else:
        warn("start-zones.sh does not run e2fsck on zone1_data")
    for img, label in ((z0, "zone0"), (z1, "zone1")):
        if debugfs_exists(img, "/.resized"):
            ok(f"{label} rootfs has /.resized marker")
        else:
            fail(f"{label} rootfs lacks /.resized marker; "
                 "resize-all.service would resize the read-only overlay lower")
        rockchip = debugfs_cat(img, "/etc/init.d/rockchip.sh")
        if re.search(r"^[ \t]*shutdown[ \t]+-r[ \t]+now", rockchip, re.M):
            fail(f"{label} rockchip.sh still reboots on first boot; "
                 "hvisor does not supervise a zone reset")
        else:
            ok(f"{label} rockchip.sh does not reset the zone on first boot")


def check_kernel_module() -> None:
    image = BOOT / "Image"
    ko = OUT / "hvisor-tool" / "hvisor.ko"
    if not image.is_file() or not ko.is_file():
        return
    p = run("modinfo", "-F", "vermagic", str(ko))
    vermagic = p.stdout.strip().split()[0] if p.stdout.strip() else ""
    p = run("strings", str(image))
    m = re.search(r"Linux version ([0-9.]+)", p.stdout)
    kver = m.group(1) if m else ""
    if kver and vermagic.startswith(kver):
        ok(f"hvisor.ko vermagic {vermagic} matches Image {kver}")
    else:
        fail(f"hvisor.ko vermagic {vermagic!r} does not match Image {kver!r}")


def check_parameter() -> None:
    pfile = FINAL / "parameter.txt"
    if not require(pfile, "parameter.txt"):
        return
    text = pfile.read_text()
    m = re.search(r"CMDLINE:mtdparts=[^:]+:(.+)", text)
    if not m:
        fail("parameter.txt has no mtdparts CMDLINE")
        return
    parts: dict[str, tuple[int, int]] = {}
    attrs: dict[str, set[str]] = {}
    for item in m.group(1).split(","):
        mm = re.match(r"0x([0-9a-f]+)@0x([0-9a-f]+)\(([^)]+)\)", item)
        if mm:
            raw = mm.group(3)
            name, _, rest = raw.partition(":")
            parts[name] = (int(mm.group(1), 16), int(mm.group(2), 16))
            attrs[name] = {a for a in rest.split(":") if a}
    for name in ("hvisor_boot", "amp", "zone0_rootfs", "zone1_rootfs", "zone2_android"):
        if name in parts:
            ok(f"parameter {name}")
        else:
            fail(f"parameter missing {name}")
    if "hvisor_boot" in parts and "amp" in parts:
        hb = parts["hvisor_boot"]
        if hb[0] * 512 == 512 * 1024 * 1024:
            ok("parameter hvisor_boot size 512MiB")
        else:
            fail("parameter hvisor_boot is not 512MiB")
    if "hvisor_boot" in attrs:
        if "bootable" in attrs["hvisor_boot"]:
            ok("parameter hvisor_boot is bootable (distro_bootcmd scans it for boot.scr)")
        else:
            fail("parameter hvisor_boot is not marked bootable (:bootable); "
                 "U-Boot distro_bootcmd will not scan it for boot.scr")
    if "mmc 0:5" in (BOOT / "boot.cmd").read_text() and "hvisor_boot" in parts:
        # GPT partition numbers start at 1 in parameter order.
        order = list(parts)
        if order.index("hvisor_boot") + 1 == 5:
            ok("parameter hvisor_boot is partition 5")
        else:
            fail("parameter hvisor_boot is not partition 5")


def main() -> int:
    for p, what in (
        (FINAL / "update.img", "update.img"),
        (OUT / "hvisor_boot.ext4", "hvisor_boot.ext4"),
        (FINAL / "Image" / "amp.img", "amp.img"),
        (OUT / "boot" / "zone0.dtb", "zone0.dtb"),
        (OUT / "boot" / "zone1-linux-npu.dtb", "zone1 DTB"),
        (OUT / "boot" / "zone2-android.dtb", "zone2 DTB"),
        (OUT / "android" / "zone2_android.img", "zone2 android disk"),
        (OUT / "final" / "direct" / "zone2_data.img", "zone2 data disk"),
    ):
        require(p, what)
    check_miniloader()
    check_update()
    check_boot_script()
    check_parameter()
    check_rootfs_uuid()
    check_zone2_initrd()
    check_zone2_boot_ramdisk()
    check_zone2_boot_devices()
    check_zone2_super_layout()
    check_zone2_display_workaround()
    check_android_features()
    check_zone2_kernel()
    check_kernel_fit()
    check_initramfs()
    check_virtio_irqs()
    check_blk_images()
    check_misc_and_fstab()
    check_rootfs_services()
    check_kernel_filesystems()
    check_kernel_module()
    # Known missing pieces are warnings, not pass/fail: do not hide them.
    if not (FINAL / "Image" / "trust.img").is_file():
        warn("trust.img is not in the host boot material; fresh-eMMC BL31/OP-TEE path unverified")
    for name in ("zone2-android14-ramdisk", "zone2-android14-vendor-ramdisk"):
        if not (HB / name).is_file():
            fail(f"{name} missing from hvisor_boot tree")
        else:
            ok(f"{name} staged")
    print("PREFLIGHT: %d passed, %d warnings, %d failures" % (len(passed), len(warnings), len(failures)))
    for x in passed:
        print("  OK   ", x)
    for x in warnings:
        print("  WARN ", x)
    for x in failures:
        print("  FAIL ", x)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
