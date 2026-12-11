import http.client
import json
import os
import threading
import time
import uuid
from pathlib import Path

from policy import Stop, check, dump
import signal_local as local


LEASE_SECONDS = 30
POLL_SECONDS = 4
MAX_JOBS = 4
MAX_STREAM_BUFFER = 128 * 1024
JOBS = {}
LOCK = threading.Lock()


def library():
    return Path(os.environ.get("TEAM_MODEL_LIBRARY", str(local.LIB)))


def installed(root):
    if not local.backend(root, prepared_only=True):
        return []
    return [model for model in local.models(root / "signal-models") if "codex" in model]


def catalog():
    return [model["codex"] for model in installed(library())]


def chat_policy(policy, origins, context_window):
    # Codex 的工具定义和固定指令占用上下文。工作流继续使用原默认值。
    # 本地普通对话只放宽默认上下文，保留显式设置和资源保护阈值。
    resources = policy["resources"]
    context = policy["contextTokens"] if "contextTokens" in origins else context_window
    maximum = resources["maxLocalContext"] if "resources.maxLocalContext" in origins else context_window
    return dict(policy, contextTokens=min(context, context_window),
                resources=dict(resources, maxLocalContext=min(maximum, context_window)))


def prepare(chat, model):
    check(isinstance(chat, dict), "离线模型请求格式无效")
    messages = chat.get("messages")
    roles = {"system", "user", "assistant", "tool"}
    check(isinstance(messages, list) and messages, "离线模型需要文字消息")
    pending = set()
    seen = set()
    clean = []
    for message in messages:
        check(isinstance(message, dict) and message.get("role") in roles, "离线模型消息角色无效")
        role = message["role"]
        content = message.get("content")
        check(isinstance(content, str) or role == "assistant" and content is None,
              "本机对话仅支持文字消息和文字工具结果")
        item = {"role": role, "content": content}
        if role == "tool":
            call_id = message.get("tool_call_id")
            check(isinstance(call_id, str) and call_id in pending, "离线工具结果缺少匹配的调用")
            pending.remove(call_id)
            item["tool_call_id"] = call_id
        else:
            check(not pending, "离线工具调用的结果不全")
            if role == "assistant" and "tool_calls" in message:
                calls = message["tool_calls"]
                check(isinstance(calls, list) and calls, "离线工具调用格式无效")
                for call in calls:
                    check(isinstance(call, dict) and call.get("type") == "function", "离线工具调用格式无效")
                    function = call.get("function")
                    call_id = call.get("id")
                    check(isinstance(function, dict) and isinstance(function.get("name"), str) and
                          isinstance(function.get("arguments"), str) and isinstance(call_id, str) and
                          call_id and call_id not in seen, "离线工具调用缺少名称、参数或唯一标识")
                    seen.add(call_id)
                    pending.add(call_id)
                item["tool_calls"] = calls
        clean.append(item)
    check(not pending, "离线工具调用的结果不全")

    stream = chat.get("stream", False)
    limit = chat.get("max_tokens", model["codex"]["maxOutput"])
    check(type(stream) is bool and type(limit) is int and limit > 0, "离线生成参数无效")
    body = {"model": model["id"], "messages": clean, "stream": stream,
            "max_tokens": min(limit, model["codex"]["maxOutput"]), "temperature": 0,
            "parallel_tool_calls": False}
    if stream:
        body["stream_options"] = {"include_usage": True}
    if "tools" in chat:
        tools = chat["tools"]
        check(isinstance(tools, list) and all(isinstance(tool, dict) and tool.get("type") == "function" and
              isinstance(tool.get("function"), dict) for tool in tools), "离线模型只接受客户端函数工具")
        if tools:
            body["tools"] = tools
            if "tool_choice" in chat:
                body["tool_choice"] = chat["tool_choice"]
    if "response_format" in chat:
        output_format = chat["response_format"]
        check(isinstance(output_format, dict) and output_format.get("type") in ("text", "json_object", "json_schema"),
              "离线输出格式不受支持")
        if output_format["type"] != "text":
            body["response_format"] = output_format
    return body


class Generation:
    def __init__(self):
        self.condition = threading.Condition()
        self.cancelled = False
        self.last_poll = time.monotonic()
        self.lines = []
        self.buffered = 0
        self.done = False
        self.result = None
        self.error = None

    def inactive(self):
        return self.cancelled or time.monotonic() - self.last_poll > LEASE_SECONDS

    def cancel(self):
        with self.condition:
            self.cancelled = True
            self.condition.notify_all()

    def publish(self, data):
        with self.condition:
            while self.buffered + len(data) > MAX_STREAM_BUFFER and not self.inactive():
                self.condition.wait(POLL_SECONDS)
            check(not self.inactive(), "本地推理已取消")
            self.lines.append(data.decode("utf-8"))
            self.buffered += len(data)
            self.condition.notify_all()

    def finish(self, *, result=None, error=None):
        with self.condition:
            self.result = result
            self.error = error
            self.done = True
            self.condition.notify_all()

    def poll(self):
        with self.condition:
            self.last_poll = time.monotonic()
            self.condition.wait_for(lambda: self.lines or self.done, POLL_SECONDS)
            out = {"events": self.lines, "done": self.done}
            self.lines = []
            self.buffered = 0
            if self.done:
                if self.error is not None:
                    out["error"] = self.error
                if self.result is not None:
                    out["result"] = self.result
            self.condition.notify_all()
            return out


