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
| zone0/zone1 | Debian 12，rootfs ro + full-root overlay |
| Android | Android 14（SDK 34 / GKI；zone2 kernel 6.1.99；non-A/B） |
| AMP | RT-Thread `rk3588-mcu`；`amp.img` 109,056 B |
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
       │    ├─ MiniCPM4-0.5B (zone1_data/models)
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
| 10 | zone1_data | 29,220 | 45,604 | 16 GiB | ext4；overlay、模型、日志 |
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
- SELinux `file_contexts` 增加：
  ```text
  /dev/block/vdb1 u:object_r:userdata_block_device:s0
  ```
- hvisor-tool zone2 配两个 virtio-blk：vda 系统盘、vdb userdata。

> `fs_mgr` 可以接受整块裸设备，但工程上使用第二块 GPT 的 userdata 分区，避免 by-name、SELinux、vold/checkpoint 的边界问题。

---

## 5. 启动链

### 5.1 U-Boot

- 从 eMMC 启动；
- `hvisor_boot` 上放 `boot.scr`；
- 编译期 `bootcmd` 加载 `boot.scr`，`CONFIG_BOOTDELAY=5`；
- 5 秒内按键进入 U-Boot prompt，否则执行启动脚本；
- 旧的保存环境会覆盖 `CONFIG_BOOTCOMMAND`/`CONFIG_BOOTDELAY`，首次需 `env default -a; saveenv` 或擦环境。

### 5.2 地址

| 项 | 地址 |
|---|---:|
| board DTB | `0x00400000` |
| hvisor.bin | `0x00500000` |
| zone0 DTB | `0x20000000` |
| zone0 kernel | `0x20400000` |
| AMP 固件 | `0x07b00000` |
| AMP RPmsg 预留 | `0x07c00000–0x08100000` |

![图 5-1 启动链与内存地址：U-Boot → hvisor → zone0 → hvisor-tool → zone1/zone2](rk3588-hvisor-manual-assets/boot-memory.svg)

- `bootm 0x500000 - 0x400000` 把 board DTB 交给 hvisor；
- zone0 DTB/kernel 必须在 `0x20000000/0x20400000`；
- AMP 固件和 RPmsg 区域必须从 Linux/hvisor 内存中保留。

启动命令示例：

```text
ext4load mmc 0:<hvisor_boot_part> 0x500000 hvisor.bin
ext4load mmc 0:<hvisor_boot_part> 0x400000 board.dtb
ext4load mmc 0:<hvisor_boot_part> 0x20000000 zone0.dtb
ext4load mmc 0:<hvisor_boot_part> 0x20400000 Image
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

需要 `arm-none-eabi` GCC（默认 `~/data/haier/toolchains/arm-none-eabi`，可用 `ARM_NONE_EABI` 指定）和 `scons`（`python3 -m pip install --user scons`）。

产物：`out/final/Image/amp.img`（约 109,056 B）。未签名；若板端强制 FIT 签名，需要 SDK 的 key/sign_tool。

### 6.4 MiniCPM4 模型

- 模型：`MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm`
- 大小：604,863,980 B（约 577MiB）
- SHA-256：`544c1a1845e789ee49e518eb3ec6a811ba89f97d42bea1215bcf5048a3b89e07`
- 路径：`zone1_data/models/`
- 转换：`openbmb/MiniCPM4-0.5B` + RKLLM toolkit 1.3.0，CPU，W8A8，`num_npu_core=3`，`optimization_level=0`，`max_context=2048`

### 6.5 rootfs

- zone0：Debian 12 + hvisor-tool/hvisor.ko + 工具；
- zone1：Debian 12 + RKNN/RKLLM + Python/Flask+gunicorn + vendor 库 + kernel modules；
- rootfs ro；数据/模型/日志放 data；
- full-root overlay upper 在 data；
- 不把模型和前端 devDependencies 放进 rootfs。

### 6.6 U-Boot 与 boot.scr

```bash
cd <SDK>/u-boot
make rk3588_defconfig
# 合并 AMP 配置（或手动打开 CONFIG_AMP / CONFIG_ROCKCHIP_AMP）
scripts/kconfig/merge_config.sh .config configs/rk-amp.config
# 确认：CONFIG_BOOTDELAY=5；CONFIG_CMD_EXT4 或 CONFIG_CMD_FAT；CONFIG_AMP / CONFIG_ROCKCHIP_AMP
make -j$(nproc)
```

- `uboot.img` 来自 U-Boot 构建；`trust.img` 由编译阶段用 SDK/rkbin 的 `trust_merger` 生成；`MiniLoaderAll.bin` 由 U-Boot TPL/SPL + SDK/rkbin 的 `boot_merger` 生成（`build-in-container.sh`）；`misc.img` 用 SDK/rkbin 对应产物。
- `boot.cmd`：
  ```text
  ext4load mmc 0:<hvisor_boot_part> 0x500000 hvisor.bin
  ext4load mmc 0:<hvisor_boot_part> 0x400000 board.dtb
  ext4load mmc 0:<hvisor_boot_part> 0x20000000 zone0.dtb
  ext4load mmc 0:<hvisor_boot_part> 0x20400000 Image
  bootm 0x500000 - 0x400000
  ```
- 生成 `boot.scr`：
  ```bash
  mkimage -A arm64 -T script -C none -n "hvisor boot" -d boot.cmd boot.scr
  ```
- 编译期 `CONFIG_BOOTCOMMAND` 指向：
  ```text
  ext4load mmc 0:<hvisor_boot_part> 0x43000000 boot.scr; source 0x43000000
  ```
- `CONFIG_BOOTDELAY=5`：5 秒内按键进 prompt，否则执行 `bootcmd`。
- 若保存过旧环境，首次 `env default -a; saveenv` 或擦环境，否则旧 `bootcmd`/`bootdelay` 会覆盖编译期默认值。

### 6.7 Linux kernel（zone0/zone1）

```bash
cd <SDK>/kernel-6.1
make ARCH=arm64 rockchip_linux_defconfig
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
./build.sh -AKCu -d rk3588-sysoul_x3300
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
- 模型和前端 devDependencies 不放进 rootfs；截图工具 Playwright 只在开发机。

