#!/usr/bin/env python3
"""Verify public JuAPI/CEHWA recovery through a temporary profile and loopback fixtures."""

import argparse
from collections import deque
from contextlib import contextmanager
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import select
import subprocess
import tempfile
import threading
import urllib.error
import urllib.request
import uuid


JUAPI = "gpt-6.2-sol"
CEHWA = "DeepSeek-V4-Pro"
IMAGE = "data:image/jpeg;base64,/9gQ//Z/"
PRIVATE = "SYNTHETIC_PRIVATE_VENDOR_DETAIL"
KEY = "synthetic-loopback-vendor"
TOKEN = "synthetic-loopback-client"
FRAMES = (
    {"choices": [{"index": 0, "delta": {"content": "PUBLIC_RECOVERED"}, "finish_reason": None}]},
    {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
     "usage": {"prompt_tokens": 4, "completion_tokens": 2, "total_tokens": 6}},
)
COMPLETE = (200, "text/event-stream", b"".join(b"data: " + json.dumps(row).encode() + b"\n\n" for row in FRAMES) + b"data: [DONE]\n\n", None)


def vendor_error(status, code, param=None, request_id=None):
    body = {"type": "invalid_request_error", "code": code, "message": PRIVATE}
    if param is not None:
        body["param"] = param
    return status, "application/json", json.dumps({"error": body}).encode(), request_id


class Vendor(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        incoming = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.calls.append((self.path, self.headers.get("Authorization"), incoming))
        if not self.server.replies:
            self.send_error(500, "unexpected loopback POST")
            return
        status, content_type, data, request_id = self.server.replies.popleft()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        if request_id is not None:
            self.send_header("X-Oneapi-Request-Id", request_id)
        self.end_headers()
        self.wfile.write(data)


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data if isinstance(data, str) else json.dumps(data), encoding="utf-8")


@contextmanager
def start_bridge(app, root, port, side):
    profile = root / ("Side/Bridge" if side else "profiles/official-multi")
    home = root / ("Side/home/.codex" if side else "home/.codex")
    home.mkdir(parents=True)
    auth = home / "auth.json"
    if not side:
        write(auth, {})
    channels = {}
    for provider, model in (("juapi", JUAPI), ("cehwa", CEHWA)):
        base = f"http://127.0.0.1:{port}/{provider}/v1"
        endpoint = {"id": str(uuid.uuid4()), "base": base}
        channels[provider] = {"name": provider, "endpoints": [endpoint], "active": endpoint["id"],
                              "manualModels": [model], "responses": False}
        write(root / "profiles" / provider / f"endpoint-{sha256(base.encode()).hexdigest()}.key", KEY)
    write(root / "api-channels.json", channels)
    write(root / "juapi-models.json", {"at": 0, "base": channels["juapi"]["endpoints"][0]["base"],
          "models": [{"id": JUAPI, "endpoints": ["openai"], "inputs": ["text", "image"]}]})
    write(root / "juapi-settings.json", {"enabled": True, "approvedModels": [JUAPI],
                                        "paidFallback": False, "rechargeUnits": 1, "rechargeYuan": 1})
    write(root / "local-gateway.json", {"enabled": False, "codexTools": False,
                                       "modelIDs": [f"api/juapi/{JUAPI}", f"api/cehwa/{CEHWA}"]})
    write(profile / "bridge-token", TOKEN)
    env = {"PATH": "/usr/bin:/bin", "DORA_PUBLIC_FIXTURE_ROOT": str(root), "CODEX_HOME": str(home)}
    args = ["--codex-side", str(profile.parent)] if side else [str(profile), str(auth)]
    with subprocess.Popen([app / "Contents/MacOS/APIBridge", *args], env=env, stdout=subprocess.PIPE, text=True) as child:
        try:
            assert select.select([child.stdout], [], [], 15)[0], "APIBridge did not announce a port"
            ready = child.stdout.readline()
            assert ready, f"APIBridge exited during startup ({child.wait(timeout=2)})"
            yield json.loads(ready)["port"]
        finally:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()


