import copy
import re
from policy import ROLES, EFFORT, Stop, check, defaults, digest, integer
from signal_external import EXACT_ROLES, MODEL_ID, is_external_api
from signal_official import PROVIDER as OFFICIAL, ROUTE as OFFICIAL_ROUTE

MODES = ("Online", "Hybrid", "Offline")
STAGES = ("dispatch", "plan", "execute", "test", "positive", "reverse", "arbitrate")
TOOLS = ("files", "search", "git", "shell", "compile", "test", "docs", "browser", "computer", "mcp", "skills", "hooks")
LOCAL_FAMILIES = ("bonsai", "gemma", "granite")
CLOUD = ("step-plan", "codex", OFFICIAL, "deepseek")

def active_mode(store):
    mode = (store.head("signal/active") or {}).get("mode", "Online")
    return mode if mode in MODES else "Offline"

def base(mode):
    check(mode in MODES, "运行模式无效")
    slots = copy.deepcopy(defaults()["roles"])
    local = mode == "Offline"
    for name, fam in zip(ROLES, ("policy", "bonsai", "bonsai", "granite", "gemma", "granite", "human")):
        s = slots[name]
        if local:
            s.update(provider="local" if fam in ("policy","human") else "gguf",family=fam,
                     model="",fallbacks=[],fixed="none",reasoning="adaptive",ceiling="none")
        elif name == "L0":
            s.update(provider="step-plan",family="step5")
        if mode=="Hybrid" and name in ("L0","L5"):
            s["fallbacks"]=s["fallbacks"]+[{"provider":"local","family":fam,"model":""}]
        if mode=="Hybrid" and name not in ("L0","L5"):
            s["fallbacks"] = s["fallbacks"]+[{"provider":"gguf","family":fam,"model":""}]
    return {"schema":1,"roles":slots,"workflow":{"steps":list(STAGES),"reviews":2,"rework":2,"arbitration":"conflict",
            "planningFrom":3},"contextTokens":4096,"pageBytes":4096,"tools":list(TOOLS),
            "resources":{"minFreePercent":15,"swapGrowthMiB":768,"maxThermal":2,"minBatteryPercent":12,
                         "protectLogic":True,"pauseOnBattery":False,"localConcurrency":1,"maxLocalContext":4096},
            "network":{"cloud":not local,"onLoss":"local" if mode=="Hybrid" else "pause","onRestore":"ask",
                       "externalTools":False},
            "cost":{"allowMetered":False,"maxUSD":0.0,"maxTokens":160000}}

def merge(target,patch,source,origins,path=""):
    check(isinstance(patch,dict),"策略层必须是 JSON 对象")
    for k,v in patch.items():
        if path == "cost" and k == "allowCustom":
            continue
        check(k in target,"未知策略字段 "+str(k))
        field=path+"."+k if path else k
        if isinstance(target[k],dict):
            merge(target[k],v,source,origins,field)
        else:
            target[k]=copy.deepcopy(v);origins[field]=source

