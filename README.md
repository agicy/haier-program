# RK3588 hvisor 多 zone 项目（haier）

本目录收纳 RK3588 hvisor 多 zone 项目的计划、手册和 SDK 状态。SDK 原始包与解压目录仍放在 `~/data/haier/` 下，便于和文档分开管理。

## 目录

```text
program/
├── plan/
│   └── rk3588-hvisor-plan.md          # 总体方案：架构、分区、启动、zone、AMP、服务
├── manual/
│   ├── rk3588-hvisor-manual.md        # 17 章部署手册（Markdown 源）
│   ├── rk3588-hvisor-manual.html      # 单文件 HTML，CSS/JS/SVG 已内联
│   ├── html/                          # 分章多页版 HTML（index.html + ch01..ch17.html + assets/）
│   ├── render-manual-html.py          # 由 Markdown 生成单文件版与分章多页版
│   ├── rk3588-hvisor-manual-assets/   # Markdown 引用的 7 张 SVG
│   └── screenshots/                   # 手册渲染截图
├── sdk/
│   └── sdk-status.md                  # 当前 Linux 6.1 / Android 14 SDK 状态与校验
├── sdk-patches/
│   ├── apply.sh                       # 把板级文件刷入新解压的 SDK
│   ├── linux61/                       # Linux kernel + U-Boot 板级文件
│   └── android14/                     # Android product/kernel 板级文件
├── initramfs/                         # zone0/zone1 外部 initramfs 源（busybox + init）
├── zone1-http/                        # zone1 Flask/gunicorn 前后端（public/ + flask_server.py）
├── docs/                              # 问题报告（virtio-blk ext4 recovery 慢等）
├── inputs.md                          # 仓库外的大输入/预编译产物清单
├── inputs/parameter.txt               # 标准 GPT 分区表（fetch-inputs 复制到 out/final）
└── build/
    ├── Dockerfile                     # 单一 Ubuntu 22.04 镜像（解压/编译/打包/AMP 依赖）
    ├── extract-sdks.sh                # 宿主机入口：解压阶段
    ├── extract-sdks-in-container.sh   # 容器内解压 repo/bundle/分卷
    ├── run.sh / run-android.sh        # 宿主机入口：Linux / Android 编译阶段
    ├── build-in-container.sh          # 容器内编译（linux|android）
    ├── package.sh                     # 宿主机入口：打包阶段
    ├── package-in-container.sh        # 容器内打包 rootfs/hvisor_boot/update.img
    ├── fetch-inputs.sh                # 宿主机入口：外部输入准备
    ├── fetch-inputs-in-container.sh   # 容器内解包 prebuilt-inputs.zip/准备输入
    ├── make-disk-images.sh            # 从零创建 data 盘与 zone2 嵌套 GPT
    ├── make-*.sh                      # 其余子步骤脚本
    ├── preflight.py                   # 静态检查（写入 deploy/preflight.log）
    ├── setup-zone-services.sh         # 向 rootfs 镜像安装 systemd 单元与网络脚本
    ├── services/                      # systemd 单元与 gpu-rebind/set-dclk/wait-virtio-ready 脚本
    ├── prune-android-out.sh           # 裁剪 android-out（默认 dry-run）
    ├── flash-update-img.sh            # 烧 deploy/update.img（Loader/Maskrom 自动处理）
    ├── flash-full-deploy.sh           # direct 烧录 11 个分区 + loader
    ├── rebind-gpu.sh                  # zone2 Android GPU 首次 probe 失败绕过
    └── network/                       # zone0/zone1/zone2 网络脚本
```

## 文档入口

- [总体方案](plan/rk3588-hvisor-plan.md)
- [部署手册 Markdown](manual/rk3588-hvisor-manual.md)
- [部署手册 HTML（单文件）](manual/rk3588-hvisor-manual.html)
- [部署手册 HTML（分章多页）](manual/html/index.html)
- [SDK 状态](sdk/sdk-status.md)
- [virtio-blk ext4 recovery 慢问题报告](docs/virtio-blk-ext4-recovery-slow.md)
- [构建容器](build/README.md)

## 当前状态

- 方案、分区、前端、AMP 固件、MiniCPM4 转换已完成；
- Linux 6.1 SDK 已解压到 `~/data/haier/linux61_sdk`，源码约 40G，已更新到 v1.3.0e；
- Android 14 SDK 已解压并 local sync 到 `~/data/haier/android14_sdk`，约 175G，实际 kernel 为 6.1.99；
- Android zone2 使用 **GKI** split boot：boot.img + init_boot.img + vendor_boot.img，非 A/B super、单 slot；
- 已按 `AUTOBOOT-ANDROID.md` 补上 fake dclk（62,526,316 Hz）、root `clkset`/`hvisor-dclk.service`、pty reader、SD/UART5 M0；
- hvisor/hvisor-tool、Android guest 和三个 zone 已按当前系统集成；
- 手册按当前 Android 14/GKI 系统维护。

## 重建顺序

```bash
# 0. 解压 SDK（在统一 Ubuntu 22.04 容器内完成，宿主机无需 Python 2.7）
program/build/extract-sdks.sh

# 1. 新解压 SDK 后先刷入板级文件（extract-sdks.sh 已自动执行；手动解压时再跑）
LINUX_SDK=~/data/haier/linux61_sdk \
ANDROID_SDK=~/data/haier/android14_sdk \
program/sdk-patches/apply.sh

# 2. 准备外部输入（模型/runtime/parameter/zone1-python 等）
program/build/fetch-inputs.sh

# 3. 编译 Linux / hvisor / U-Boot / hvisor-tool / DTB / AMP
program/build/run.sh

# 4. 编译 Android 14 GKI 产物
program/build/run-android.sh

# 5. 打包阶段：zone2 镜像装配 + rootfs + hvisor_boot + deploy
program/build/package.sh
```

## 烧录速查

```bash
# 只烧 update.img（最小整包：loader + GPT + trust/uboot/misc + hvisor_boot + amp）
program/build/flash-update-img.sh --dry-run
program/build/flash-update-img.sh

# direct 全量分区（11 个分区 + loader）
program/build/flash-full-deploy.sh --dry-run
program/build/flash-full-deploy.sh      # 全新 eMMC / GPT 不匹配时加 --write-parameter

# zone2 Android GPU 首次 probe 失败绕过
program/build/rebind-gpu.sh
```

完整流程（Loader/Maskrom 模式、制品与 loader 校验、update.img vs direct、故障对照）见手册 §7；`update.img` md5 与分区 LBA 以 `deploy/` 下产物为准。


## 说明

- 本目录是整理后的副本，原始计划/手册仍保留在 `~/workspace/`；
- `~/workspace/program` 是指向本目录的符号链接；
- 手册 Markdown 的图片使用相对路径 `rk3588-hvisor-manual-assets/...`，请保持手册和 assets 目录同级；
- 手册 HTML 由 Markdown 生成：`python3 -m pip install markdown-it-py && python3 manual/render-manual-html.py`，同时输出单文件 `rk3588-hvisor-manual.html` 和分章多页版 `manual/html/`（共享 `manual/html/assets/` 的 CSS/JS）；
- 大输入/预编译产物见 `inputs.md`；不要把 original SDK 或 Debian base 镜像复制进本仓库；
- 不要在此目录写入密钥、密码、序列号或现场凭据。
