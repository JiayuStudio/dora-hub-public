"""Exercise the public archive client against a temporary local OpenViking fixture."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Review"))


class Service(BaseHTTPRequestHandler):
    requests = []
    writes = []
    outage = False

    def log_message(self, *args):
        pass

    def reply(self, data, code=200):
        payload = json.dumps(data).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        self.requests.append(self.path)
        if self.path == "/ready":
            self.reply({"status": "ready"})
        elif self.path == "/health":
            body = {"healthy": True, "version": "1.0", "auth_mode": "api_key"}
            if self.headers.get("X-API-Key", "").startswith("fixture"):
                body.update({"user_id": "test-user", "role": "user"})
            self.reply(body)
        else:
            self.reply({"status": "ok", "result": "synthetic text"})

    def do_POST(self):
        self.requests.append(self.path)
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if Service.outage:
            self.reply({}, 503)
        elif self.path.endswith("/write"):
            self.writes.append(body["uri"])
            self.reply({"status": "ok", "result": {"uri": body["uri"], "vector_status": "ready"}})
        else:
            self.reply({"status": "ok", "result": {}})


def main():
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Service) as server:
        library = Path(tmp)
        os.environ["DORA_PUBLIC_LIBRARY"] = str(library)
        from signal_memory import CONFIGURATION, MemoryClient
        from signal_memory_auto import run
        from policy import Stop

        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            root = library / "openviking-auto"
            args = {"key": "a" * 64, "scope": "b" * 64, "prompt": "Synthetic question", "answer": "Synthetic response"}
            assert not MemoryClient().status()["ready"]
            assert run(root, "capture", args) == {} and not root.exists()
            assert not Service.requests

            CONFIGURATION.parent.mkdir()
            def select(key):
                CONFIGURATION.write_text(json.dumps({"url": f"http://127.0.0.1:{server.server_port}", "api_key": key}))
                CONFIGURATION.chmod(0o600)

            select("fixture-first")
            args["connection"] = hashlib.sha256(f"http://127.0.0.1:{server.server_port}\0fixture-first".encode()).hexdigest()
            assert run(root, "capture", args) == {} and not Service.requests
            assert MemoryClient().status()["ready"]
            try:
                MemoryClient().read("viking://user/another-user/resources/sample.md")
            except Stop:
                pass
            else:
                raise AssertionError("accepted another user's resource")
            assert not any("/content/read" in path for path in Service.requests)

            root.mkdir()
            (root / "enabled").touch()
            Service.outage = True
            run(root, "capture", args)
            assert len(list((root/"pending").glob("*.json"))) == 1
            Service.outage = False
            select("fixture-second")
            before = len(Service.requests)
            run(root, "capture", dict(args, key="c" * 64))
            assert len(Service.requests) == before and len(list((root/"pending").glob("*.json"))) == 1
            run(root, "flush", {})
            assert not Service.writes
            select("fixture-first")
            run(root, "flush", {})
            assert len(Service.writes) == 1 and Service.writes[0].startswith("viking://user/test-user/resources/dora-hub-public/")
            assert not list((root/"pending").glob("*.json"))
            (root/"enabled").unlink()
            before = len(Service.requests)
            run(root, "recall", args)
            assert len(Service.requests) == before
        finally:
            server.shutdown()
    print("PASS: clean install, opt-in, selected endpoint, user scope, queued writes bound to the connection, opt-out")


if __name__ == "__main__":
    main()
