"""Minimal JSON-RPC client for the optional native smoke test."""
import json
import queue
import threading
import time
from collections import Counter

class Engine:
    def __init__(self, process, marker):
        self.process = process
        self.output = queue.Queue()
        self.messages = []
        self.calls = Counter()
        self.observed = Counter()
        self.marker = marker
        self.last = 0
        self.retained_mcp = []
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.process.stdout:
            try:
                self.output.put(json.loads(line))
            except ValueError:
                continue
        self.output.put(None)

    def send(self, message):
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()

    def next(self, deadline):
        try:
            message = self.output.get(timeout=max(0.01, deadline - time.monotonic()))
        except queue.Empty:
            raise RuntimeError("engine timed out")
        if message is None:
            raise RuntimeError("engine closed")
        if method := message.get("method"):
            self.observed[method] += 1
        if message.get("method") == "item/tool/call" and "id" in message:
            args = message["params"].get("arguments") or {}
            slot = args.get("slot")
            ok = type(slot) is int and 0 <= slot < 30
            if ok:
                self.calls[slot] += 1
            self.send({"id": message["id"], "result": {"success": ok, "contentItems": [
                {"type": "inputText", "text": self.marker(slot) if ok else "Invalid slot"}]}})
        return message

    def rpc(self, method, params):
        self.last += 1
        self.send({"id": self.last, "method": method, "params": params})
        deadline = time.monotonic() + 40
        while True:
            message = self.next(deadline)
            if message.get("id") == self.last and "method" not in message:
                if "error" in message:
                    error = message["error"]
                    raise RuntimeError(f"{method} RPC error {error.get('code')}")
                return message.get("result", {})
            self.messages.append(message)

    def wait_turn(self, turn):
        text, methods = [], []
        self.messages.reverse()
        deadline = time.monotonic() + 140
        while True:
            msg = self.messages.pop() if self.messages else self.next(deadline)
            method, params = msg.get("method"), msg.get("params", {})
            if method in {"item/completed", "item/agentMessage/delta", "turn/completed", "error"}:
                if params.get("turnId", turn) != turn:
                    continue
            if method == "item/completed":
                item = params.get("item", {})
                methods.append(item.get("type"))
                if item.get("type") == "mcpToolCall":
                    self.retained_mcp.append(item)
                if item.get("type") == "agentMessage":
                    text.append(item.get("text", ""))
            if method == "turn/completed" and params.get("turn", {}).get("id") == turn:
                return params["turn"].get("status"), "\n".join(text), methods

