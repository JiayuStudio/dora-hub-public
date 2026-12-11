import concurrent.futures
import fcntl
import hashlib
import json
import os
import socket
import socketserver
import subprocess
import sys
import threading
import time
from pathlib import Path
from public_paths import LIBRARY
from engine import ACTIVE
from signal_engine import SignalEngine
from signal_api import SignalAPI
from policy import Stop, check, config, digest, dump, integer
from registry import discover, simulation_registry
from store import Store, VISIBLE_TASKS

ROOT=Path(os.environ.get("TEAM_REVIEW_HOME",str(LIBRARY/"signal-v35")))
LIMIT=2_000_000


def address(create=True):
    if len(os.fsencode(ROOT/"service.sock"))<98:return str(ROOT/"service.sock")
    short=Path("/tmp")/("team-review-"+str(os.getuid()))
    if create:short.mkdir(mode=0o700,exist_ok=True)
    check(not short.is_symlink() and short.stat().st_uid==os.getuid() and short.stat().st_mode&0o077==0,"临时套接字目录权限错误")
    return str(short/(hashlib.sha256(os.fsencode(ROOT)).hexdigest()[:24]+".sock"))


def authenticate(ident,action,snapshot,paid):
    helper=Path(__file__).resolve().parents[2]/"MacOS/TeamConsent"
    if not helper.is_file():return False
    try:return subprocess.run([str(helper),ident[:8],action,snapshot[:12],"metered" if paid else "risk"],timeout=90,
                              stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode==0
    except (OSError,subprocess.TimeoutExpired):return False


class Service:
    def __init__(self,root):
        self.store=Store(root);self.engine=SignalEngine(self.store);self.signal=SignalAPI(self.store,self.engine);self.running=set();self.mutex=threading.Lock()
        self.pool=concurrent.futures.ThreadPoolExecutor(max_workers=8)
        self.wake=threading.Event();self.refresh_lock=threading.Lock()

    def loop(self):
        while True:
            with self.store.lock:
                ids=[r[0] for r in self.store.db.execute(f"SELECT id FROM tasks WHERE {VISIBLE_TASKS} AND json_extract(body,'$.state')='ready' ORDER BY rowid")]
            with self.mutex:
                for ident in ids:
                    if len(self.running)>=8:break
                    if ident not in self.running:
                        self.running.add(ident);self.pool.submit(self.work,ident)
            self.wake.wait(.4 if ids else 2);self.wake.clear()

    def work(self,id_):
        try:self.engine.run_one(id_)
        except Exception:
            with self.store.tx():
                t=self.store.task(id_);t.update(state="uncertain",error="任务处理意外中止，需核对在途回执")
                self.store.save(t);self.store.event(id_,"错误",{"message":t["error"]})
        finally:
            with self.mutex:self.running.discard(id_)

    def call(self,op,a):
        s=self.store
        if op in ("create","signalCreate"):
            mode=self.signal.mode()
            check(a.get("runMode",mode)==mode,"任务运行模式与当前模式不同")
        if op=="signalCreate" and not a.get("simulation") and self.signal.mode() in ("Online","Hybrid"):
            with s.lock:previous=s.head("registry")
            if not previous or time.time()-previous["checked"]>86400:self.call("refresh",{})
        if op.startswith("signal"):
            result=self.signal.call(op,a);self.wake.set();return result
        if op in ("refresh","nativeLogin"):check(self.signal.mode() in ("Online","Hybrid"),"当前模式禁止云端访问")
        if op=="stop":
            with s.tx():
                check(not s.has_running_calls(),"仍有在途调用，请暂停并等待其回执")
                for r in s.db.execute(f"SELECT body FROM tasks WHERE {VISIBLE_TASKS} AND json_extract(body,'$.state')='ready'").fetchall():
                    t=json.loads(r[0]);t["state"]="paused";s.save(t);s.event(t["id"],"服务停止",{})
            threading.Thread(target=self.shutdown,daemon=True).start()
            return {"stopped":True}
        if op=="nativeLogin":
            from codex_peer import begin_login
            return begin_login()
        if op=="refresh":
            check(self.refresh_lock.acquire(False),"目录刷新已在进行")
            try:
                reg=discover()
                with s.tx():s.version("registry",reg);s.event("", "目录更新", {"revision":reg["revision"]})
                return reg
            finally:self.refresh_lock.release()
        if op=="saveConfig":
            cfg=config(a["config"])
            with s.tx():
                check(a.get("previous")==digest(s.head("config")),"配置已由另一窗口更新，请重新载入")
                revision=s.version("config",cfg);s.event("", "配置更新", {"revision":revision});return {"revision":revision}
        if op=="rollback":
            check(a.get("kind") in ("registry","config"),"请选择旧目录或配置")
            with s.tx():s.select_version(a["kind"],a["revision"]);s.event("", "版本恢复", {"revision":a["revision"]})
            return {"restored":a["revision"]}
        if op=="create":
            check(type(a.get("simulation",False)) is bool,"模拟标记无效")
            if not a.get("simulation") and self.signal.mode() in ("Online","Hybrid"):
                with s.lock:previous=s.head("registry")
                if not previous or time.time()-previous["checked"]>86400:self.call("refresh",{})
            return self.signal.create(a)
        if op=="control":
            out=self.engine.control(a["id"],a["action"],a,authenticate);self.wake.set();return out
        if op=="events":
            end=time.monotonic()+integer(a.get("wait",0),0,20,"等待时间")
            after=integer(a.get("after",0),0,2**60,"游标")
            while True:
                with s.lock:
                    s.task(a["id"]);events=s.events(a["id"],after)
                if events or time.monotonic()>=end:return events
                time.sleep(.15)
        if op=="watch":
            after=integer(a.get("after",-1),-1,2**60,"游标")
            end=time.monotonic()+12
            while True:
                with s.lock:cursor=s.db.execute("SELECT COALESCE(max(seq),0) FROM events").fetchone()[0]
                if cursor!=after or time.monotonic()>=end:return {"cursor":cursor}
                time.sleep(.35)
        with s.lock:
            if op=="dashboard":
                cfg=s.head("config")
                tasks=[json.loads(r[0]) for r in s.db.execute(f"SELECT body FROM tasks WHERE {VISIBLE_TASKS} ORDER BY rowid DESC LIMIT 150")]
                return {"api":35,"runMode":self.signal.mode(),"config":cfg,"configRevision":digest(cfg),"registry":s.head("registry"),
                        "versions":[dict(r) for r in s.db.execute("SELECT kind,id FROM versions WHERE kind<>'signal/mode/Private' ORDER BY rowid DESC LIMIT 90")],
                        "simulationModels":simulation_registry()["models"],
                        "tasks":[{k:t[k] for k in ("id","state","stage","sim","created","level")}|{"title":t["contract"]["title"]} for t in tasks],
                        "cursor":s.db.execute("SELECT COALESCE(max(seq),0) FROM events").fetchone()[0]}
            if op=="changes":
                return {"cursor":s.db.execute("SELECT COALESCE(max(seq),0) FROM events").fetchone()[0]}
            if op=="status":
                t=s.task(a["id"])
                if t.get("directReview"):
                    from signal_review_model import invalidate_changed
                    invalidate_changed(s,t)
                out=s.view(t);out["events"]=s.events(t["id"],a.get("after",0),300)
                out["models"]=t["catalog"];out["snapshots"]=[r[0] for r in s.db.execute("SELECT hash FROM snapshots WHERE task=? ORDER BY rowid DESC",(t["id"],))]
                return out
            if op=="result":
                t=s.task(a["id"]);check(not t.get("directReview"),"直接审核的文件保留在原项目")
                check(t["state"]=="complete","任务尚未通过最终验收")
                return {"task":t["id"],"snapshot":t["snapshot"],"simulation":t["sim"],"files":s.files(t),"evidence":t["evidence"]}
            if op=="export":
                t=s.task(a["id"]);check(not t.get("directReview"),"直接审核不生成交付目录")
                return s.export(t)
            if op=="packet":
                t=s.task(a["id"]);return {"contract":t["contract"],"snapshot":t["snapshot"],"files":s.files(t),"permissions":{r:v["permissions"] for r,v in t["config"]["roles"].items()}}
            raise Stop("不支持的请求")


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(125)
        try:
            data=self.rfile.readline(LIMIT+1);check(data.endswith(b"\n") and len(data)<=LIMIT,"请求过大")
            req=json.loads(data);check(isinstance(req.get("args",{}),dict),"参数无效")
            out={"ok":True,"data":self.server.service.call(req["op"],req.get("args",{}))}
        except Stop as err:out={"ok":False,"error":str(err)}
        except (KeyError,IndexError,TypeError,ValueError):out={"ok":False,"error":"请求字段无效"}
        except Exception:out={"ok":False,"error":"本地服务操作失败"}
        try:self.wfile.write((dump(out)+"\n").encode())
        except OSError:pass


class UnixServer(socketserver.ThreadingMixIn,socketserver.UnixStreamServer):
    daemon_threads=True


def serve():
    os.umask(0o077); ROOT.mkdir(parents=True,exist_ok=True,mode=0o700)
    with (ROOT/"daemon.lock").open("a+") as lock:
        try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return
        sock=Path(address())
        if sock.exists():sock.unlink()
        with UnixServer(str(sock),Handler) as server:
            server.service=Service(ROOT);server.service.shutdown=server.shutdown;threading.Thread(target=server.service.loop,daemon=True).start()
            server.serve_forever()


def rpc(op,args,*,start=True):
    deadline=time.monotonic()+4;spawned=False
    while True:
        client=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM);client.settimeout(125)
        try:client.connect(address(create=start));break
        except (FileNotFoundError,ConnectionRefusedError):
            client.close()
            if op=="stop":return {"stopped":True}
            check(start,"本机审核服务未连接")
            if not spawned:
                subprocess.Popen([sys.executable,"-I","-B",str(Path(__file__).with_name("reviewctl.py")),"serve"],
                                 stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
                spawned=True
            if time.monotonic()>=deadline:raise Stop("无法启动本地审核服务")
            time.sleep(.06)
    with client:
        client.sendall((dump({"op":op,"args":args})+"\n").encode())
        with client.makefile("rb") as sock:
            response=sock.readline(12_000_001)
    check(len(response)<=12_000_000 and response.endswith(b"\n"),"本地服务回执不完整")
    out=json.loads(response);check(out.get("ok"),out.get("error","服务错误"));return out["data"]

