import ctypes
import sys
import os
import subprocess
import resource
import threading
import time
import argparse
import json
import uuid
import signal
import queue
import codecs
from flask import Flask, request, jsonify, Response, stream_with_context, send_from_directory
import re

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
WEB_ROOT = os.environ.get("WEB_ROOT", os.path.join(BASE_DIR, "public"))
MODEL_PATH = os.environ.get("RKLLM_MODEL_PATH", "")
TARGET_PLATFORM = os.environ.get("TARGET_PLATFORM", "rk3588")
RKLLM_LIB = os.environ.get("RKLLM_LIB", os.path.join(BASE_DIR, "lib", "librkllmrt.so"))
QUANT = "W8A8"
MODEL_NAME = os.path.basename(MODEL_PATH) if MODEL_PATH else ""
MODEL_READY = False
MODEL_INIT_ERROR = None
LAST_PERF = None
REQUEST_LOCK = threading.Lock()
ACTIVE_QUEUE = None
ACTIVE_DECODER = None
rkllm_model = None

app = Flask(__name__, static_folder=WEB_ROOT, static_url_path="")

# Set the dynamic library path
rkllm_lib = ctypes.CDLL(RKLLM_LIB)
# Define the structures from the library
RKLLM_Handle_t = ctypes.c_void_p
userdata = ctypes.c_void_p(None)

LLMCallState = ctypes.c_int
LLMCallState.RKLLM_RUN_NORMAL  = 0
LLMCallState.RKLLM_RUN_WAITING  = 1
LLMCallState.RKLLM_RUN_FINISH  = 2
LLMCallState.RKLLM_RUN_ERROR   = 3

RKLLMInputType = ctypes.c_int
RKLLMInputType.RKLLM_INPUT_PROMPT      = 0
RKLLMInputType.RKLLM_INPUT_TOKEN       = 1
RKLLMInputType.RKLLM_INPUT_EMBED       = 2
RKLLMInputType.RKLLM_INPUT_MULTIMODAL  = 3

RKLLMInferMode = ctypes.c_int
RKLLMInferMode.RKLLM_INFER_GENERATE = 0
RKLLMInferMode.RKLLM_INFER_GET_LAST_HIDDEN_LAYER = 1
RKLLMInferMode.RKLLM_INFER_GET_LOGITS = 2
class RKLLMExtendParam(ctypes.Structure):
    _fields_ = [
        ("base_domain_id", ctypes.c_int32),
        ("embed_flash", ctypes.c_int8),
        ("enabled_cpus_num", ctypes.c_int8),
        ("enabled_cpus_mask", ctypes.c_uint32),
        ("n_batch", ctypes.c_uint8),
        ("use_cross_attn", ctypes.c_int8),
        ("reserved", ctypes.c_uint8 * 104)
    ]

class RKLLMParam(ctypes.Structure):
    _fields_ = [
        ("model_path", ctypes.c_char_p),
        ("max_context_len", ctypes.c_int32),
        ("max_new_tokens", ctypes.c_int32),
        ("top_k", ctypes.c_int32),
        ("n_keep", ctypes.c_int32),
        ("top_p", ctypes.c_float),
        ("temperature", ctypes.c_float),
        ("repeat_penalty", ctypes.c_float),
        ("frequency_penalty", ctypes.c_float),
        ("presence_penalty", ctypes.c_float),
        ("mirostat", ctypes.c_int32),
        ("mirostat_tau", ctypes.c_float),
        ("mirostat_eta", ctypes.c_float),
        ("skip_special_token", ctypes.c_bool),
        ("ignore_eos_token", ctypes.c_bool),
        ("is_async", ctypes.c_bool),
        ("extend_param", RKLLMExtendParam),
    ]

class RKLLMLoraAdapter(ctypes.Structure):
    _fields_ = [
        ("lora_adapter_path", ctypes.c_char_p),
        ("lora_adapter_name", ctypes.c_char_p),
        ("scale", ctypes.c_float)
    ]

class RKLLMEmbedInput(ctypes.Structure):
    _fields_ = [
        ("embed", ctypes.POINTER(ctypes.c_float)),
        ("n_tokens", ctypes.c_size_t)
    ]

class RKLLMTokenInput(ctypes.Structure):
    _fields_ = [
        ("input_ids", ctypes.POINTER(ctypes.c_int32)),
        ("n_tokens", ctypes.c_size_t)
    ]