### 6.10 update.img 与分区镜像

- `update.img` 可由 Rockchip `Linux_Pack_Firmware`/`mkupdate.sh` 按 `package-file` 打包；
- 当前完整布局超过 4GiB 时，`update.img` 容易失败；建议：
  - `update.img` 只放 bootloader + hvisor_boot + amp（体积小）；
  - rootfs/data/Android 系统盘/userdata 按分区直刷；
- 分区直刷可用 `upgrade_tool`/`rkdeveloptool`/Linux `dd`，以 `by-partlabel` 或 `parameter` 偏移为准；
- 完整命令见 §17。

---

## 7. 烧写与首次部署

> 以下命令均为示例，设备名必须按现场 `lsblk`/`by-partlabel` 替换。

1. 在 eMMC 上创建 GPT 和分区（见 §4.2）。
2. 写入 bootloader：loader/security/uboot/trust/misc。
3. 格式化 `hvisor_boot` 为 ext4，写入 hvisor/DTB/Image/boot.scr。
4. 写入 `amp.img` 到 `amp` 分区起始。
5. 写入 `zone0_rootfs`/`zone1_rootfs`（ro ext4/erofs）。
6. 格式化 `zone0_data`/`zone1_data` 为 ext4。
7. 写入 `zone2_android` 系统盘（嵌套 GPT，无 userdata）。
8. 在 `zone2_data` 创建 GPT + userdata 分区，首次由 Android 格式化。
9. 启动 U-Boot，确认 5 秒后自动进入 hvisor。
10. 在 zone0 挂载/检查 `hvisor_boot`，启动 hvisor-tool，再启动 zone1/zone2。

> 不把 `update.img` 当成唯一部署方式：整体镜像可能超过 4GiB，且 Android raw 盘较大；建议按分区直接刷写，保留可恢复路径。

---

## 8. zone0：根 Linux

- Debian 12；rootfs ro；full-root overlay；
- `/data`：zone0_data 的 overlay upper/work；
- hvisor-tool、`hvisor.ko`、zone 配置；
- 网络：zone0 管理网，zone1/zone2 的 virtio-net；
- **不在这里跑 RKLLM/Python 模型**；AI 服务在 zone1。

---

## 9. zone1：AI Linux

- Debian 12；rootfs ro；data overlay；
- RKNN runtime：`librknnrt.so`、`rknn_server`；
- RKLLM runtime：`librkllmrt.so` 1.3.0；
- MiniCPM4 模型放 `zone1_data/models`；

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

Python Flask + gunicorn 在 zone1 运行：