def submit(port, provider, model, history):
    body = {"model": f"api/{provider}/{model}", "input": history, "stream": True,
            "tools": [{"type": "function", "name": "fixture_image", "description": "Synthetic test image",
                       "parameters": {"type": "object", "properties": {}}}],
            "reasoning": {"effort": "xhigh"}}
    request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/responses", data=json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json", "thread-id": str(uuid.uuid4())})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=15) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as response:
        with response:
            return response.code, response.read()


def check(app, side):
    with tempfile.TemporaryDirectory(prefix="dora-public-recovery-", dir="/tmp") as folder, ThreadingHTTPServer(("127.0.0.1", 0), Vendor) as vendor:
        threading.Thread(target=vendor.serve_forever, daemon=True).start()
        root = Path(folder).resolve() / "Library"
        with start_bridge(app, root, vendor.server_port, side) as port:
            user = {"role": "user", "content": "Synthetic request"}
            history = [user]
            for call in ("call_a", "call_b"):
                history.append({"type": "function_call", "call_id": call, "name": "fixture_image", "arguments": "{}"})
            for call in ("call_a", "call_b"):
                history.append({"type": "function_call_output", "call_id": call, "output": [
                    {"type": "input_text", "text": f"Synthetic result {call}"}, {"type": "input_image", "image_url": IMAGE},
                ]})
            history.append(user)

            def turn(provider, model, items, replies, expected_count):
                vendor.calls = []
                vendor.replies = deque(replies)
                status, response = submit(port, provider, model, items)
                assert len(vendor.calls) == expected_count, (status, response, len(vendor.calls))
                assert not vendor.replies
                assert all(target == f"/{provider}/v1/chat/completions" and auth == f"Bearer {KEY}"
                           for target, auth, _ in vendor.calls)
                return status, response, [json.loads(raw) for _, _, raw in vendor.calls]

            status, response, (initial, repaired) = turn("juapi", JUAPI, history, [
                vendor_error(400, "unsupported_value", "reasoning_effort", "req_public_recovery"), COMPLETE,
            ], 2)
            assert status == 200 and b"PUBLIC_RECOVERED" in response and b"response.completed" in response
            assert initial.pop("reasoning_effort") == "xhigh" and repaired == initial
            expected_roles = ["user", "assistant", "tool", "tool", "user", "user"]
            assert [m["role"] for m in repaired["messages"]] == expected_roles
            results = repaired["messages"][2:4]
            assert [result["tool_call_id"] for result in results] == ["call_a", "call_b"]
            assert all(isinstance(result["content"], str) for result in results)
            attachments = repaired["messages"][4]["content"]
            assert [part["image_url"]["url"] for part in attachments if part["type"] == "image_url"] == [IMAGE]

            status, response, _ = turn("juapi", JUAPI, [user], [
                vendor_error(400, "context_length_exceeded"),
            ], 1)
            assert status >= 400 and "上下文".encode() in response and PRIVATE.encode() not in response

            route_log = next(root.rglob(f"route-status-{port}.json"))
            raw_log = route_log.read_text()
            diagnostics = [event["juapiDiagnostic"] for event in json.loads(raw_log)["events"]
                           if event.get("juapiDiagnostic")]
            assert {"code": "unsupported_value", "param": "reasoning_effort",
                    "requestID": "req_public_recovery"} in diagnostics, diagnostics
            assert PRIVATE not in raw_log and KEY not in raw_log

            for provider, model in (("juapi", JUAPI), ("cehwa", CEHWA)):
                status, response, (first, second) = turn(provider, model, [user], [
                    vendor_error(502, "bad_gateway"), COMPLETE,
                ], 2)
                assert status == 200 and b"response.completed" in response and first == second
        vendor.shutdown()
    print(f"PASS public {'Side' if side else 'Main'} JuAPI/CEHWA 502 recovery, one JuAPI 400 adjustment with diagnostic, and tool image layout")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    for side in (False, True):
        check(args.app.resolve(), side)
