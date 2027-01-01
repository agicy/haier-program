# Build container（Ubuntu 22.04，单一镜像）

这套文件是 hvisor / Linux 6.1 / Android 14 的构建与部署脚手架。构建
脚本放在 `program/build/`；板级 SDK 文件（DTS、defconfig、产品 makefile、
U-Boot DTS/header）由 `program/sdk-patches/apply.sh` 刷入新解压的 SDK。
容器内的写操作仍然只落在 `program/build/overlay/upper`，lower SDK 不变。

## 前置条件

- Docker 可用；
- `~/data/haier/linux61_sdk` 已解压（只读 lower），并执行过
  `program/sdk-patches/apply.sh` 刷入板级 DTS/defconfig/U-Boot 文件；
- `~/data/haier/android14_sdk` 已解压并 local sync，且执行过
  `program/sdk-patches/apply.sh`（Android 板级 product/kernel 文件）；
- `~/data/haier/hvisor` 已 clone 到 `luanlai/haier`，且 `hvisor-tool` 是
  monorepo 内的目录；
- `hvisor-tool/cJSON` 子模块已初始化；
- `~/data/haier/out` 用于接收最终产物；
- 模型目录默认 `out/model`（由 `fetch-inputs.sh` 从 `sdk_origin/prebuilt-inputs.zip` 准备），可用 `MODEL_DIR` 覆盖；
- 其余预编译输入（Debian base、模型、librkllmrt、zone1-python、parameter）见
  `program/inputs.md`；`amp.img`、`trust.img`、`MiniLoaderAll.bin` 由编译阶段
  从 Linux SDK 源码/rkbin 生成；
- 宿主机有 `fuse-overlayfs` 或可用的 `sudo mount -t overlay`。

## 使用

```bash
cd ~/data/haier/program/build
./extract-sdks.sh      # 解压阶段：Linux 6.1 / Android 14 SDK
./fetch-inputs.sh      # 外部输入：model/rkllm/parameter/zone1-python
./run.sh               # 编译阶段（Linux）：hvisor/kernel/U-Boot/hvisor-tool/DTB/AMP
./run-android.sh       # 编译阶段（Android 14 GKI）
./package.sh           # 打包阶段：zone2 装配 + rootfs + hvisor_boot + update.img
```

所有阶段共用同一个 `Dockerfile` 和镜像 `hvisor-builder:22.04`。镜像内包含
Linux 旧 repo 需要的 Python 2.7、Android repo 需要的 Python 3、7z、git、
ARM 裸机工具链 `gcc-arm-none-eabi` 和 `scons`（用于从 Linux SDK 编译 AMP），
以及打包 rootfs/update.img 所需的 `debugfs`/`7z`/`fdtput`/`sgdisk`/`lz4` 等。
`fetch-inputs.sh` 也在同一镜像内执行，宿主机不需要 `python3`/`unzip`/`pip`
工具链。
Rust 工具链也安装在镜像内（`nightly-2026-11-01`、`rust-src`、
`llvm-tools-preview`、`cargo-binutils`），`run.sh` 不再挂载宿主机的
`~/.cargo`；hvisor 的 crate 依赖会在容器内按需从网络拉取。
容器内脚本拆为三个阶段：

- `extract-sdks-in-container.sh`：解压 + 本地 `repo sync` + bundle 升级（默认丢弃 Android `.repo` 元数据；`KEEP_REPO=1` 保留）
- `build-in-container.sh [linux|android]`：编译
- `package-in-container.sh`：`make-disk-images.sh` → `update-android-zone2.sh` →
  `make-rootfs.sh` → `make-deploy.sh`；可从空 `out/` 完整生成所有分区盘镜像

第一次会先 `docker build`。容器内始终是构建用户（UID/GID 与宿主一致），
不会用 root 编译。`extract-sdks.sh` 目标目录必须为空，`APPLY=0` 可跳过
apply.sh。`run.sh` 和 `run-android.sh` 现在只编译，不再自动打包；打包统一
运行 `package.sh`。

