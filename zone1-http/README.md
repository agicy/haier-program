# RKLLM Web

RK3588 zone1 的一问一答聊天前端。目标架构：**前端只依赖 Python 后端**。

- 前端：`public/` 下的纯 HTML/CSS/JS，**不需要编译**；由 Flask 直接静态服务。
- 后端：Flask + gunicorn，同端口提供 `/`、`/api/chat`、`/api/status`、`/api/metrics`。
- 无历史：每次请求只发当前 `question`，Python 只收到一条 user message；不存 SQLite/会话。
- 固定参数：temperature 0.8、max tokens 256、thinking off 由后端固定，前端不提供修改入口。
- 模型：MiniCPM4-0.5B（RKLLM 1.3.0 `.rkllm`，放 zone1_data）。

## zone1 运行（Python only）

Flask 用 `static_folder='public', static_url_path=''`，例如：

```python
app = Flask(__name__, static_folder="public", static_url_path="")
```

用 gunicorn 跑：

```bash
RKLLM_MODEL_PATH=/data/models/MiniCPM4-0.5B_w8a8_rk3588_1.3.0.rkllm \
RKLLM_LIB=/opt/rkllm/lib/librkllmrt.so \
WEB_ROOT=/opt/rkllm/public \
gunicorn --workers 1 --worker-class gthread --threads 4 --timeout 0 \
  --bind 0.0.0.0:8080 flask_server:app
```

- 不需要 Node/npm/Fastify，也不需要 `dist/`。
- `flask_server.py` 已在模块级初始化模型；`RKLLM_MODEL_PATH` 未设置或文件不存在时服务仍能启动，但 `/api/chat` 返回 503，`/api/status` 会给出 `last_error`，不会假装 ready。
- 打开 `http://<zone1-ip>:8080`。

## Python API

- `POST /api/chat`：只接受 `{"question": "..."}`；服务端固定 temperature/max tokens/thinking；SSE 返回。
- `GET /api/status`：`model`、`quant`、`npu_ready`、`tok_s`、`memory_mb`；无实测时返回 `null`，前端显示 `—`。
- `GET /api/metrics`：最近一次 `RKLLMPerfStat` 的 `prefill_time_ms`、`generate_time_ms`、`generate_tokens`、`memory_usage_mb`。

`tok_s` 用 `generate_tokens / (generate_time_ms / 1000)` 计算；`memory_mb` 用 `memory_usage_mb`。

## 本地预览（可选）

`server.js` 只是开发机的本地预览，**不部署到 zone1**：

```bash
npm install --omit=dev
npm run start
# http://127.0.0.1:8090
```

它把 `/api/chat` 代理到 `http://127.0.0.1:8080`，仅用于没有 Flask 时看 UI。

## 截图

在开发机（不是 zone1）上：

```bash
npm install
npm run shot
```

会生成：

- `screenshots/portrait.png`（390×844）
- `screenshots/landscape.png`（844×390）

截图使用 `?demo=1` 的示例 Q&A，不需要后端。

## 说明

- `?demo=1` 是本地示例模式；正常 8080 页面会请求 `/api/chat`、`/api/status`。
- 截图里的 45.3 tok/s、535 MB、NPU ready 是官方基准/占位；真实值来自 `/api/status` + `/api/metrics`；`?demo=1` 的 Q&A 是 mock。
- SSE：`text/event-stream`、`Cache-Control: no-cache`、`X-Accel-Buffering: no`。
- 聊天记录只存在当前页面；刷新/新对话即清空，符合“一问一答、不拼上下文”。
- 前端不提供 temperature / max tokens / thinking 设置，避免用户改坏服务端行为。