```bash
RKLLM_MODEL_PATH=/data/models/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm \
RKLLM_LIB=/opt/rkllm/lib/librkllmrt.so \
WEB_ROOT=/opt/rkllm/public \
gunicorn --workers 1 --worker-class gthread --threads 4 --timeout 0 \
  --bind 0.0.0.0:8080 flask_server:app
```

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

截图：

- `rkllm-web/screenshots/portrait.png`
- `rkllm-web/screenshots/landscape.png`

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

- 5 秒超时内进入 prompt；
- 可从 hvisor_boot 备份或外部介质加载；
- 旧环境变量可能覆盖 bootcmd/bootdelay，必要时 `env default -a; saveenv`。

---

## 14. 故障排查

| 现象 | 优先检查 |
|---|---|
| U-Boot 不进 hvisor | boot.scr 路径、ext4 读取、bootcmd、环境变量 |
| hvisor 启动后 zone0 挂起 | kernel/DTB 地址、hvisor_boot 文件、串口 |
| zone1 起不来 | hvisor-tool、内存/CPU、virtio/SCMI、kernel/DTB |
| Android 起不来 | vda/vdb、嵌套 GPT、boot_devices、super、SELinux |
| Android 挂载 /data 失败 | fstab `/dev/block/vdb1`、SELinux 标签、userdata GPT、vold/checkpoint |
| AMP 无 UART | CONFIG_AMP、amp 分区、UART5 1.5M、GPIO4_D4/D5 |
| `/api/chat` 503 | `RKLLM_MODEL_PATH`、模型文件、`librkllmrt.so`、模型版本 |
| `/api/status` tok_s 为 null | 还没有完成一次推理；跑一次后再看 |
| 流式不即时 | gunicorn gthread、`stream_with_context`、`X-Accel-Buffering`、fetch reader |

---

## 15. 已知限制

| 项 | 状态 |
|---|---|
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
| MiniCPM4 | `zone1_data/models/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm` |
| Web | `rkllm-web/public/` |
| 手册 | `rk3588-hvisor-manual.md` |

### 16.3 部署检查清单

- [ ] eMMC GPT 分区与 §4 一致；
- [ ] bootloader/hvisor_boot/amp 写入；
- [ ] zone0/zone1 rootfs ro + data；
- [ ] zone2 系统盘 nested GPT（无 userdata）；
- [ ] zone2_data GPT userdata；
- [ ] fstab `/dev/block/vdb1`、SELinux 标签、recovery fstab；
- [ ] hvisor-tool zone2 两个 blk；
- [ ] AMP U-Boot 配置与 UART5；
- [ ] `/api/status` 与真实 tok/s；
- [ ] 升级/回滚路径演练。

---

## 17. 端到端操作流程

> 这一章把 §1–§16 串成“照着做”的顺序。命令中的 `<SDK>`、`<ANDROID_SDK>`、`<hvisor_boot_part>`、IP 和分区名都要按现场替换。所有示例都不包含真实密钥、密码、序列号。

### 17.1 准备主机、SDK 与工具链

**目标机**：RK3588 板卡、128GB eMMC、串口（UART2，1500000 8N1）、USB OTG；主机与板卡在同一网段，主机示例 IP `192.168.255.1`。

**主机依赖**：

```bash
sudo apt install -y git build-essential bc bison flex \
  libssl-dev libncurses-dev python3 python3-pip python2.7 \
  p7zip-full rsync cpio unzip file \
  qemu-user-static debootstrap e2fsprogs gdisk \
  picocom minicom android-tools-adb android-tools-fastboot
```

> 两个 SDK 自带的 repo 工具版本不同：Linux 6.1 SDK 的旧 repo（1.23）依赖 Python 2.7（使用 `formatter` 模块，用 Python 3 执行会报 `No module named 'formatter'`）；Android 14 SDK 的 repo（2.17）要求 Python 3.5+（软性要求 3.6+），不能再用 Python 2.7。Ubuntu 24.04/26.04 宿主机不再提供 `python2.7`，推荐直接用 `program/build/extract-sdks.sh` 在 Ubuntu 22.04 容器里完成下面全部解压步骤（容器内同时有 `python2.7` 和 `python3`）。

**目录布局**（与 `program/build/*.sh` 的默认路径一致；换路径时导出 `HAIER`/`SDK`/`OUT` 等变量）：

```bash
export WORK=~/data/haier
export SDK="$WORK/linux61_sdk"          # Linux 6.1 SDK 解压目录，约 40 GiB
export ANDROID_SDK="$WORK/android14_sdk" # Android 14 SDK 解压目录，约 175 GiB
mkdir -p "$WORK/sdk_origin/linux61" "$WORK/sdk_origin/android14"
```

