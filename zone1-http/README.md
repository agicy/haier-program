# RKLLM Web

RK3588 zone1 的一问一答聊天前端。目标架构：**前端只依赖 Python 后端**。

- 前端：`public/` 下的纯 HTML/CSS/JS，**不需要编译**；由 Flask 直接静态服务。
- 后端：Flask + gunicorn，同端口提供 `/`、`/api/chat`、`/api/status`、`/api/metrics`、`/api/health`、`/v1/models`。
- 无历史：每次请求只发当前 `question`，Python 只收到一条 user message；不存 SQLite/会话。
- 固定参数：temperature 0.8、max tokens 256、max_context 2048、thinking off 由后端固定，前端不提供修改入口。
- 模型：MiniCPM4-0.5B（RKLLM 1.3.0 `.rkllm`），由 `make-rootfs.sh` 部署在 zone1 rootfs 的 `/opt/rkllm-web/models/`。

## zone1 运行（Python only）

`make-rootfs.sh` 把本目录的 `flask_server.py`、`public/`、`README.md`、`requirements.txt` 写到 zone1 rootfs 的 `/opt/rkllm-web/`，并安装 `rkllm-web.service`（源：`build/services/rkllm-web.service`）：

```ini
[Service]
WorkingDirectory=/opt/rkllm-web
Environment=RKLLM_LIB=/opt/rkllm-web/lib/librkllmrt.so
Environment=RKLLM_MODEL_PATH=/opt/rkllm-web/models/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm
ExecStart=/usr/local/bin/gunicorn --bind 0.0.0.0:8080 --workers 1 --threads 4 flask_server:app
```

等价的手工启动：

```bash
cd /opt/rkllm-web
RKLLM_MODEL_PATH=/opt/rkllm-web/models/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm \
RKLLM_LIB=/opt/rkllm-web/lib/librkllmrt.so \
gunicorn --bind 0.0.0.0:8080 --workers 1 --threads 4 flask_server:app
```

- `flask_server.py` 的 `WEB_ROOT` 默认是它旁边的 `public/`（板端 `/opt/rkllm-web/public/`），不需要额外设置。
- 不需要 Node/npm/Fastify，也不需要 `dist/`。
- `flask_server.py` 已在模块级初始化模型；`RKLLM_MODEL_PATH` 未设置或文件不存在时服务仍能启动，但 `/api/chat` 返回 503，`/api/status` 会给出 `last_error`，不会假装 ready。
- 打开 `http://<zone1-ip>:8080`。

## Python API

- `POST /api/chat`：只接受 `{"question": "..."}`；服务端固定 temperature/max tokens/thinking；SSE 返回；并发时返回 429。
- `GET /api/status`：`model`、`quant`、`npu_ready`、`tok_s`、`memory_mb`、`last_error`；无实测时 `tok_s`/`memory_mb` 为 `null`，前端显示 `—`。
- `GET /api/metrics`：最近一次 `RKLLMPerfStat` 的 `prefill_time_ms`、`generate_time_ms`、`generate_tokens`、`memory_usage_mb`。
- `GET /api/health`：`{ok, model_ready, npu_ready}`。
- `GET /v1/models`：OpenAI 兼容的模型列表（单个 `rkllm` 模型 id）。

`tok_s` 用 `generate_tokens / (generate_time_ms / 1000)` 计算；`memory_mb` 用 `memory_usage_mb`。

## 说明

- `?demo=1` 是前端内置的示例模式（离线演示，不需要后端）；正常 8080 页面会请求 `/api/chat`、`/api/status`。
- 示例模式里的 45.3 tok/s、535 MB、NPU ready 是官方基准/占位；真实值来自 `/api/status` + `/api/metrics`；`?demo=1` 的 Q&A 是 mock。
- SSE：`text/event-stream`、`Cache-Control: no-cache, no-transform`、`X-Accel-Buffering: no`。
- 聊天记录只存在当前页面；刷新/新对话即清空，符合“一问一答、不拼上下文”。
- 前端不提供 temperature / max tokens / thinking 设置，避免用户改坏服务端行为。