class RKLLMImageInput(ctypes.Structure):
    _fields_ = [
        ("image_embed", ctypes.POINTER(ctypes.c_float)),
        ("n_image_tokens", ctypes.c_size_t),
        ("n_image", ctypes.c_size_t),
        ("image_start", ctypes.c_char_p),
        ("image_end", ctypes.c_char_p),
        ("image_content", ctypes.c_char_p),
        ("image_width", ctypes.c_size_t),
        ("image_height", ctypes.c_size_t),
    ]

class RKLLMVideoInput(ctypes.Structure):
    _fields_ = [
        ("video_embed", ctypes.POINTER(ctypes.c_float)),
        ("n_frame_tokens", ctypes.c_size_t),
        ("n_frame_per_video", ctypes.c_size_t),
        ("n_video", ctypes.c_size_t),
        ("video_start", ctypes.c_char_p),
        ("video_end", ctypes.c_char_p),
        ("video_content", ctypes.c_char_p),
        ("frame_width", ctypes.c_size_t),
        ("frame_height", ctypes.c_size_t),
    ]

class RKLLMMultiModalInput(ctypes.Structure):
    _fields_ = [
        ("prompt", ctypes.c_char_p),
        ("image", RKLLMImageInput),
        ("video", RKLLMVideoInput),
    ]

class RKLLMInputUnion(ctypes.Union):
    _fields_ = [
        ("prompt_input", ctypes.c_char_p),
        ("embed_input", RKLLMEmbedInput),
        ("token_input", RKLLMTokenInput),
        ("multimodal_input", RKLLMMultiModalInput)
    ]

class RKLLMInput(ctypes.Structure):
    _anonymous_ = ("input_data",)
    _fields_ = [
        ("role", ctypes.c_char_p),
        ("enable_thinking", ctypes.c_bool),
        ("input_type", RKLLMInputType),
        ("input_data", RKLLMInputUnion)
    ]

class RKLLMLoraParam(ctypes.Structure):
    _fields_ = [
        ("lora_adapter_name", ctypes.c_char_p)
    ]

class RKLLMPromptCacheParam(ctypes.Structure):
    _fields_ = [
        ("save_prompt_cache", ctypes.c_int),
        ("prompt_cache_path", ctypes.c_char_p)
    ]

class RKLLMSamplingParam(ctypes.Structure):
    _fields_ = [
        ("top_k", ctypes.c_int32),
        ("top_p", ctypes.c_float),
        ("temperature", ctypes.c_float),
        ("repeat_penalty", ctypes.c_float),
        ("frequency_penalty", ctypes.c_float),
        ("presence_penalty", ctypes.c_float),
        ("mirostat", ctypes.c_int32),
        ("mirostat_tau", ctypes.c_float),
        ("mirostat_eta", ctypes.c_float),
    ]

class RKLLMInferParam(ctypes.Structure):
    _fields_ = [
        ("mode", RKLLMInferMode),
        ("lora_params", ctypes.POINTER(RKLLMLoraParam)),
        ("prompt_cache_params", ctypes.POINTER(RKLLMPromptCacheParam)),
        ("sampling_params", ctypes.POINTER(RKLLMSamplingParam)),
        ("keep_history", ctypes.c_int),
        ("max_new_tokens", ctypes.c_int32),
    ]

class RKLLMResultLastHiddenLayer(ctypes.Structure):
    _fields_ = [
        ("hidden_states", ctypes.POINTER(ctypes.c_float)),
        ("embd_size", ctypes.c_int),
        ("num_tokens", ctypes.c_int)
    ]

class RKLLMResultLogits(ctypes.Structure):
    _fields_ = [
        ("logits", ctypes.POINTER(ctypes.c_float)),
        ("vocab_size", ctypes.c_int),
        ("num_tokens", ctypes.c_int)
    ]

class RKLLMPerfStat(ctypes.Structure):
    _fields_ = [
        ("prefill_time_ms", ctypes.c_float),
        ("prefill_tokens", ctypes.c_int),
        ("generate_time_ms", ctypes.c_float),
        ("generate_tokens", ctypes.c_int),
        ("memory_usage_mb", ctypes.c_float)
    ]