原始包放在 `sdk_origin` 下（可从旧机器 rsync，或按厂商包目录放入）：

```text
~/data/haier/sdk_origin/linux61/base-v1.1.1e/   # linux_sdk_tar/*.split00..04、md5sum.txt、sdk_tools.sh
~/data/haier/sdk_origin/linux61/bundle/         # rk3588-v1.1.1e→v1.3.0e 的 4 个 .7z 升级包
~/data/haier/sdk_origin/linux61/rootfs/         # Debian12-Xfce_rootfs_v1.2-73_20260130.7z
~/data/haier/sdk_origin/android14/              # Rockchip_Android14.0_SDK_RELEASE.tar.gz00..20 与 md5
```

**容器内一键解压（推荐；宿主机无需 Python 2.7）**：

```bash
"$WORK/program/build/extract-sdks.sh"
```

脚本使用单一镜像 `hvisor-builder:22.04`（`program/build/Dockerfile`，含 `python2.7`/`python3`/`7z`/`git`/`gcc-arm-none-eabi`/`scons` 以及打包工具）完成 Linux 6.1 与 Android 14 SDK 的 md5 校验、分卷解压、`repo sync -l`、4 个 bundle 升级和 `.chips` 软链，最后自动执行 `sdk-patches/apply.sh`（`APPLY=0` 可跳过）。目标目录必须为空，否则脚本拒绝覆盖。

下面是不使用容器时的手动命令（需要宿主机有 `python2.7` 和 `python3`）。`.repo` 分卷中只有 repo 元数据和 git 对象；`repo sync -l`（`-l` 表示只从本地对象库读取，不联网）负责按 manifest 检出各项目的工作树，跳过它就不会有 `kernel-6.1`/`u-boot`/`device` 等源码目录，后续 bundle 也无法应用。

**Linux 6.1 SDK 解压**（校验 → 解 `.repo` 分卷 → 本地 `repo sync` → 顺序应用 4 个升级 bundle → 建芯片软链）：

```bash
set -euo pipefail
cd "$WORK/sdk_origin/linux61/base-v1.1.1e"
md5sum -c md5sum.txt

mkdir -p "$SDK"
cat linux_sdk_tar/rk3588_linux6.1_release_20250513_v1.1.1e.sdk.split{00..04} \
  | tar -x -C "$SDK"

cd "$SDK"
python2.7 .repo/repo/repo sync -l
python2.7 .repo/repo/repo start firefly --all

for b in \
  rk3588-v1.1.1e-to-v1.3.0b \
  rk3588-v1.3.0b-to-v1.3.0c \
  rk3588-v1.3.0c-to-v1.3.0d \
  rk3588-v1.3.0d-to-v1.3.0e
do
  7z x -y -o"$PWD" "$WORK/sdk_origin/linux61/bundle/$b.7z"
  bash "./$b/bundle_update.sh"
done

ln -sfn .chips/rk3588 "$SDK/device/rockchip/.chip"
ln -sfn .chips/rk3588 "$SDK/device/rockchip/rk3588"
git -C "$SDK/kernel-6.1" describe --tags   # 期望：rk3588/linux6.1_release_v1.3.0e
```

**Android 14 SDK 解压**（校验 → 合并 21 个分卷解压 → 本地恢复工作树）：

```bash
set -euo pipefail
cd "$WORK/sdk_origin/android14"
tr -d '\r' < Rockchip_Android14.0_SDK_RELEASE.tar.gz.md5sum.txt | md5sum -c -

mkdir -p "$ANDROID_SDK"
# 不要把 .md5sum.txt 一起 cat，否则 tar 末尾会报 invalid compressed data
cat Rockchip_Android14.0_SDK_RELEASE.tar.gz{00..20} | tar -xz -C "$ANDROID_SDK"

cd "$ANDROID_SDK"
python3 .repo/repo/repo sync -l   # Android 14 repo 需要 Python 3.5+；本地恢复工作树（约 175 GiB）
```

**刷入板级文件**（两个 SDK 都解压完成后执行）：

```bash
LINUX_SDK="$SDK" ANDROID_SDK="$ANDROID_SDK" \
  "$WORK/program/sdk-patches/apply.sh"
```

