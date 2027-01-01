# RK3588 hvisor 多 zone + MiniCPM4 Chat

当前系统：zone0 Linux + zone1 AI Linux + zone2 Android 14 + RT-Thread AMP；zone3 已移除。

## 1. 目标

在 sysoul_x3300（RK3588，128GB eMMC，无 TF 卡）上：

- zone0：Debian 12，root Linux，跑 hvisor-tool。
- zone1：Debian 12，AI zone，跑 RKNN/RKLLM + chat 服务。
- zone2：Android guest，8GiB 系统 raw 盘内嵌 Android GPT + 8GiB 独立 userdata raw 盘；hvisor-tool 作为两个 virtio-blk 暴露。
- AMP：PMU Cortex-M0 RT-Thread，`amp` 分区，UART5 console，无 rpmsg。
- 单 eMMC GPT，raw 分区，U-Boot 从 eMMC 启动 hvisor。

## 2. 分区

| 分区 | 大小 | 内容 |
|---|---:|---|
| bootloader（loader 4 + security/uboot/trust/misc 各 4） | 20 MiB | Rockchip loader、U-Boot、trust、misc；security 可选 |
| hvisor_boot | 512 MiB | ext4；hvisor.bin、board DTB、zone0 DTB、Image、zone1 kernel/DTB、boot.scr |
| amp | 16 MiB | amp.img（RT-Thread FIT） |
| zone0_rootfs | 8 GiB | Debian 12 + hvisor-tool + hvisor.ko + 工具；ro |
| zone0_data | 8 GiB | ext4；full-root overlay upper/work；hvisor-tool 日志/配置 |
| zone1_rootfs | 12 GiB | Debian 12 + RKNN/RKLLM + Python 推理/静态前端；ro |
| zone1_data | 16 GiB | ext4；overlay upper/work；日志 |
| zone2_android | 8 GiB | 嵌套 GPT Android 系统盘；non-A/B；不含 userdata |
| zone2_data | 8 GiB | 独立 userdata 盘；Android fstab 指向第二块 virtio-blk |
| 未分配 spare | 约 58.7 GiB | eMMC over-provisioning、OTA、Android 扩容 |

合计约 **60.53 GiB**，128GB eMMC 可用约 119.24 GiB。

- `zone1_data` 扩到 24GiB：spare 约 50.7GiB。
- Android 系统盘扩到 12GiB：spare 约 54.7GiB；userdata 扩到 16GiB：约 50.7GiB。
- 两者都扩（zone1_data 24 + Android 12+16）：spare 约 38.7GiB。

rootfs 均为 **ro + full-root overlay**：rootfs lower 预装，运行写入进 data 的 upper。hvisor_boot 用 ext4，不用双目录；更新前手动备份。

### Android 14 SDK 实际分区（sysoul_x3300）

来源：`android-out/out/target/product/sysoul_x3300/parameter.txt` 和
`sgdisk -p out/android/zone2_android.img`，非 A/B：

| 分区 | 大小 |
|---|---:|
| security / uboot / trust / misc | 各 4 MiB（host bootloader，不入 zone2 系统盘） |
| dtbo | 4 MiB |
| vbmeta | 1 MiB |
| boot | 64 MiB |
| recovery | 96 MiB（保留，当前不生成 recovery 镜像） |
| backup | 384 MiB |
| cache | 384 MiB |
| metadata | 16 MiB（ext4 预格式化） |
| frp | 1 MiB |
| baseparamer | 1 MiB |
| super | 3 GiB（raw LP，动态分区） |
| init_boot | 4 MiB（GKI generic ramdisk） |
| vendor_boot | 32 MiB（GKI vendor ramdisk + modules） |
| userdata | 独立 `zone2_data`（8GiB），不放在系统盘 |

