import ast
import hashlib
import json
import re
from pathlib import PurePosixPath

ROLES = ("L0", "L1", "L2", "L2B", "L3", "L4", "L5")
PROVIDERS = ("local", "step-plan", "deepseek", "codex")
EFFORT = ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")
PERMISSIONS = {"contract", "evidence", "snapshot", "propose"}
ROLE_GRANTS = {"L0": {"contract"}, "L1": {"contract"}, "L2": PERMISSIONS,
               "L2B": PERMISSIONS, "L3": PERMISSIONS-{"propose"},
               "L4": PERMISSIONS-{"propose"}, "L5": PERMISSIONS-{"propose"}}
DEFAULTS = [("local","policy"), ("codex","sol"), ("step-plan","step5"),
            ("deepseek","deepseek"), ("codex","sol"), ("deepseek","deepseek"), ("codex","astra")]
SENSITIVE = re.compile(r"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----|(?:sk-(?:proj-)?[A-Za-z0-9_-]{18,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[A-Z0-9]{16}|Bearer\s+[A-Za-z0-9._/-]{16,})|(?:api[_-]?key|access[_-]?token|password|client_secret)[\"']?\s*[:=]\s*[\"']?[^\s\"',}]{8,}", re.I)


class Stop(ValueError):
    """可在窗口中显示的错误；供应商原始消息不得传入。"""


class NotSent(Stop):
    """已确认尚未提交推理请求。"""

def check(condition, message):
    if not condition:
        raise Stop(message)


def dump(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",",":"), allow_nan=False)


def digest(value):
    return hashlib.sha256(dump(value).encode()).hexdigest()


def integer(v, lo, hi, name):
    check(type(v) is int and lo <= v <= hi, name + " 超出允许范围")
    return v


def safe_text(v, maximum, label, empty=False):
    check(isinstance(v, str) and (empty or v.strip()) and len(v.encode()) <= maximum, label+" 缺失或过长")
    check(not SENSITIVE.search(v), label+" 含有疑似凭据，请移除后再提交")
    return v


def defaults():
    roles = {}
    for role,(provider,family) in zip(ROLES,DEFAULTS):
        roles[role] = {"provider":provider,"family":family,"model":"","fallbacks":[],
                       "reasoning":"adaptive","fixed":"medium","ceiling":"high",
                       "budgetMode":"reserve","budget":48000,"maxOutput":4096,"concurrency":1,"timeout":120,
                       "permissions":sorted(ROLE_GRANTS[role])}
    roles["L4"]["fallbacks"]=[{"provider":"step-plan","family":"step5","model":""}]
    return {"mode":"Smart","floors":{"Eco":0,"Smart":1,"Strict":2},"maxRework":2,"roles":roles}


