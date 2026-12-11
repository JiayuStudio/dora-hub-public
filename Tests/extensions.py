"""Public extensions round-trip; optional real Codex handshake uses local stdio only."""
import argparse
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading


BROKER = Path(__file__).resolve().parents[1] / "MCP/broker.py"
SERVER = """
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    if 'id' not in msg:
        continue
    method = msg['method']
    if method == 'initialize':
        value = {'protocolVersion': msg['params']['protocolVersion'], 'serverInfo': {'name':'fixture','version':'1'}, 'capabilities': {'tools':{}}}
    elif method == 'tools/list':
        value = {'tools': [{'name':'read_marker','description':'Read the fixed test marker.','inputSchema':{'type':'object','properties':{}}}]}
    elif method == 'tools/call':
        value = {'content':[{'type':'text','text':'public-extensions-ok'}]}
    else:
        value = {}
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':value}),flush=True)
"""


def official_client(binary, root, profile, empty=False):
    home = profile.parent
    env = {"HOME": str(home), "CODEX_HOME": str(profile), "CFFIXED_USER_HOME": str(home),
           "PATH": "/usr/bin:/bin", "TMPDIR": str(root)}
    proc = subprocess.Popen([binary, "app-server", "--listen", "stdio://", "-c", "analytics.enabled=false",
                             "-c", "features.apps=false", "-c", "features.plugins=false", "-c", "check_for_update_on_startup=false"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            text=True, cwd=root, env=env)
    events = queue.Queue()
    def read():
        try:
            for line in proc.stdout:
                events.put(json.loads(line))
        finally:
            events.put(None)
    threading.Thread(target=read, daemon=True).start()
    seq = 0
    def send(value):
        proc.stdin.write(json.dumps(value) + "\n")
        proc.stdin.flush()
    def rpc(method, params):
        nonlocal seq
        seq += 1
        send({"id": seq, "method": method, "params": params})
        while True:
            msg = events.get(timeout=20)
            assert msg is not None, method
            if msg.get("id") == seq:
                assert "error" not in msg, (method, msg.get("error"))
                return msg["result"]
    try:
        rpc("initialize", {"clientInfo": {"name": "public_extension_check", "version": "1"},
                           "capabilities": {"experimentalApi": True}})
        send({"method": "initialized"})
        found = rpc("skills/list", {"cwds": [str(root)], "forceReload": True})
        skills = [skill for row in found["data"] for skill in row["skills"]]
        if empty:
            assert not skills, [(skill["scope"], skill["name"]) for skill in skills]
            assert rpc("mcpServerStatus/list", {})["data"] == []
            print("Official Codex in clean profile: zero skills across all scopes, zero MCP servers.")
            return
        assert len(skills) == 1 and skills[0]["name"] == "public-fixture"
        skill = skills[0]
        assert "fixture marker" in Path(skill["path"]).read_text()
        thread = rpc("thread/start", {"cwd": str(root), "ephemeral": True, "approvalPolicy": "never",
                                     "sandbox": "read-only", "useSearchMcp": False})["thread"]["id"]
        mcp = rpc("mcpServerStatus/list", {"threadId": thread, "serverName": "fixture"})
        assert any(x.get("name") == "fixture" and "read_marker" in x.get("tools", {}) for x in mcp["data"]), mcp
        result = rpc("mcpServer/tool/call", {"threadId": thread, "server": "fixture", "tool": "read_marker", "arguments": {}})
        assert "public-extensions-ok" in json.dumps(result)
        print("Official Codex listed the imported skill and tool; local tool call returned its marker.")
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def main(binary):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        library = root / "public"
        profile = library / "Side/home/.codex"
        def run(action, arg=None, client="side", ok=True):
            command = [sys.executable, "-I", "-B", str(BROKER), "--library", str(library), "--profile", client, action]
            if arg:
                command.append(str(arg))
            result = subprocess.run(command, capture_output=True, text=True)
            assert (result.returncode == 0) == ok, (action, result.stdout, result.stderr)
            return json.loads(result.stdout)
        empty = {"services": [], "skills": []}
        assert run("status") == run("status", client="primary") == empty
        if binary:
            for location in [profile, library / "home/.codex"]:
                official_client(binary, root, location, empty=True)
        base = (profile / "config.toml").read_text() + '# keep custom settings\nmodel = "sample-model"\n'
        (profile / "config.toml").write_text(base)
        server = root / "fixture.py"
        server.write_text(SERVER)
        config = root / "mcp.json"
        config.write_text(json.dumps({"mcpServers": {"fixture": {"command": sys.executable, "args": ["-I", str(server)]}}}))
        assert run("import-mcp", config)["services"] == ["fixture"]
        run("import-mcp", config, ok=False)
        package = root / "package"
        package.mkdir()
        (package / "SKILL.md").write_text("---\nname: public-fixture\ndescription: Temporary local extension fixture.\n---\nfixture marker\n")
        (package / "asset.txt").write_text("supporting file")
        assert run("import-skill", package)["skills"] == ["public-fixture"]
        assert (profile / "skills/public-fixture/asset.txt").read_text() == "supporting file"
        assert run("status", client="primary") == empty
        if binary:
            official_client(binary, root, profile)
        assert run("remove-mcp", "fixture")["services"] == []
        assert run("remove-skill", "public-fixture") == empty
        assert (profile / "config.toml").read_text().rstrip() == base.rstrip()
        assert (package / "SKILL.md").is_file()
        print("Empty defaults, import, duplicate prevention, profile isolation, persistence and removal passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--codex")
    main(parser.parse_args().codex)