- 上表是 Android 14 SDK 的完整 parameter；hvisor 方案中 security/uboot/trust/misc 是 host bootloader，zone2 系统盘只放 guest 分区；userdata 独立到 `zone2_data`（见 §10）。
- GKI split boot 带来额外 `init_boot` 4 MiB 和 `vendor_boot` 32 MiB；`super` 仍为 3 GiB。
- 8GiB 系统盘 + 8GiB userdata 当前够用；若后续扩大 super 或改 A/B，可利用 spare 扩到 12GiB 系统 + 16GiB userdata。
- 独立 userdata：`zone2_data` 作为一个 virtio-blk；Android vendor fstab 的 `userdata` 指向第二块盘的 userdata 分区（如 `/dev/block/vdb1`），`/metadata` 仍留系统盘；hvisor-tool zone2 要配两个 blk，并验证 FBE、首启、OTA/recovery。

## 3. 启动与 rootfs

- hvisor_boot：ext4；U-Boot 默认 bootcmd 走 `distro_bootcmd` 扫描 bootable 分区的 `/boot.scr`，`CONFIG_BOOTDELAY=5`；5 秒内可进 prompt。
- 不用 `current/previous` 自动双目录；更新前把旧文件拷到 `backup/old/` 或 `zone0_data`。
- 本构建未启用持久化环境（`CONFIG_ENV_IS_NOWHERE`）；若串口看到旧环境变量覆盖 `bootcmd`/`bootdelay`，`env default -a` 即可（不需要/不能 `saveenv`）。
- zone0/zone1 rootfs：Debian 12，ro，full-root overlay；日志放 data；模型随 zone1 rootfs 部署（`/opt/rkllm-web/models/`）。

## 4. 服务架构

```text
Android zone2 / 浏览器
        |
        v  http://192.168.255.3:8080
Python Flask (gunicorn) — 静态 public/ + API
        |
        v  ctypes
librkllmrt.so / RK3588 NPU
```

- **前端只依赖 Python 后端**：Flask 同时服务 `public/` 静态页面和 API；不需要 Node/Fastify/npm。
- **Python 做推理**：Flask + gunicorn；单 worker、显式队列；不引入 FastAPI/uvicorn/C++。
- **固定参数**：`temperature=0.8`、`max_new_tokens=256`、`max_context=2048`、`thinking=off` 由后端固定；前端不提供修改入口，只展示只读值。
- **一问一答**：每个请求只带当前问题，不拼历史；`keep_history=0`；不维护 `_last_messages`/会话历史；每次请求独立（需要时清 KV cache）。
- API：`POST /api/chat` 只接受 `{question}`；服务端只发一条 user message；不读历史。
- **状态/指标**：`GET /api/status` 返回 model、quant、npu_ready、tok_s、memory_mb；`GET /api/metrics` 返回 `RKLLMPerfStat` 的 prefill/generate 数据。
- **流式**：RKLLM callback 直接写 `queue.Queue`，SSE generator 阻塞在 `q.get()`，**不再 5ms 轮询**。
- Flask 当前 `threaded=False` 会阻塞并发；改用 `gunicorn --workers 1 --threads 4 --timeout 0`；队列满时返回 429/503。
- Flask 用 `static_folder='public', static_url_path=''`；同一端口服务 `/` 和 `/api/*`，没有 CORS/代理。
- 端口：Python `0.0.0.0:8080`；systemd 管理；不需要 Node 8090。

Python 流式实现要点：

```python
# 回调 -> queue -> SSE，无轮询
q = queue.Queue()

def callback(result, userdata, state):
    if state == RKLLM_RUN_NORMAL:
        q.put(result.contents.text)
    elif state == RKLLM_RUN_FINISH:
        q.put(None)
    elif state == RKLLM_RUN_ERROR:
        q.put(Error)

def sse():
    while (item := q.get()) is not None:
        if isinstance(item, Exception):
            yield f"data: {json.dumps({'error': str(item)})}\n\n"
            break
        yield f"data: {json.dumps({'token': item}, ensure_ascii=False)}\n\n"
    yield "data: [DONE]\n\n"
```

- `rkllm_run` 放 worker thread；Flask 返回 `Response(stream_with_context(sse()), mimetype='text/event-stream')`。
- 删除 `generate_stream`/`run_inference` 里的 `time.sleep(0.005)`、`join(timeout=0.005)`、`global_text`、`_last_messages`。
- gunicorn 不会执行 `if __name__ == '__main__'`；把模型初始化移到模块级/工厂，用环境变量 `RKLLM_MODEL_PATH`、`TARGET_PLATFORM`、`LD_LIBRARY_PATH`。

