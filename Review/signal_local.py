import contextlib
import fcntl
import hashlib
import http.client
import json
import os
import re
import signal
import socket
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from public_paths import LIBRARY, selected_tool
from policy import NotSent, Stop, check, dump, normalized_usage
from signal_resources import sample, allowance

LIB=LIBRARY
MODEL_ROOT=LIB/"signal-models"
CACHED_HASHES={}
def sha(path):
    st=path.stat();key=(str(path),st.st_dev,st.st_ino,st.st_size,st.st_mtime_ns,st.st_ctime_ns)
    if key not in CACHED_HASHES:
        h=hashlib.sha256()
        with path.open("rb") as f:
            for chunk in iter(lambda:f.read(4*1024*1024),b""):h.update(chunk)
        CACHED_HASHES[key]=h.hexdigest()
    return CACHED_HASHES[key]

def models(model_root=None):
    model_root = MODEL_ROOT if model_root is None else model_root
    catalog=Path(__file__).with_name("signal-models.json")
    if not catalog.exists():return []
    rows=[]
    for expected in json.loads(catalog.read_text()):
        p=model_root/expected["repo"]/expected["revision"]/expected["file"]
        if expected["family"]=="projector" or not p.is_file() or p.is_symlink() or p.stat().st_size!=expected["bytes"]:continue
        m=expected.copy();m.update(provider="gguf",id=m["repo"]+"@"+m["revision"][:12],version=m["revision"],
            vendor={"bonsai":"PrismML","gemma":"Google","granite":"IBM"}[m["family"]],pin="immutable",billing="local",
            efforts=["none"],tools="universal tool layer",source="https://huggingface.co/"+m["repo"],status="installed",path=str(p))
        rows.append(m)
    return rows

def backend(library=LIB, *, prepared_only=False):
    prepared = library/"signal-runtime/llama-b12892/llama-server"
    configured = selected_tool(library, "llama-server")
    if configured:
        return configured
    return prepared if prepared.is_file() and os.access(prepared, os.X_OK) else None


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self,path,timeout):super().__init__("localhost",timeout=timeout);self.path=str(path)
    def connect(self):
        self.sock=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM);self.sock.settimeout(self.timeout);self.sock.connect(self.path)

def request(path,method,route,body=None,timeout=8):
    conn=UnixHTTP(path,timeout)
    try:
        conn.request(method,route,body=dump(body).encode() if body is not None else None,headers={"Content-Type":"application/json"})
        r=conn.getresponse();data=r.read(1024*1024+1)
        check(r.status==200 and len(data)<=1024*1024,"本地后端拒绝请求或回执过大")
        return json.loads(data)
    finally:conn.close()

def stop_process(proc):
    if proc.poll() is None:
        try:os.killpg(proc.pid,signal.SIGTERM);proc.wait(5)
        except (ProcessLookupError,subprocess.TimeoutExpired):
            if proc.poll() is None:os.killpg(proc.pid,signal.SIGKILL);proc.wait()

def server_profile(path):
    # 本地套接字只向当前任务的临时目录开放。进程无法创建 IP 连接。
    escaped=str(Path(path).resolve()).replace("\\","\\\\").replace('"','\\"')
    return '(version 1)(allow default)(deny network*)(allow network* (local unix-socket (path "'+escaped+'")))'