所有阶段脚本（`extract-sdks.sh`、`fetch-inputs.sh`、`run.sh`、
`run-android.sh`、`package.sh`）都用环境变量 `IMAGE` 指定构建镜像，默认
`hvisor-builder:22.04`。本地镜像的名称或标签与默认值不一致时，`run-android.sh`
会直接报 `missing hvisor-builder:22.04` 退出；其余脚本则会把镜像当成不存在，
触发一次完整的 `docker build` 重新构建。建议编译前先用 `docker images` 确认
本地镜像名，再 export 后运行：

```bash
docker images | grep hvisor-builder
export IMAGE=<docker images 里的实际名称:标签>   # 例如 hvisor-builder:22.04
```

## 回收 android-out 空间

Android 编译产物 `android-out/` 全量约 124 GiB，其中大部分是增量编译中间产物
（`out/soong/.intermediates` 约 81 GiB、`symbols`、`obj`、`overlay`、宿主机
工具链等），打包阶段和 `preflight.py` 只读取约 2.4 GiB 的成品与工具：

```bash
./prune-android-out.sh            # 默认 dry-run，只列出保留/删除清单
./prune-android-out.sh --apply    # 确认后执行删除
```

保留项：`out/target/product/sysoul_x3300/` 下的 `boot.img`、`init_boot.img`、
`vendor_boot.img`、`super.img`、`parameter.txt`、`kernel` 和 `vendor/` 暂存目录；
`rockdev/Image-sysoul_x3300/` 的 `dtbo/vbmeta/baseparameter/resource.img`；
`out/host/linux-x86/bin/` 的 `mkbootimg`、`lpdump`、`simg2img`，以及
`out/host/linux-x86/lib64/` 中 `lpdump`/`simg2img` 运行所需的 11 个 `.so`
（脚本会用 `ldd` 校验）。删除中间产物后 `package.sh` 仍可运行，但再次编译
Android 将变成全量编译。

## 烧录

主机侧烧录脚本（完整流程见手册 §7）：

- `flash-update-img.sh`：烧 `deploy/update.img`（loader + parameter/GPT +
  trust/uboot/misc + hvisor_boot + amp）；Loader 模式直接 `UF`，Maskrom 先
  `DB` 好 loader 再 `UF`；`--dry-run` 只校验并打印命令。
- `flash-full-deploy.sh`：direct 烧录 11 个分区（`WL <LBA> <image>`）+ `UL`
  loader；支持 `--write-parameter`（全新 eMMC/GPT 不匹配时先写
  `parameter.txt`）、`--skip-loader`、`--verify-checksums`。
- `rebind-gpu.sh`：zone2 Android GPU 首次 probe 失败时，SSH 到 zone0 向 zone2
  console（`/dev/pts/1`）注入 rebind 命令并验证。
- 两个 flash 脚本都会校验 `MiniLoaderAll.bin`：必须 ≥ 400,000 B 且含
  `ddr-v1.`（rkbin DDR init）；2026-12-29 的 358,848 B 坏 loader
  （md5 `db001f9a...`）会被拒绝。GPT 偏移以 `deploy/parameter.txt` 为准。

SDK 以 host-side overlay 方式挂载：

```text
lowerdir = ~/data/haier/linux61_sdk
upperdir = program/build/overlay/upper
workdir  = program/build/overlay/work
merged   = program/build/overlay/merged
```

容器里看到的是 `merged`；对源码目录的写操作只落进 `upper/`，lower 保持只读。

## 构建内容

`build-in-container.sh linux` 目前做：

1. hvisor monorepo：`make BID=aarch64/sysoul_x3300 defconfig && make all`
2. Linux 6.1 kernel：in-source（overlay upper）`sysoul_x3300_defconfig`，`CONFIG_INITRAMFS_SOURCE=""`
3. hvisor-tool：从 `hvisor/hvisor-tool` 构建 `hvisor` 和 `hvisor.ko`
4. DTS：`platform/aarch64/sysoul_x3300/image/dts`
5. U-Boot：`sysoul_x3300_defconfig` + `rk-amp.config`，BL31/OP-TEE，`u-boot.itb`，4MiB 双份 `uboot.img`
6. 用 U-Boot 树内的 `mkimage` 生成 `boot.scr`
7. 从 Linux SDK `rtos/` + `hal/` 编译 AMP `amp.img`
8. 收集 `hvisor.bin`、DTB、`Image`、hvisor-tool、模型、三 zone 网络脚本