- Linux 6.1 SDK：内核、U-Boot、rkbin、Buildroot/Debian、打包工具；最终版本 v1.3.0e；
- Android 14 SDK：当前基线（实际 kernel 6.1.99）；GKI split boot、non-A/B dynamic super、vendor_boot/metadata ext4 已按 `program/build/README.md` 的流程生成；
- 解压后按 `program/inputs.md` 准备外部输入（模型、`librkllmrt.so`、`zone1-python` 等；`amp.img`、`trust.img`、`MiniLoaderAll.bin` 由编译阶段从 Linux SDK 生成）；`program/build/run.sh` 首次会自动构建 `hvisor-builder:22.04` 镜像；编译与打包已拆成独立阶段（`run.sh` / `run-android.sh` / `package.sh`）。

**Rust 工具链**（hvisor 的 `rust-toolchain.toml` 固定 `nightly-2026-11-01`）：

```bash
export PATH="$HOME/.cargo/bin:$PATH"
rustup toolchain install nightly-2026-11-01 --profile minimal
rustup component add --toolchain nightly-2026-11-01 \
  rust-src llvm-tools-preview rustfmt clippy rust-analyzer
rustup component list --installed --toolchain nightly-2026-11-01
```

- `rust-src` 供 `-Z build-std=core,alloc` 使用，`llvm-tools-preview` 提供 `llvm-objcopy`/`llvm-nm`（见 `hvisor/Makefile`）；
- 不需要 `rustup target add`：实际 target `aarch64-unknown-none-softfloat` 是 rustc 内建 target，由 `build-std` 编译；
- `rustup component add` 不加 `--toolchain` 会装到默认 stable，必须指定 `--toolchain nightly-2026-11-01`。

**交叉工具链**：

```bash
export PATH="$SDK/prebuilts/gcc/linux-x86/aarch64/gcc-arm-10.3-2021.07-x86_64-aarch64-none-linux-gnu/bin:$PATH"
aarch64-none-linux-gnu-gcc --version
```

### 17.2 编译 hvisor 与 hvisor-tool

```bash
cd "$WORK"
git clone --recurse-submodules -b luanlai/haier \
  git@github.com:agicy/hvisor.git hvisor
cd hvisor
git checkout e92d73aef24cfd77401bceb8542589a6afc3d6ab
make BID=aarch64/sysoul_x3300 defconfig
make all BID=aarch64/sysoul_x3300
ls -l target/aarch64-unknown-none/release/hvisor.bin
```

```bash
cd "$WORK/hvisor"
make -C hvisor-tool all ARCH=arm64 LOG=LOG_INFO \
  KDIR="$SDK/kernel-6.1" VIRTIO_SCMI=y \
  OUTPUT_DIR="$WORK/out/hvisor-tool"
ls -l "$WORK/out/hvisor-tool/hvisor" "$WORK/out/hvisor-tool/hvisor.ko"
```

- `hvisor.ko` 必须和最终 zone0 内核版本/配置一致；换内核后要重编。
- 确认 ABI：`MAX_ZONE_NUM`、`MAX_DEVS`、`CONFIG_MAGIC_VERSION` 与 hvisor-tool 一致；`luanlai/haier` 的 `e92d73ae` 当前为 16/128/7。
- 产物路径见 §16.2。

### 17.3 编译 U-Boot 与 boot.scr

```bash
cd "$SDK/u-boot"
make rk3588_defconfig
# 合并 AMP 配置
scripts/kconfig/merge_config.sh .config configs/rk-amp.config
# 用 menuconfig 或直接改 .config：
# CONFIG_BOOTDELAY=5
# CONFIG_AMP=y
# CONFIG_ROCKCHIP_AMP=y
# CONFIG_ROCKCHIP_SMCCC=y
# CONFIG_CMD_EXT4=y 或 CONFIG_CMD_FAT=y
# CONFIG_BOOTCOMMAND="ext4load mmc 0:<hvisor_boot_part> 0x43000000 boot.scr; source 0x43000000"
make -j$(nproc)
```

- U-Boot 产物：`uboot.img`；`trust.img` 由编译阶段用 SDK/rkbin 的 `trust_merger` 生成；`MiniLoaderAll.bin` 由 U-Boot TPL/SPL + SDK/rkbin 的 `boot_merger` 生成（`build-in-container.sh`）；`misc.img` 用 SDK/rkbin 对应产物。
- `hvisor_boot` 的 ext4 分区号要填对（本方案通常是 `mmc 0:5`，以 `sgdisk -p` 为准）。
- 生成 `boot.scr`：