## 5. 默认模型

- **MiniCPM4-0.5B W8A8**：官方 RK3588 ≈45.3 tok/s，TTFT ≈135ms，内存 ≈535MB；适合低延迟聊天。
- 模型文件必须是 **RKLLM 1.3.0 兼容** 的 `.rkllm`；不要直接使用 1.2.x 的预转模型。
- 部署位置：`/opt/rkllm-web/models/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm`（zone1 rootfs，由 `make-rootfs.sh` 写入）。
- 转换：从 HF 镜像（`HF_ENDPOINT=https://hf-mirror.com`）下载 `openbmb/MiniCPM4-0.5B`，用 RKLLM toolkit 1.3.0 在 CPU 上转 W8A8；`num_npu_core=3`、`optimization_level=0`、`max_context=2048`；输出文件打包时由 `make-rootfs.sh` 写入 zone1 rootfs。
- 转换已完成（2026-11-21）：604,863,980 B（约 577 MiB），sha256 `544c1a1845e789ee49e518eb3ec6a811ba89f97d42bea1215bcf5048a3b89e07`；转换成功不等于板端 runtime 已验证，仍需上板测 chat template 和出字。
- 备选：Qwen3-0.6B（≈33 tok/s）、Qwen3.5-0.8B（≈27 tok/s，质量更好）；Qwen2.5-0.5B 保留作对照。
- MiniCPM4 是 0.5B，复杂推理/长代码有限；先实测中文 Q&A、摘要、简单代码，再决定是否换回 0.8B。

## 6. 加速配置建议

Python/RKLLM：

- W8A8；不要用 W4A16（RK3588 上更慢）。
- `max_context_len = 2048`（聊天可 1024）；
- `max_new_tokens = 256`（最长 512）；
- `enabled_cpus_num = 3`，mask 只开 CPU4/5/6；和 4 核对比实测；
- 转换时 `num_npu_core = 3`、`optimization_level = 0`；
- `enable_thinking = false`；
- `keep_history = 0`，每个问题独立，不拼上下文；每次请求清 KV cache（或确认不保留）；
- 固定 system prompt 用 prompt cache（`--prompt_cache_path`）；
- `fix_freq_rk3588.sh` 锁 NPU 1GHz、CPU/DDR 高频；
- `taskset -c 4-7` 跑服务；
- `RKLLM_LOG_LEVEL=1`，看 `prefill_time_ms` / `generate_time_ms` / `generate_tokens`。

服务端：

- Python 单 worker + 队列；队列满返回 429/503，不要 `is_blocking` 直接 503；
- 前端用 SSE 流式输出；一问一答，不维护历史；
- NPU 是串行的，不要靠多进程/多 worker 硬扛；gunicorn 只 1 worker。

## 7. Python 静态前端

- 后端：Flask + gunicorn 同时服务 `public/` 和 API；不需要 Node/Fastify/npm。
- 前端：`public/` 下的原生 HTML/CSS/JS，**不需要编译**；Flask `static_folder` 直接服务；没有 `dist/`。
- 前端：`zone1-http/public/` 下的原生 HTML/CSS/JS；Playwright 截图只在开发机，仓库不带截图脚本。
- Python 优化版：`zone1-http/flask_server.py`；callback→`queue.Queue`→SSE（无 5ms 轮询）；`/api/chat` 只收 `{question}`；`/api/status` + `/api/metrics`；固定参数；静态 `public/`；模型在模块级初始化，环境变量 `RKLLM_MODEL_PATH`/`RKLLM_LIB`/`WEB_ROOT`。
- 运行依赖：Python Flask + gunicorn；前端静态；`librkllmrt` + MiniCPM4；无 Node/SQLite/FastAPI/Gradio/C++。
- UI：
  - 视觉：浅色、低装饰；白色/浅灰 + 单一蓝色；不用深色主题/复杂渐变；
  - 数据：模型名/W8A8/一问一答/SSE 是真实设计；45.3 tok/s、535 MB、NPU ready 是官方基准/占位；部署后用 `/api/status`、`/api/metrics` 接真实值；`?demo=1` 的 Q&A 只用于截图。
  - 固定参数：temperature 0.8、max tokens 256、thinking off；前端只读展示，不提供滑杆/输入；
  - 一问一答：只展示当前 Q&A；可清空/重答；不拼历史；
  - 流式 markdown、代码高亮、复制、停止、清空；
  - 连接/队列/模型状态；
  - 移动端触控目标 ≥44px。