class RKLLMResult(ctypes.Structure):
    _fields_ = [
        ("text", ctypes.c_char_p),
        ("token_id", ctypes.c_int),
        ("last_hidden_layer", RKLLMResultLastHiddenLayer),
        ("logits", RKLLMResultLogits),
        ("perf", RKLLMPerfStat)
    ]

# The callback pushes tokens into the active request queue; no polling, no history.
def _perf_to_dict(perf):
    return {
        "prefill_time_ms": float(perf.prefill_time_ms),
        "prefill_tokens": int(perf.prefill_tokens),
        "generate_time_ms": float(perf.generate_time_ms),
        "generate_tokens": int(perf.generate_tokens),
        "memory_usage_mb": float(perf.memory_usage_mb),
    }


# Define the callback function
def callback_impl(result, userdata, state):
    global LAST_PERF
    q = ACTIVE_QUEUE
    if q is None:
        return 0
    if state == LLMCallState.RKLLM_RUN_FINISH:
        if ACTIVE_DECODER is not None:
            tail = ACTIVE_DECODER.decode(b"", final=True)
            if tail:
                q.put(("token", tail))
        try:
            LAST_PERF = _perf_to_dict(result.contents.perf)
        except Exception:
            LAST_PERF = None
        q.put(("done", None))
    elif state == LLMCallState.RKLLM_RUN_ERROR:
        q.put(("error", "RKLLM run error"))
    elif state == LLMCallState.RKLLM_RUN_NORMAL:
        raw = result.contents.text
        if raw:
            text = ACTIVE_DECODER.decode(raw) if ACTIVE_DECODER is not None else raw.decode("utf-8", "ignore")
            if text:
                q.put(("token", text))
    return 0
    

# Connect the callback function between the Python side and the C++ side
LLMResultCallback_type = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.POINTER(RKLLMResult), ctypes.c_void_p, ctypes.c_int)
LLMTokenizerCallback_type = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32, ctypes.POINTER(ctypes.c_int32), ctypes.c_int32)
LLMGetEmbedCallback_type = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32), ctypes.c_uint64, ctypes.c_void_p, ctypes.c_uint64)

class RKLLMCallback(ctypes.Structure):
    _fields_ = [
        ("result_callback", LLMResultCallback_type),
        ("result_userdata", ctypes.c_void_p),
        ("tokenizer_callback", LLMTokenizerCallback_type),
        ("tokenizer_userdata", ctypes.c_void_p),
        ("embed_callback", LLMGetEmbedCallback_type),
        ("embed_userdata", ctypes.c_void_p),
    ]

callback = LLMResultCallback_type(callback_impl)