def stream_response(sock, body, timeout, publish):
    conn = local.UnixHTTP(sock, timeout)
    try:
        conn.request("POST", "/v1/chat/completions", body=dump(body).encode(),
                     headers={"Content-Type": "application/json"})
        upstream = conn.getresponse()
        check(upstream.status == 200 and upstream.getheader("Content-Type", "").startswith("text/event-stream"),
              "本机后端无法开始流式回答")
        while True:
            line = upstream.readline(MAX_STREAM_BUFFER + 1)
            check(line and len(line) <= MAX_STREAM_BUFFER and line.endswith(b"\n"), "本机回答流中断或回执过大")
            if not line.startswith(b"data:"):
                continue
            payload = line[5:].strip()
            if payload != b"[DONE]":
                chunk = json.loads(payload)
                check(isinstance(chunk, dict) and chunk.get("model") == body["model"] and chunk.get("error") is None,
                      "本机回答流中的模型或状态无效")
            publish(line)
            if payload == b"[DONE]":
                return
    finally:
        conn.close()


def generate(job, model, body, policy, root):
    deadline = time.monotonic() + policy["roles"]["L2"]["timeout"]

    def remaining():
        check(time.monotonic() < deadline, "本地推理超过本轮时间预算")
        check(not job.inactive(), "本地推理已取消")
        return max(.2, deadline - time.monotonic())

    try:
        with local.instance(model, policy, deadline, library=root, cancelled=job.inactive) as (sock, ctx, reasons, _):
            try:
                formatted = local.request(sock, "POST", "/apply-template", body, timeout=remaining())
                tokens = local.request(sock, "POST", "/tokenize",
                                       {"content": formatted["prompt"], "add_special": True},
                                       timeout=remaining())["tokens"]
                input_tokens = len(tokens)
                limit = min(ctx, policy["cost"]["maxTokens"])
                reserve = limit - input_tokens - 16
                check(reserve > 0, f"本机本轮上限为 {limit} Token，消息和工具已占 {input_tokens} Token。请缩短内容或开启新对话。")
                body["max_tokens"] = min(body["max_tokens"], reserve)
                if body["stream"]:
                    stream_response(sock, body, remaining(), job.publish)
                    result = None
                else:
                    result = local.request(sock, "POST", "/v1/chat/completions", body, timeout=remaining())
                    check(result.get("model") == model["id"], "本机后端回执的模型 ID 不匹配")
            except Stop:
                if reasons:
                    raise Stop(reasons[0]) from None
                raise
            except (OSError, http.client.HTTPException, json.JSONDecodeError) as exc:
                raise Stop(reasons[0] if reasons else "本机后端未完成回答（" + type(exc).__name__ + "）") from None
        job.finish(result=result)
    except Stop as exc:
        job.finish(error=str(exc))
    except Exception:
        job.finish(error="本机推理回执无效")


def run(args, policy, origins=None):
    action = args.get("action")
    if action == "start":
        root = library()
        model = next((row for row in installed(root) if row["codex"]["id"] == args.get("model")), None)
        check(model is not None, "本机模型或固定推理后端尚未准备")
        body = prepare(args.get("chat"), model)
        job = Generation()
        ident = uuid.uuid4().hex
        with LOCK:
            for stale in [key for key, pending in JOBS.items() if pending.inactive()]:
                JOBS.pop(stale).cancel()
            check(len(JOBS) < MAX_JOBS, "本机模型的等待队列已满")
            JOBS[ident] = job
        frozen = chat_policy(policy, origins or {}, model["codex"]["contextWindow"])
        threading.Thread(target=generate, args=(job, model, body, frozen, root), daemon=True).start()
        return {"id": ident}
    check(action in ("poll", "cancel") and isinstance(args.get("id"), str), "本机推理操作无效")
    ident = args["id"]
    with LOCK:
        job = JOBS.get(ident)
        if action == "cancel":
            if job is not None:
                job.cancel()
                JOBS.pop(ident)
            return {"cancelled": True}
    check(job is not None and not job.inactive(), "本机推理回执已过期")
    out = job.poll()
    if out["done"]:
        with LOCK:
            JOBS.pop(ident, None)
    return out