- Android 横屏/竖屏：
  - `<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">`；
  - `100dvh`、`env(safe-area-inset-*)`、`visualViewport` 处理键盘；
  - `@media (orientation: landscape)`：左侧状态/模型，右侧聊天；
  - 竖屏：全屏聊天 + 状态抽屉；
  - 输入框 sticky，`min-width: 0`，`overflow-wrap`，不固定像素宽度；
  - 在 zone2 的 Chrome/WebView 上实测横竖屏、软键盘、安全区。

## 8. 验证清单

- [ ] zone1 `dmesg | grep -i rknpu` 版本 0.9.8；`/dev/rknpu` 存在。
- [ ] `fix_freq` 后 NPU 1GHz。
- [ ] MiniCPM4 `.rkllm` 能被 1.3.0 runtime 加载；chat template 正常。
- [ ] `llm_demo` 测出 tok/s；`RKLLM_LOG_LEVEL=1` 有 prefill/generate 数据。
- [ ] Python 8080 直接服务 `/`、`/api/chat`、`/api/status`；SSE 不缓冲；Android 横竖屏可对话。
- [ ] Flask + gunicorn 可启动；`/api/health`、`/api/status` 正常；静态页面无需编译；截图生成 `screenshots/portrait.png` / `landscape.png`。
- [ ] MiniCPM4 转换产物存在，1.3.0 runtime 能加载；chat template 正常。
- [ ] 队列/停止/清空/代码复制可用；`/api/status` 返回真实 `npu_ready`/`tok_s`/`memory_mb` 或 null，前端不显示假 45.3。
- [ ] 连续问两个问题，第二个不携带第一个上下文；服务端没有 `_last_messages`/历史；流式首 token 无 5ms 轮询延迟。
- [ ] 更新 rootfs/hvisor_boot 后回滚路径可用。

## 9. 风险

- MiniCPM4-0.5B 中文质量不足时，回退 Qwen3-0.6B 或 Qwen3.5-0.8B。
- 模型/runtime/chat template 版本不匹配；预转模型不能跨 1.2/1.3 混用。
- 只有 Python 一个服务：Flask + gunicorn；不要 Node BFF/多端口/代理；队列/线程复杂度低。
- Flask/Python 流式：不要 `threaded=False` + 5ms 轮询；用 queue + gunicorn；确认 SSE 不被中间层缓冲。
- 前端无编译：Flask `static_folder` 指向 `public/`；没有 `dist`；不要部署 `server.js`。
- 一问一答：客户端不拼历史；服务端不读 `messages` 历史、不维护 `_last_messages`；`keep_history=0`；验证第二个问题不回显第一个。
- Android WebView 的软键盘/安全区/横竖屏需要真机验证，不能只靠桌面浏览器。
- 仍要保留 0x07b00000 固件区和 0x07c00000–0x08100000 RPmsg 预留，避免 Linux 覆盖。

## 10. 分区方案定稿（2026-11-21，Android 14 更新 2026-12-14）

### 10.1 三个系统盘 + 三个数据盘

| zone | 系统盘 | 数据盘 |
|---|---:|---:|
| zone0 Linux | zone0_rootfs 8GiB | zone0_data 8GiB |
| zone1 Linux | zone1_rootfs 12GiB | zone1_data 16GiB |
| zone2 Android | zone2_android 8GiB（嵌套 GPT，无 userdata） | zone2_data 8GiB（GPT userdata） |
| 公共 | hvisor_boot 512MiB（ext4） + amp 16MiB + bootloader 20MiB | — |
| 未分配 | spare 58.7GiB | — |

