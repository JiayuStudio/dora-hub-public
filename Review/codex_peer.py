import json
import os
import queue
import shutil
import subprocess
import tempfile
import threading
import time
from urllib.parse import urlparse
from pathlib import Path
from public_paths import LIBRARY
from policy import NotSent, Stop, check, dump, normalized_usage

BINARIES = [Path("/Applications")/app/"Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
            for app in ("ChatGPT.app","Codex.app")]
BINARY = next((str(p) for p in BINARIES if p.is_file()), None) or shutil.which("codex")
# 由运行时合并配置列举全部 MCP/插件名。只读取名称，值不会进入任务包。
def disabled_entries(config):
    rows=[]
    for group in ("mcp_servers","plugins"):
        for key in (config.get(group) or {}):
            check("." not in key and "\n" not in key,"Codex 工具配置名称无法安全隔离")
            rows.append(group+"."+key+".enabled=false")
    return rows


class Peer:
    def __init__(self, timeout, settings=(), private=False):
        check(BINARY,"未安装支持的 Codex CLI")
        self.end=time.monotonic()+timeout
        self.folder=tempfile.TemporaryDirectory(prefix="team-review-")
        env={k:os.environ[k] for k in ("PATH","HOME","TMPDIR","USER","LANG") if k in os.environ}
        env["CODEX_HOME"] = str(LIBRARY / "home/.codex")
        if private:
            home=LIBRARY/"review-v3/native-codex"
            home.mkdir(mode=0o700,exist_ok=True,parents=True)
            env["CODEX_HOME"]=str(home)
        options=['model_provider="openai"','forced_login_method="chatgpt"','project_doc_max_bytes=0',
                 'include_environment_context=false','include_environment_context_time=false','include_apps_instructions=false','skills.max_context_tokens=1','skills.bundled.enabled=false','web_search="disabled"','features.apps=false','features.plugins=false','features.hooks=false',
                 'features.multi_agent=false','features.multi_agent_v2=false','features.shell_tool=false',
                 'features.unified_exec=false','analytics.enabled=false','features.memories=false']
        args=[BINARY,"app-server","--listen","stdio://"]
        for value in options+list(settings): args.extend(["-c",value])
        self.proc=subprocess.Popen(args,cwd=self.folder.name,env=env,stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True,bufsize=1)
        self.seq=0;self.inbox=queue.Queue()
        def read():
            try:
                for line in self.proc.stdout:self.inbox.put(json.loads(line))
            except (OSError,ValueError):pass
            self.inbox.put(None)
        threading.Thread(target=read,daemon=True).start()
        try:
            self.rpc("initialize",{"clientInfo":{"name":"team_review","title":"Team Monitor","version":"3.5.0"},"capabilities":{"experimentalApi":True}})
            self.send({"method":"initialized"})
        except BaseException:
            self.close();raise

    def send(self,obj):
        self.proc.stdin.write(dump(obj)+"\n");self.proc.stdin.flush()

    def next(self):
        try:msg=self.inbox.get(timeout=max(.01,self.end-time.monotonic()))
        except queue.Empty:raise Stop("Codex 响应超时；未自动重发")
        check(msg is not None,"Codex App Server 已断开")
        if "method" in msg and "id" in msg:
            self.send({"id":msg["id"],"error":{"code":-32601,"message":"This client supplies no tools or approvals"}})
            raise Stop("该模型请求了未授权工具或额外授权")
        return msg

    def rpc(self,method,params):
        self.seq+=1;self.send({"id":self.seq,"method":method,"params":params})
        while True:
            msg=self.next()
            if msg.get("id")==self.seq:
                check("result" in msg,method+" 未获当前 Codex 支持或授权")
                return msg["result"]

    def account(self):
        a=self.rpc("account/read",{"refreshToken":False}).get("account") or {}
        check(a.get("type")=="chatgpt","Codex 需要当前用户的 ChatGPT 订阅登录")
        return True

    def close(self):
        try:self.proc.stdin.close()
        except OSError:pass
        try:self.proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            try:self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:self.proc.kill();self.proc.wait()
        self.proc.stdout.close();self.folder.cleanup()

    def __enter__(self):return self
    def __exit__(self,*args):self.close()


def private_dir():
    return LIBRARY/"review-v3/native-codex"

def has_private_login():
    return (private_dir()/"login-confirmed").is_file()