```bash
cat > boot.cmd <<'EOF'
ext4load mmc 0:<hvisor_boot_part> 0x500000 hvisor.bin
ext4load mmc 0:<hvisor_boot_part> 0x400000 board.dtb
ext4load mmc 0:<hvisor_boot_part> 0x20000000 zone0.dtb
ext4load mmc 0:<hvisor_boot_part> 0x20400000 Image
bootm 0x500000 - 0x400000
EOF
mkimage -A arm64 -T script -C none -n "hvisor boot" -d boot.cmd boot.scr
```

- 若 U-Boot 没有 `CONFIG_FS_EXT4`，`ext4load` 会失败：要么加 `CONFIG_FS_EXT4=y`，要么把 `hvisor_boot` 改成 FAT 并用 `fatload`。
- 保存过旧环境时，首次进 prompt 执行 `env default -a; saveenv`，否则旧的 `bootcmd`/`bootdelay` 会覆盖编译期默认值。

### 17.4 编译 kernel、DTB 与 rootfs

**kernel 6.1：**

```bash
cd "$SDK/kernel-6.1"
make ARCH=arm64 rockchip_linux_defconfig
# 确认 SCMI/VirtIO（见 §9.2）与 zone 需要的 NPU/GPU/Android 驱动
make ARCH=arm64 Image dtbs modules -j$(nproc)
```

**DTB：**

```bash
cd "$WORK/hvisor/platform/aarch64/sysoul_x3300-scmi/image/dts"
make          # 或按 Makefile 用 dtc -I dts -O dtb
ls *.dtb
```

- zone0：`sysoul_iron.dtb`、`zone0.dtb`；
- zone1：`zone1-linux-npu.dtb`；
- zone2：Android 对应 DTB；
- 产物和 `Image`、zone1/zone2 kernel/DTB 放进 `hvisor_boot` 或各 zone 可访问的存储。

**Debian 12 rootfs（zone0/zone1 各一份）：**

```bash
cd "$WORK"
sudo debootstrap --arch=arm64 --foreign bookworm rootfs-arm64 http://<debian-mirror>
sudo cp /usr/bin/qemu-aarch64-static rootfs-arm64/usr/bin/
sudo chroot rootfs-arm64 /debootstrap/debootstrap --second-stage
# 进入 chroot 安装 systemd/openssh/python3/python3-venv/network-manager/curl 等
```

- zone0 rootfs：hvisor-tool、`hvisor.ko`、zone JSON、boot 配置；不放模型；
- zone1 rootfs：RKNN/RKLLM runtime、Flask+gunicorn、`public/`、systemd 服务；模型放 `zone1_data`；
- 生成 ext4：

```bash
sudo mkfs.ext4 -d rootfs-arm64 -L zone0_rootfs zone0_rootfs.ext4 8G
sudo mkfs.ext4 -L zone0_data zone0_data.ext4 8G
sudo mkfs.ext4 -d rootfs-zone1 -L zone1_rootfs zone1_rootfs.ext4 12G
sudo mkfs.ext4 -L zone1_data zone1_data.ext4 16G
```

- rootfs 最终 ro 挂载；overlay upper/work 放各自 data 盘；
- 模型文件不要进 rootfs，放 `zone1_data/models/`。

### 17.5 编译 AMP

```bash
~/data/haier/program/build/make-amp.sh
ls -l ~/data/haier/out/final/Image/amp.img
```

- 源码来自 Linux SDK 的 `rtos/bsp/rockchip/rk3588-mcu`、`rtos/bsp/rockchip/common` 和 `hal/`；需要 `arm-none-eabi` GCC 与 `scons`；
- `amp.img` 是 FIT，load 地址 `0x07b00000`；U-Boot 的 `amp_cpus_on()` 读 `amp` 分区；
- U-Boot 必须有 `CONFIG_AMP`/`CONFIG_ROCKCHIP_AMP`；
- 验证只看 UART5（M0）输出；rpmsg 不是本期要求。

### 17.6 准备 Android 系统盘与 userdata 盘

```bash
cd "$ANDROID_SDK"
source build/envsetup.sh
lunch sysoul_x3300-userdebug
./build.sh -AKCu -d rk3588-sysoul_x3300
```

- 当前基线 Android 14 / GKI（SDK 34，kernel 6.1.99）；
- 产物在 `out/target/product/sysoul_x3300/` 或 `rockdev/Image-sysoul_x3300/`：`boot.img`、`init_boot.img`、`vendor_boot.img`、`super.img`、`dtbo.img`、`vbmeta.img`、`baseparameter.img`、`kernel`、`resource.img`、`parameter.txt`；SDK 还会产出 `recovery.img`/`vendor_dlkm.img`，但 `recovery` 不写入 zone2 系统盘。