- Linux zone：rootfs ro + data 全根 overlay；Android zone：系统盘 raw + 独立 userdata。
- 合计约 **60.53GiB**；128GB eMMC 可用约 119.24GiB，spare 约 **58.7GiB**。
- Android 14 如需 A/B/更大 super：系统盘 12GiB + userdata 16GiB，利用 spare。

### 10.2 Host GPT

| # | 分区 | 大小 | 内容 |
|---|---|---:|---|
| 0 | loader 裸区 | 4 MiB | Rockchip loader（0–4MiB） |
| 1 | security | 4 MiB | 安全启动/密钥，可选 |
| 2 | uboot | 4 MiB | U-Boot；`CONFIG_AMP`/`CONFIG_ROCKCHIP_AMP` |
| 3 | trust | 4 MiB | ATF/OP-TEE、SMC/PSCI |
| 4 | misc | 4 MiB | host BCB/reboot reason |
| 5 | hvisor_boot | 512 MiB | ext4；hvisor.bin、board DTB、zone0 DTB、Image、zone1 kernel/DTB、boot.scr |
| 6 | amp | 16 MiB | amp.img（RT-Thread FIT） |
| 7 | zone0_rootfs | 8 GiB | Debian 12；ro |
| 8 | zone0_data | 8 GiB | ext4；full-root overlay upper/work |
| 9 | zone1_rootfs | 12 GiB | Debian 12；ro |
| 10 | zone1_data | 16 GiB | ext4；overlay upper/work、日志 |
| 11 | zone2_android | 8 GiB | Android 系统 raw；嵌套 GPT；无 userdata |
| 12 | zone2_data | 8 GiB | GPT，一个 userdata 分区 |
| 13 | spare | 58.7 GiB | 不分配；eMMC over-provisioning/OTA/扩容 |

- GPT 1MiB 对齐；loader 为 0–4MiB 裸区；其余按上表顺序；分区名用 `by-partlabel`。
- 不把 Android 的 security/uboot/trust 放进 zone2 系统盘：它们是 host bootloader。

### 10.3 zone2_android 系统盘（8GiB，嵌套 GPT）

| 分区 | 大小 |
|---|---:|
| misc | 4 MiB |
| dtbo | 4 MiB |
| vbmeta | 1 MiB |
| boot | 64 MiB |
| recovery | 96 MiB |
| backup | 384 MiB |
| cache | 384 MiB |
| metadata | 16 MiB（ext4 预格式化） |
| frp | 1 MiB |
| baseparamer | 1 MiB |
| super | 3112 MiB（3.04 GiB，raw LP） |
| init_boot | 4 MiB（GKI generic ramdisk） |
| vendor_boot | 32 MiB（GKI vendor ramdisk + modules） |
| 未分配 | 约 4.06 GiB |

- 不含 userdata、不含 host security/uboot/trust。
- 固定分区约 4.0GiB；super.img 约 2.0GB（sparse），写入前转 raw LP。
- `/metadata` 留在系统盘，FBE 密钥目录继续 `/metadata/vold/metadata_encryption`。

### 10.4 zone2_data 数据盘（8GiB）

- GPT，一个 `userdata` 分区（8GiB）给 Android `/data`。
- Android vendor fstab：
  ```text
  /dev/block/vdb1 /data f2fs ... latemount,wait,check,fileencryption=...,keydirectory=/metadata/vold/metadata_encryption,quota,formattable,reservedsize=128M,checkpoint=fs
  ```
- recovery fstab 同步改成 `/dev/block/vdb1`。
- SELinux `file_contexts` 增加（位于 Android SDK 的 SELinux 目录，当前 `sdk-patches/android14/` 未收录；重新解压 SDK 后需手工确认或补进 `sdk-patches`）：
  ```text
  /dev/block/vdb1 u:object_r:userdata_block_device:s0
  ```
- hvisor-tool zone2 配两个 virtio-blk：
  - `zone2_android` → 系统盘（vda）
  - `zone2_data` → userdata（vdb）
- fs_mgr 本身接受整块裸设备或分区；工程上使用第二块 GPT 的 `userdata` 分区，避免 by-name/SELinux/vold 边界问题。不需要改 fs_mgr 代码。
