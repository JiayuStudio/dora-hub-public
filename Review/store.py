import contextlib
import json
import os
import sqlite3
import threading
import tempfile
import shutil
import time
from pathlib import Path
from policy import EFFORT, Stop, check, config, defaults, digest, dump

VISIBLE_TASKS = "COALESCE(json_extract(body, '$.runMode'), '') <> 'Private'"

class Store:
    def __init__(self, root):
        self.root=Path(root);self.root.mkdir(parents=True,exist_ok=True,mode=0o700)
        check(not self.root.is_symlink() and self.root.stat().st_uid==os.getuid(),"任务目录归属无效")
        self.root.chmod(0o700)
        self.lock=threading.RLock()
        self.db=sqlite3.connect(str(self.root/"team.sqlite3"),check_same_thread=False,isolation_level=None)
        self.db.row_factory=sqlite3.Row
        self.db.executescript("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS versions(kind TEXT,id TEXT,body TEXT,PRIMARY KEY(kind,id));
        CREATE TABLE IF NOT EXISTS heads(kind TEXT PRIMARY KEY,id TEXT);
        CREATE TABLE IF NOT EXISTS tasks(id TEXT PRIMARY KEY,body TEXT);
        CREATE TABLE IF NOT EXISTS events(seq INTEGER PRIMARY KEY,task TEXT,at REAL,kind TEXT,body TEXT);
        CREATE INDEX IF NOT EXISTS events_by_task ON events(task,seq);
        CREATE TABLE IF NOT EXISTS snapshots(task TEXT,hash TEXT,body TEXT,PRIMARY KEY(task,hash));
        CREATE TABLE IF NOT EXISTS calls(id TEXT PRIMARY KEY,task TEXT,role TEXT,model TEXT,reserve INTEGER,status TEXT,body TEXT);
        """)
        with self.tx():
            if not self.head("config"): self.version("config",config(defaults()))
            for r in self.db.execute(f"SELECT body FROM tasks WHERE {VISIBLE_TASKS}").fetchall():
                t=json.loads(r["body"])
                if t.get("inflight"):
                    self.db.execute("UPDATE calls SET status='unknown' WHERE id=?",(t["inflight"],))
                    t.update(inflight=None,state="uncertain",error="服务重启时仍有在途请求，供应商用量与结果未知")
                    self.save(t);self.event(t["id"],"中断",{"message":t["error"]})

    @contextlib.contextmanager
    def tx(self):
        with self.lock:
            self.db.execute("BEGIN IMMEDIATE")
            try:yield
            except BaseException:self.db.rollback();raise
            else:self.db.commit()

    def head(self,kind):
        with self.lock:r=self.db.execute("SELECT v.body FROM versions v JOIN heads h ON h.kind=v.kind AND h.id=v.id WHERE v.kind=?",(kind,)).fetchone()
        return json.loads(r[0]) if r else None

    def version(self,kind,body):
        key=digest(body) if kind!="registry" else body["revision"]
        self.db.execute("INSERT OR IGNORE INTO versions VALUES(?,?,?)",(kind,key,dump(body)))
        self.db.execute("INSERT OR REPLACE INTO heads VALUES(?,?)",(kind,key))
        return key

    def select_version(self,kind,key):
        check(kind in ("config","registry") and self.db.execute("SELECT 1 FROM versions WHERE kind=? AND id=?",(kind,key)).fetchone(),"版本不存在")
        self.db.execute("INSERT OR REPLACE INTO heads VALUES(?,?)",(kind,key))

    def task(self,id_):
        r=self.db.execute(f"SELECT body FROM tasks WHERE id=? AND {VISIBLE_TASKS}",(id_,)).fetchone()
        check(r,"任务不存在");return json.loads(r[0])

    def save(self,t):
        self.db.execute("INSERT OR REPLACE INTO tasks VALUES(?,?)",(t["id"],dump(t)))

    def has_running_calls(self):
        return self.db.execute(f"""SELECT 1 FROM calls
            WHERE status='running' AND task IN (SELECT id FROM tasks WHERE {VISIBLE_TASKS}) LIMIT 1""").fetchone() is not None

    def snap(self,t,files):
        key=digest(files)
        self.db.execute("INSERT OR IGNORE INTO snapshots VALUES(?,?,?)",(t["id"],key,dump(files)))
        t["snapshot"]=key
        return key

    def files(self,t,key=None):
        r=self.db.execute("SELECT body FROM snapshots WHERE task=? AND hash=?",(t["id"],key or t["snapshot"])).fetchone()
        check(r,"快照不存在");return json.loads(r[0])

    def export(self,t):
        check(t["state"]=="complete","仅可导出已通过的快照")
        files=self.files(t)
        parent=self.root/"workspaces"/("simulation" if t["sim"] else "live")/t["id"]
        parent.mkdir(parents=True,exist_ok=True,mode=0o700)
        target=parent/t["snapshot"]
        if target.exists():
            check(not target.is_symlink() and not any(f.is_symlink() for f in target.rglob("*")),"导出目录含链接")
            existing={f.relative_to(target).as_posix():f.read_bytes() for f in target.rglob("*") if f.is_file()}
            check(existing=={name:v.encode() for name,v in files.items()},"已导出副本曾被修改，请移走后重新导出")
        else:
            staging=Path(tempfile.mkdtemp(dir=parent,prefix=".stage-"))
            try:
                for name,value in files.items():
                    f=staging/name;f.parent.mkdir(parents=True,exist_ok=True);f.write_bytes(value.encode());f.chmod(0o400)
                staging.rename(target)
            finally:
                if staging.exists():shutil.rmtree(staging)
        return {"path":str(target),"snapshot":t["snapshot"]}

    def event(self,id_,kind,body):
        self.db.execute("INSERT INTO events(task,at,kind,body) VALUES(?,?,?,?)",(id_,time.time(),kind,dump(body)))

    def events(self,id_,after=0,limit=150):
        result=self.db.execute("SELECT * FROM events WHERE task=? AND seq>? ORDER BY seq LIMIT ?",(id_,after,limit))
        return [dict(seq=r["seq"],at=r["at"],kind=r["kind"],data=json.loads(r["body"])) for r in result]

    def view(self,t):
        calls=self.db.execute("SELECT role,status,body FROM calls WHERE task=? ORDER BY rowid",(t["id"],)).fetchall()
        totals={}
        for rec in calls:
            if rec["status"]=="not_sent":continue
            meta=json.loads(rec["body"]);billing=meta["billing"]
            group=totals.setdefault(billing,{"count":0,"usage":{},"missing":{}})
            group["count"]+=1
            for key in ("input","cached","output","reasoning","total"):
                n=meta.get("usage",{}).get(key)
                if n is None:group["missing"][key]=group["missing"].get(key,0)+1
                else:group["usage"][key]=group["usage"].get(key,0)+n
        effort_choices = {}
        for role, models in t["pins"].items():
            if models:
                ceiling = t["config"]["roles"][role]["ceiling"]
                effort_choices[role] = [value for value in EFFORT[:EFFORT.index(ceiling) + 1]
                                        if value in models[0]["efforts"]]
        return {k:t.get(k) for k in ("id","state","stage","level","mode","snapshot","rework","error","reviews","evidence","sim","generation","overrides","allowed","pins","contractHash","catalogRevision","configRevision","conflict","created","runMode","signalRevision","handoffSource","reviewHistory")}|{
            "directReview":bool(t.get("directReview")),"totals":totals,"title":t["contract"]["title"],"thread":t["contract"]["thread"],"goal":t["contract"]["goal"],
            "effortChoices":effort_choices,
            "fileNames":list(t["contract"]["files"]),"checks":t["contract"]["checks"],
            "calls":[dict(json.loads(r["body"]),role=r["role"],status=r["status"]) for r in calls]}

