# RK3588 hvisor 多 zone 项目（haier）

本目录收纳 RK3588 hvisor 多 zone 项目的计划、手册和 SDK 状态。SDK 原始包与解压目录仍放在 `~/data/haier/` 下，便于和文档分开管理。

## 目录

```text
program/
├── plan/
│   └── rk3588-hvisor-plan.md          # 总体方案：架构、分区、启动、zone、AMP、服务
├── manual/
│   ├── rk3588-hvisor-manual.md        # 17 章部署手册（Markdown 源）
│   ├── rk3588-hvisor-manual.html      # 单文件 HTML，SVG 已内联
│   ├── rk3588-hvisor-manual-assets/   # Markdown 引用的 7 张 SVG
│   └── screenshots/                   # 手册渲染截图
├── sdk/
│   └── sdk-status.md                  # 当前 Linux 6.1 / Android 14 SDK 状态与校验
├── sdk-patches/
│   ├── apply.sh                       # 把板级文件刷入新解压的 SDK
│   ├── linux61/                       # Linux kernel + U-Boot 板级文件
│   └── android14/                     # Android product/kernel 板级文件
├── inputs.md                          # 仓库外的大输入/预编译产物清单
└── build/
    ├── Dockerfile                     # Ubuntu 22.04.5，非 root 构建
    ├── run.sh                         # 宿主机侧 overlay + docker run
    ├── build-in-container.sh          # 容器内构建与产物收集
    └── network/                       # zone0/zone1/zone2 网络脚本
```

## 文档入口

- [总体方案](plan/rk3588-hvisor-plan.md)
- [部署手册 Markdown](manual/rk3588-hvisor-manual.md)
- [部署手册 HTML](manual/rk3588-hvisor-manual.html)
- [SDK 状态](sdk/sdk-status.md)
- [构建容器](build/README.md)

## 当前状态

- 方案、分区、前端、AMP 固件、MiniCPM4 转换已完成；
- Linux 6.1 SDK 已解压到 `~/data/haier/linux61_sdk`，源码约 40G，已更新到 v1.3.0e；
- Android 14 SDK 已解压并 local sync 到 `~/data/haier/android14_sdk`，约 175G，实际 kernel 为 6.1.99；
- Android zone2 使用 **GKI** split boot：boot.img + init_boot.img + vendor_boot.img，非 A/B super、单 slot；
- 已按 `AUTOBOOT-ANDROID.md` 补上 fake dclk（62,526,316 Hz）、root `clkset`/`hvisor-dclk.service`、pty reader、SD/UART5 M0；
- hvisor/hvisor-tool 的板级验证、Android guest 真板启动、三个 zone 的真板联调仍待完成；
- 手册仍是 **0.1 草案**，Android 14 相关章节需要根据新 SDK 回填。

## 重建顺序

```bash
# 1. 新解压 SDK 后先刷入板级文件
LINUX_SDK=~/data/haier/linux61_sdk \
ANDROID_SDK=~/data/haier/android14_sdk \
program/sdk-patches/apply.sh

# 2. 准备外部输入（模型/runtime/amp/trust/parameter/zone1-python 等）
program/build/fetch-inputs.sh

# 3. hvisor + Linux + U-Boot + hvisor-tool + zone DTB
program/build/run.sh

# 4. Android 14 非 GKI 产物
program/build/run-android.sh

# 5. zone2 Android 镜像、rootfs、hvisor_boot、deploy
program/build/update-android-zone2.sh
program/build/make-rootfs.sh
program/build/make-deploy.sh
```


## 说明

- 本目录是整理后的副本，原始计划/手册仍保留在 `~/workspace/`；
- `~/workspace/program` 是指向本目录的符号链接；
- 手册 Markdown 的图片使用相对路径 `rk3588-hvisor-manual-assets/...`，请保持手册和 assets 目录同级；
- 大输入/预编译产物见 `inputs.md`；不要把 original SDK 或 Debian base 镜像复制进本仓库；
- 不要在此目录写入密钥、密码、序列号或现场凭据。
