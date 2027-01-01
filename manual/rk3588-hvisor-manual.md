# RK3588 hvisor 多 zone 部署手册

| 项目 | 内容 |
|---|---|
| 适用硬件 | sysoul_x3300 / RK3588，128GB eMMC |
| 系统 | zone0 Linux + zone1 AI Linux + zone2 Android 14 + RT-Thread AMP |
| 状态 | 当前系统可用 |

> 本手册以“单 eMMC、无 TF 卡、hvisor 多 zone + RT-Thread AMP”为目标。所有 IP、串口、设备名均为示例，部署时替换为现场值；不要把密钥、密码、序列号写入手册。

## 目录

1. [概述](#1-概述)
2. [版本与硬件](#2-版本与硬件)
3. [总体架构](#3-总体架构)
4. [分区方案](#4-分区方案)
5. [启动链](#5-启动链)
6. [编译与产物](#6-编译与产物)
7. [烧写与首次部署](#7-烧写与首次部署)
8. [zone0：根 Linux](#8-zone0根-linux)
9. [zone1：AI Linux](#9-zone1ai-linux)
10. [zone2：Android guest](#10-zone2android-guest)
11. [RT-Thread AMP](#11-rt-thread-amp)
12. [Web 与 API](#12-web-与-api)
13. [升级、回滚与恢复](#13-升级回滚与恢复)
14. [故障排查](#14-故障排查)
15. [已知限制](#15-已知限制)
16. [附录](#16-附录)
17. [端到端操作流程](#17-端到端操作流程)

---

## 1. 概述

### 1.1 目标

在一块 RK3588 板卡上，用 hvisor 同时运行：

- **zone0**：根 Linux，负责硬件、hvisor-tool、存储和网络；
- **zone1**：AI Linux，运行 RKNN/RKLLM、MiniCPM4 和 Web 服务；
- **zone2**：Android guest，独立系统盘 + userdata；
- **AMP**：PMU Cortex-M0 上的 RT-Thread，串口输出。

不使用 TF 卡，所有系统、数据、Android 镜像都在 eMMC。

### 1.2 读者

面向负责板卡部署、系统集成和现场维护的工程师。默认读者熟悉 U-Boot、Linux、分区和串口。

### 1.3 术语

| 术语 | 含义 |
|---|---|
| zone0 | hvisor 的根 Linux |
| zone1 | Linux AI guest |
| zone2 | Android guest |
| AMP | 非对称多处理；本方案指 PMU MCU 上的 RT-Thread |
| hvisor_boot | 存放 hvisor/DTB/kernel/boot.scr 的启动分区 |
| userdata | Android 的 `/data`，独立于 Android 系统盘 |

---

## 2. 版本与硬件

### 2.1 硬件

- RK3588 / sysoul_x3300；
- 128GB eMMC；
- 调试串口：按板卡实际接线；
- AMP 串口：UART5 M0，GPIO4_D4/D5（SD CMD/CLK），默认 1,500,000 8N1。

### 2.2 软件基线

| 组件 | 版本/分支 |
|---|---|
| Linux host SDK | Linux 6.1 SDK |
| hvisor | `luanlai/haier` @ `e92d73ae`（base `origin/dev` `b9988e31`；MAX_ZONE 16 / MAX_DEVS 128 / magic 7） |
| hvisor-tool | 与 hvisor 匹配的 monorepo 分支，ABI 必须一致 |
| U-Boot | SDK 2017.09；`CONFIG_AMP`/`CONFIG_ROCKCHIP_AMP`；`CONFIG_BOOTDELAY=5` |
| zone0/zone1 | Debian 12，rootfs ro + full-root overlay；Linux 6.1.118 |
| Android | Android 14（SDK 34 / GKI；zone2 kernel 6.1.99；non-A/B） |
| AMP | RT-Thread `rk3588-mcu`；`amp.img` 112,128 B |
| AI | MiniCPM4-0.5B W8A8；RKLLM 1.3.0；rknpu 0.9.8 |
| Web | Python 3.11 + Flask + gunicorn；静态前端，无 Node 运行时 |

> hvisor/hvisor-tool 使用 `luanlai/haier` 的固定 commit；分支会移动，构建前按 `program/inputs.md` 的 pin 更新。

---

## 3. 总体架构

```text
U-Boot (eMMC)
  └─ hvisor.bin + board DTB
       ├─ zone0: Debian 12 root Linux
       │    └─ hvisor-tool / hvisor.ko
       ├─ zone1: Debian 12 + RKNN/RKLLM
       │    ├─ MiniCPM4-0.5B (/opt/rkllm-web/models)
       │    ├─ Python Flask + gunicorn (/api/chat, /api/status, /api/metrics)
       │    └─ 静态前端 public/ + OpenAI 兼容 SSE
       ├─ zone2: Android
       │    ├─ vda: 8GiB 系统 raw（嵌套 GPT）
       │    └─ vdb: 8GiB userdata（zone2_data GPT）
       └─ AMP: PMU M0 RT-Thread
            └─ amp 分区 + UART5
```

- hvisor-tool 负责向 zone1/zone2 暴露 virtio-blk/console/net/SCMI；
- zone0 是唯一直接管理 eMMC 和 hvisor-tool 的 zone；
- Android 系统盘和 userdata 盘作为两个 virtio-blk 暴露。

![图 3-1 总体架构：U-Boot、hvisor、zone0/zone1/zone2 与 AMP](rk3588-hvisor-manual-assets/architecture.svg)

**图 3-1 总体架构**：zone0 负责硬件与 hvisor-tool；zone1 负责 RKNN/RKLLM 和 Web；zone2 是 Android；AMP 是 PMU M0 上的 RT-Thread。

| zone | CPU | RAM | 系统盘 | 数据盘 | 角色 |
|---|---|---|---|---|---|
| zone0 | 0–1 | 按 hvisor/板卡配置 | 8GiB rootfs | 8GiB data | root Linux、hvisor-tool、eMMC |
| zone1 | 4–7 | 约 8GiB | 12GiB rootfs | 16GiB data | AI Linux、RKNN/RKLLM、Web |
| zone2 | 2–3 | 按 hvisor/板卡配置 | 8GiB Android 系统 raw | 8GiB userdata | Android guest |
| AMP | PMU M0 | TCM/DDR | 16MiB amp | — | RT-Thread、UART5 |

> RAM 的最终值以 hvisor zone 配置和板卡实际内存为准；上表 CPU 分配是当前方案，现场可按负载调整。

---

## 4. 分区方案

### 4.1 三个系统盘 + 三个数据盘

| zone | 系统盘 | 数据盘 |
|---|---:|---:|
| zone0 Linux | zone0_rootfs 8GiB | zone0_data 8GiB |
| zone1 Linux | zone1_rootfs 12GiB | zone1_data 16GiB |
| zone2 Android | zone2_android 8GiB（嵌套 GPT，无 userdata） | zone2_data 8GiB（GPT userdata） |
| 公共 | hvisor_boot 512MiB + amp 16MiB + bootloader 20MiB | — |
| spare | 58.7GiB 不分配 | — |

合计约 **60.53GiB**；128GB eMMC 可用约 119.24GiB。

### 4.2 Host GPT

| # | 分区 | 起始 (MiB) | 结束 (MiB) | 大小 | 内容 |
|---|---|---:|---:|---:|---|
| 0 | loader 裸区 | 0 | 4 | 4 MiB | Rockchip loader |
| 1 | security | 4 | 8 | 4 MiB | 安全启动/密钥，可选 |
| 2 | uboot | 8 | 12 | 4 MiB | U-Boot（`CONFIG_AMP`/`CONFIG_ROCKCHIP_AMP`） |
| 3 | trust | 12 | 16 | 4 MiB | ATF/OP-TEE、SMC/PSCI |
| 4 | misc | 16 | 20 | 4 MiB | host BCB/reboot reason |
| 5 | hvisor_boot | 20 | 532 | 512 MiB | ext4；hvisor.bin、DTB、Image、zone1 kernel/DTB、boot.scr |
| 6 | amp | 532 | 548 | 16 MiB | `amp.img` |
| 7 | zone0_rootfs | 548 | 8,740 | 8 GiB | Debian 12，ro |
| 8 | zone0_data | 8,740 | 16,932 | 8 GiB | ext4；full-root overlay upper/work |
| 9 | zone1_rootfs | 16,932 | 29,220 | 12 GiB | Debian 12，ro |
| 10 | zone1_data | 29,220 | 45,604 | 16 GiB | ext4；overlay、日志 |
| 11 | zone2_android | 45,604 | 53,796 | 8 GiB | Android 系统 raw；嵌套 GPT；无 userdata |
| 12 | zone2_data | 53,796 | 61,988 | 8 GiB | GPT，一个 userdata 分区 |
| 13 | spare | 61,988 | ~122,102 | 58.7 GiB | eMMC over-provisioning/OTA/扩容 |

![图 4-1 Host eMMC GPT：启动分区、三个系统盘、三个数据盘与 spare](rk3588-hvisor-manual-assets/partition-host.svg)

- GPT 1MiB 对齐；分区名使用 `by-partlabel`；实际偏移以 `sgdisk`/`parted` 结果为准。
- `hvisor_boot` 使用 ext4，不长期 rw 挂载；更新前手动备份。
- Android 的 `security/uboot/trust` 属于 host bootloader，不放进 zone2 系统盘。

### 4.3 zone2_android 系统盘（8GiB，嵌套 GPT）

| 分区 | 起始 (MiB) | 结束 (MiB) | 大小 |
|---|---:|---:|---:|
| reserved（host bootloader 不放入 guest） | 0 | 16 | 16 MiB |
| misc | 16 | 20 | 4 MiB |
| dtbo | 21 | 25 | 4 MiB |
| vbmeta | 26 | 27 | 1 MiB |
| boot | 28 | 92 | 64 MiB |
| recovery | 93 | 189 | 96 MiB |
| backup | 190 | 574 | 384 MiB |
| cache | 575 | 959 | 384 MiB |
| metadata | 960 | 976 | 16 MiB（ext4） |
| frp | 977 | 978 | 1 MiB |
| baseparamer | 979 | 980 | 1 MiB |
| super | 981 | 4093 | 3112 MiB（3.04 GiB，raw LP） |
| init_boot | 4100 | 4104 | 4 MiB |
| vendor_boot | 4105 | 4136 | 32 MiB |
| free | 4136 | 8192 | 约 4.06 GiB |

![图 4-2 Android 系统盘与独立 userdata 盘](rk3588-hvisor-manual-assets/partition-android.svg)

- 不含 userdata；userdata 在 `zone2_data` 的 vdb。
- `/metadata` 留系统盘，FBE 密钥目录为 `/metadata/vold/metadata_encryption`。
- `super.img` 约 2.0GB（sparse），写入分区前 `simg2img` 成约 3.0GiB raw LP；系统盘 8GiB 中约 4.06GiB 未分配，可留给 super 增长。
- 固定分区 + reserved 约 4.0GiB；不含 host security/uboot/trust。

### 4.4 zone2_data（8GiB）

- GPT，一个 `userdata` 分区；
- Android fstab 使用 `/dev/block/vdb1`；
- recovery fstab 同步；
- SELinux `file_contexts` 增加（该改动位于 Android SDK 的 SELinux 目录，当前 `sdk-patches/android14/` 未收录此文件；重新解压 SDK 后需手工确认或补进 `sdk-patches`）：
  ```text
  /dev/block/vdb1 u:object_r:userdata_block_device:s0
  ```
- hvisor-tool zone2 配两个 virtio-blk：vda 系统盘、vdb userdata。

> `fs_mgr` 可以接受整块裸设备，但工程上使用第二块 GPT 的 userdata 分区，避免 by-name、SELinux、vold/checkpoint 的边界问题。

---

## 5. 启动链

### 5.1 U-Boot

- 从 eMMC 启动：SPL（在引导区 loader 中）加载 `uboot` 分区的 4 MiB FIT（`uboot.img`，双份 U-Boot），U-Boot 再按默认 `bootcmd` 启动；
- `hvisor_boot`（GPT 第 5 分区）根目录放 `boot.scr`；`parameter.txt` 必须把该分区标为 `bootable`：`0x00100000@0x0000a000(hvisor_boot:bootable)`；
- U-Boot 编译期 `bootcmd` 是 Rockchip 默认的 `RKIMG_BOOTCOMMAND`：`boot_android ${devtype} ${devnum}; boot_fit; bootrkp; run distro_bootcmd;`。`distro_bootcmd` 通过 `part list mmc 0 -bootable` 扫描标记为 bootable 的分区，在 `hvisor_boot` 找到 `boot.scr` 后 `source` 执行（`boot.scr` 内即 §5.2 的加载命令）；
- `CONFIG_BOOTDELAY=5`：串口打印 `Hit key to stop autoboot('CTRL+C'): 5`，5 秒内按键（Ctrl+C）进 U-Boot prompt，否则执行 `bootcmd`；
- 本构建未启用持久化环境（`CONFIG_ENV_IS_NOWHERE=y`），每次启动都打印 `Using default environment`；若串口看到旧环境变量覆盖 `bootcmd`/`bootdelay`，`env default -a` 即可（不需要/不能 `saveenv`）；
- 如果 GPT 里没有任何 bootable 分区（例如用不带 `:bootable` 的 `parameter.txt` 重建过 GPT），`distro_bootcmd` 只会尝试扫描分区 1（`security`，无文件系统），随后 `boot_android`/`boot_fit`/`bootrkp`/PXE 都失败并停在 `=>` prompt，**不会加载 `boot.scr`**。修复见 §7.7。

### 5.2 地址

| 项 | 地址 |
|---|---:|
| board DTB（`sysoul_iron.dtb`） | `0x00400000` |
| hvisor.bin | `0x00500000` |
| zone0 DTB（`zone0.dtb`） | `0x21000000` |
| zone0 kernel（`Image`） | `0x21400000` |
| zone0 initramfs（`zone0-initramfs.cpio.gz`） | `0x24000000` |
| zone1 initramfs（hvisor-tool 加载） | `0x34000000` |
| zone2 vendor/init ramdisk（hvisor-tool 加载） | `0x5b000000`（vendor 在前，init 在 512B 对齐之后） |
| AMP 固件 | `0x07b00000` |
| AMP RPmsg 预留 | `0x07c00000–0x08100000` |

![图 5-1 启动链与内存地址：U-Boot → hvisor → zone0 → hvisor-tool → zone1/zone2](rk3588-hvisor-manual-assets/boot-memory.svg)

- `bootm 0x500000 - 0x400000` 把 board DTB 交给 hvisor；
- zone0 DTB/kernel/initramfs 必须在 `0x21000000/0x21400000/0x24000000`；
- AMP 固件和 RPmsg 区域必须从 Linux/hvisor 内存中保留。

启动命令示例（当前 `out/boot/boot.cmd`，`hvisor_boot` 为 GPT 第 5 分区）：

```text
ext4load mmc 0:5 0x500000 hvisor.bin
ext4load mmc 0:5 0x400000 sysoul_iron.dtb
ext4load mmc 0:5 0x21000000 zone0.dtb
ext4load mmc 0:5 0x21400000 Image
ext4load mmc 0:5 0x24000000 zone0-initramfs.cpio.gz
bootm 0x500000 - 0x400000
```

### 5.3 AMP

- U-Boot `amp_cpus_on()` 按名字 `"amp"` 读取 `amp` 分区；
- `fit_standalone_release()` 释放 PMU M0；
- 需要 `CONFIG_AMP`、`CONFIG_ROCKCHIP_AMP`、`CONFIG_ROCKCHIP_SMCCC`、`RKIMG_BOOTLOADER`。

---

## 6. 编译与产物

![图 6-1 各组件编译产物与依赖关系](rk3588-hvisor-manual-assets/build-flow.svg)

### 6.1 hvisor

```bash
cd ~/data/haier/hvisor
# luanlai/haier 已固定到 e92d73ae；升级分支后同步重编 hvisor-tool
git checkout e92d73aef24cfd77401bceb8542589a6afc3d6ab
make BID=aarch64/sysoul_x3300 defconfig
make all BID=aarch64/sysoul_x3300
```

产物：`target/aarch64-unknown-none/release/hvisor.bin`。

### 6.2 hvisor-tool

```bash
cd ~/data/haier/hvisor
make -C hvisor-tool all ARCH=arm64 LOG=LOG_INFO \
  KDIR=~/data/haier/linux61_sdk/kernel-6.1 \
  VIRTIO_SCMI=y OUTPUT_DIR=~/data/haier/out/hvisor-tool
```

产物：`out/hvisor-tool/hvisor`、`out/hvisor-tool/hvisor.ko`。hvisor 与 hvisor-tool 的 magic/MAX_DEVS 必须一致；也可以直接运行 `program/build/run.sh`，脚本会在容器内完成这两步。

### 6.3 AMP

由 `program/build/make-amp.sh` 从 Linux SDK 自带的 RT-Thread 源码（`rtos/bsp/rockchip/rk3588-mcu` + `common` + `hal/`）编译并打包：

```bash
~/data/haier/program/build/make-amp.sh
```

由 `hvisor-builder:22.04` 镜像内置的 `arm-none-eabi` GCC 与 `scons` 编译（`run.sh` 在容器内调用 `make-amp.sh`）；宿主机不需要安装工具链。

产物：`out/final/Image/amp.img`（当前 112,128 B，uImage FIT，load 0x07b00000）。未签名；若板端强制 FIT 签名，需要 SDK 的 key/sign_tool。

### 6.4 MiniCPM4 模型

- 模型：`MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm`
- 大小：604,863,980 B（约 577MiB）
- SHA-256：`544c1a1845e789ee49e518eb3ec6a811ba89f97d42bea1215bcf5048a3b89e07`
- 位置：zone1 rootfs 的 `/opt/rkllm-web/models/`（由 `make-rootfs.sh` 写入）
- 转换：`openbmb/MiniCPM4-0.5B` + RKLLM toolkit 1.3.0，CPU，W8A8，`num_npu_core=3`，`optimization_level=0`，`max_context=2048`

### 6.5 rootfs

- zone0：Debian 12 + hvisor-tool/hvisor.ko + 工具；
- zone1：Debian 12 + RKNN/RKLLM + Python/Flask+gunicorn + vendor 库 + kernel modules；
- rootfs ro；日志/运行时数据放 data；
- full-root overlay upper 在 data；
- 模型随 zone1 rootfs 部署（`/opt/rkllm-web/models/`）；前端无 Node/devDependencies。

### 6.6 U-Boot 与 boot.scr

```bash
cd <SDK>/u-boot
make sysoul_x3300_defconfig
# 合并 AMP 配置（rk-amp.config，由 build-in-container.sh 追加并 olddefconfig）
scripts/kconfig/merge_config.sh .config configs/rk-amp.config
# 确认：CONFIG_BOOTDELAY=5；CONFIG_CMD_EXT4；CONFIG_AMP / CONFIG_ROCKCHIP_AMP
make -j$(nproc)
COMPRESSION=gzip make u-boot.itb
```

- `uboot.img` 是 4 MiB 双份 U-Boot FIT（`u-boot.itb` 写 0 和 2 MiB 偏移）；`trust.img` 由 `trust_merger` 用 SDK/rkbin 的 BL31/OP-TEE 生成；`misc.img` 为 4 MiB 清零 BCB。
- **U-Boot DTS**：`u-boot/arch/arm/dts/rk3588-sysoul_x3300.dts` 的 `chosen { u-boot,spl-boot-order = &sdhci, &spi_nand, &spi_nor; }` 让 SPL 只从 eMMC 启动、不探测已禁用的 TF 卡槽（TF 卡槽与 UART5 M0 共用 GPIO4_D4/D5）。改后需重编 SPL 与 U-Boot。
- **MiniLoaderAll.bin**：由 rkbin DDR init + USB plug + 本树 U-Boot SPL 经 `scripts/spl.sh`/`boot_merger` 生成（`build-in-container.sh`）。**不要传 `--tpl`**：本树 `tpl/u-boot-tpl.bin` 只是约 1 KiB 的 tiny TPL，`spl.sh` 会用它替换 rkbin FlashData 的 DDR init，生成无法拉起 DRAM 的 loader（358,848 B，2026-12-29 的故障版本）。正确的 loader 必须 ≥ 400,000 B 且包含 `ddr-v1.`（当前 510,400 B），`preflight.py` 与烧录脚本都会校验。
- `boot.cmd`（`hvisor_boot` 为 GPT 第 5 分区）：

  ```text
  ext4load mmc 0:5 0x500000 hvisor.bin
  ext4load mmc 0:5 0x400000 sysoul_iron.dtb
  ext4load mmc 0:5 0x21000000 zone0.dtb
  ext4load mmc 0:5 0x21400000 Image
  ext4load mmc 0:5 0x24000000 zone0-initramfs.cpio.gz
  bootm 0x500000 - 0x400000
  ```
- 生成 `boot.scr`（必须用本树 `tools/mkimage`）：
  ```bash
  mkimage -A arm64 -T script -C none -n "hvisor boot" -d boot.cmd boot.scr
  ```
- **U-Boot 如何找到 `boot.scr`**：本 U-Boot 的默认 `bootcmd` 是 Rockchip 的 `RKIMG_BOOTCOMMAND`（`boot_android ...; boot_fit; bootrkp; run distro_bootcmd;`），其中 `distro_bootcmd` 用 `part list mmc 0 -bootable` 找可启动分区并在其根目录查找 `boot.scr`。因此 `parameter.txt` 必须把 `hvisor_boot` 标为 bootable：`0x00100000@0x0000a000(hvisor_boot:bootable)`（`inputs/parameter.txt` 已包含）；GPT 由 `update.img` 里的 `parameter.txt`（`UF`）或 `upgrade_tool DI -p parameter.txt` 生成。若 `hvisor_boot` 没有 bootable 标志，U-Boot 不会扫描第 5 分区，会停在 `=>` prompt。
- `CONFIG_BOOTDELAY=5`：串口打印 `Hit key to stop autoboot('CTRL+C'): 5`，5 秒内按键进 prompt，否则执行 `bootcmd`。
- 本构建未启用持久化环境（`CONFIG_ENV_IS_NOWHERE=y`），每次启动打印 `Using default environment`；若旧环境变量覆盖 `bootcmd`/`bootdelay`，`env default -a` 即可。

### 6.7 Linux kernel（zone0/zone1）

```bash
cd <SDK>/kernel-6.1
make ARCH=arm64 sysoul_x3300_defconfig
# 确认：
# CONFIG_ARM_SCMI_PROTOCOL=y
# CONFIG_ARM_SCMI_TRANSPORT_VIRTIO=y
# CONFIG_COMMON_CLK_SCMI=y / CONFIG_RESET_SCMI=y / CONFIG_ARM_SCMI_POWER_DOMAIN=y
# CONFIG_VIRTIO_MMIO=y / CONFIG_VIRTIO_BLK=y
make ARCH=arm64 Image dtbs modules -j$(nproc)
```

- zone0：`sysoul_iron.dtb`、`zone0.dtb`；
- zone1：`zone1-linux-npu.dtb`（RKLLM/NPU）和/或 Android 对应 DTB；
- 产物 `Image`、DTB、`modules` 放进 `hvisor_boot` 或 rootfs 的 `/lib/modules`；
- 如果改内核，`hvisor.ko` 必须用同一内核重新编译。

### 6.8 Android guest（Android 14 / GKI）

```bash
cd ~/data/haier/android14_sdk
source build/envsetup.sh
lunch sysoul_x3300-userdebug
./build.sh -AKC -d rk3588-sysoul_x3300
```

- 基线为 Android 14（SDK 34，build `UQ1A.240205.004.B1`），zone2 使用 GKI split boot：header v4 的 `boot.img` + `init_boot.img` + `vendor_boot.img`。
- 非 A/B、单 slot：`BOARD_USES_AB_IMAGE=false`、`AB_OTA_UPDATER=false`；`super.img` 是 sparse，写入分区前由 `simg2img` 转成 raw LP，不是 A/B 的 `_a/_b` 分区。
- 主要产物：`boot.img`、`init_boot.img`、`vendor_boot.img`、`super.img`、`dtbo.img`、`vbmeta.img`、`baseparameter.img`、`kernel`、`resource.img`、`parameter.txt`。SDK `rockdev` 仍会产出 `recovery.img`/`vendor_dlkm.img`，但当前 zone2 装配不写 recovery；嵌套 GPT 的 `recovery`/`backup`/`cache` 保留为空，`vendor_dlkm` 作为 super 逻辑分区。
- `vendor_boot` 的 `first_stage_ramdisk/fstab.rk30board` 负责 first-stage 挂载；`init_boot` 提供 generic ramdisk。
- `androidboot.boot_devices=ffa70000.virtio_mmio,ffa90000.virtio_mmio`，Android 侧 `/data` 是 `/dev/block/vdb1`；metadata 分区固定 16 MiB，预格式化为 ext4。
- 生成后的镜像由 `program/build/update-android-zone2.sh` 写入 8GiB `zone2_android` 的嵌套 GPT；**不含 userdata**，userdata 单独放 `zone2_data`。

### 6.9 前端

- 前端在 `public/`，是原生 HTML/CSS/JS，**不需要编译**；
- Flask `static_folder` 直接服务，不需要 Node、npm、dist；
- 前端没有 Node/devDependencies；模型随 zone1 rootfs 部署在 `/opt/rkllm-web/models/`。

### 6.10 update.img 与分区镜像

- `update.img` 由 `make-deploy.sh` 用 Rockchip `rkImageMaker -RK3588 MiniLoaderAll.bin update.tmp.img update.img` 打包；`package-file` 只含最小启动链（8 个条目）：
  ```text
  package-file    package-file
  bootloader      MiniLoaderAll.bin
  parameter       parameter.txt
  trust           Image/trust.img
  uboot           Image/uboot.img
  misc            Image/misc.img
  hvisor_boot     hvisor_boot.ext4
  amp             Image/amp.img
  ```
- 当前 `update.img` 为 550,595,146 B（525.1 MiB）；**不含**六个大直刷盘（`zone0/zone1 rootfs+data`、`zone2_android`、`zone2_data`，逻辑大小约 60 GiB）。
- 分区直刷用 `program/build/flash-full-deploy.sh`（`upgrade_tool WL <LBA> <img>` + `UL` loader），或在运行中的 root Linux 用 `dd` 按 `by-partlabel` 写入；LBA 以 `parameter.txt` 为准。
- 两种烧录方式的完整流程、Loader/Maskrom 处理、校验和故障对照见 §7。

---

## 7. 烧写与首次部署

本章是烧录与首次上电的完整流程，分为 **update.img**（最小整包，只更新启动链）和 **direct**（11 个分区全量烧录）两条路径，以及 Loader/Maskrom 模式处理、首次启动验证和 Android GPU rebind 绕过。三个烧录辅助脚本都在 `program/build/`：

| 脚本 | 用途 |
|---|---|
| `flash-update-img.sh` | 烧 `deploy/update.img`（loader + GPT + trust/uboot/misc + hvisor_boot + amp）；Loader 直接 `UF`，Maskrom 先 `DB` 好 loader |
| `flash-full-deploy.sh` | direct 烧录：`WL` 11 个分区 + `UL` loader；支持 `--write-parameter`、`--skip-loader`、`--verify-checksums` |
| `rebind-gpu.sh` | zone2 Android GPU 首次 probe 失败时的临时绕过（SSH 到 zone0 向 zone2 console 注入 rebind） |

> 两条路径都依赖 `deploy/parameter.txt` 的 LBA 与 `deploy/bootloader/MiniLoaderAll.bin`。`parameter.txt` 必须把 `hvisor_boot` 标为 `bootable`（`0x00100000@0x0000a000(hvisor_boot:bootable)`），U-Boot 的 `distro_bootcmd` 才会扫描它并加载 `boot.scr`（见 §5.1、§6.6）。

### 7.1 烧录制品与校验

`program/build/package.sh` 结束后的产物在 `~/data/haier/deploy/`：

```text
deploy/
├── update.img / update.img.md5       # 最小整包（RKFW，8 个 entry）
├── MiniLoaderAll.bin                 # 与 bootloader/MiniLoaderAll.bin 相同
├── hvisor_boot.ext4                  # 与 boot/hvisor_boot.ext4 相同（package-file 根目录引用）
├── bootloader/{MiniLoaderAll.bin,trust.img,uboot.img,misc.img}
├── boot/{hvisor_boot.ext4,amp.img}
├── direct/{zone0_rootfs.img,zone0_data.img,zone1_rootfs.img,zone1_data.img,zone2_android.img,zone2_data.img}
├── Image/                            # 打包中间镜像副本（trust/uboot/misc/hvisor_boot/amp/parameter）
├── checksums.sha256 / direct-checksums.sha256 / checksums.all.sha256
├── direct-sizes.txt / package-file / parameter.txt
├── preflight.log
└── flash-*.log                       # 每次烧录的日志（脚本生成）
```

校验命令：

```bash
cd ~/data/haier/deploy
md5sum -c update.img.md5                   # 快（525 MiB）
sha256sum -c checksums.all.sha256          # 慢（直刷盘 ~60 GiB），可选
head -n 1 preflight.log                    # 期望：PREFLIGHT: ... 0 failures
```

`update.img` 的 8 个条目（`upgrade_tool SFI update.img`）：

| EntryNo | 文件 | 目标 | 大小 |
|---:|---|---|---:|
| 0 | `package-file` | — | 251 |
| 1 | `MiniLoaderAll.bin` | eMMC loader | 510,400 |
| 2 | `parameter.txt` | `parameter`（GPT） | 614 |
| 3 | `trust.img` | `trust` | 4 MiB |
| 4 | `uboot.img` | `uboot` | 4 MiB |
| 5 | `misc.img` | `misc` | 4 MiB |
| 6 | `hvisor_boot.ext4` | `hvisor_boot` | 512 MiB |
| 7 | `amp.img` | `amp` | 112,128 |

**Loader 关键点**：`MiniLoaderAll.bin` 必须包含 rkbin DDR init firmware（大小 ≥ 400,000 B，且包含字符串 `ddr-v1.`）。2026-12-29 的旧 loader（358,848 B，md5 `db001f9a4f71b0cfb32b501892940630`）错误地用了 `--tpl`，丢掉 DDR init firmware，`UL` 写入后冷启动会直接落回 Maskrom、UART2 无输出。当前 loader（510,400 B，md5 `e2e0458f02a72255632814ea32067c7a`）已修复；`preflight.py`、`flash-update-img.sh`、`flash-full-deploy.sh` 都会校验并拒绝该坏 md5 或缺少 DDR init 的 loader（`--allow-unknown-loader` 仅用于跳过非坏 md5 的 DDR init 检查，慎用）。

### 7.2 工具与连接

- **upgrade_tool**：Linux SDK 自带 v2.44，位于 `~/data/haier/linux61_sdk/tools/linux/Linux_Upgrade_Tool/Linux_Upgrade_Tool/upgrade_tool`；脚本会自动探测（也可 `UPGRADE_TOOL=/path/to/upgrade_tool`）。
- **USB OTG**：板卡接 USB OTG 烧录线到主机；`upgrade_tool LD` 应看到 `Vid=0x2207,Pid=0x350b` 以及 `Mode=Loader` 或 `Mode=Maskrom`。
- **主机 USB 权限**：`upgrade_tool LD` 只读设备即可，但 `DB`/`UF`/`WL` 需要写权限；若 `LD` 能看到设备而 `DB`/`UF` 报 `Creating Comm Object failed!`，给 Rockchip USB 设备加 udev 规则（或 sudo 运行）：
  ```bash
  echo 'SUBSYSTEM=="usb", ATTR{idVendor}=="2207", MODE="0666"' | sudo tee /etc/udev/rules.d/99-rockchip-usb.rules
  sudo udevadm control --reload-rules && sudo udevadm trigger --action=change --subsystem-match=usb
  ```
- **串口**：UART2（CP2104）1500000 8N1 → 主机上通常为 `/dev/ttyUSB0`（或 `/dev/serial/by-id/usb-Silicon_Labs_CP2104_*`），例如 `picocom -b 1500000 /dev/ttyUSB0`。AMP 串口为 UART5 M0（另一路 1,500,000 8N1）。
- **网络**：主机 `192.168.255.1/24`，zone0 `192.168.255.2`，zone1 `192.168.255.3`，zone2 `192.168.255.4`（见 §17.11）。
- **断电/上电**：按现场方式（继电器/电源按钮）；`DB` 报 `check ddr`/`check usb` 时断电约 30 s 再上电重试。
- **主机依赖**：`picocom`（串口）、`sshpass`（`rebind-gpu.sh` 用），`upgrade_tool` 来自 SDK，不需要额外安装。

### 7.3 进入 Loader / Maskrom 模式

`upgrade_tool LD` 输出示例：

```text
List of rockusb connected(1)
DevNo=1	Vid=0x2207,Pid=0x350b,LocationID=19	Mode=Loader	SerialNo=
```

- **Loader 模式（推荐）**：板子已正常启动到 root Linux 时，在 UART2 的 zone0 root shell 执行 `reboot loader`，等几秒后 `LD` 显示 `Mode=Loader`。
- **Maskrom 模式（BootROM）**：loader 损坏或起不来时自动落到 BootROM Maskrom，`LD` 显示 `Mode=Maskrom`。此时必须先 `DB` 下载好的 loader 到 RAM，再 `UF`/`WL`；`flash-update-img.sh`/`flash-full-deploy.sh` 会自动做这一步。
- **经验**：
  - `DB` 报 `check usb` / `check ddr`：断电约 30 s 再上电，重试；
  - `UL` 报 `Test Device`（处于 DB/USB-MSC 状态）：断电上电回到 BootROM Maskrom（`LD` 显示 `Mode=Maskrom`）后再 `UL`，或重新运行 `flash-update-img.sh`；
  - `RD` 失败/超时常见（`UF`/`UL` 已把板子复位），不影响；
  - 任何情况下都不要用坏的 358,848 B loader 做 `DB`/`UL`。

### 7.4 update.img 烧录（最小整包，只更新启动链）

**写入**：eMMC loader + `parameter.txt`（GPT）+ `trust` + `uboot` + `misc` + `hvisor_boot` + `amp`。**不写**六个直刷盘（`zone0/zone1 rootfs+data`、`zone2_android`、`zone2_data`）。

**脚本（推荐）**：

```bash
cd ~/data/haier/program/build
./flash-update-img.sh --dry-run     # 校验 md5/SFI/loader 并打印命令，不碰板子
./flash-update-img.sh               # 实际烧录
```

脚本行为：

1. 校验 `update.img.md5`、loader（拒绝坏 loader，要求 `ddr-v1.`）和 `SFI` 的 8 个 entry；
2. `upgrade_tool LD`：`Mode=Loader` → 直接 `UF`；`Mode=Maskrom` → `upgrade_tool DB deploy/bootloader/MiniLoaderAll.bin`，再 `UF`；
3. `upgrade_tool UF deploy/update.img`；
4. `upgrade_tool RD` 复位（`UF` 自动复位时 `RD` 失败属正常）；
5. 日志写入 `deploy/flash-update-img-<timestamp>.log`。

常用参数：`--dry-run`、`--image PATH`、`--loader PATH`、`--allow-unknown-loader`、`--no-md5`、`--no-reset`。

**手动等价步骤**：

```bash
TOOL=~/data/haier/linux61_sdk/tools/linux/Linux_Upgrade_Tool/Linux_Upgrade_Tool/upgrade_tool
D=~/data/haier/deploy
"$TOOL" LD
# 若 Mode=Maskrom：先把好 loader 下载到 RAM
"$TOOL" DB "$D/bootloader/MiniLoaderAll.bin"
"$TOOL" LD                # 期望 Mode=Loader
"$TOOL" UF "$D/update.img"
"$TOOL" RD
```

**说明**：

- `update.img` 里只有启动链和 `parameter.txt`，`UF` 会更新 GPT 并重写上述 7 个分区；`zone0_rootfs`/`zone0_data`/`zone1_rootfs`/`zone1_data`/`zone2_android`/`zone2_data` 保持原样（新板或换内容需 §7.5）。
- `update.img` 内 `parameter.txt` 的 `hvisor_boot` 带 `bootable` 标志（`(hvisor_boot:bootable)`），`UF` 重建 GPT 后会保留该标志，U-Boot 的 `distro_bootcmd` 才能扫描第 5 分区并加载 `boot.scr`；若日志停在 `=>`、出现 `bootrkp` 报错，按 §7.7 检查。
- 烧完先看 UART2 是否有 U-Boot/hvisor 输出（§7.6）；冷启动进 Maskrom 说明 loader 未生效/损坏，用 §7.1 校验后重烧。

### 7.5 direct 分区烧录（11 个分区 + loader）

**脚本（推荐）**：

```bash
cd ~/data/haier/program/build
./flash-full-deploy.sh --dry-run              # 打印步骤，不碰板子
./flash-full-deploy.sh                        # Loader: 直接 WL；Maskrom: 先 DB 再 WL
./flash-full-deploy.sh --verify-checksums     # 先校验 sha256（~60 GiB，慢）
./flash-full-deploy.sh --write-parameter      # 全新 eMMC / GPT 不匹配时先写 parameter
```

脚本按 `parameter.txt` 的 LBA 依次 `WL` 11 个分区，最后 `UL` loader 写入 eMMC，再 `RD`：

| 分区 | LBA（512B 扇区） | 镜像 |
|---|---|---|
| uboot | `0x4000` | `bootloader/uboot.img` |
| trust | `0x6000` | `bootloader/trust.img` |
| misc | `0x8000` | `bootloader/misc.img` |
| hvisor_boot | `0xa000` | `boot/hvisor_boot.ext4` |
| amp | `0x10a000` | `boot/amp.img` |
| zone0_rootfs | `0x112000` | `direct/zone0_rootfs.img` |
| zone0_data | `0x1112000` | `direct/zone0_data.img` |
| zone1_rootfs | `0x2112000` | `direct/zone1_rootfs.img` |
| zone1_data | `0x3912000` | `direct/zone1_data.img` |
| zone2_android | `0x5912000` | `direct/zone2_android.img` |
| zone2_data | `0x6912000` | `direct/zone2_data.img` |

- `--write-parameter`：在 Loader 模式下先执行 `upgrade_tool DI -p deploy/parameter.txt`（重建 GPT/parameter）；全新 eMMC 或 GPT 不匹配时必须先做（等价于先烧一次 `update.img` 或单独 `DI -p`）。`parameter.txt` 中 `(hvisor_boot:bootable)` 会写入 GPT 的 Legacy BIOS bootable 属性；
- `--skip-loader`：不动 eMMC loader（eMMC 上已是好 loader 时）；
- `--loader PATH`、`--allow-unknown-loader`：同 §7.4；
- 日志写入 `deploy/flash-full-deploy-<timestamp>.log`。

**手动等价步骤**：

```bash
TOOL=~/data/haier/linux61_sdk/tools/linux/Linux_Upgrade_Tool/Linux_Upgrade_Tool/upgrade_tool
D=~/data/haier/deploy
"$TOOL" LD
# Mode=Maskrom:  "$TOOL" DB "$D/bootloader/MiniLoaderAll.bin"
# 全新 GPT:      "$TOOL" DI -p "$D/parameter.txt"
$TOOL WL 0x4000    $D/bootloader/uboot.img
$TOOL WL 0x6000    $D/bootloader/trust.img
$TOOL WL 0x8000    $D/bootloader/misc.img
$TOOL WL 0xa000    $D/boot/hvisor_boot.ext4
$TOOL WL 0x10a000  $D/boot/amp.img
$TOOL WL 0x112000  $D/direct/zone0_rootfs.img
$TOOL WL 0x1112000 $D/direct/zone0_data.img
$TOOL WL 0x2112000 $D/direct/zone1_rootfs.img
$TOOL WL 0x3912000 $D/direct/zone1_data.img
$TOOL WL 0x5912000 $D/direct/zone2_android.img
$TOOL WL 0x6912000 $D/direct/zone2_data.img
$TOOL UL $D/bootloader/MiniLoaderAll.bin
$TOOL RD
```

**从运行中的 root Linux 写分区（可选，主机无 USB OTG 时）**：

```bash
cd ~/data/haier/deploy/direct
# 设备名按 lsblk 替换；用 by-partlabel 最稳
sudo dd if=zone0_rootfs.img   of=/dev/disk/by-partlabel/zone0_rootfs   bs=4M conv=fsync
sudo dd if=zone0_data.img     of=/dev/disk/by-partlabel/zone0_data     bs=4M conv=fsync
sudo dd if=zone1_rootfs.img   of=/dev/disk/by-partlabel/zone1_rootfs   bs=4M conv=fsync
sudo dd if=zone1_data.img     of=/dev/disk/by-partlabel/zone1_data     bs=4M conv=fsync
sudo dd if=zone2_android.img  of=/dev/disk/by-partlabel/zone2_android  bs=4M conv=fsync
sudo dd if=zone2_data.img     of=/dev/disk/by-partlabel/zone2_data     bs=4M conv=fsync
sync
```

- `zone2_data` 是空 GPT + userdata 分区，首次由 Android 格式化，host 侧不要预格式化；
- 单独恢复 bootloader 用 `deploy/bootloader/` 下 4 个镜像（loader/trust/uboot/misc）；
- 烧完执行 `sgdisk -p`/`lsblk -f` 检查 GPT 与文件系统。

**选型**：

| 场景 | 用法 |
|---|---|
| 只更新 bootloader / GPT / hvisor_boot / amp（日常迭代） | §7.4 `flash-update-img.sh`（525 MiB，快） |
| 首次整板装机 / 换 rootfs / 换 Android / 换 userdata | 先 §7.4（写 GPT+loader）再 §7.5（或 `flash-full-deploy.sh --write-parameter`） |
| 只换 zone2 Android 系统盘 | §7.5 的 `zone2_android` 单分区（或整跑 direct） |

### 7.6 首次启动、验证与 GPU rebind

1. UART2 接好（1500000 8N1）并上电；U-Boot 打印 `Hit key to stop autoboot('CTRL+C'): 5`，不按键则执行 `bootcmd`：`distro_bootcmd` 扫描 bootable 分区（`hvisor_boot`，第 5 分区）并加载其根目录的 `boot.scr`；
2. `boot.scr` 依次加载 `hvisor.bin@0x500000`、`sysoul_iron.dtb@0x400000`、`zone0.dtb@0x21000000`、`Image@0x21400000`、`zone0-initramfs.cpio.gz@0x24000000`，然后 `bootm 0x500000 - 0x400000`；后续地址见 §5.2；
3. 看到 hvisor 日志、zone0 Linux 启动；systemd 按单元依赖启动：`zone0-net` → `hvisor-virtio`（`zone0-dhcp` 在 `zone0-net` 之后，与 `hvisor-virtio` 无先后）→ `hvisor-dclk` → `hvisor-zones`，之后 `hvisor-gpu-rebind` 等 zone2 GPU probe 结果，zone1/zone2 自动启动（`hvisor-zones` 启动 zone1 前会先对 `zone1_data` 分区做 `e2fsck -p/-fy`，见 §14/§15、`docs/virtio-blk-ext4-recovery-slow.md`）；
4. 网络验证（主机 192.168.255.1）：`ping 192.168.255.2/3/4`；`curl -s http://192.168.255.3:8080/api/status`；
5. Android 验证：`/var/log/hvisor/zone2-console.log`（在 zone0 上），等 `sys.boot_completed=1`；
6. **Android GPU 首次 probe 失败（已知问题，已由 zone0 服务自动处理）**：zone2 冷启动时第一次 GPU probe 可能失败（zone2 日志 `Failed to soft-reset GPU` / `probe of fb000000.gpu failed`，SurfaceFlinger 崩溃循环、`sys.boot_completed` 为空）。zone0 的 `hvisor-gpu-rebind.service`（`/opt/hvisor/gpu-rebind.sh`）会在 `hvisor-zones.service` 之后自动等该失败标记出现，向 zone2 console pty（`/run/hvisor-zone2.pty`，回退 `/dev/pts/1`）注入 `su 0 sh -c 'echo fb000000.gpu > /sys/bus/platform/drivers/mali/bind'`，直到日志出现 `Probed as mali0`；若 GPU 自行 probe 成功则直接退出。详见 §10.4。

   - 验证：`systemctl status hvisor-gpu-rebind.service`、`journalctl -u hvisor-gpu-rebind`、`grep -a 'Probed as mali0' /var/log/hvisor/zone2-console.log`；
   - 主机侧应急/手动触发（需要 zone0 SSH 可用，主机需 `sshpass`）：
     ```bash
     cd ~/data/haier/program/build
     ./rebind-gpu.sh                       # 默认 firefly@192.168.255.2；可用 ROOTLINUX_HOST/ROOTLINUX_PASS 覆盖
     ```
   - 若 zone0 尚未配管理 IP，在 UART2 root shell 执行 `ip link set br0 up; ip addr replace 192.168.255.2/24 dev br0`；
7. 若 U-Boot 停在 prompt 或没进 hvisor：`printenv bootcmd`/`bootdelay`，必要时 `env default -a`；确认 `hvisor_boot` 是第 5 分区、在 GPT 中 bootable（`part list mmc 0 -bootable devplist; printenv devplist` 应为 5），且 `boot.scr` 存在。

### 7.7 烧录与启动故障对照

| 现象 | 原因/处理 |
|---|---|
| `upgrade_tool LD` 看不到设备 | 检查 USB OTG 线/口、板子供电；`lsusb` 应有 `2207:350b`；必要时 sudo |
| `LD` 显示 `Mode=Maskrom` | 先 `DB` 好 loader（`flash-update-img.sh` 自动做），或板子 loader 损坏只能走 Maskrom |
| `DB` 报 `check ddr` / `check usb` | 断电约 30 s 再上电重试 |
| `UL` 报 `Test Device` | 断电上电回 BootROM Maskrom 后重试，或重跑 `flash-update-img.sh` |
| `RD` 失败/超时 | 常见：`UF`/`UL` 已复位板子，不影响 |
| 冷启动直接进 Maskrom、UART2 无输出 | loader 无 DDR init（坏 loader）；用含 `ddr-v1.` 的 loader 重烧（§7.4） |
| 串口乱码/无输出 | 波特率 1500000 8N1，接 UART2（不是 UART5 AMP 口） |
| 烧完 update.img 后 rootfs/Android 还是旧内容 | 正常：update.img 只含启动链；大分区用 §7.5 direct 或 dd |
| 烧完 update.img 后分区表不对 | GPT 由 `parameter.txt` 决定；用 §7.5 `--write-parameter` 或 direct 全量重写 |
| U-Boot 打印 `boot_android`/`boot_fit`/`bootrkp`/PXE 失败后停在 `=>`，未加载 `boot.scr` | GPT 中没有任何 bootable 分区：`hvisor_boot` 缺少 bootable 标志。确认 `parameter.txt` 为 `(hvisor_boot:bootable)`（`inputs/parameter.txt`），重烧 `update.img`（`UF` 会重建 GPT）；或在 root Linux 上执行 `sgdisk -A 5:set:2 /dev/mmcblk0` |
| `printenv bootcmd` 是 `boot_android ... distro_bootcmd` 而不是 `boot.scr` | 正常：本 U-Boot 就是靠 `distro_bootcmd` 扫描 bootable 分区找 `boot.scr`（见 §5.1）；检查 bootable 标志与 `hvisor_boot`/boot.scr |
| Android 起来后黑屏/SurfaceFlinger 崩溃循环 | GPU 首次 probe 失败；zone0 `hvisor-gpu-rebind.service` 应已自动处理，检查 `systemctl status`/`journalctl`；必要时运行 `rebind-gpu.sh`（§7.6、§10.4） |

---

## 8. zone0：根 Linux

- Debian 12；rootfs ro；full-root overlay；
- `/data`：zone0_data 的 overlay upper/work；
- hvisor-tool、`hvisor.ko`、zone 配置；
- 网络：zone0 管理网，zone1/zone2 的 virtio-net；
- 登录（与 zone1 同一份 Debian 12 base）：`firefly` / `firefly`（`sudo` 组，`%sudo ALL=(ALL) NOPASSWD: ALL`）；`root` 密码锁定（`/etc/shadow` 为 `root:*`）；UART2 串口无登录提示，base 把 `serial-getty@.service` 的 `ExecStart` 改成了 `- /bin/sh -c '/bin/bash -l </dev/%I >/dev/%I 2>&1'`，直接给 root bash；
- **不在这里跑 RKLLM/Python 模型**；AI 服务在 zone1。

---

## 9. zone1：AI Linux

- Debian 12；rootfs ro；data overlay；
- RKNN runtime：`librknnrt.so`、`rknn_server`；
- RKLLM runtime：`librkllmrt.so` 1.3.0；
- MiniCPM4 模型在 zone1 rootfs 的 `/opt/rkllm-web/models/`（由 `make-rootfs.sh` 写入）；
- 登录：`firefly` / `firefly`（`sudo` 组，`%sudo ALL=(ALL) NOPASSWD: ALL`）；`root` 密码锁定（`/etc/shadow` 为 `root:*`）；`ssh.service` 已启用（`ssh firefly@192.168.255.3`）；
- 控制台：cmdline 的 `console=hvc0` 触发 `serial-getty@hvc0.service`，base 改了 `serial-getty@.service` 的 `ExecStart`（`/bin/bash -l` 而非 `agetty`），所以 hvc0 console 直接是 root bash（`root@firefly:/#`），不需要密码；

| 项 | 值 |
|---|---|
| 模型 | MiniCPM4-0.5B |
| 量化 | W8A8 |
| 文件大小 | 604,863,980 B（约 577MiB） |
| SHA-256 | `544c1a1845e789ee49e518eb3ec6a811ba89f97d42bea1215bcf5048a3b89e07` |
| RKLLM runtime | 1.3.0 |
| NPU driver | rknpu 0.9.8 |
| 官方基准 | 45.3 tok/s，TTFT ≈135ms，≈535MB |
| 板端实测 | 待上板回填 |
| 固定参数 | temperature 0.8 / max tokens 256 / max_context 2048 / thinking off |

- 固定参数：temperature 0.8、max tokens 256、max_context 2048、thinking off；
- 一问一答：`/api/chat` 只接收 `{question}`，不拼历史；
- `/api/status`：模型/NPU/tok_s/memory；
- `/api/metrics`：`RKLLMPerfStat`。

### 9.1 推理服务

Python Flask + gunicorn 由 zone1 rootfs 的 `rkllm-web.service`（源：`build/services/rkllm-web.service`）启动，等价于：

```bash
cd /opt/rkllm-web
RKLLM_MODEL_PATH=/opt/rkllm-web/models/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm \
RKLLM_LIB=/opt/rkllm-web/lib/librkllmrt.so \
gunicorn --bind 0.0.0.0:8080 --workers 1 --threads 4 flask_server:app
```

`flask_server.py` 的 `WEB_ROOT` 默认是它旁边的 `public/`（板端 `/opt/rkllm-web/public/`）。

模型未加载时：

- `/api/chat` 返回 503；
- `/api/status` 返回 `last_error`，不会假装 ready。

### 9.2 VirtIO-SCMI 配置

SCMI 让 zone1/zone2 通过 virtio 获取时钟、复位和电源域。host 侧 hvisor-tool 暴露 `type: "scmi"` 设备，guest 侧使用 `arm,scmi-virtio`。

**guest kernel 6.1 配置：**

```text
CONFIG_ARM_SCMI_PROTOCOL=y
CONFIG_ARM_SCMI_TRANSPORT_VIRTIO=y
CONFIG_ARM_SCMI_TRANSPORT_VIRTIO_VERSION1_COMPLIANCE=y
CONFIG_COMMON_CLK_SCMI=y
CONFIG_RESET_SCMI=y
CONFIG_ARM_SCMI_POWER_DOMAIN=y
CONFIG_VIRTIO_MMIO=y
```

**guest DTS（示例，zone1 NPU）：**

```dts
firmware {
    scmi {
        compatible = "arm,scmi-virtio";
        #address-cells = <1>;
        #size-cells = <0>;
        phandle = <0x1000>;

        scmi_clk: protocol@14 {
            reg = <0x14>;
            #clock-cells = <1>;
        };
        scmi_rst: protocol@16 {
            reg = <0x16>;
            #reset-cells = <1>;
        };
        scmi_pwr: protocol@11 {
            reg = <0x11>;
            #power-domain-cells = <1>;
        };
    };
};

virtio_mmio@ff9c0000 {
    dma-coherent;
    interrupt-parent = <&gic>;
    interrupts = <GIC_SPI 0x24 IRQ_TYPE_EDGE_RISING>;
    reg = <0x0 0xff9c0000 0x0 0x200>;
    compatible = "virtio,mmio";
};
```

NPU 的 `clocks`/`resets`/`power-domains` 分别引用 `&scmi_clk`、`&scmi_rst`、`&scmi_pwr`，ID 使用虚拟 ID，例如 0–7/0–5/0–2。

**hvisor-tool zone JSON：**

```json
{
  "type": "scmi",
  "addr": "0xff9c0000",
  "len": "0x200",
  "irq": "0x44",
  "status": "enable",
  "clock_ids": [0, 1, 2, 3, 4, 5, 6, 7],
  "reset_ids": [0, 1, 2, 3, 4, 5],
  "power_ids": [0, 1, 2]
}
```

- zone2 GPU 的示例：`addr 0xffa10000`、`irq 0x66`、`clock_ids` 从 8 开始、`reset_ids` 从 6 开始、`power_ids` 从 3 开始；具体以 `hvisor-tool/examples/rk3588-aarch64/with_virtio_scmi/` 和 `hvisor/platform/aarch64/sysoul_x3300-scmi/` 的配置为准。
- zone0 侧还需在 `zone0.dts` 的 `hvisor_virtio_device`/物理资源映射中声明被暴露的时钟、复位、电源域；参考 `platform/aarch64/sysoul_x3300-scmi/image/dts/zone0.dts` 和该平台 README。
- 验证：
  ```bash
  dmesg | grep -i scmi
  ls /sys/kernel/debug/clk
  cat /sys/kernel/debug/clk/clk_summary
  dmesg | grep -i rknpu
  ```
- SCMI 的虚拟 ID 必须和 guest DTS 的引用一致；不要直接把物理 clock ID 写进 guest。

---

## 10. zone2：Android guest

### 10.1 系统盘

- `zone2_android` 8GiB raw，嵌套 GPT；
- 不包含 userdata；
- 分区见 §4.3。

### 10.2 userdata

- `zone2_data` 8GiB GPT，一个 `userdata`；Android 侧 `/data` 使用 `/dev/block/vdb1`，f2fs。
- Android vendor fstab 的 `/metadata` 使用 ext4：
  ```text
  /dev/block/by-name/metadata /metadata ext4 noatime,nosuid,nodev,discard,sync wait,check,formattable,first_stage_mount
  ```
- userdata fstab 保留 f2fs 和 FBE：
  ```text
  /dev/block/vdb1 /data f2fs ... latemount,wait,check,fileencryption=...,keydirectory=/metadata/vold/metadata_encryption,quota,formattable,reservedsize=128M,checkpoint=fs
  ```
- recovery fstab 同步；SELinux 加 `/dev/block/vdb1` 和 metadata 标签；hvisor-tool zone2 暴露两个 blk。

### 10.3 Android 14

当前 zone2 基线是 Android 14 / GKI（SDK 34，kernel 6.1.99），已按以下组合构建并生成镜像：

- **GKI split boot**：`boot.img`（kernel）+ `init_boot.img`（generic ramdisk）+ `vendor_boot.img`（vendor ramdisk、modules、first-stage fstab），header v4。
- **非 A/B**：`BOARD_USES_AB_IMAGE=false`、`AB_OTA_UPDATER=false`；super 为 raw LP，逻辑分区无 `_a/_b`，单 slot。
- **启动设备名**：`androidboot.boot_devices=ffa70000.virtio_mmio,ffa90000.virtio_mmio`；不能写 `vda`，否则 first-stage 不会创建 `/dev/block/by-name/*`。
- **metadata**：16 MiB ext4，`update-android-zone2.sh` 预格式化；vendor ramdisk 和 vendor 分区两份 fstab 都使用 ext4。
- **userdata**：独立 `zone2_data`，fstab 使用 `/dev/block/vdb1`，f2fs + FBE。
- 构建脚本：`program/build/run-android.sh`；镜像装配：`program/build/update-android-zone2.sh`；静态检查：`program/build/preflight.py`。

### 10.4 zone2 GPU 首次 probe 失败与自动 rebind

- **现象**：冷启动时 zone2 内核第一次 GPU probe 失败：

  ```text
  mali fb000000.gpu: Failed to soft-reset GPU (timed out after 500 ms), now attempting a hard reset
  mali fb000000.gpu: Late backend initialization failed error = -22
  mali: probe of fb000000.gpu failed with error -22
  ```

  SurfaceFlinger 崩溃循环、`sys.boot_completed` 为空；zone0 上 `/sys/kernel/debug/pm_genpd/pm_genpd_summary` 的 `gpu` 为 `off-0`、`genpd:3:hvisor-pd` 为 `suspended`。
- **规避原理**：稍后向 `/sys/bus/platform/drivers/mali/bind` 写一次 `fb000000.gpu`，GPU 电源域重新上电，probe 成功（`Probed as mali0`，随后 `Loading Mali firmware`），Android 约 1 分钟内完成启动（`sys.boot_completed=1`）。
- **自动服务**：zone0 的 `hvisor-gpu-rebind.service`（`/opt/hvisor/gpu-rebind.sh`，`After=hvisor-virtio.service hvisor-zones.service`，`Type=oneshot`）：
  1. 等 `/var/log/hvisor/zone2-console.log` 出现 `Probed as mali0`（直接成功，退出 0）或 `probe of fb000000.gpu failed`（进入注入）；
  2. 向 zone2 console pty（`/run/hvisor-zone2.pty`，由 `wait-virtio-ready.sh` 写入；缺失时回退 `/dev/pts/1`）先发 Ctrl-C，再发 base64 编码的 `su 0 sh -c 'echo fb000000.gpu > /sys/bus/platform/drivers/mali/bind'\r`；
  3. 每 3 秒重试注入，直到日志出现 `Probed as mali0`（最多 30 次）；超时退出 1 并在 journal 留日志。
- **验证**：
  ```bash
  systemctl status hvisor-gpu-rebind.service
  journalctl -u hvisor-gpu-rebind --no-pager
  grep -a -E 'Probed as mali0|probe of fb000000.gpu failed' /var/log/hvisor/zone2-console.log
  cat /sys/kernel/debug/pm_genpd/pm_genpd_summary | grep -E '^gpu |genpd:3:hvisor-pd'
  ```
  在 zone2 console（`/dev/pts/1`）注入 `echo BC=$(getprop sys.boot_completed)\r`，日志应出现 `BC=1`。
- **手动方式**：主机侧 `program/build/rebind-gpu.sh`（SSH 到 zone0 注入同一命令并检查 `Probed as mali0` / genpd）；或直接在 zone2 console 以 `su 0` 执行该 echo。

---

## 11. RT-Thread AMP

- MCU：PMU Cortex-M0；
- 固件：`amp.img`，load 0x07b00000；
- 串口：UART5 M0，1,500,000 8N1；
- 不需要 rpmsg；RPmsg 区域仍保留；
- U-Boot `amp_cpus_on()` 从 `amp` 分区加载；
- 启动日志应出现 `Handle standalone: 'mcu' at 0x07b00000`；
- 若 UART 无输出：检查 `CONFIG_AMP`、`amp` 分区、UART5 引脚/时钟/波特率。

---

## 12. Web 与 API

- 前端：`public/` 原生 HTML/CSS/JS，浅色、低装饰；Flask 静态服务；
- 不需要编译，不需要 Node 运行时；
- 一问一答；SSE 流式；无历史；
- `POST /api/chat`：`{question}`；
- `GET /api/status`：model/quant/npu_ready/tok_s/memory_mb；
- `GET /api/metrics`：最近一次 `RKLLMPerfStat`；
- `?demo=1` 仅为截图/离线演示，不代表真实模型。

![图 12-1 Web / API / SSE / RKLLM 数据流](rk3588-hvisor-manual-assets/api-flow.svg)

| 接口 | 方法 | 输入 | 输出 | 说明 |
|---|---|---|---|---|
| `/api/chat` | POST | `{"question":"..."}` | SSE `data: {"token":"..."}` + `[DONE]` | 一问一答；参数固定在服务端 |
| `/api/status` | GET | — | `model/quant/npu_ready/tok_s/memory_mb/last_error` | 无实测时 `tok_s/memory_mb` 为 null |
| `/api/metrics` | GET | — | `RKLLMPerfStat` 最近值 | prefill/generate/memory |
| `/api/health` | GET | — | `{ok, model_ready, npu_ready}` | 存活检查 |

---

## 13. 升级、回滚与恢复

### 13.1 hvisor_boot

- 平时 ro；更新时 rw；
- 更新前备份到 `zone0_data/backup/`；
- 改 `boot.scr` 后 `sync`、`umount`、`reboot`；
- hvisor.bin/DTB/Image 更新后重启生效；
- zone1/zone2 kernel/DTB 更新前先停对应 zone。

### 13.2 rootfs

- rootfs ro；新版本写回 rootfs 分区；
- full-root overlay upper 用版本化目录，rootfs 升级切新 upper；
- 失败时用旧 rootfs 分区/备份恢复。

### 13.3 Android

- 系统盘和 userdata 分离：重刷系统盘不丢 userdata；
- 系统盘更新前确认 fstab/SELinux 与 userdata 路径；
- userdata 备份在 host 侧按 raw 块进行，Android FBE 下不要在 host 直接挂载。

### 13.4 U-Boot 恢复

- 5 秒内（`Hit key to stop autoboot('CTRL+C'): 5`）按 Ctrl+C 进入 U-Boot prompt；
- 可从 hvisor_boot 备份或外部介质加载；`boot.scr` 缺失时手动 `ext4load mmc 0:5 0x43000000 boot.scr; source 0x43000000` 可应急启动；
- 本构建为 `CONFIG_ENV_IS_NOWHERE`（每次 `Using default environment`）；若旧环境变量覆盖 bootcmd/bootdelay，`env default -a` 即可；
- GPT 无 bootable 分区导致 `distro_bootcmd` 找不到 `boot.scr`：在 root Linux 上 `sgdisk -A 5:set:2 /dev/mmcblk0`，或用带 `(hvisor_boot:bootable)` 的 `parameter.txt` 重烧 `update.img`。

### 13.5 Bootloader / 整板恢复（Loader 与 Maskrom）

- 板子起不来/冷启动进 Maskrom：用 `program/build/flash-update-img.sh`（自动处理 Loader/Maskrom 并校验 loader），或按 §7.4 手动 `DB` + `UF`；需要连 rootfs/Android 一起恢复时用 `flash-full-deploy.sh`（§7.5）。
- 只换 eMMC loader：Loader 模式下 `upgrade_tool UL deploy/bootloader/MiniLoaderAll.bin`；Maskrom 下先 `DB` 再 `UL`。写入前必须确认 loader ≥ 400,000 B 且含 `ddr-v1.`（坏的 358,848 B loader 会让板子冷启动直接回 Maskrom）。
- U-Boot 进 prompt 但 `distro_bootcmd` 找不到 `boot.scr`：确认 `hvisor_boot` 在 GPT 中为 bootable（`parameter.txt` 的 `(hvisor_boot:bootable)`）；可用 `sgdisk -A 5:set:2` 或重烧 `update.img` 修复。
- 更新前备份 `hvisor_boot` 到 `zone0_data/backup/`，失败时可用 dpkg/直刷回退。

---

## 14. 故障排查

| 现象 | 优先检查 |
|---|---|
| `upgrade_tool LD` 看不到设备 | USB OTG 线/口、供电；`lsusb` 应有 `2207:350b` |
| 烧录后冷启动进 Maskrom、UART2 无输出 | loader 缺 DDR init（`ddr-v1.`）；用 510,400 B 好 loader 重烧（§7.4） |
| 烧录 `DB` 报 `check ddr`/`check usb` | 断电约 30 s 再上电重试 |
| 烧录 `UL` 报 `Test Device` | 断电上电回 BootROM Maskrom 后重试 |
| U-Boot 不进 hvisor | boot.scr 路径、ext4 读取、`hvisor_boot` 是否 bootable（`distro_bootcmd` 只扫描 bootable 分区）、环境变量 |
| hvisor 启动后 zone0 挂起 | kernel/DTB/initramfs 地址（0x21000000/0x21400000/0x24000000）、hvisor_boot 文件、串口 |
| zone1 起不来 | hvisor-tool、内存/CPU、virtio/SCMI、kernel/DTB |
| zone1 启动卡几十秒在 `mount /data`（`EXT4-fs (vdb): recovery complete` 很晚才出现） | `zone1_data` 非正常关机后带 `needs_recovery`，mount 时 journal recovery 在 virtio-blk 上很慢（实测 ~50s）；`hvisor-zones.service` 启动 zone1 前已自动 `e2fsck -p/-fy /dev/disk/by-partlabel/zone1_data`；也可在 zone1 未运行时手动 e2fsck；避免硬杀 zone（先 sync/umount）。详见 `docs/virtio-blk-ext4-recovery-slow.md` |
| zone1 起不来且日志停在 `vendor storage`/`crypto_algapi_init` 附近，出现 `rcu_sched self-detected stall`、`smp_call_function_many_cond`/`kick_all_cpus_sync` | 已知 hvisor vgic guest SGI/IPI 投递偶发卡住（与 ext4 无关）；整板重启重试；详见 `docs/virtio-blk-ext4-recovery-slow.md` §6 |
| Android 起不来 / SurfaceFlinger 崩溃循环 | 先看是否 GPU 首次 probe 失败（`Failed to soft-reset GPU`）以及 `hvisor-gpu-rebind.service` 是否成功（`Probed as mali0`）；必要时手动 `rebind-gpu.sh`（§7.6、§10.4） |
| Android 挂载 /data 失败 | fstab `/dev/block/vdb1`、SELinux 标签、userdata GPT、vold/checkpoint |
| 想在 zone0 上交互查看 zone1/zone2 console（没有 `screen`/`picocom`） | base 自带 BusyBox `microcom`：`/bin/busybox microcom /dev/pts/N`（pty 编号看 `/run/hvisor-zone{1,2}.pty`，先停掉 `wait-virtio-ready.sh` 起的 `cat` reader，否则抢字节）；或写 pty 注入命令 + `tail /var/log/hvisor/zoneX-console.log`（§17.10） |
| AMP 无 UART | CONFIG_AMP、amp 分区、UART5 1.5M、GPIO4_D4/D5 |
| `/api/chat` 503 | `RKLLM_MODEL_PATH`、模型文件、`librkllmrt.so`、模型版本 |
| `/api/status` tok_s 为 null | 还没有完成一次推理；跑一次后再看 |
| 流式不即时 | gunicorn gthread、`stream_with_context`、`X-Accel-Buffering`、fetch reader |

---

## 15. 已知限制

| 项 | 状态 |
|---|---|
| MiniLoaderAll | 必须含 rkbin DDR init（`ddr-v1.`，≥ 400,000 B）；2026-12-29 的 358,848 B 坏 loader 已废弃 |
| zone2 GPU 首次 probe | 冷启动可能失败导致 SurfaceFlinger 崩溃循环；zone0 `hvisor-gpu-rebind.service` 在启动时自动 rebind（§10.4），主机侧 `program/build/rebind-gpu.sh` 可手动触发（§7.6） |
| zone2 wakelock 服务 | 新 vendor `init.rk30board.rc` 已 import `init.sysoul.rc`；若仍被 SELinux 拒绝，可在 zone2 console 用 `su 0` 手动设置旋转/亮度/wake_lock |
| zone1_data ext4（virtio-blk） | 非正常关机后带 `needs_recovery`，mount 时 journal recovery 经 virtio-blk 很慢（实测 ~50s）；`hvisor-zones.service` 启动 zone1 前自动 `e2fsck -p/-fy /dev/disk/by-partlabel/zone1_data`；仍应避免硬杀 zone（先 sync/umount）；详见 `docs/virtio-blk-ext4-recovery-slow.md` |
| zone1 早期 RCU stall | `crypto_algapi_init → kick_all_cpus_sync` 偶发等待其它 vCPU 的 IPI/SGI 超时（hvisor vgic/SGI 问题，与 ext4 无关）；整板重启重试 |
| Android 14 / GKI 镜像 | 当前系统使用；GKI split boot、non-A/B、preflight 通过 |
| Android guest | 当前系统可用 |
| Android userdata 独立盘 | 当前系统使用；fstab/SELinux/FBE |
| Android metadata 16 MiB ext4 | 当前系统使用 ext4 |
| MiniCPM4 实际 tok/s | 官方 45.3 tok/s，以实测为准 |
| MiniCPM4 中文质量 | 0.5B 限制；复杂任务回退 Qwen3-0.6B/3.5-0.8B |
| hvisor `luanlai/haier` | 固定 commit `e92d73ae`；与 hvisor-tool ABI 必须匹配 |
| U-Boot FIT 签名 | amp.img 未签名；安全启动需额外签名 |
| eMMC 实际容量 | 以 `lsblk`/厂商参数为准；预留 spare |
| hvisor_boot ext4 | 当前系统使用 |

---

## 16. 附录

### 16.1 分区名

`security`、`uboot`、`trust`、`misc`、`hvisor_boot`、`amp`、`zone0_rootfs`、`zone0_data`、`zone1_rootfs`、`zone1_data`、`zone2_android`、`zone2_data`。

### 16.2 关键路径

| 文件 | 路径 |
|---|---|
| hvisor.bin | `target/aarch64-unknown-none/release/hvisor.bin` |
| hvisor-tool | `out/hvisor-tool/hvisor` |
| hvisor.ko | `out/hvisor-tool/hvisor.ko` |
| boot.scr | `boot.cmd` + `mkimage -T script` |
| hvisor_boot.ext4 | `hvisor_boot/` 目录 + `mkfs.ext4 -d` |
| update.img | `deploy/update.img`（`make-deploy.sh`） |
| amp.img | `out/final/Image/amp.img` |
| flash-update-img.sh | `program/build/flash-update-img.sh`（烧 update.img，§7.4） |
| flash-full-deploy.sh | `program/build/flash-full-deploy.sh`（direct 分区烧录，§7.5） |
| rebind-gpu.sh | `program/build/rebind-gpu.sh`（主机侧手动 GPU rebind，§7.6） |
| gpu-rebind.sh | `build/services/gpu-rebind.sh` → `/opt/hvisor/gpu-rebind.sh`（zone0 自动 GPU rebind，§10.4） |
| hvisor-gpu-rebind.service | `build/services/hvisor-gpu-rebind.service` → `/etc/systemd/system/`（已 enable） |
| prune-android-out.sh | `program/build/prune-android-out.sh`（裁剪 android-out 中间产物） |
| MiniCPM4 | `/opt/rkllm-web/models/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm`（zone1 rootfs） |
| Web | `zone1-http/public/`（源）；板端 `/opt/rkllm-web/public/` |
| 手册 | `rk3588-hvisor-manual.md` |

### 16.3 部署检查清单

- [ ] eMMC GPT 分区与 §4 一致；
- [ ] `update.img` md5 与 SFI 8 个条目校验通过；loader ≥ 400,000 B 且含 `ddr-v1.`；`parameter.txt` 的 `hvisor_boot` 带 `:bootable`；
- [ ] 烧录后 UART2 从 U-Boot → hvisor → zone0 正常启动（冷启动不再回 Maskrom）；
- [ ] bootloader/hvisor_boot/amp 写入；
- [ ] zone0/zone1 rootfs ro + data；
- [ ] zone2 系统盘 nested GPT（无 userdata）；
- [ ] zone2_data GPT userdata；
- [ ] fstab `/dev/block/vdb1`、SELinux 标签、recovery fstab；
- [ ] hvisor-tool zone2 两个 blk；
- [ ] AMP U-Boot 配置与 UART5；
- [ ] `hvisor-gpu-rebind.service` 已启用；冷启动后 zone2 日志出现 `Probed as mali0` 且 `sys.boot_completed=1`；
- [ ] `/api/status` 与真实 tok/s；
- [ ] 升级/回滚路径演练。

---

## 17. 端到端操作流程

> 这一章把 §1–§16 串成“照着做”的顺序。命令中的 `<SDK>`、`<ANDROID_SDK>`、IP 和分区名都要按现场替换（当前 `boot.scr` 使用 `hvisor_boot`=GPT 第 5 分区）。所有示例都不包含真实密钥、密码、序列号。

### 17.1 准备主机、目录与 `sdk_origin`

**目标机**：RK3588 板卡、128GB eMMC、串口（UART2）、USB OTG；主机与板卡在同一网段，主机示例 IP `192.168.255.1`。

**主机依赖**：只需要 Docker、Git、`fuse-overlayfs`（或可用的 `sudo mount -t overlay`）以及串口/烧录工具。Rust、ARM GCC、`arm-none-eabi` GCC、`scons`、Python 2.7/3、`7z`、`debugfs`、打包工具都在 `program/build/Dockerfile` 构建的统一镜像 `hvisor-builder:22.04` 内，**不挂载宿主机工具链**。

```bash
sudo apt install -y git docker.io fuse-overlayfs \
  picocom minicom sshpass android-tools-adb android-tools-fastboot
```

**目录布局**（与 `program/build/*.sh` 的默认路径一致；可用 `HAIER`/`SDK`/`ANDROID_SDK`/`SDK_ORIGIN`/`OUT`/`ANDROID_OUT`/`ARCHIVE`/`IMAGE` 覆盖）：

```text
~/data/haier/
├── program/                         # 本仓库（构建脚本与板级文件）
├── sdk_origin/                      # 原始压缩包与预编译输入
│   ├── linux61/
│   │   ├── base-v1.1.1e/            # linux_sdk_tar/*.split00..04 + md5sum.txt + sdk_tools.sh
│   │   ├── bundle/                  # rk3588-v1.1.1e→v1.3.0e 的 4 个 .7z 升级包
│   │   └── rootfs/Debian12-Xfce_rootfs_v1.2-73_20260130.7z
│   ├── android14/                   # Rockchip_Android14.0_SDK_RELEASE.tar.gz00..20 + md5sum.txt
│   └── prebuilt-inputs.zip          # librkllmrt.so、RKLLM 模型、zone1-python/
├── hvisor/                          # 下一步从 luanlai/haier 分支克隆
└── linux61_sdk/ android14_sdk/ out/ android-out/ deploy/   # 由脚本生成
```

`sdk_origin/prebuilt-inputs.zip` 只包含：

```text
librkllmrt.so
MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm
zone1-python/
```

`trust.img`、`MiniLoaderAll.bin` 和 `amp.img` 不在 zip 中，由编译阶段从 Linux SDK 的 `rkbin`、U-Boot SPL（保留 SDK/rkbin 的 DDR/usbplug）和 RT-Thread 源码生成。

### 17.2 克隆 hvisor（`luanlai/haier` 分支）

```bash
cd ~/data/haier
git clone --recurse-submodules -b luanlai/haier \
  git@github.com:agicy/hvisor.git hvisor
cd hvisor
git checkout e92d73aef24cfd77401bceb8542589a6afc3d6ab
git submodule update --init --recursive
```

- 仓库：`git@github.com:agicy/hvisor.git`（也可用 `https://github.com/agicy/hvisor.git`）；分支 `luanlai/haier`，当前验证提交 `e92d73aef24cfd77401bceb8542589a6afc3d6ab`；
- `hvisor-tool` 已包含在 monorepo 内，`hvisor-tool/common/third_party/cJSON` 是必需子模块；
- 后续脚本默认读取 `~/data/haier/hvisor`（`HV` 可覆盖），板级配置在 `platform/aarch64/sysoul_x3300/`。

### 17.3 解压 SDK 并刷入板级文件

```bash
cd ~/data/haier
./program/build/extract-sdks.sh
```

脚本在 `hvisor-builder:22.04` 内完成（镜像不存在时会自动 `docker build`）：

1. 校验 `sdk_origin` 下的 md5；
2. 解压并本地 `repo sync -l` Linux 6.1 SDK，顺序应用 4 个 bundle，建立 `.chips/rk3588` 软链；
3. 解压并本地 `repo sync -l` Android 14 SDK（使用镜像内 Python 3）；同步完成后默认删除 Android `.repo` 元数据以节省约 86 GiB 空间（需要保留时设 `KEEP_REPO=1`）；
4. 宿主机侧运行 `program/sdk-patches/apply.sh`，把 sysoul_x3300 的 DTS/defconfig/product 文件刷入两个 SDK（`APPLY=0` 可跳过）。

要求 `linux61_sdk/` 和 `android14_sdk/` 目标目录不存在或为空，否则脚本拒绝覆盖。产物为 `linux61_sdk/` 与 `android14_sdk/`。

### 17.4 准备预编译输入

```bash
cd ~/data/haier
./program/build/fetch-inputs.sh
```

同样在 `hvisor-builder:22.04` 内执行，宿主机不需要 Python/unzip/pip：

- 从 `sdk_origin/prebuilt-inputs.zip` 解出到 `out/model/`、`out/rkllm/librkllmrt.so`、`out/rootfs/zone1-python/`；
- 复制 `program/inputs/parameter.txt` 到 `out/final/Image/parameter.txt` 和 `out/final/parameter.txt`；
- 输入已存在时自动复用；可用 `PREBUILT_ZIP` 指定其他 zip，或用 `MODEL_URL`/`RKLLM_URL` 下载，`PY_REFRESH=1` 会在容器内用 pip 重建 zone1 Python payload。

### 17.5 编译 Linux / hvisor / U-Boot / DTB / AMP

```bash
cd ~/data/haier
./program/build/run.sh
```

- Linux SDK 通过宿主机 overlay 挂载（写操作只落 `program/build/overlay/upper`，lower SDK 不变）；`hvisor` 仓库可写，产物写入 `out/`；
- 使用镜像内 `nightly-2026-11-01` Rust 工具链（`rust-src`/`llvm-tools-preview`/`cargo-binutils`）、Linux SDK prebuilt AArch64 GCC、镜像内 `arm-none-eabi` GCC 与 `scons`；
- 主要产物：
  - `out/boot/`：`hvisor.bin`、`Image`、`sysoul_iron.dtb`、`zone0.dtb`、`zone1-linux-npu.dtb`、`zone2-android.dtb`、`rk3588-sysoul_x3300.dtb`、`boot.cmd`、`boot.scr`、`uboot.img`（4 MiB 双份 U-Boot FIT）；
  - `out/hvisor-tool/`：`hvisor`、`hvisor.ko`；
  - `out/final/Image/`：`trust.img`、`MiniLoaderAll.bin`、`amp.img`（分别由 `trust_merger`、U-Boot SPL（保留 SDK/rkbin 的 DDR/usbplug）+ `boot_merger`、SDK RT-Thread `scons` 生成）；
  - `out/model/`、`out/network/`。

`MiniLoaderAll.bin` 必须包含 rkbin DDR init firmware（≥ 400,000 B 且含 `ddr-v1.`，当前 510,400 B）；构建脚本不再传 `--tpl`，`preflight.py` 会校验，坏的 358,848 B 版本会在烧录时被拒绝。

`run.sh` 只负责编译，不打包；打包统一由 `package.sh` 完成。

### 17.6 编译 Android 14 GKI

```bash
cd ~/data/haier
./program/build/run-android.sh
```

- Android 14 SDK 通过 `android-out/overlay` 挂载；构建输出在 `android-out/out/target/product/sysoul_x3300/`，最终镜像也会复制到 `android-out/rockdev/Image-sysoul_x3300/`；
- 默认执行 `lunch sysoul_x3300-userdebug` 和 `./build.sh -AKC -d rk3588-sysoul_x3300 -J$(nproc)`（可用 `ANDROID_BUILD_ARGS` 覆盖；不带 `-u`，烧录用 `update.img` 由打包阶段用 Linux U-Boot/MiniLoaderAll 生成）；默认 `SKIP_ABI_CHECKS=true`；
- 产物：`boot.img`、`init_boot.img`、`vendor_boot.img`、`super.img`、`dtbo.img`、`vbmeta.img`、`baseparameter.img`、`kernel`、`resource.img`、`parameter.txt` 等；`recovery.img` 不写入 zone2 系统盘；
- 脚本会安装 zone2 模块列表（含 `phy-rockchip-inno-usb2.ko` 等），并在构建后检查 Bluetooth/WiFi feature XML、wakelock 服务文件以及 `init.rk30board.rc` 对 `init.sysoul.rc` 的 import（否则服务不会执行）；

### 17.7 打包并检查烧录文件

```bash
cd ~/data/haier
./program/build/package.sh
```

`package.sh` 在容器内依次执行：

1. `make-disk-images.sh`：从零创建 `zone0_data.img`（8 GiB ext4）、`zone1_data.img`（16 GiB ext4）、`zone2_data.img`（8 GiB GPT `userdata`）、`zone2_android.img`（8 GiB 嵌套 GPT）；
2. `update-android-zone2.sh`：解包/修补 Android 镜像，写入 `zone2_android.img`（含 raw LP `super` 和预格式化 ext4 `metadata`），并把 zone2 Image/ramdisk/vendor-ramdisk 放入 `out/hvisor_boot-tree/`；
3. `make-rootfs.sh`：用 `sdk_origin` 的 Debian 12 base 生成 zone0/zone1 rootfs（8 GiB/12 GiB），写入 hvisor-tool、配置、服务、zone1 payload、RKLLM runtime/模型；随后 `make-hvisor-boot.sh` 生成 zone0/zone1 initramfs、更新 DTB initrd 窗口与 zone2 config 地址、生成 512 MiB `hvisor_boot.ext4`；
4. `make-deploy.sh`：组装最小 `update.img`（bootloader + hvisor_boot + amp）并复制直接分区镜像、生成校验和、运行 `preflight.py`。

最终可烧录文件都在 `~/data/haier/deploy/`：

```text
deploy/
├── update.img / update.img.md5       # bootloader + hvisor_boot + amp
├── MiniLoaderAll.bin / parameter.txt / hvisor_boot.ext4   # 根目录副本（package-file 引用）
├── bootloader/{MiniLoaderAll.bin,trust.img,uboot.img,misc.img}
├── boot/{hvisor_boot.ext4,amp.img}
├── direct/{zone0_rootfs.img,zone0_data.img,zone1_rootfs.img,zone1_data.img,zone2_android.img,zone2_data.img}
├── Image/                            # 打包中间镜像副本
├── package-file
├── checksums.sha256 / direct-checksums.sha256 / checksums.all.sha256
├── direct-sizes.txt
└── preflight.log
```

烧录脚本在 `program/build/`：`flash-update-img.sh`（烧 update.img，§7.4）、`flash-full-deploy.sh`（direct 分区烧录，§7.5）、`rebind-gpu.sh`（Android GPU 首次 probe 失败绕过，§7.6）。磁盘紧张时用 `program/build/prune-android-out.sh` 裁剪 `android-out/`（默认 dry-run，`--apply` 才删除；保留 `package.sh`/`preflight.py` 必需的最小集）。

检查：

```bash
tail -n 60 ~/data/haier/deploy/preflight.log
(cd ~/data/haier/deploy && sha256sum -c checksums.all.sha256)
```

`preflight.log` 应显示 `PREFLIGHT: ... 0 failures`，并覆盖 `update.img` 解包、`boot.cmd`、`parameter.txt`、rootfs 与 initrd 窗口、zone2 vendor ramdisk 模块（含 USB2 PHY）、non-A/B super 与 metadata ext4、Android feature/wakelock、DTB PWM/dclk、virtio IRQ、blk 分区标签、内核 vermagic 等检查。

### 17.8 烧写

完整的烧录流程（制品校验、Loader/Maskrom 模式、update.img 与 direct 两条路径、故障对照）见 **§7**。速查：

**只烧 update.img（最小整包：loader + GPT + trust/uboot/misc + hvisor_boot + amp）**：

```bash
cd ~/data/haier/program/build
./flash-update-img.sh --dry-run     # 校验 md5/SFI/loader，打印命令
./flash-update-img.sh               # Loader 直接 UF；Maskrom 先 DB loader 再 UF
```

手动等价（Maskrom 先 `DB` 好 loader）见 §7.4。

**direct 全量分区（11 个分区 + loader）**：

```bash
cd ~/data/haier/program/build
./flash-full-deploy.sh --dry-run
./flash-full-deploy.sh                # 全新 eMMC/GPT 不匹配时加 --write-parameter
```

手动 `WL`/`UL` 列表见 §7.5；也可在 root Linux 内按 `by-partlabel` 用 `dd` 写六个大盘。**不要**用坏 loader（358,848 B）烧录；脚本会拒绝它。烧完执行冷启动并看 UART2 日志（§7.6、§17.9）。

### 17.9 启动：boot.scr + 5 秒打断

1. 串口接 UART2，1500000 8N1；上电。
2. U-Boot 打印 `Hit key to stop autoboot('CTRL+C'): 5`：
   - 需要维护：5 秒内按键（Ctrl+C）进 prompt；
   - 不打断：执行默认 `bootcmd`。
3. 默认 `bootcmd` 是 Rockchip 的 `RKIMG_BOOTCOMMAND`：

```text
boot_android ${devtype} ${devnum};boot_fit;bootrkp;run distro_bootcmd;
```

   其中 `distro_bootcmd` 用 `part list mmc 0 -bootable` 找到 bootable 分区（`hvisor_boot`，第 5 分区），在其根目录查找 `boot.scr` 并 `source`（脚本被读到 `scriptaddr=0x00300000`）。这要求 `parameter.txt` 中 `hvisor_boot` 带 `:bootable`（`0x00100000@0x0000a000(hvisor_boot:bootable)`）。

4. `boot.scr` 加载并执行（`hvisor_boot` 为 GPT 第 5 分区）：

```text
ext4load mmc 0:5 0x500000 hvisor.bin
ext4load mmc 0:5 0x400000 sysoul_iron.dtb
ext4load mmc 0:5 0x21000000 zone0.dtb
ext4load mmc 0:5 0x21400000 Image
ext4load mmc 0:5 0x24000000 zone0-initramfs.cpio.gz
bootm 0x500000 - 0x400000
```

5. 看到 hvisor 日志、zone0 内核启动，随后直接出现 root bash 提示（`root@firefly:/#`；base 改过 serial-getty，串口无登录提示）。
6. 若没进 hvisor：
   - 确认 `hvisor_boot` 分区号、ext4 读取、GPT 中 `hvisor_boot` 是否 bootable（`part list mmc 0 -bootable devplist; printenv devplist` 应输出 5）；
   - `printenv bootcmd`/`bootdelay`；本 U-Boot 为 `CONFIG_ENV_IS_NOWHERE`（`Using default environment`），旧环境覆盖时 `env default -a`；
   - 手动应急：`ext4load mmc 0:5 0x43000000 boot.scr; source 0x43000000`。

### 17.10 root Linux 内启动两个 zone

正常启动由 zone0 rootfs 内的 systemd 服务自动完成：

- `hvisor-virtio.service`：加载 `hvisor.ko` 并执行 `hvisor virtio start /opt/hvisor/configs/zones-npu-android.json`，随后 `wait-virtio-ready.sh` 起两个 console reader（并写 `/run/hvisor-zone1.pty`、`/run/hvisor-zone2.pty`）；
- `hvisor-dclk.service`：设置 zone2 display 所需 dclk；
- `hvisor-zones.service`：等 virtio 就绪后先对 `zone1_data`（`/dev/disk/by-partlabel/zone1_data`，ext4 on virtio-blk）做 `e2fsck -p`（失败回退 `e2fsck -fy`）再依次启动 zone1/zone2，避免 zone1 挂载时在 virtio-blk 上做慢速 journal recovery；
- `hvisor-gpu-rebind.service`：等 zone2 首次 GPU probe 失败后注入 rebind（§10.4）；
- `zone0-net.service` / `zone0-dhcp.service`：创建 br0/tap0/tap1 和 DHCP。

手工调试：

```bash
systemctl status hvisor-virtio hvisor-dclk hvisor-zones
journalctl -u hvisor-virtio -f

cd /opt/hvisor
insmod ./hvisor.ko
nohup ./hvisor virtio start ./configs/zones-npu-android.json \
  > /var/log/hvisor-virtio.log 2>&1 &

# virtio 就绪后启动两个 guest
./hvisor zone start ./configs/zone1-linux-npu.json
./hvisor zone start ./configs/zone2-android.json
./hvisor zone list
```

- `zones-npu-android.json` 是 virtio 后端设备/内存配置；`zone1-linux-npu.json` 和 `zone2-android.json` 是各自 zone 配置；
- `virtio start` 必须先于 `zone start`；
- 控制台日志由 `wait-virtio-ready.sh` 导出到 `/var/log/hvisor/zone1-console.log` 和 `/var/log/hvisor/zone2-console.log`；
- guest console 是 hvisor-tool 创建的 pty，编号记录在 `/run/hvisor-zone1.pty`、`/run/hvisor-zone2.pty`；需要交互 attach（类似 `screen /dev/pts/N`）时，Debian base 里**没有** `screen`/`tmux`/`minicom`/`picocom`/`socat`，但自带 BusyBox 1.35.0 的 `microcom`：先停掉占用该 pty 的 `cat` reader（否则和 microcom 抢字节；退出后 reader 不会自动恢复，重启 `hvisor-virtio` 才会重建），再打开：
  ```bash
  P=$(cat /run/hvisor-zone2.pty)
  pkill -f "cat $P"
  /bin/busybox microcom "$P"     # 用法：busybox microcom [-s SPEED] [-d DELAY] [-t TIMEOUT] [-X] [-o OUTFILE] TTY
  ```
  不想 attach 就继续用写 `/dev/pts/N` 注入命令 + `tail` 日志的方式（§10.4 的 `gpu-rebind.sh`）；base 里也有 `python3.11` 和 util-linux 的 `script`（`script` 是新建 pty 录会话，不能 attach 已有 `/dev/pts/N`）；
- 停 zone：`/opt/hvisor/hvisor zone shutdown -id 2`、`/opt/hvisor/hvisor zone shutdown -id 1`；
- zone2 启动后若 SurfaceFlinger 崩溃循环、`sys.boot_completed` 为空，多半是 GPU 首次 probe 失败：zone0 的 `hvisor-gpu-rebind.service` 会在启动时自动 rebind（§10.4）；也可在主机执行 `program/build/rebind-gpu.sh`（§7.6）。

### 17.11 三个 zone 的网络配置

**拓扑：**

```text
PC/服务器 192.168.255.1
        |
   br0（zone0）192.168.255.2
     |-- tap0 -> zone1 192.168.255.3
     `-- tap1 -> zone2 192.168.255.4
```

![图 17-1 三个 zone 的网络拓扑与地址](rk3588-hvisor-manual-assets/network.svg)

| 节点 | IP | 接口 | 说明 |
|---|---|---|---|
| PC/服务器 | 192.168.255.1/24 | 物理网口 | 开发/SSH/浏览器 |
| zone0 | 192.168.255.2/24 | br0 | 网关、hvisor-tool |
| zone1 | 192.168.255.3/24 | eth0（virtio-net/tap0） | AI/Web 服务 |
| zone2 | 192.168.255.4/24 | eth0（virtio-net/tap1） | Android 浏览器 |

**zone0：先建 tap 和网桥，再启动 virtio 后端：**

```bash
ip tuntap add dev tap0 mode tap
ip tuntap add dev tap1 mode tap
ip link set tap0 up
ip link set tap1 up

ip link add br0 type bridge
ip link set eth0 master br0
ip link set tap0 master br0
ip link set tap1 master br0
ip addr add 192.168.255.2/24 dev br0
ip link set br0 up
```

> 也可以在 NetworkManager 里建 br0 和两个 tap；关键是 tap0/tap1 要在 `hvisor virtio start` 之前存在，并且都在 br0 里。

> 默认部署已经由 zone0 的 `zone0-dhcp.service`（dnsmasq on br0）按 MAC 分配固定地址：zone1 `00:11:22:33:44:55` → `192.168.255.3`，zone2 `02:00:00:00:01:02` → `192.168.255.4`，网关/DNS `192.168.255.2`；zone1 的 NetworkManager（`eth0.nmconnection`）和 zone2 都走 DHCP。下面的静态 IP 命令只在未启用 DHCP 或手工调试时使用。

**zone1：**

```bash
ip addr add 192.168.255.3/24 dev eth0
ip link set eth0 up
ip route add default via 192.168.255.2
```

**zone2 Android：**

```bash
# Android root shell / adb shell；或系统设置里配静态 IP
ip addr add 192.168.255.4/24 dev eth0
ip link set eth0 up
ip route add default via 192.168.255.2
```

**连通性检查：**

```bash
# zone0
ip link show master br0          # eth0/tap0/tap1 都应在桥内
ping -c4 192.168.255.3
ping -c4 192.168.255.4
# zone1 / zone2 内
ping -c4 192.168.255.1
ping -c4 192.168.255.2
```

- 没有外网需求时，可以只保留 br0 内网段；
- zone0 默认只做 L2 桥转发（zone1↔zone2↔主机互通不依赖 `ip_forward`）；`zone0-net.sh` 未设置 `ip_forward`，当前 zone0 内核也没有 NAT（defconfig 未开 `CONFIG_IP_NF_NAT`/MASQUERADE），需要外网转发时要补内核配置和 NAT 规则；DNS 可用 `192.168.255.1` 或现场 DNS；
- 服务只在 zone1 的 8080 端口，Android/PC 浏览器访问 `http://192.168.255.3:8080/`。

### 17.12 服务使用与验证

```bash
# 状态
curl -s http://192.168.255.3:8080/api/status | python3 -m json.tool

# 一问一答 + SSE 流式
curl -N -X POST http://192.168.255.3:8080/api/chat \
  -H 'Content-Type: application/json' \
  -d '{"question":"用三句话介绍杭州。"}'

# 指标
curl -s http://192.168.255.3:8080/api/metrics | python3 -m json.tool
```

- 浏览器：`http://192.168.255.3:8080/`；
- Android 浏览器同一地址；只保留当前问答，刷新即清空；
- 参数固定在服务端：temperature 0.8 / max tokens 256 / max_context 2048 / thinking off；
- 日志：

```bash
# zone1
journalctl -u rkllm-web -f
# zone0
tail -f /var/log/hvisor-virtio.log
dmesg | tail
```

- 停服务/停 zone：

```bash
systemctl stop rkllm-web
./hvisor zone shutdown -id 2
./hvisor zone shutdown -id 1
```

### 17.13 一页验收清单

- [ ] SDK/工具链版本固定；hvisor/hvisor-tool ABI 一致；
- [ ] `preflight.log` 0 failures；`update.img` md5/SFI 校验通过；loader 含 `ddr-v1.`；`hvisor_boot` 在 GPT 中 bootable；
- [ ] hvisor.bin、boot.scr、DTB、Image、zone kernel/DTB 在 hvisor_boot；
- [ ] GPT 分区名/偏移与 §4.2 一致；hvisor_boot ext4 可读；
- [ ] amp 分区/U-Boot AMP/UART5 输出；
- [ ] zone0/zone1 rootfs ro + data overlay；
- [ ] zone2 系统盘 nested GPT 无 userdata；zone2_data GPT userdata；
- [ ] Android fstab `/dev/block/vdb1`、SELinux、recovery fstab；
- [ ] `hvisor virtio start` 先于 `hvisor zone start`；
- [ ] zone1 SCMI dmesg 正常、NPU 可用；
- [ ] br0/tap0/tap1、三 zone ping；
- [ ] `hvisor-gpu-rebind.service` 在冷启动后自动 rebind 成功（`Probed as mali0`），`sys.boot_completed=1`；
- [ ] `/api/status` ready、`/api/chat` 流式、tok/s 实测；
- [ ] 回滚：hvisor_boot 备份、rootfs 旧版本、userdata 备份。

> 当前系统按 Android 14/GKI 维护；本文档记录当前部署配置，性能数据以实测为准。