@contextlib.contextmanager
def instance(m,policy,deadline,vision=False,*,library=LIB,cancelled=None):
    p=Path(m["path"])
    binpath=backend(library,prepared_only=cancelled is not None);check(binpath,"本机缺少已准备的 llama.cpp 推理后端")
    root=Path(os.environ.get("TEAM_REVIEW_HOME",str(LIB/"signal-v35")));root.mkdir(mode=0o700,parents=True,exist_ok=True)
    LIB.mkdir(mode=0o700,parents=True,exist_ok=True)
    lock=LIB/"signal-local-model.lock"
    with lock.open("a") as guard,tempfile.TemporaryDirectory(prefix="signal-infer-",dir="/tmp") as tmp:
        while True:
            if cancelled is not None and cancelled():raise NotSent("本地推理已取消")
            if time.monotonic() >= deadline:raise NotSent("本地模型仍在使用，排队超时")
            try:fcntl.flock(guard,fcntl.LOCK_EX|fcntl.LOCK_NB);break
            except BlockingIOError:time.sleep(.1)
        def phase(label):
            guard.seek(0)
            guard.truncate()
            guard.write(json.dumps({"file": p.name, "phase": label}, ensure_ascii=False))
            guard.flush()
        phase("正在校验")
        reading=sample();ctx=allowance(policy,reading);sock=Path(tmp)/"model.sock"
        check(p.is_file() and sha(p)==m["sha256"],"本地权重与冻结摘要不符")
        if cancelled is not None and cancelled():raise NotSent("本地推理已取消")
        if time.monotonic() >= deadline:raise NotSent("本地权重校验超过本轮时间预算")
        args=[str(binpath),"-m",str(p),"--host",str(sock),"--alias",m["id"],"-c",str(ctx),"-np","1","-t","4","--reasoning","off","--reasoning-budget","0","--log-disable"]
        if cancelled is not None:args+=["--no-context-shift"]
        if vision:
            rows=json.loads(Path(__file__).with_name("signal-models.json").read_text())
            pr=next((x for x in rows if x["family"]=="projector" and x["repo"]==m["repo"] and x["revision"]==m["revision"]),None)
            check(pr,"本模型未登记视觉投影");q=p.parent/pr["file"];check(q.is_file() and sha(q)==pr["sha256"],"视觉投影未验证");args+=["--mmproj",str(q)]
        env={"HOME":tmp,"TMPDIR":tmp,"PATH":"/usr/bin:/bin","HF_HUB_OFFLINE":"1","XDG_CACHE_HOME":tmp,"METAL_DEVICE_WRAPPER_TYPE":"0"}
        phase("正在加载")
        proc=subprocess.Popen(["/usr/bin/sandbox-exec","-p",server_profile(sock),*args],env=env,cwd=tmp,start_new_session=True,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        halted=threading.Event();reason=[]
        def monitor():
            next_read = time.monotonic() + 3
            while not halted.wait(3 if cancelled is None else .25):
                if cancelled is not None and cancelled():
                    reason.append("本地推理已取消");stop_process(proc);return
                if time.monotonic() >= deadline:
                    reason.append("本地推理超过本轮时间预算");stop_process(proc);return
                if time.monotonic() < next_read:continue
                next_read = time.monotonic() + 3
                try:allowance(policy,sample(),reading["swapMiB"])
                except NotSent as e:
                    reason.append(str(e));stop_process(proc);return
        thread=threading.Thread(target=monitor,daemon=True);thread.start()
        try:
            while proc.poll() is None and time.monotonic()<deadline:
                try:
                    if request(sock,"GET","/health",timeout=1).get("status")=="ok":break
                except (OSError,ValueError,Stop):pass
                time.sleep(.15)
            else:raise NotSent(reason[0] if reason else "本地后端未能加载固定权重或启动超时")
            ids=[x.get("id") for x in request(sock,"GET","/v1/models").get("data",[])]
            check(m["id"] in ids,"本地后端加载的模型不匹配")
            phase("已加载")
            yield sock,ctx,reason,proc
        finally:
            halted.set();thread.join(timeout=4);stop_process(proc)

def generate(m,messages,timeout,limit,policy,vision=False,structured=True):
    deadline=time.monotonic()+timeout
    with instance(m,policy,deadline,vision) as (sock,ctx,reasons,proc):
        cap=min(limit,max(32,ctx//3))
        body={"model":m["id"],"messages":messages,"stream":False,"temperature":0,"max_tokens":cap}
        if isinstance(structured,dict):body["response_format"]={"type":"json_schema","json_schema":{"name":"signal_result","schema":structured}}
        elif structured:body["response_format"]={"type":"json_object"}
        try:
            r=request(sock,"POST","/v1/chat/completions",body,max(.2,deadline-time.monotonic()))
        except (OSError,ValueError,http.client.HTTPException) as exc:
            if reasons:raise Stop(reasons[0]) from None
            code=proc.poll()
            raise Stop("本地推理未完成（"+type(exc).__name__+"，后端状态 "+str(code)+"）") from None
        row=r["choices"][0];answer=row["message"].get("content")
        check(row.get("finish_reason")!="length" and isinstance(answer,str) and answer.strip(),"本地模型未在预算内完成回答")
        check(r.get("model")==m["id"],"后端回执的模型 ID 不匹配")
        return answer,normalized_usage(r.get("usage")),"none",m["id"]