`build-in-container.sh android` 做 Android 14 GKI 编译、模块列表安装和产物检查。

产物：

```text
~/data/haier/out/
├── boot/
│   ├── boot.scr
│   ├── hvisor.bin
│   ├── Image
│   └── *.dtb
├── hvisor-tool/
│   ├── hvisor
│   └── hvisor.ko
├── model/
└── network/
    ├── zone0-net.sh
    ├── zone1-net.sh
    └── zone2-net.sh
```

## rootfs（zone0 / zone1）

`make-rootfs.sh` 用 `sdk_origin` 里的 Debian 12 base 镜像重新生成两张 rootfs，
而不是依赖板子上已经跑过的镜像：

```bash
cd ~/data/haier/program/build
./package.sh        # 在容器内依次执行 make-disk-images/update-android-zone2/make-rootfs/make-deploy
```

`make-rootfs.sh` 依赖容器内的 `7z`/`debugfs`/`e2fsck`/`resize2fs`/`python3`
以及从挂载的 Linux SDK 中取的 `aarch64-none-linux-gnu-gcc`，不搜索宿主机
工具链；请通过 `package.sh` 在容器内运行。

输入：

- `~/data/haier/sdk_origin/linux61/rootfs/Debian12-Xfce_rootfs_v1.2-73_20260130.7z`
- `out/hvisor-tool/`、`out/boot/`、`out/hvisor_boot-tree/`（Android zone2）
- `out/model/`、`out/rootfs/zone1-python/`
- `out/rkllm/librkllmrt.so`（由 `fetch-inputs.sh` 准备；可用 `RKLLM_LIB` 覆盖）

产物：

```text
out/rootfs/zone0_rootfs.img   8 GiB
out/rootfs/zone1_rootfs.img  12 GiB
out/hvisor_boot.ext4         512 MiB
```

脚本只把新增的 `/opt/hvisor`、`/opt/rkllm-web`、Python 包和 systemd
unit 写入 base 镜像，base 自身保留原来的属主；整个过程不需要 root。
`make-hvisor-boot.sh` 会再刷新 zone1 initramfs/DTB 的 initrd 窗口。

`patch-rootfs-firstboot.sh` 在镜像里做两处 zone 化处理：去掉 Rockchip
Debian 首次启动脚本末尾的 `shutdown -r now`（zone1 没有监管进程，重启会
让 zone 停在首次启动），并写入 `/.resized` 防止 `resize-all.service` 在
overlay lower 只读挂载时对根文件系统做在线 resize。首次启动仍会安装
GPU/NPU 用户态包，但会在同一次启动内完成。

Android zone2 使用 **GKI split boot**：`BOARD_BUILD_GKI=true`，header v4，
`boot.img`（GKI kernel）+ `init_boot.img`（generic ramdisk）+
`vendor_boot.img`（vendor ramdisk，包含 `first_stage_ramdisk/fstab` 和
vendor modules）。非 A/B 由 `BoardConfig.mk` 的 `AB_OTA_*` 覆盖保持单 slot。

`update-android-zone2.sh` 分别解包三个镜像：kernel 写成
`zone2-android14-Image`，init_boot ramdisk 写成
`zone2-android14-ramdisk`，vendor_boot ramdisk 写成
`zone2-android14-vendor-ramdisk`；zone2 config 有两个 module（vendor 在前，
init 紧随其后的 512 字节对齐地址），并写入嵌套 GPT 的 boot/init_boot/
vendor_boot/super。preflight 会检查 vendor ramdisk 的
`first_stage_ramdisk/fstab`、modules.load 文件完整性、init ramdisk 的
`init`、DTB 的 `force_normal_boot=1`、双 ramdisk 窗口以及 fake dclk 节点。