def begin_login():
    peer=Peer(250,private=True)
    try:
        response=peer.rpc("account/login/start",{"type":"chatgpt"})
    except Exception:
        peer.close();raise
    url=response.get("authUrl","")
    if urlparse(url).scheme!="https" or urlparse(url).hostname not in ("auth.openai.com","auth0.openai.com","chatgpt.com","auth.chatgpt.com"):
        peer.close();raise Stop("登录地址不属于官方授权页面")
    def finish():
        try:
            while True:
                msg=peer.next()
                if msg.get("method")=="account/login/completed":
                    if msg.get("params",{}).get("success") and peer.account():
                        (private_dir()/"login-confirmed").touch(mode=0o600)
                    break
        except Exception:pass
        finally:peer.close()
    threading.Thread(target=finish,daemon=True).start()
    return {"url":url}

def list_models():
    with Peer(16,private=has_private_login()) as peer:
        peer.account(); rows=[];cursor=None
        for _ in range(16):
            page=peer.rpc("model/list",{"limit":100,"includeHidden":False,"modelProvider":"openai","cursor":cursor})
            rows.extend(page["data"]);cursor=page.get("nextCursor")
            if not cursor:break
        return rows


def complete(model, effort, messages, timeout, limit, schema=None):
    started=time.monotonic()
    with Peer(min(15,timeout),private=has_private_login()) as meta:
        meta.account()
        cfg=meta.rpc("config/read",{"includeLayers":False}).get("config",{})
        endpoint=urlparse(cfg.get("chatgpt_base_url") or "https://chatgpt.com")
        check(endpoint.scheme=="https" and endpoint.hostname in ("chatgpt.com","chat.openai.com"),"当前订阅端点不是官方地址")
        check(not any(cfg.get(k) for k in ("openai_base_url","model_catalog_json","developer_instructions","instructions","model_instructions_file")),
              "当前 Codex 配置覆盖官方入口或注入指令；已停止投递")
        extra=disabled_entries(cfg)
    with Peer(max(1,timeout-(time.monotonic()-started)),extra,private=has_private_login()) as peer:
        peer.account()
        effective=peer.rpc("config/read",{"includeLayers":False}).get("config",{})
        check(all(v.get("enabled")==False for g in ("mcp_servers","plugins") for v in (effective.get(g) or {}).values()),
              "未能确认临时会话已关闭全部外部工具")
        start=peer.rpc("thread/start",{"model":model,"modelProvider":"openai","cwd":peer.folder.name,
                         "sandbox":"read-only","approvalPolicy":"never","ephemeral":True,"environments":[],
                         "selectedCapabilityRoots":[],"dynamicTools":[],"allowProviderModelFallback":False,
                         "runtimeWorkspaceRoots":[peer.folder.name],"baseInstructions":messages[0]["content"],
                         "config":{"project_doc_max_bytes":0,"model_reasoning_effort":effort,"web_search":"disabled"},
                         "serviceName":"team-review"})
        check(start.get("model")==model and start.get("modelProvider")=="openai","临时会话无法核实固定模型")
        if start.get("instructionSources"):
            raise NotSent("原生会话附带额外指令；请在岗位与策略中登录独立审核账号")
        thread=start["thread"]["id"];answer="";usage=None
        turn=peer.rpc("turn/start",{"threadId":thread,"model":model,"effort":effort,"environments":[],
                      "approvalPolicy":"never",**({"outputSchema":schema} if schema else {}),"input":[{"type":"text","text":messages[1]["content"]}]})["turn"]["id"]
        while True:
            msg=peer.next(); m=msg.get("method");p=msg.get("params",{})
            if p.get("threadId")!=thread or p.get("turnId",turn)!=turn:continue
            if m=="thread/tokenUsage/updated":
                usage=normalized_usage(p.get("tokenUsage",{}).get("last",{}))
                if (usage.get("output") or 0)-(usage.get("reasoning") or 0)>limit:
                    raise Stop("Codex 已报告可见输出超过本次上限；已中止")
            if m in ("item/started","item/completed"):
                item=p.get("item",{});kind=item.get("type")
                check(kind in ("userMessage","agentMessage","reasoning","plan"),"无工具会话出现额外动作，已中止")
                if m=="item/completed" and kind=="agentMessage":answer=item.get("text","")
            if m=="turn/completed":
                check(p.get("turn",{}).get("status")=="completed" and answer,"Codex 未交付完整文本")
                break
        return answer,usage or normalized_usage({}),start.get("reasoningEffort"),model