# Define the RKLLM class, which includes initialization, inference, and release operations for the RKLLM model in the dynamic library
class RKLLM(object):
    def __init__(self, model_path, lora_model_path = None, prompt_cache_path = None, platform = "rk3588"):
        rkllm_param = RKLLMParam()
        rkllm_param.model_path = bytes(model_path, 'utf-8')

        rkllm_param.max_context_len = 2048
        rkllm_param.max_new_tokens = 256
        rkllm_param.skip_special_token = True
        rkllm_param.n_keep = -1
        rkllm_param.top_k = 1
        rkllm_param.top_p = 0.9
        rkllm_param.temperature = 0.8
        rkllm_param.repeat_penalty = 1.1
        rkllm_param.frequency_penalty = 0.0
        rkllm_param.presence_penalty = 0.0

        rkllm_param.mirostat = 0
        rkllm_param.mirostat_tau = 5.0
        rkllm_param.mirostat_eta = 0.1

        rkllm_param.is_async = False

        rkllm_param.ignore_eos_token = False

        rkllm_param.extend_param.base_domain_id = 0
        rkllm_param.extend_param.embed_flash = 1
        rkllm_param.extend_param.n_batch = 1
        rkllm_param.extend_param.use_cross_attn = 0
        rkllm_param.extend_param.enabled_cpus_num = 3
        if platform.lower() in ["rk3576", "rk3588"]:
            rkllm_param.extend_param.enabled_cpus_mask = (1 << 4)|(1 << 5)|(1 << 6)
        else:
            rkllm_param.extend_param.enabled_cpus_mask = (1 << 0)|(1 << 1)|(1 << 2)

        self.handle = RKLLM_Handle_t()

        self.rkllm_init = rkllm_lib.rkllm_init
        self.rkllm_init.argtypes = [ctypes.POINTER(RKLLM_Handle_t), ctypes.POINTER(RKLLMParam), ctypes.POINTER(RKLLMCallback)]
        self.rkllm_init.restype = ctypes.c_int
        self.callback = RKLLMCallback()
        self.callback.result_callback = callback
        self.callback.result_userdata = None
        self.callback.tokenizer_callback = LLMTokenizerCallback_type()
        self.callback.tokenizer_userdata = None
        self.callback.embed_callback = LLMGetEmbedCallback_type()
        self.callback.embed_userdata = None
        ret = self.rkllm_init(ctypes.byref(self.handle), ctypes.byref(rkllm_param), ctypes.byref(self.callback))
        if (ret != 0):
            raise RuntimeError("rkllm init failed")
        print("\nrkllm init success!\n")

        self.rkllm_run = rkllm_lib.rkllm_run
        self.rkllm_run.argtypes = [RKLLM_Handle_t, ctypes.POINTER(RKLLMInput), ctypes.POINTER(RKLLMInferParam), ctypes.c_void_p]
        self.rkllm_run.restype = ctypes.c_int
        
        self.set_chat_template = rkllm_lib.rkllm_set_chat_template
        self.set_chat_template.argtypes = [RKLLM_Handle_t, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p]
        self.set_chat_template.restype = ctypes.c_int
        
        self.set_function_tools_ = rkllm_lib.rkllm_set_function_tools
        self.set_function_tools_.argtypes = [RKLLM_Handle_t, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p]
        self.set_function_tools_.restype = ctypes.c_int

        self.rkllm_destroy = rkllm_lib.rkllm_destroy
        self.rkllm_destroy.argtypes = [RKLLM_Handle_t]
        self.rkllm_destroy.restype = ctypes.c_int
        
        self.rkllm_abort = rkllm_lib.rkllm_abort

        rkllm_lora_params = None
        if lora_model_path:
            lora_adapter_name = "test"
            lora_adapter = RKLLMLoraAdapter()
            ctypes.memset(ctypes.byref(lora_adapter), 0, ctypes.sizeof(RKLLMLoraAdapter))
            lora_adapter.lora_adapter_path = ctypes.c_char_p((lora_model_path).encode('utf-8'))
            lora_adapter.lora_adapter_name = ctypes.c_char_p((lora_adapter_name).encode('utf-8'))
            lora_adapter.scale = 1.0

            rkllm_load_lora = rkllm_lib.rkllm_load_lora
            rkllm_load_lora.argtypes = [RKLLM_Handle_t, ctypes.POINTER(RKLLMLoraAdapter)]
            rkllm_load_lora.restype = ctypes.c_int
            rkllm_load_lora(self.handle, ctypes.byref(lora_adapter))
            rkllm_lora_params = RKLLMLoraParam()
            rkllm_lora_params.lora_adapter_name = ctypes.c_char_p((lora_adapter_name).encode('utf-8'))
        
        self.rkllm_infer_params = RKLLMInferParam()
        ctypes.memset(ctypes.byref(self.rkllm_infer_params), 0, ctypes.sizeof(RKLLMInferParam))
        self.rkllm_infer_params.mode = RKLLMInferMode.RKLLM_INFER_GENERATE
        self.rkllm_infer_params.lora_params = ctypes.pointer(rkllm_lora_params) if rkllm_lora_params else None
        self.rkllm_infer_params.keep_history = 0

        self.prompt_cache_path = None
        if prompt_cache_path:
            self.prompt_cache_path = prompt_cache_path

            rkllm_load_prompt_cache = rkllm_lib.rkllm_load_prompt_cache
            rkllm_load_prompt_cache.argtypes = [RKLLM_Handle_t, ctypes.c_char_p]
            rkllm_load_prompt_cache.restype = ctypes.c_int
            rkllm_load_prompt_cache(self.handle, ctypes.c_char_p((prompt_cache_path).encode('utf-8')))
        
        self.tools = None
        self.model_name = os.path.basename(model_path).rsplit('.', 1)[0]

    def set_chat_template(self, system_prompt, prompt_prefix, prompt_postfix):
        self.set_chat_template_(self.handle, ctypes.c_char_p(system_prompt.encode('utf-8')), ctypes.c_char_p(prompt_prefix.encode('utf-8')), ctypes.c_char_p(prompt_postfix.encode('utf-8')))

    def set_function_tools(self, system_prompt, tools, tool_response_str):
        if self.tools is None or not self.tools == tools:
            self.tools = tools
            self.set_function_tools_(self.handle, ctypes.c_char_p(system_prompt.encode('utf-8')), ctypes.c_char_p(tools.encode('utf-8')),  ctypes.c_char_p(tool_response_str.encode('utf-8')))

    def run(self, role, enable_thinking, prompt, sampling_params=None, max_new_tokens=None):
        rkllm_input = RKLLMInput()
        rkllm_input.role = role.encode('utf-8') if role is not None else "user".encode('utf-8')
        rkllm_input.enable_thinking = ctypes.c_bool(enable_thinking if enable_thinking is not None else False)
        rkllm_input.input_type = RKLLMInputType.RKLLM_INPUT_PROMPT
        rkllm_input.prompt_input = ctypes.c_char_p(prompt.encode('utf-8'))

        # Apply per-request sampling params and max_new_tokens
        if sampling_params is not None:
            self.rkllm_infer_params.sampling_params = ctypes.pointer(sampling_params)
        if max_new_tokens is not None:
            self.rkllm_infer_params.max_new_tokens = max_new_tokens

        self.rkllm_run(self.handle, ctypes.byref(rkllm_input), ctypes.byref(self.rkllm_infer_params), None)

        # Reset sampling_params to NULL after run (avoid dangling pointer)
        if sampling_params is not None:
            self.rkllm_infer_params.sampling_params = None
        # Reset max_new_tokens to 0 after run (<=0 means use init value)
        if max_new_tokens is not None:
            self.rkllm_infer_params.max_new_tokens = 0
        return
    
    def abort(self):
        return self.rkllm_abort(self.handle)
    
    def release(self):
        self.rkllm_destroy(self.handle)


