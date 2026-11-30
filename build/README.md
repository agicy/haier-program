# Build container（Ubuntu 22.04.5）

这套文件是 hvisor / Linux 6.1 SDK 的构建脚手架。构建代码统一放在
`program/build/`，SDK 原始目录不在这里修改。

## 前置条件

- Docker 可用；
- `~/data/haier/linux61_sdk` 已解压（只读 lower）；
- `~/data/haier/hvisor` 已 clone，且 `hvisor-tool` 是 monorepo 内的目录；
- `hvisor-tool/cJSON` 子模块已初始化；
- `~/data/haier/out` 用于接收最终产物；
- 模型目录默认 `~/workspace/rkllm-deploy/models`，可用 `MODEL_DIR` 覆盖；
- 宿主机有 `fuse-overlayfs` 或可用的 `sudo mount -t overlay`。

## 使用

```bash
cd ~/data/haier/program/build
./run.sh
```

第一次会先 `docker build`。容器内始终是构建用户（UID/GID 与宿主一致），
不会用 root 编译。

SDK 以 host-side overlay 方式挂载：

```text
lowerdir = ~/data/haier/linux61_sdk
upperdir = program/build/overlay/upper
workdir  = program/build/overlay/work
merged   = program/build/overlay/merged
```

容器里看到的是 `merged`；对源码目录的写操作只落进 `upper/`，lower 保持只读。

## 构建内容

`build-in-container.sh` 目前做：

1. hvisor monorepo：`make all BID=aarch64/sysoul_x3300-scmi`
2. Linux 6.1 kernel：out-of-tree `O=/work/kernel-build`
3. hvisor-tool：从 `hvisor/hvisor-tool` 构建 `hvisor` 和 `hvisor.ko`
4. U-Boot：out-of-tree `O=/work/uboot-build`
5. 生成 `boot.scr`
6. 收集 `hvisor.bin`、DTB、`Image`、hvisor-tool、模型、三 zone 网络脚本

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
./make-rootfs.sh
```

输入：

- `~/data/haier/sdk_origin/linux61/rootfs/Debian12-Xfce_rootfs_v1.2-73_20260130.7z`
- `out/hvisor-tool/`、`out/boot/`、`out/hvisor_boot-tree/`（Android zone2）
- `out/model/`、`out/rootfs/zone1-python/`
- `~/workspace/rkllm-deploy/zone1-bundle/demo_Linux_aarch64/lib/librkllmrt.so`
  （可用 `RKLLM_LIB` 覆盖）

产物：

```text
out/rootfs/zone0_rootfs.img   8 GiB
out/rootfs/zone1_rootfs.img  12 GiB
out/hvisor_boot.ext4         512 MiB
```

脚本只把新增的 `/opt/hvisor`、`/opt/rkllm-web`、Python 包和 systemd
unit 写入 base 镜像，base 自身保留原来的属主；整个过程不需要 root。
`make-hvisor-boot.sh` 会再刷新 zone1 initramfs/DTB 的 initrd 窗口。

Android zone2 有一个容易混淆的点：该 product 是 GKI，`TARGET_NO_KERNEL=true`，
Android 的 `boot.img` 来自 GKI APEX 的预编译镜像（kernel 约 35.3 MB），
**不包含** `sysoul_x3300.config` 里的 virtio 选项。hvisor-tool 实际加载的是
kernel-6.1 构建出的 vendor `Image`（约 36.0 MB，`PRODUCT_OUT/kernel`），
由 `update-android-zone2.sh` 写入 `out/hvisor_boot-tree/zone2-android14-Image`
并同步到 zone0 rootfs 的 `/opt/hvisor/`。preflight 会检查这个 Image 是否包含
`virtio_mmio`/`virtio_blk`/`virtio_console`。

zone0 启动时由 `zone0-net.service` 建 bridge/tap，`hvisor-virtio.service`
启动 virtio backend 并等待 `/run/hvisor-virtio.ready`，`hvisor-zones.service`
再幂等启动 zone1/zone2，最后由 `zone0-dhcp.service`（dnsmasq）按 MAC
固定分配 `192.168.255.3`（zone1）和 `192.168.255.4`（zone2）。

## 重要约束

- **hvisor-tool 不再单独 clone**：源码位于 `hvisor/hvisor-tool`；
- 当前 hvisor `dev` 的 ABI 是 `MAX_ZONE_NUM=16`、`MAX_DEVS=128`、
  `CONFIG_MAGIC_VERSION=0x7`；hvisor-tool 的 `MAX_DEVS`/magic 已匹配；
- 旧 Firefly repo 需要 Python 2.7；Dockerfile 已把 `/usr/bin/python`
  指到 Python 2.7；
- `boot.cmd` 里的 `mmc 0:5` 是示例分区号，必须按实际 GPT 修改；
- Android 14 不在这套 Linux 构建容器里编译；它有自己的 175G 源码和产物，
  应单独构建，只把 Android 镜像放进最终交付；
- rootfs 由 `make-rootfs.sh` 从 `sdk_origin` 的 Debian 12 base 生成；
- 这是一版可审查的脚手架，第一次实际构建后需要按 SDK 的真实产物路径修正。
