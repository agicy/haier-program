# SDK 状态（2026-11-23）

## 路径

```text
~/data/haier/
├── sdk_origin/
│   ├── linux61/base-v1.1.1e/     # Linux 6.1 原始分卷 + sdk_tools.sh + md5
│   ├── linux61/bundle/           # v1.1.1e→v1.3.0b→c→d→e 更新包
│   ├── linux61/rootfs/           # Debian 12 base rootfs 7z
│   ├── android14/                # Android 14 原始 21 个分卷 + md5 + PDF
│   └── prebuilt-inputs.zip       # RKLLM runtime/模型 + zone1-python
├── linux61_sdk/                  # 解压后 Linux 6.1 源码，约 40G
├── android14_sdk/                # 解压并 local sync 后 Android 14 工作树（脚本默认删除 .repo）
└── logs/                         # 历史解压、校验、repo/bundle 日志
```

## Linux 6.1

- checksum：`base-v1.1.1e/md5sum.txt` 的 **5 个分卷全部 OK**；
- `bundle/` 下 4 个 `.7z` 没有随包 md5，已按顺序应用，日志均为 `rc=0`；
- 最终源码版本：v1.3.0e（与 `~/data/Linux6.1_SDK/Firefly_SDK` 的 `device/rockchip/rk3588` 提交一致）；
- 已建立：

```text
device/rockchip/.chip -> .chips/rk3588
device/rockchip/rk3588 -> .chips/rk3588
```

- 解压/同步注意：旧 repo 需要 Python 2.7；用 Python 3.10 会因 `formatter` 模块缺失失败。

### RT-Thread

Linux SDK 已包含 RT-Thread：

```text
linux61_sdk/rtos/                         约 2.8G
linux61_sdk/hal/                          约 65M
linux61_sdk/rtos/bsp/rockchip/rk3588-mcu/ # PMU Cortex-M0
linux61_sdk/rtos/bsp/rockchip/rk3588-64/
```

关键配置：

- `rk3588-mcu/rtconfig.py`：`ARCH = 'arm'`、`CPU = 'cortex-m0'`
- TCM：`0x20000000`
- console：`RT_USING_UART5=y`，`uart5`
- AMP FIT：`Image/amp.its`，`load = <0x07b00000>`
- 链接脚本含 `LINUX_RPMSG`/`rpmsg` 共享内存定义

## Android 14

- checksum：重传后 `Rockchip_Android14.0_SDK_RELEASE.tar.gz00..20` **21/21 全部 OK**；`09`、`12` 均为 4G；
- 解压后 `.repo` 约 86G；`repo sync -l` 成功，工作树约 175G；
- `program/build/extract-sdks.sh` 在同步完成后默认删除 `android14_sdk/.repo`
  以节省空间（`KEEP_REPO=1` 可保留）；构建只使用工作树；
- Android 版本：

```text
PLATFORM_VERSION_LAST_STABLE := 14
DEFAULT_PLATFORM_VERSION := UP1A
```

- kernel：

```text
android14_sdk/kernel-6.1/Makefile
VERSION = 6
PATCHLEVEL = 1
SUBLEVEL = 99
```

- product：

```text
device/rockchip/rk3588/AndroidProducts.mk
  rk3588_t-userdebug
  rk3588_t-user
  # program/sdk-patches/apply.sh 之后还注册 sysoul_x3300-userdebug / sysoul_x3300-user
```

- `/.repo/project.list` 明确包含 `kernel-6.1` 和 `kernel/prebuilts/6.1/arm64`。

### Android 解压/同步注意

- 分卷是 `tar.gz00..20`，用 `cat ...tar.gz?? | tar -xz -C ...`；
- 不要把 `.md5sum.txt` 一起 cat，否则会在结尾出现 `invalid compressed data`；
- md5 文件是 CRLF，校验用 `tr -d '\r' | md5sum -c -`；
- Android 14 的 repo 工具（2.17）需要 Python 3.5+，用 `python3 .repo/repo/repo sync -l` 完成本地恢复；只有 Linux 6.1 SDK 的旧 repo（1.23）需要 `python2.7`。

## hvisor monorepo

- `hvisor-tool` 已在上游 monorepo 的 `hvisor/hvisor-tool` 内，**不需要单独 clone**；
- 已初始化子模块 `hvisor-tool/cJSON`；
- 当前 hvisor `luanlai/haier` @ `e92d73ae`：`MAX_ZONE_NUM=16`、`MAX_DEVS=128`、`CONFIG_MAGIC_VERSION=0x7`；
- hvisor-tool 头文件中的 `MAX_DEVS=128`、`CONFIG_MAGIC_VERSION=0x07`，与 hvisor 匹配。

## 已知待办

- Android 14 的 fstab/dynamic partitions/AVB/vendor_boot、userdata 独立盘和 virtio 配置已按当前 SDK 构建并通过 preflight；当前系统使用；
- 手册按当前 Android 14/GKI 系统维护；
- hvisor/hvisor-tool、Android guest、三 zone 网络与服务已按当前系统集成；
- 真板 RKLLM/NPU 的 tok/s 仍需实测。

## 原始包保留位置

- Linux 原始包：`~/data/haier/sdk_origin/linux61/`
- Android 原始包：`~/data/haier/sdk_origin/android14/`
- 旧的 `~/data/Linux6.1_SDK/Firefly_SDK` 解压树仍保留，作为对照/历史工作区，不是本次 haier 的交付目录。
