#!/usr/bin/env python3
"""Use a fresh temporary library and loopback vendor. Never send a billable request."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from native_engine import Engine

MODEL = "fixture-chat"

class Vendor(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.path == "/v1/chat/completions"
        assert self.headers.get("Authorization") == "Bearer fixture-vendor"
        assert not self.headers.get("ChatGPT-Account-ID")
        self.server.calls.append(body)
        if body.get("tools") and not any(x.get("role") == "tool" for x in body["messages"]):
            name = next(x["function"]["name"] for x in body["tools"] if "public_probe" in x["function"]["name"])
            delta = {"role":"assistant", "tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":name,"arguments":'{"slot":0}'}}]}
            finish = "tool_calls"
        else:
            delta, finish = {"role":"assistant","content":"PUBLIC_OK"}, "stop"
        frames = [{"choices":[{"index":0,"delta":delta,"finish_reason":None}]},
                  {"choices":[{"index":0,"delta":{},"finish_reason":finish}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}]
        wire = ("".join("data: "+json.dumps(f)+"\n\n" for f in frames)+"data: [DONE]\n\n").encode()
        self.send_response(200); self.send_header("Content-Type","text/event-stream")
        self.send_header("Content-Length",str(len(wire))); self.end_headers(); self.wfile.write(wire)


def owned_terminate(pid, marker):
    def matches():
        result = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "args="], capture_output=True, text=True)
        return result.returncode == 0 and marker in result.stdout
    if not matches():
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + 12
    while matches() and time.monotonic() < deadline:
        time.sleep(.1)
    if matches():
        raise RuntimeError("Isolated test process did not exit.")


def run(binary, desktop):
    with tempfile.TemporaryDirectory(prefix="dora-public-smoke-") as folder, ThreadingHTTPServer(("127.0.0.1",0),Vendor) as server:
        root = Path(folder).resolve()/"Library"
        server.calls = []
        threading.Thread(target=server.serve_forever,daemon=True).start()
        env = dict(os.environ, DORA_PUBLIC_FIXTURE_ROOT=str(root))
        # Match the local files written by the channel editor for an explicitly entered endpoint.
        provider = "custom-" + str(uuid.uuid4())
        endpoint_id = str(uuid.uuid4()).upper()
        address = f"http://127.0.0.1:{server.server_port}/v1"
        channels = {provider: {"name":"Fixture", "endpoints":[{"id":endpoint_id,"base":address}],
                              "active":endpoint_id, "manualModels":[MODEL], "responses":False}}
        key_dir = root/"profiles"/provider
        key_dir.mkdir(parents=True)
        (root/"api-channels.json").write_text(json.dumps(channels))
        (key_dir/("endpoint-" + hashlib.sha256(address.encode()).hexdigest() + ".key")).write_text("fixture-vendor")
        route = f"api/{provider}/{MODEL}"
        assert len(channels)==1
        side = root/"Side"; bridge = side/"Bridge"; profile = side/"home/.codex"
        worker = native = None
        desktop_pid = port = None
        try:
            if desktop:
                first = subprocess.check_output([binary,"--open-side"],env=env,text=True,timeout=35)
                desktop_pid = int(first.strip().splitlines()[-1])
                second = subprocess.check_output([binary,"--open-side"],env=env,text=True,timeout=35)
                assert int(second.strip().splitlines()[-1])==desktop_pid
                time_limit=time.monotonic()+8
                while not (side/"Desktop/SingletonLock").is_symlink() and time.monotonic()<time_limit:
                    time.sleep(.1)
                port=int((bridge/"port").read_text())
                token=(bridge/"bridge-token").read_text()
                assert (root/"Workspace - Side/AGENTS.md").read_bytes() == b"" and not (profile/"auth.json").exists()
            else:
                profile.mkdir(parents=True);bridge.mkdir()
                token="fixture-local";(bridge/"bridge-token").write_text(token)
                worker=subprocess.Popen([binary.with_name("APIBridge"),"--codex-side",side],env=env,stdout=subprocess.PIPE,text=True)
                port=json.loads(worker.stdout.readline())["port"]
            def request(name, data=None, credential=token):
                req=urllib.request.Request(f"http://127.0.0.1:{port}/v1/{name}",data=json.dumps(data).encode() if data else None,
                    headers={"Authorization":"Bearer "+credential,"Content-Type":"application/json","session_id":str(uuid.uuid4())})
                with urllib.request.urlopen(req,timeout=10) as response:
                    return response.read()
            try: request("health",credential="invalid")
            except urllib.error.HTTPError as exc: assert exc.code==401
            else: raise AssertionError("Wrong token accepted")
            assert json.loads(request("health"))["service"]=="dora-codex-side"
            if not desktop:
                events=request("responses",{"model":route,"input":"synthetic","stream":True})
                assert b"PUBLIC_OK" in events and b"response.completed" in events and len(server.calls)==1
            else:
                available=json.loads(request("models"))["models"]
                assert [r["slug"] for r in available]==[route]
                cli=next(p for app in (Path("/Applications/ChatGPT.app"), Path("/Applications/Codex.app"))
                    if (p:=app/"Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex").is_file())
                clean={"PATH":"/usr/bin:/bin","HOME":str(side/"home"),"CODEX_HOME":str(profile),"CFFIXED_USER_HOME":str(side/"home"),"DORA_SIDE_TOKEN":token}
                native=subprocess.Popen([cli,"app-server","-c","analytics.enabled=false"],cwd=root/"Workspace - Side",env=clean,
                    stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True)
                client=Engine(native,lambda _:"PUBLIC_TOOL_RESULT")
                client.rpc("initialize",{"clientInfo":{"name":"public-smoke","version":"1"},"capabilities":{"experimentalApi":True}})
                client.send({"method":"initialized","params":{}})
                account=client.rpc("account/read",{"refreshToken":False})
                assert account["account"] is None and not account["requiresOpenaiAuth"]
                model_list=client.rpc("model/list",{"includeHidden":False})["data"]
                assert {row.get("model",row.get("id")) for row in model_list}=={route}
                tool={"type":"function","name":"public_probe","description":"Return a synthetic marker.","inputSchema":{"type":"object","properties":{"slot":{"type":"integer"}},"required":["slot"]}}
                thread=client.rpc("thread/start",{"cwd":str(root/"Workspace - Side"),"dynamicTools":[tool],"sandbox":"workspace-write","approvalPolicy":"never","allowProviderModelFallback":False})
                tid=thread["thread"]["id"];assert thread["model"]==route
                turn=client.rpc("turn/start",{"threadId":tid,"input":[{"type":"text","text":"Use the synthetic probe."}]})
                status,text,_=client.wait_turn(turn["turn"]["id"])
                assert status=="completed" and "PUBLIC_OK" in text and client.calls[0]==1 and len(server.calls)==2
                assert "PUBLIC_TOOL_RESULT" in json.dumps(server.calls[-1])
                with sqlite3.connect((profile/"state_5.sqlite").as_uri()+"?mode=ro",uri=True) as db:
                    assert db.execute("SELECT count(*) FROM threads WHERE id=?",(tid,)).fetchone()[0]==1
            print("PASS independent profile, bearer protection and streaming", "with official desktop reuse, account-free tool turn and saved history" if desktop else "")
        finally:
            if native: native.terminate();native.wait(timeout=12)
            if desktop_pid: owned_terminate(desktop_pid,"--user-data-dir="+str(side/"Desktop"))
            if worker: worker.terminate();worker.wait(timeout=8)
            if desktop and port:
                listeners = subprocess.run(["/usr/sbin/lsof", "-nP", "-iTCP:" + str(port),
                                            "-sTCP:LISTEN", "-t"], capture_output=True, text=True)
                for pid in listeners.stdout.splitlines():
                    if pid.isdigit(): owned_terminate(int(pid), "--codex-side " + str(side))
            server.shutdown()

if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("app",type=Path)
    parser.add_argument("--desktop",action="store_true")
    args=parser.parse_args()
    run(args.app.resolve()/"Contents/MacOS/DoraHubPublic",args.desktop)