def selector(row):
    check(isinstance(row,dict) and row.get("provider") in PROVIDERS, "请选择受支持的渠道")
    model = row.get("model","")
    check(isinstance(model,str) and (not model or re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.:/-]{0,159}",model)),"模型 ID 无效")
    family = row.get("family","")
    check(family in ("","policy","sol","astra","step5","deepseek") and (family or model),"需要实际模型 ID 或发现规则")
    return {"provider":row["provider"],"model":model,"family":family}


def config(raw):
    check(isinstance(raw,dict) and raw.get("mode") in ("Eco","Smart","Strict"),"策略不可用")
    floors=raw.get("floors",{})
    check(isinstance(floors,dict) and set(floors)=={"Eco","Smart","Strict"}, "需要三种策略的审核下限")
    for k,v in floors.items(): integer(v,0,4,k)
    check(set(raw.get("roles",{}))==set(ROLES),"需要七个岗位")
    rows={}
    for key in ROLES:
        p=raw["roles"][key]; row=selector(p)
        check(key=="L0" or row["provider"]!="local","本地规则仅可负责调度")
        check(p.get("reasoning") in ("fixed","adaptive") and p.get("fixed") in EFFORT and p.get("ceiling") in EFFORT,"推理档位无效")
        check(p["reasoning"]!="fixed" or EFFORT.index(p["fixed"])<=EFFORT.index(p["ceiling"]),"固定推理档位超过上限")
        check(isinstance(p.get("fallbacks"),list) and len(p["fallbacks"])<=8,"备用序列无效")
        fall=[selector(v) for v in p["fallbacks"]]
        check(key=="L0" or all(v["provider"]!="local" for v in fall),"本地规则仅可负责调度")
        perms=p.get("permissions");check(isinstance(perms,list) and set(perms)<=ROLE_GRANTS[key] and "contract" in perms,"岗位权限超出范围")
        budget_mode=p.get("budgetMode","reserve");check(budget_mode in ("reserve","hard"),"预算模式无效")
        rows[key]=dict(row,budgetMode=budget_mode,fallbacks=fall,reasoning=p["reasoning"],fixed=p["fixed"],ceiling=p["ceiling"],permissions=sorted(set(perms)),
                       budget=integer(p.get("budget"),128,10000000,"岗位预算"),maxOutput=integer(p.get("maxOutput"),32,65536,"单次输出"),
                       concurrency=integer(p.get("concurrency"),1,8,"并发"),timeout=integer(p.get("timeout"),3,900,"超时"))
    return {"mode":raw["mode"],"floors":dict(floors),"maxRework":integer(raw.get("maxRework"),0,5,"返工上限"),"roles":rows}


def target_name(value):
    safe_text(value,160,"文件名")
    path=PurePosixPath(value)
    check(value==str(path) and len(path.parts) and not path.is_absolute() and all(re.fullmatch(r"[\w -][\w. -]{0,79}",p) and p not in (".","..") for p in path.parts),"只允许工作区内的相对文件名")
    return value


def contract(raw):
    check(isinstance(raw,dict),"任务需为对象")
    title=safe_text(raw.get("title"),200,"任务标题")
    goal=safe_text(raw.get("goal"),24000,"任务需求")
    files=raw.get("files");check(isinstance(files,dict) and 1<=len(files)<=24,"指定 1 至 24 个文本文件")
    files={target_name(k):safe_text(v,96000,"文件内容",True) for k,v in files.items()}
    check(not any(str(parent) in files for name in files for parent in PurePosixPath(name).parents),"文件与目录同名")
    check(len(dump(files).encode())<=192000,"文件总量超过 192 KB")
    checks=raw.get("checks");check(isinstance(checks,list) and 1<=len(checks)<=64,"至少需要一项客观验收条件")
    valid=[]
    for c in checks:
        check(isinstance(c,dict) and c.get("file") in files and c.get("type") in ("exact","contains","absent","json","jsonValue","pythonSyntax","sha256","text"),"验收项类型或文件无效")
        op=c["type"]; out={"type":op,"file":c["file"]}
        if op in ("exact","contains","absent","sha256"): out["value"]=safe_text(c.get("value"),24000,"验收值",op=="exact")
        if op=="sha256":check(re.fullmatch(r"[0-9a-f]{64}",out["value"]),"摘要无效")
        if op=="jsonValue":
            check(isinstance(c.get("path"),list) and all(isinstance(k,(str,int)) for k in c["path"]) and "value" in c,"JSON 键路径无效")
            safe_text(dump([c["path"],c["value"]]),12000,"验收值");out.update(path=c["path"],value=c["value"])
        valid.append(out)
    risk=integer(raw.get("risk",1),0,4,"风险")
    level=integer(raw.get("level",0),0,4,"审核等级")
    thread=raw.get("thread","")
    check(isinstance(thread,str) and (not thread or re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}",thread)),"Codex 会话标识无效")
    if re.search(r"生产(?:环境|数据).{0,8}(?:删|发布|迁移|覆盖)|(?:删除|覆盖|迁移).{0,8}(?:生产库|生产数据库)|(?:delete|drop|migrate|overwrite)\s+(?:the\s+)?production\b", goal, re.I):
        risk=4
    immutable=raw.get("requireImmutable",False);check(type(immutable) is bool,"快照要求无效")
    return dict(title=title,goal=goal,files=files,checks=valid,risk=risk,level=level,thread=thread,requireImmutable=immutable)


def evidence(c, files):
    rows=[]
    for i,rule in enumerate(c["checks"],1):
        value=files[rule["file"]];op=rule["type"]; passed=False
        try:
            if op=="exact":passed=value==rule["value"]
            elif op=="contains":passed=rule["value"] in value
            elif op=="absent":passed=rule["value"] not in value
            elif op=="sha256":passed=hashlib.sha256(value.encode()).hexdigest()==rule["value"]
            elif op=="pythonSyntax":ast.parse(value);passed=True
            elif op=="text":passed="\x00" not in value
            else:
                obj=json.loads(value)
                if op=="jsonValue":
                    for k in rule["path"]:obj=obj[k]
                    passed=dump(obj)==dump(rule["value"])
                else:passed=True
        except (ValueError,TypeError,KeyError,IndexError,SyntaxError,RecursionError):pass
        rows.append({"id":"E"+str(i),"file":rule["file"],"test":op,"passed":passed})
    return rows


def verdict(value, snapshot, tests):
    check(isinstance(value,dict) and value.get("snapshot")==snapshot,"审核未关联本次快照")
    decision=value.get("verdict");check(decision in ("pass","revise","block"),"审核结论无效")
    ids={x["id"] for x in tests}
    def references(refs):
        check(isinstance(refs,list) and refs and all(isinstance(x,str) and x in ids for x in refs),"审核须引用本版证据编号")
        return sorted(set(refs))
    refs=references(value.get("evidence"));issues=value.get("issues")
    check(isinstance(issues,list) and len(issues)<=32,"结构化问题清单无效")
    normalized=[]
    for issue in issues:
        check(isinstance(issue,dict) and issue.get("severity") in ("info","minor","major","critical"),"问题严重等级无效")
        normalized.append({"severity":issue["severity"],"finding":safe_text(issue.get("finding"),3000,"问题说明"),"evidence":references(issue.get("evidence"))})
    check(decision=="pass" or normalized,"退回或阻断时需列出具体问题")
    check(decision!="pass" or (all(t["passed"] for t in tests) and not any(i["severity"] in ("major","critical") for i in normalized)),"客观测试或严重问题尚未解决")
    return {"snapshot":snapshot,"verdict":decision,"evidence":refs,"issues":normalized}


def effort(row, model, level, override=None):
    supported=model["efforts"]
    if not supported:return None
    top=EFFORT.index(row["ceiling"])
    if override or row["reasoning"]=="fixed":
        choice=override or row["fixed"]
        check(choice in supported and EFFORT.index(choice)<=top,"固定档位不受该模型支持或已超过上限")
        return choice
    wish=EFFORT.index(("low","medium","high","xhigh","max")[level])
    options=[e for e in supported if e in EFFORT and EFFORT.index(e)<=top]
    check(options,"上限内没有可用档位")
    return min(options,key=lambda e:(abs(EFFORT.index(e)-wish),EFFORT.index(e)))


def normalized_usage(data):
    u=data or {}
    def n(*values):
        return next((x for x in values if type(x) is int and x>=0),None)
    inp=n(u.get("prompt_tokens"),u.get("input_tokens"),u.get("inputTokens"))
    out=n(u.get("completion_tokens"),u.get("output_tokens"),u.get("outputTokens"))
    cache=n((u.get("prompt_tokens_details") or {}).get("cached_tokens"),u.get("prompt_cache_hit_tokens"),u.get("cachedInputTokens"))
    reason=n((u.get("completion_tokens_details") or {}).get("reasoning_tokens"),u.get("reasoningOutputTokens"))
    total=n(u.get("total_tokens"),u.get("totalTokens"),inp+out if inp is not None and out is not None else None)
    return {"input":inp,"cached":cache,"output":out,"reasoning":reason,"total":total,"cost":None}