def validate(p,mode):
    check(p["schema"]==1,"策略版本不受支持")
    local=mode == "Offline"
    net=p["network"]
    check(all(type(net[k]) is bool for k in ("cloud","externalTools")),"网络字段必须为开关")
    check(net["onLoss"] in ("pause","local") and net["onRestore"]=="ask","网络恢复后需要用户确认")
    check(not net["externalTools"], "此执行器仅登记本机工具")
    check(not local or not net["cloud"],"离线模式禁止云模型")
    check(mode=="Hybrid" or net["onLoss"]=="pause","仅 Hybrid 支持自动离线候选")
    c=p["cost"];check(type(c["allowMetered"]) is bool and isinstance(c["maxUSD"],(int,float)) and not isinstance(c["maxUSD"],bool) and 0<=c["maxUSD"]<=100000,"费用预算无效")
    check(not local or not c["allowMetered"],"离线模式禁止按量通道")
    integer(c["maxTokens"],256,100000000,"任务 Token 预算")
    integer(p["contextTokens"],512,262144,"上下文预算");integer(p["pageBytes"],256,65536,"上下文分页")
    check(isinstance(p["tools"],list) and len(set(p["tools"]))==len(p["tools"]) and set(p["tools"])<=set(TOOLS),"未知工具权限")
    r=p["resources"]
    for k,lo,hi in [("minFreePercent",1,95),("swapGrowthMiB",1,65536),("maxThermal",0,3),("minBatteryPercent",0,100),("maxLocalContext",512,131072),("localConcurrency",1,1)]:integer(r[k],lo,hi,k)
    check(type(r["protectLogic"]) is bool and type(r["pauseOnBattery"]) is bool,"资源开关无效")
    flow=p["workflow"];steps=flow["steps"]
    check(isinstance(steps,list) and all(s in STAGES for s in steps) and len(steps)==len(set(steps)),"工作流含未知或重复步骤")
    check(all(s in steps for s in ("dispatch","execute","test","positive")),"必须保留调度、执行、客观测试和独立审核")
    check(steps==sorted(steps,key=STAGES.index),"工作流依赖顺序冲突")
    integer(flow["reviews"],1,2,"独立审核数");integer(flow["rework"],0,8,"最多返工");integer(flow["planningFrom"],0,4,"规划下限")
    check(flow["reviews"]==1 or "reverse" in steps,"双审需要反向审核步骤")
    check(flow["arbitration"] in ("conflict","always","human"),"仲裁策略无效")
    check("arbitrate" in steps or flow["arbitration"]=="human","没有仲裁节点时须转人工")
    for role,s in p["roles"].items():
        def valid_sel(row):
            check(isinstance(row,dict) and set(("provider","family","model"))<=set(row),"模型选择缺少字段")
            prov=row["provider"]
            if is_external_api(prov):
                check(not local and role in EXACT_ROLES, "外部 API 仅限 Online 或 Hybrid 的执行、审核和仲裁岗位")
                check(isinstance(row["model"], str) and MODEL_ID.fullmatch(row["model"])
                      and isinstance(row["family"], str) and len(row["family"]) <= 192, "外部 API 必须选择目录中的具体模型")
                return
            if prov == OFFICIAL:
                check(not local and role in EXACT_ROLES, "固定官方账号仅限 Online 或 Hybrid 的执行、审核和仲裁岗位")
                check(isinstance(row["model"], str) and OFFICIAL_ROUTE.fullmatch(row["model"]),
                      "官方订阅审核必须选择账号目录中的具体模型")
                return
            check(prov in (*CLOUD,"local","gguf"),"渠道未接入")
            check(not local or prov in ("gguf","local"),mode+" 模式拒绝云岗位 "+role)
            check(prov!="local" or (role=="L0" and row["family"]=="policy") or (role=="L5" and row["family"] in ("human","tests")),"规则或人工仅限调度和仲裁")
            check(re.fullmatch(r"[\w./:@+-]{0,220}",row["model"] or "") is not None,"模型 ID 无效")
            check(row["model"] or row["family"] in ("policy","human","tests","step5","sol","astra","deepseek",*LOCAL_FAMILIES),"模型系列无效")
        valid_sel(s)
        check(isinstance(s["fallbacks"],list) and len(s["fallbacks"])<=8,"备用序列无效")
        for item in s["fallbacks"]:valid_sel(item)
        check(s["reasoning"] in ("adaptive","fixed") and s["fixed"] in EFFORT and s["ceiling"] in EFFORT,"推理设置无效")
        check(s["reasoning"]!="fixed" or EFFORT.index(s["fixed"])<=EFFORT.index(s["ceiling"]),"固定推理超过上限")
        check(s["budgetMode"] in ("reserve","hard"),"预算约束无效")
        for k,lo,hi in [("budget",256,10000000),("maxOutput",32,32768),("timeout",5,600),("concurrency",1,8)]:integer(s[k],lo,hi,k)
        known=set(defaults()["roles"][role]["permissions"])
        check(isinstance(s["permissions"],list) and "contract" in s["permissions"] and set(s["permissions"])<=known,"岗位权限越界")
    return p

def project_id(name):
    check(isinstance(name,str) and re.fullmatch(r"[\w. -]{1,90}",name) and name not in (".",".."),"项目标识无效")
    return name

def scope_key(scope,mode,project):
    check(scope in ("global","mode","project"),"单任务策略随建单冻结")
    if scope=="global":return "signal/global"
    if scope=="mode":return "signal/mode/"+mode
    return "signal/project/"+project_id(project)

def effective(store,mode,project="default",task=None,override=None,*,initial=None):
    check(mode in MODES,"运行模式无效");project_id(project)
    p=base(mode);origins={}
    if initial:merge(p,initial,"publishedWork",origins)
    for scope in ("global","mode","project"):
        key=scope_key(scope,mode,project)
        layer=override[1] if override and override[0]==scope else store.head(key)
        if layer:merge(p,layer,scope,origins)
    if task:merge(p,task,"task",origins)
    validate(p,mode)
    return {"schema":1,"runMode":mode,"project":project,"policy":p,"revision":digest([mode,p]),"origins":origins}