# ---------------------------------------------------------------------------
# OpenAI-compatible helpers
# ---------------------------------------------------------------------------

def build_openai_response(model_name, content, finish_reason="stop", prompt_tokens=0, completion_tokens=0):
    """Build a standard OpenAI chat completion response."""
    return {
        "id": f"chatcmpl-{uuid.uuid4().hex[:24]}",
        "object": "chat.completion",
        "created": int(time.time()),
        "model": model_name,
        "choices": [{
            "index": 0,
            "message": {
                "role": "assistant",
                "content": content
            },
            "logprobs": None,
            "finish_reason": finish_reason
        }],
        "usage": {
            "prompt_tokens": prompt_tokens,
            "completion_tokens": completion_tokens,
            "total_tokens": prompt_tokens + completion_tokens
        }
    }


def build_openai_stream_chunk(model_name, delta_content, finish_reason=None, index=0):
    """Build a standard OpenAI streaming chat completion chunk."""
    chunk = {
        "id": f"chatcmpl-{uuid.uuid4().hex[:24]}",
        "object": "chat.completion.chunk",
        "created": int(time.time()),
        "model": model_name,
        "choices": [{
            "index": index,
            "delta": {"role": "assistant"} if delta_content is None else {"content": delta_content},
            "logprobs": None,
            "finish_reason": finish_reason
        }]
    }
    return f"data: {json.dumps(chunk)}\n\n"


def build_openai_error(message, error_type="invalid_request_error", status_code=400):
    """Build a standard OpenAI error response."""
    return jsonify({
        "error": {
            "message": message,
            "type": error_type,
            "param": None,
            "code": None
        }
    }), status_code


def extract_system_prompt_and_tools(messages):
    """Extract system prompt and tools from messages."""
    system_prompt = ""
    tools = None
    for msg in messages:
        if msg.get("role") == "system":
            system_prompt = msg.get("content", "")
    return system_prompt, tools


def _start_inference(model, prompt, role="user"):
    """Start inference and return (queue, thread); callback pushes tokens."""
    global ACTIVE_QUEUE, ACTIVE_DECODER
    q = queue.Queue()
    ACTIVE_QUEUE = q
    ACTIVE_DECODER = codecs.getincrementaldecoder("utf-8")("ignore")

    def worker():
        try:
            model.run(role, False, prompt, sampling_params=None, max_new_tokens=None)
        except Exception as exc:
            q.put(("error", str(exc)))

    thread = threading.Thread(target=worker, daemon=True)
    thread.start()
    return q, thread


