import copy
import json
import os
import shutil
import threading
import uuid
from pathlib import Path
from policy import check, Stop, contract, defaults, digest, dump, safe_text
from registry import simulation_registry, resolve
import signal_context as context
import signal_local as local
from signal_policy import MODES,CLOUD,active_mode,effective,scope_key,base,project_id
from signal_resources import sample,allowance
from signal_tools import run, inventory, offline_checks
from store import VISIBLE_TASKS

def rules_row(family):
    return dict(provider="local",id=family,family=family,vendor="Local",efforts=[],billing="local",tools="none",source="local",version="1",pin="immutable",status="local")

class SignalAPI:
    def __init__(self,store,engine):self.s=store;self.e=engine
    def mode(self):
        return active_mode(self.s)
    def catalog(self,mode):
        check(mode in MODES, "模型目录的模式无效")
        saved=self.s.head("registry") if mode in ("Hybrid","Online") else None
        rows=[m for m in (saved or {}).get("models",[]) if m["provider"]!="local"]
        if mode in ("Online", "Hybrid"):
            from signal_external import catalog as custom_catalog
            from signal_official import catalog as official_catalog
            rows.extend(official_catalog())
            rows.extend(custom_catalog())
        rows.extend(local.models());rows.extend(rules_row(k) for k in ("policy","tests","human"))
        return {"models":rows,"revision":digest(rows),"errors":(saved or {}).get("errors",{})}
    def work_policy(self, mode, project="default", task=None, override=None):
        from signal_review_model import published_work_profile, work_policy_layer
        return effective(self.s, mode, project, task, override,
                         initial=work_policy_layer(published_work_profile(mode)))

    def create(self,a,review_only=None,profile=None,prepare=None,catalog=None):
        mode=self.mode();check(a.get("runMode",mode)==mode,"任务运行模式与当前模式不同")
        c=contract(a["contract"]);pid=project_id(a.get("project","default"))
        cap=context.capsule(a["capsule"],c) if "capsule" in a else context.legacy_capsule(c)
        reference = a.get("memoryReference")
        if reference is not None:
            check(mode in ("Online", "Hybrid") and not review_only and profile is None,
                  "OpenViking 参考仅供 Online 或 Hybrid 的新任务")
            check(isinstance(reference,dict) and set(reference)=={"uri","digest"},
                  "OpenViking 参考必须关联所选来源和摘要")
            from signal_memory import MemoryClient
            approved = MemoryClient().read(reference["uri"])
            check(reference["digest"] == approved["digest"], "OpenViking 原文已变化，请重新预览并选入任务")

        with self.s.lock:
            if profile:
                check(mode==profile["mode"],"审核模型与当前模式不同")
                p=copy.deepcopy(profile["policy"])
                sig={"schema":1,"runMode":mode,"project":pid,"revision":profile["revision"],
                     "policy":p,"origins":{"profile":profile["id"]}}
            else:
                from signal_review_model import published_work_profile, work_policy_layer
                work = None if review_only else published_work_profile(mode)
                sig = effective(self.s, mode, pid, a.get("taskPolicy"), initial=work_policy_layer(work))
                p = sig["policy"]
            sim=a.get("simulation",False);check(type(sim) is bool,"演练标记无效")
            cat=simulation_registry() if sim else (catalog if catalog is not None else self.catalog(mode))
            if profile:
                from signal_review_model import pinned_models
                cat["pins"]=pinned_models(profile,cat)
            elif work is not None and not sim:
                from signal_review_model import check_work_pins
                check_work_pins(work, p, cat)
        test=a.get("objectiveTools",[]);check(isinstance(test,list) and len(test)<=12,"工具测试清单无效")
        for x in test:check(isinstance(x,dict) and x.get("tool") in ("test","compile","shell") and x["tool"] in p["tools"] and x.get("file") in c["files"],"客观测试未获授权或入口不在工作包")
        locked=list(set(a.get("readOnlyFiles",[]))|{x["file"] for x in test});check(all(n in c["files"] for n in locked),"只读文件未包含在初始快照")
        cfg=copy.deepcopy(profile["config"]) if profile else defaults()
        if not profile:cfg.update(roles=copy.deepcopy(p["roles"]),maxRework=p["workflow"]["rework"])
        recipe=a.get("mode") or "Smart"
        check(recipe in ("Eco","Smart","Strict"),"审核配方无效")
        c["level"]=max(c["level"],p["workflow"]["reviews"],profile["level"] if profile else 0)
        ts={"runMode":mode,"signalPolicy":sig,"signalRevision":sig["revision"],"capsule":cap,"project":pid,
            "objectiveTools":test,"protected":{k:c["files"][k] for k in locked},"reviewHistory":[],"memoryQuarantine":[]}
        if reference is not None:ts["memoryReference"] = approved
        if review_only:ts.update(review_only)
        ident = uuid.uuid4().hex
        if a.get("source"):
            ts["branch"] = context.branch(self.s, ident, a["source"], c["files"])
        try:
            self.e.create(c, sim, recipe, a.get("limits"), {
                "preparedId": ident, "config": cfg, "registry": cat, "task": ts, "prepare": prepare,
            })
        except BaseException:
            if "branch" in ts:
                shutil.rmtree(ts["branch"]["path"])
            raise
        return {"id":ident,"revision":sig["revision"],"capsule":cap["id"]}
    def call(self,op,a):
        s=self.s;mode=self.mode()
        if op=="signalReviewRunMode":
            check(not a, "运行模式状态不接受参数")
            return {"runMode":mode}
        if op=="signalMode":
            new=a.get("mode");check(new in MODES,"仅支持 Online、Hybrid 和 Offline")
            with s.tx():
                n=s.db.execute(f"SELECT count(*) FROM tasks WHERE {VISIBLE_TASKS} AND json_extract(body,'$.state') IN ('ready','running')").fetchone()[0]
                check(not n or new==mode,"请先暂停正在运行的任务并等候回执")
                check(not s.has_running_calls() or new==mode,"仍有在途调用")
                s.version("signal/active",{"mode":new});s.event("","运行模式",{"mode":new})
            return {"runMode":new}
        if op in ("signalMemoryStatus", "signalMemorySearch", "signalMemoryRead"):
            from signal_memory import MemoryClient
            client = MemoryClient()
            if op == "signalMemoryStatus":
                return client.status()
            check(mode in ("Online", "Hybrid"), "本模式使用本机上下文胶囊")
            if op == "signalMemorySearch":
                return client.search(a.get("query"))
            return client.read(a.get("uri"))
        if op in ("signalCodexLocal", "signalCodexLocalCatalog"):
            import signal_codex_local as codex_local
            if op == "signalCodexLocalCatalog":
                return codex_local.catalog()
            with s.lock:
                offline = effective(s, "Offline")
            return codex_local.run(a, offline["policy"], offline["origins"])
        if op=="signalReviewModel":
            from signal_review_model import MODEL_ID, editable_profile
            return editable_profile(self, a.get("mode"), a.get("id", MODEL_ID))
        if op=="signalReviewModels":
            from signal_review_model import profiles
            return profiles()
        if op=="signalReviewModelPreview":
            from signal_review_model import preview_profile
            return preview_profile(self,a)
        if op=="signalReviewModelSave":
            from signal_review_model import save_profile
            return save_profile(self,a)
        if op=="signalReviewModelVersions":
            from signal_review_model import MODEL_ID, versions
            return versions(a.get("id", MODEL_ID))
        if op=="signalReviewModelRollback":
            from signal_review_model import rollback
            return rollback(self,a)
        if op in ("signalReviewRun", "signalReviewWork", "signalReviewAnswer", "signalReviewAutomatic"):
            from signal_review_model import direct_run
            return direct_run(self, a, work_intent=op == "signalReviewWork",
                              answer_intent=op in ("signalReviewAnswer", "signalReviewAutomatic"),
                              automatic=op == "signalReviewAutomatic")
        if op=="signalReviewResult":
            from signal_review_model import result
            return result(s,a["id"],a.get("wait",0),a.get("conversation"))
        if op=="signalResources":return sample()
        if op=="signalReady":
            with s.lock:
                task = s.task(a["id"]) if a.get("id") else None
                if task:
                    check(task.get("runMode") == "Offline", "请选择普通 Offline 任务检查依赖")
                policy = task["signalPolicy"]["policy"] if task else effective(s, "Offline", project_id(a.get("project", "default")))["policy"]
                files = s.files(task) if task else {}
            reg = self.catalog("Offline")
            flags = offline_checks(local.backend(), local.server_profile)
            roles, verified = {}, {}
            for role, selector in policy["roles"].items():
                model = resolve(selector, reg)
                if task and task.get("pins", {}).get(role):
                    pinned = task["pins"][role][0]
                    model = next((m for m in reg["models"] if (m["provider"], m["id"], m["version"]) ==
                                  (pinned["provider"], pinned["id"], pinned["version"])), None)
                roles[role] = model is not None
                if model and model["provider"] == "gguf":
                    if model["id"] not in verified:
                        try:
                            verified[model["id"]] = local.sha(Path(model["path"])) == model["sha256"]
                        except OSError:
                            verified[model["id"]] = False
                    roles[role] = verified[model["id"]]
            flags["weights"] = all(roles.values())
            manual = Path(__file__).with_name("SIGNAL.md")
            try:
                document = manual.read_text()
                flags["offlineDocs"] = bool(document.strip())
                flags["localSearch"] = bool(run("search", {"query": "SIGNAL"}, {manual.name: document},
                                                {"tools": ["search"]})["matches"])
            except (OSError, UnicodeError):
                flags["offlineDocs"] = flags["localSearch"] = False
            try:
                allowance(policy, sample())
                flags["resources"] = True
            except Stop:
                flags["resources"] = False
            deps = {x["file"]: x["file"] in files for x in (task or {}).get("objectiveTools", [])}
            return {"ready": all(flags.values()) and all(deps.values()), "checks": flags, "roles": roles,
                    "projectDependencies": deps, "scope": "declared-files-and-local-runtime",
                    "models": [{k: m[k] for k in ("id", "version", "family", "sha256")} for m in reg["models"] if m["provider"] == "gguf"]}
        if op=="signalInventory":
            catalog_mode = a.get("catalogMode", mode)
            with s.lock:
                data=self.catalog(catalog_mode)
                return {"modes":list(MODES),"runMode":mode,"catalogMode":catalog_mode,"tools":inventory(),"models":[{k:v for k,v in m.items() if k!="path"} for m in data["models"]]}
        if op in ("signalPreview","signalPolicySave","signalPolicyExport","signalPolicyImport","signalPolicyRollback","signalPolicyVersions"):
            wanted=a.get("mode",mode);check(wanted in MODES,"模式无效");project=project_id(a.get("project","default"))
            scope=a.get("scope","mode");key=scope_key(scope,wanted,project)
            with s.tx():
                old=s.head(key) or {}
                if op=="signalPolicyVersions":return [{"revision":r[0]} for r in s.db.execute("SELECT id FROM versions WHERE kind=? ORDER BY rowid DESC",(key,))]
                if op=="signalPolicyExport":return {"schema":1,"scope":scope,"mode":wanted,"project":project,"patch":old,"revision":digest(old)}
                if op=="signalPolicyRollback":
                    val=s.db.execute("SELECT body FROM versions WHERE kind=? AND id=?",(key,a["revision"])).fetchone()
                    check(val,"策略版本不存在");patch=json.loads(val[0])
                elif op=="signalPolicyImport":
                    envelope=a["document"];check(envelope.get("schema")==1 and envelope.get("scope")==scope and envelope.get("mode")==wanted,"导入版本、范围或模式不匹配")
                    patch=envelope["patch"];check(digest(patch)==envelope["revision"],"导入摘要不匹配")
                else:patch=a.get("patch",old)
                out=self.work_policy(wanted,project,a.get("taskPolicy"),(scope,patch))
                if op!="signalPreview":
                    check(a.get("previous")==digest(old),"策略已变化，请重新载入")
                    if scope=="global":
                        for other in MODES:self.work_policy(other,project,None,(scope,patch))
                    if not s.head(key):s.version(key,{})
                    s.version(key,patch);s.event("","策略版本",{"scope":scope,"revision":digest(patch)})
                return dict(out,layer=patch,layerRevision=digest(patch))
        if op=="signalResourcesPreview":return effective(s,mode,a.get("project","default"))["policy"]["resources"]
        if op=="signalCreate":return self.create(a)
        with s.lock:
            t=s.task(a["id"]);check(t.get("signalPolicy"),"请在 SIGNAL 任务中操作")
            if op=="signalPage":return context.page(t["capsule"],a.get("query",""),a.get("offset",0),a.get("bytes",t["signalPolicy"]["policy"]["pageBytes"]))
            if op=="signalQuarantine":
                val=safe_text(a.get("text"),8000,"候选记忆")
                with s.tx():
                    t.setdefault("memoryQuarantine",[]).append({"text":val,"state":"quarantined","snapshot":t["snapshot"]});s.save(t)
                return {"state":"quarantined","shared":False}
            if op=="signalTool":
                check(t["state"] not in ("ready","running"),"工具仅用于当前稳定快照")
                files=s.files(t);policy=t["signalPolicy"]["policy"];branch=(t.get("branch") or {}).get("path")
            else:raise Stop("未知 SIGNAL 操作")
        return run(a["tool"],a.get("params",{}),files,policy,branch)