**系统盘（8GiB，嵌套 GPT，无 userdata）：**

- 按 §4.3 的偏移创建 `zone2_android.img`，或从 SDK `parameter.txt`/`rockdev` 生成后再删除 userdata 分区；
- 写入 `misc`、`dtbo`、`vbmeta`、`boot`、`init_boot`、`vendor_boot`、`baseparameter.img`（GPT 名 `baseparamer`）、`super`；`recovery`/`backup`/`cache` 保留为空；`metadata` 写入预格式化的 16 MiB ext4；
- 不要放 host 的 `security`/`uboot`/`trust`；
- 保留 `super` 后面的 free 空间。

**userdata 盘（8GiB）：**

```bash
truncate -s 8G zone2_data.img
sgdisk -n 1:0:0 -c 1:userdata -t 1:8300 zone2_data.img
```

- Android 首次启动由 fs_mgr/vold 格式化为 f2fs；
- fstab 用 `/dev/block/vdb1`；recovery fstab 同步；SELinux 加 `userdata_block_device` 标签；
- `/metadata` 留在系统盘。

**hvisor-tool zone2 两个 blk：**

```json
{ "type": "blk", "addr": "0xffa20000", "len": "0x200", "irq": "0x67", "img": "zone2_android.img", "status": "enable" }
{ "type": "blk", "addr": "0xffa30000", "len": "0x200", "irq": "0x68", "img": "zone2_data.img",  "status": "enable" }
```

- 地址/IRQ 只是示例，不能和 SCMI/console/net 冲突；以实际 zone JSON 为准。

### 17.7 生成 update.img 或分区镜像

**hvisor_boot（ext4，512MiB）：**

```bash
mkdir -p hvisor_boot
cp hvisor.bin boot.scr board.dtb zone0.dtb Image \
   zone1-Image zone1-linux-npu.dtb zone2-Image zone2-android.dtb \
   hvisor_boot/
# hvisor-tool / zone JSON 属于 zone0 rootfs，不需要放进 hvisor_boot
mkfs.ext4 -d hvisor_boot -L hvisor_boot hvisor_boot.ext4 512M
```

**最小 update.img**（bootloader + hvisor_boot + amp）：

```bash
cd "$SDK/tools/linux/Linux_Pack_Firmware/rockdev"
cat > package-file <<'EOF'
# NAME          IMAGE
parameter       parameter.txt
uboot           uboot.img
trust           trust.img
misc            misc.img
hvisor_boot     hvisor_boot.ext4
amp             amp.img
EOF
./mkupdate.sh
ls -l update.img
```

- `package-file` 的格式/`mkupdate.sh` 参数随 SDK 版本略有差异，以 `rockdev/README` 为准；
- 当前完整布局超过 4GiB 时，`update.img` 可能失败或不可靠；**推荐只把 bootloader + hvisor_boot + amp 放进 update.img**，其余分区直刷；
- 若你的工具确认支持 >4GiB，可把 `zone0_rootfs`/`zone1_rootfs` 也加进 `package-file`，但必须实测。

**其余分区镜像**：

- `zone0_rootfs.ext4`、`zone0_data.ext4`、`zone1_rootfs.ext4`、`zone1_data.ext4`；
- `zone2_android.img`、`zone2_data.img`；
- `rootfs`/`data` 分区大小与 §4.2 一致。

### 17.8 烧写

**进 loader/Maskrom：**

```bash
upgrade_tool ld                 # 列出设备
upgrade_tool uf update.img      # 最小 update.img
```

或：

```bash
upgrade_tool db <loader.bin>
upgrade_tool di -p parameter.txt
```

**分区直刷：**

```bash
# 以 by-partlabel 为例；设备名按 lsblk 替换
sudo dd if=zone0_rootfs.ext4 of=/dev/disk/by-partlabel/zone0_rootfs bs=4M conv=fsync
sudo dd if=zone0_data.ext4   of=/dev/disk/by-partlabel/zone0_data   bs=4M conv=fsync
sudo dd if=zone1_rootfs.ext4 of=/dev/disk/by-partlabel/zone1_rootfs bs=4M conv=fsync
sudo dd if=zone1_data.ext4   of=/dev/disk/by-partlabel/zone1_data   bs=4M conv=fsync
sudo dd if=zone2_android.img of=/dev/disk/by-partlabel/zone2_android bs=4M conv=fsync
sudo dd if=zone2_data.img    of=/dev/disk/by-partlabel/zone2_data    bs=4M conv=fsync
sync
```