def run_inference(rkllm_model, prompt, role="user", enable_thinking=False, sampling_params=None, max_new_tokens=None):
    """Blocking one-shot inference; no polling."""
    return "".join(generate_stream(rkllm_model, prompt, role, enable_thinking, sampling_params, max_new_tokens))


def generate_stream(rkllm_model, prompt, role="user", enable_thinking=False, sampling_params=None, max_new_tokens=None):
    """Yield tokens from a blocking queue; callback pushes them, no 5ms polling."""
    global ACTIVE_QUEUE
    q, thread = _start_inference(rkllm_model, prompt, role)
    try:
        while True:
            kind, data = q.get()
            if kind == "token":
                yield data
            elif kind == "done":
                break
            elif kind == "error":
                yield f"\n[错误: {data}]"
                break
    finally:
        thread.join(timeout=2)
        ACTIVE_QUEUE = None
        ACTIVE_DECODER = None


# ---------------------------------------------------------------------------
# OpenAI-compatible routes
# ---------------------------------------------------------------------------


def _npu_ready():
    return bool(MODEL_READY and os.path.exists('/dev/rknpu'))


@app.route('/')
def index():
    return send_from_directory(app.static_folder, 'index.html')


@app.get('/api/health')
def api_health():
    return jsonify({"ok": True, "model_ready": MODEL_READY, "npu_ready": _npu_ready()})


@app.get('/api/status')
def api_status():
    perf = LAST_PERF or {}
    gen_tokens = int(perf.get('generate_tokens', 0) or 0)
    gen_ms = float(perf.get('generate_time_ms', 0) or 0)
    tok_s = (gen_tokens / (gen_ms / 1000.0)) if gen_ms > 0 else None
    return jsonify({
        "model": MODEL_NAME,
        "quant": QUANT,
        "npu_ready": _npu_ready(),
        "tok_s": tok_s,
        "memory_mb": perf.get('memory_usage_mb'),
        "last_error": MODEL_INIT_ERROR,
    })


@app.get('/api/metrics')
def api_metrics():
    return jsonify(LAST_PERF or {})


@app.get('/v1/models')
def list_models():
    return jsonify({"object": "list", "data": [{
        "id": MODEL_NAME or "rkllm",
        "object": "model",
        "owned_by": "rkllm",
    }]})


@app.post('/api/chat')
def api_chat():
    if not MODEL_READY or rkllm_model is None:
        return jsonify({"error": "model not loaded", "detail": MODEL_INIT_ERROR}), 503
    data = request.get_json(silent=True) or {}
    question = (data.get("question") or "").strip()
    if not question:
        return jsonify({"error": "question required"}), 400
    if not REQUEST_LOCK.acquire(blocking=False):
        return jsonify({"error": "busy"}), 429

    def sse():
        try:
            for token in generate_stream(rkllm_model, question, "user", False):
                yield f"data: {json.dumps({'token': token}, ensure_ascii=False)}\n\n"
            yield "data: [DONE]\n\n"
        finally:
            REQUEST_LOCK.release()

    return Response(
        stream_with_context(sse()),
        mimetype="text/event-stream",
        headers={
            "Cache-Control": "no-cache, no-transform",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


def _init_model():
    global rkllm_model, MODEL_READY, MODEL_INIT_ERROR, MODEL_NAME
    if not MODEL_PATH:
        MODEL_INIT_ERROR = "RKLLM_MODEL_PATH not set"
        print(MODEL_INIT_ERROR)
        return
    if not os.path.exists(MODEL_PATH):
        MODEL_INIT_ERROR = f"model not found: {MODEL_PATH}"
        print(MODEL_INIT_ERROR)
        return
    try:
        rkllm_model = RKLLM(MODEL_PATH, None, os.environ.get("RKLLM_PROMPT_CACHE"), TARGET_PLATFORM)
        MODEL_NAME = os.path.basename(MODEL_PATH)
        MODEL_READY = True
        print(f"rkllm model ready: {MODEL_NAME}")
    except Exception as exc:
        MODEL_INIT_ERROR = str(exc)
        print(f"rkllm model init failed: {exc}")


_init_model()


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080, threaded=True)