非 A/B 的 super 必须按 AOSP 块设备布局落盘：`super.img` 是 sparse 文件，
写入分区前先 `simg2img`；解 sparse 后 `+0x1000` 是 primary geometry，
`+0x3000` 是 metadata slot 0。preflight 用 `lpdump` 解析 raw super，并校验
逻辑分区名与新的 vendor_boot fstab 一致（无 `slotselect`、无 `_a/_b`）。
不能把旧 A/B boot 与新 non-A/B super 混用。

zone2 的 metadata 分区只有 16 MiB。F2FS 至少需要 9 个 segment
（`F2FS_MIN_SEGMENTS=9`，约 18 MiB），首次启动的 `make_f2fs` 必然失败，
因此 `sysoul_x3300` 设置 `BOARD_USE_EXT4_METADATA := true`，让 vendor
ramdisk first-stage fstab 和 `/vendor/etc/fstab.rk30board` 都使用 ext4。
`update-android-zone2.sh` 对已有 Android 产物也会把两份 fstab 里的
`/metadata` 改成 ext4，并把 16 MiB metadata 分区预格式化为无 journal 的
ext4 镜像；preflight 检查 ext4 superblock magic。

zone2 的 virtio-blk 设备名是平台名，不是 `vda`。DTB 必须写
`androidboot.boot_devices=ffa70000.virtio_mmio,ffa90000.virtio_mmio`；
`PRODUCT_BOOT_DEVICE` 也保持同一组值。Android first-stage 只为 boot device
创建 `/dev/block/by-name/*`，写成 `vda` 会让 `/dev/block/by-name/super`
不存在，init 在读取 super 之前就 `reboot --bootloader`。preflight 会校验
DTB、zone2 config 的 blk 地址和 BoardConfig 三者一致。

zone0 启动时由 `zone0-net.service` 建 bridge/tap，`hvisor-virtio.service`
启动 virtio backend；`wait-virtio-ready.sh` 等 virtio 设备就绪，并按
journal 里的 pty 编号为 zone1/zone2 各启动一个 console reader（避免 guest
console 背压），然后 touch `/run/hvisor-virtio.ready`。随后
`hvisor-dclk.service` 用 `clkset` 把 root 侧真实 `dclk_vop3` 设为
62,526,316 Hz，`hvisor-zones.service` 再幂等启动 zone1/zone2（启动 zone1
前先对 `/dev/disk/by-partlabel/zone1_data` 执行 `e2fsck -p/-fy`，避免
virtio-blk 上的 ext4 journal recovery 耗时几十秒），最后由
`zone0-dhcp.service`（dnsmasq）按 MAC 固定分配 `192.168.255.3`（zone1）和
`192.168.255.4`（zone2）。`hvisor-gpu-rebind.service` 在 zone2 首次 GPU
probe 失败时自动 rebind（§7.6）。

## 重要约束

- **hvisor-tool 不再单独 clone**：源码位于 `hvisor/hvisor-tool`；
- 当前 hvisor `dev` 的 ABI 是 `MAX_ZONE_NUM=16`、`MAX_DEVS=128`、
  `CONFIG_MAGIC_VERSION=0x7`；hvisor-tool 的 `MAX_DEVS`/magic 已匹配；
- 旧 Firefly repo 需要 Python 2.7；Dockerfile 已把 `/usr/bin/python`
  指到 Python 2.7；
- `boot.cmd` 里的 `mmc 0:5` 对应 `inputs/parameter.txt` 中固定的 `hvisor_boot`（GPT 第 5 分区）；改分区布局时必须同步修改，`preflight.py` 会校验二者一致；
- Android 14 与 Linux 共用同一个 `hvisor-builder:22.04` 镜像，由
  `run-android.sh` 在容器内编译；产物在 `android-out/`，由 `package.sh`
  消费；
- rootfs 由 `make-rootfs.sh` 从 `sdk_origin` 的 Debian 12 base 生成；
- 这是一版可审查的脚手架，第一次实际构建后需要按 SDK 的真实产物路径修正。