- 也可用 `upgrade_tool wl <start_sector> <image>` 或 `rkdeveloptool wl`；
- 烧完执行 `sgdisk -p`/`lsblk -f` 检查 GPT 和文件系统；
- `zone2_data` 首次由 Android 格式化，host 侧不要预格式化。

### 17.9 启动：boot.scr + 5 秒打断

1. 串口接 UART2，1500000 8N1；上电。
2. U-Boot 打印 `Hit any key to stop autoboot: 5`：
   - 需要维护：5 秒内按键进 prompt；
   - 不打断：执行 `bootcmd`，读取 `boot.scr`。
3. 默认 `bootcmd`：

```text
ext4load mmc 0:<hvisor_boot_part> 0x43000000 boot.scr; source 0x43000000
```

4. `boot.scr` 加载并执行：

```text
ext4load mmc 0:<hvisor_boot_part> 0x500000 hvisor.bin
ext4load mmc 0:<hvisor_boot_part> 0x400000 board.dtb
ext4load mmc 0:<hvisor_boot_part> 0x20000000 zone0.dtb
ext4load mmc 0:<hvisor_boot_part> 0x20400000 Image
bootm 0x500000 - 0x400000
```

5. 看到 hvisor 日志、zone0 内核启动、登录提示。
6. 若没进 hvisor：
   - 确认 `hvisor_boot` 分区号、ext4/FAT 读取；
   - `printenv bootcmd`/`bootdelay`；
   - 旧环境变量用 `env default -a; saveenv` 清掉。

### 17.10 root Linux 内启动两个 zone

```bash
# zone0
insmod /lib/modules/$(uname -r)/extra/hvisor.ko
cd /opt/hvisor

# 1) 先起 virtio 后端（SCMI/blk/console/net）
nohup ./hvisor virtio start zones-ai-android.json \
  > /var/log/hvisor-virtio.log 2>&1 &

# 2) 再起 zone1（AI Linux）
./hvisor zone start zone1-ai.json

# 3) 再起 zone2（Android）
./hvisor zone start zone2-android.json

# 4) 查看
./hvisor zone list
```

- `zones-ai-android.json` 是 `virtio start` 的设备/内存配置；可以从 `hvisor-tool/examples/rk3588-aarch64/with_virtio_scmi/zones-npu-gpu-virtio.json` 改写；
- `zone1-ai.json`/`zone2-android.json` 是各自的 `zone start` 配置，含 `kernel_filepath`、`dtb_filepath`、CPU/RAM、设备地址；
- `virtio start` 必须先于 `zone start`；否则 zone 起来后找不到 virtio 设备；
- zone1 的 SCMI 配置见 §9.2；zone2 的两个 blk 见 §17.6；
- 控制台：zone1 走 virtio-console（hvisor-tool 的 pty/log）；zone2 Android 走 Android console/serial；具体以 hvisor-tool 输出为准；
- 停 zone：`./hvisor zone shutdown -id 1`、`./hvisor zone shutdown -id 2`。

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
- 需要外网时，在 zone0 开 `ip_forward`/NAT；DNS 可用 `192.168.255.1` 或现场 DNS；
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
- [ ] hvisor.bin、boot.scr、DTB、Image、zone kernel/DTB 在 hvisor_boot；
- [ ] GPT 分区名/偏移与 §4.2 一致；hvisor_boot ext4 可读；
- [ ] amp 分区/U-Boot AMP/UART5 输出；
- [ ] zone0/zone1 rootfs ro + data overlay；
- [ ] zone2 系统盘 nested GPT 无 userdata；zone2_data GPT userdata；
- [ ] Android fstab `/dev/block/vdb1`、SELinux、recovery fstab；
- [ ] `hvisor virtio start` 先于 `hvisor zone start`；
- [ ] zone1 SCMI dmesg 正常、NPU 可用；
- [ ] br0/tap0/tap1、三 zone ping；
- [ ] `/api/status` ready、`/api/chat` 流式、tok/s 实测；
- [ ] 回滚：hvisor_boot 备份、rootfs 旧版本、userdata 备份。

> 当前系统按 Android 14/GKI 维护；本文档记录当前部署配置，性能数据以实测为准。
