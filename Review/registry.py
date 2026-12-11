import concurrent.futures
import hashlib
import json
import multiprocessing
import os
import re
import stat
import time
import urllib.error
import urllib.request
from html.parser import HTMLParser
from pathlib import Path
from public_paths import LIBRARY
from policy import NotSent, Stop, check, digest, dump, EFFORT, normalized_usage
import codex_peer

STEP="https://api.stepfun.com/step_plan/v1"
DEEP="https://api.deepseek.com"
STEP_DOC="https://platform.stepfun.com/docs/zh/guides/models/"
DEEP_DOC="https://api-docs.deepseek.com/quick_start/pricing/"
THINK_DOC="https://api-docs.deepseek.com/guides/thinking_mode/"
CODEX_DOC="https://developers.openai.com/codex/app-server/"



class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self,*args):return None


def request(url, timeout, key=None, body=None, raw=False):
    headers={"User-Agent":"Codex-Team-SIGNAL/3.5","Accept":"*/*" if raw else "application/json"}
    if key:headers["Authorization"]="Bearer "+key
    if body is not None:headers["Content-Type"]="application/json"
    req=urllib.request.Request(url,data=dump(body).encode() if body is not None else None,headers=headers)
    # 每次创建 opener，VPN 动态切换只作用于下一请求。禁转发认证至重定向地址。
    client=urllib.request.build_opener(urllib.request.ProxyHandler(urllib.request.getproxies()),NoRedirect())
    try:
        with client.open(req,timeout=timeout) as res:
            data=res.read(2_000_001)
            check(len(data)<=2_000_000,"服务回执过大")
            return data.decode() if raw else json.loads(data)
    except urllib.error.HTTPError as error:raise Stop("官方接口 HTTP "+str(error.code)+"；未重试") from None
    except (OSError,ValueError,UnicodeError):raise Stop("官方接口连接失败、超时或回执无效；未重发") from None


def network_preflight(provider):
    # 探测无认证的官方 HTTPS 入口。仅在尚未提交推理时允许离线接续。
    urls={"codex":"https://chatgpt.com/robots.txt","step-plan":STEP+"/models","deepseek":DEEP+"/models"}
    key = "codex" if provider == "codex-subscription" else provider
    u=urllib.request.Request(urls[key],method="HEAD")
    opener=urllib.request.build_opener(urllib.request.ProxyHandler(urllib.request.getproxies()),NoRedirect())
    try:
        with opener.open(u,timeout=4):return
    except urllib.error.HTTPError:return
    except OSError:raise NotSent("网络预检连接失败，未派发推理") from None

def credential(provider):
    if provider=="deepseek":
        keyfile=LIBRARY/"profiles/deepseek/api-key"
        channels=json.loads((LIBRARY/"api-channels.json").read_text()) if (LIBRARY/"api-channels.json").exists() else {}
        if "deepseek" in channels:
            item=channels["deepseek"]
            check(any(e.get("id")==item.get("active") and e.get("base")==DEEP for e in item.get("endpoints",[])),"DeepSeek 当前渠道不是官方地址")
    else:
        check(provider=="step-plan","未知渠道")
        channels=json.loads((LIBRARY/"api-channels.json").read_text())
        ids=[k for k,c in channels.items() if re.fullmatch(r"custom-[a-fA-F0-9-]{36}",k)
             and any(e.get("id")==c.get("active") and e.get("base")==STEP for e in c.get("endpoints",[]))]
        check(len(ids)==1,"请在 Team 选定唯一的官方 Step Plan 渠道")
        keyfile=LIBRARY/"profiles"/ids[0]/("endpoint-"+hashlib.sha256(STEP.encode()).hexdigest()+".key")
    try:
        f=keyfile.lstat()
        check(stat.S_ISREG(f.st_mode) and f.st_uid==os.getuid() and f.st_mode&0o077==0,"现有渠道凭据的权限不符")
        key=keyfile.read_text().strip();check(key and not any(c.isspace() for c in key),"渠道凭据无效");return key
    except OSError:raise Stop("Team 中尚未配置该官方渠道凭据") from None


class Tables(HTMLParser):
    def __init__(self):super().__init__();self.rows=[];self.row=None;self.cell=None
    def handle_starttag(self,tag,attrs):
        if tag=="tr":self.row=[]
        elif tag in ("td","th") and self.row is not None:self.cell=[]
    def handle_data(self,text):
        if self.cell is not None:self.cell.append(text)
    def handle_endtag(self,tag):
        if tag in ("td","th") and self.cell is not None:
            self.row.append("".join(self.cell).strip());self.cell=None
        elif tag=="tr" and self.row is not None:self.rows.append(self.row);self.row=None


def row(provider,id_,family,levels,billing,tools,source,version=None):
    return {"provider":provider,"id":id_,"vendor":{"step-plan":"StepFun","deepseek":"DeepSeek","codex":"OpenAI","local":"Local"}[provider],
            "family":family,"efforts":levels,"billing":billing,"tools":tools,"source":source,"version":version,
            "pin":"provider-id","status":"account_catalog" if provider!="local" else "local"}


def discover_one(provider):
    if provider=="codex":
        return [row(provider,m["model"],"sol" if "sol" in m["model"].lower().split("-") else
                    "astra" if "astra" in m["model"].lower().split("-") else "other",
                    [x["reasoningEffort"] for x in m["supportedReasoningEfforts"] if x["reasoningEffort"] in EFFORT],
                    "subscription","environment disabled",CODEX_DOC) for m in codex_peer.list_models()
                if m.get("model") and not re.search(r"preview|experimental|latest|beta",m["model"],re.I) and not m.get("hidden")]
    key=credential(provider);base=STEP if provider=="step-plan" else DEEP
    ids=[m["id"] for m in request(base+"/models",9,key).get("data",[]) if isinstance(m.get("id"),str)]
    rows=[]
    if provider=="step-plan":
        for id_ in ids:
            if not re.fullmatch(r"step-5(?:[.-]\d+)*",id_):continue
            src=STEP_DOC+id_+".md";doc=request(src,8,raw=True)
            if not re.search(r"模型 ID[^\n]*"+re.escape("\x60"+id_+"\x60"),doc):continue
            line=next((s for s in doc.splitlines() if "推理强度" in s and "reasoning_effort" in s),"")
            levels=[v for v in EFFORT if "\x60"+v+"\x60" in line]
            if levels:rows.append(row(provider,id_,"step5",levels,"subscription","documented" if re.search(r"工具调用\s*\|\s*支持",doc) else "unknown",src))
    else:
        parser=Tables();parser.feed(request(DEEP_DOC,8,raw=True))
        headings=next((r[1:] for r in parser.rows if r and r[0]=="MODEL"),[])
        versions=next((r[1:] for r in parser.rows if r and r[0]=="MODEL VERSION"),[])
        think=request(THINK_DOC,8,raw=True)
        levels=["none","low","high","max"] if "low/high/max" in think and "disabled" in think else []
        prices={};group=None
        for cells in parser.rows:
            label=" ".join(cells[:-len(headings)]) if headings else ""
            if "1M INPUT TOKENS(CACHE MISS)" in label:group="input"
            elif "1M OUTPUT TOKENS" in label:group="output"
            elif "1M INPUT TOKENS(CACHE HIT)" in label:group="cache"
            if group and "PEAK" in label and headings and all(re.fullmatch(r"\$\d+(?:\.\d+)?",x) for x in cells[-len(headings):]):
                for col,x in zip(headings,cells[-len(headings):]):
                    entry=prices.setdefault(col,{})
                    entry[group]=max(entry.get(group,0),float(x[1:]))
        for col,version in zip(headings,versions):
            id_=re.sub(r"\s*\(\d+\).*","",col).strip()
            if id_ in ids and levels:
                m=row(provider,id_,"deepseek",levels,"metered","documented" if "Tool Calls" in str(parser.rows) else "unknown",DEEP_DOC,version)
                if set(prices.get(col,{}))=={"input","output","cache"}:m["usdPerMillion"]=prices[col]
                rows.append(m)
    check(rows,"官方目录与能力文档没有共同确认的稳定模型")
    return rows


def discover():
    rows=[row("local","policy-v1","policy",[],"local","local","embedded","1")];errors={}
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        jobs={pool.submit(discover_one,p):p for p in ("step-plan","deepseek","codex")}
        for future in concurrent.futures.as_completed(jobs):
            try:rows.extend(future.result())
            except Exception as ex:errors[jobs[future]]=str(ex) if isinstance(ex,Stop) else "目录不可用"
    result={"models":sorted(rows,key=lambda r:(r["provider"],r["id"])),"errors":errors}
    return dict(result,revision=digest(result),checked=int(time.time()))


def simulation_registry():
    rows=[row(p,"sim-"+f,f,[] if p=="local" else list(EFFORT),"simulation","simulated","simulation","fixture-1")
          for p,f in (("local","policy"),("step-plan","step5"),("deepseek","deepseek"),("codex","sol"),("codex","astra"))]
    return {"models":[dict(m,status="simulation",pin="fixture") for m in rows],"revision":"simulation-v1","errors":{},"checked":0}


def resolve(sel,registry):
    rows=[m for m in registry["models"] if m["provider"]==sel["provider"] and
          (m["id"]==sel["model"] if sel["model"] else m["family"]==sel["family"])]
    def order(m):
        label=m.get("version") or m["id"]
        if m["provider"]=="deepseek":
            release=re.search(r"-v(\d+)(?:\.(\d+))?(?:\.(\d+))?",label,re.I)
            if release:return tuple(int(n or 0) for n in release.groups())+tuple(int(n) for n in re.findall(r"\d+",label[release.end():]))
        return tuple(int(x) for x in re.findall(r"\d+",label))
    return max(rows,key=order) if rows else None


def _invoke(model,reason,messages,timeout,out_limit):
    provider=model["provider"];id_=model["id"]
    if provider=="codex":return codex_peer.complete(id_,reason,messages,timeout,out_limit)
    body={"model":id_,"messages":messages,"max_tokens":out_limit,"stream":False}
    if reason:body["reasoning_effort"]=reason
    if provider=="deepseek":
        current=next((r for r in discover_one(provider) if r["id"]==id_),None)
        if current is None or current["version"]!=model["version"]:
            raise NotSent("官方模型版本与冻结目录不同，请为新版本重新建单")
        body["thinking"]={"type":"disabled" if reason=="none" else "enabled"}
        if reason=="none":body.pop("reasoning_effort",None)
    data=request((STEP if provider=="step-plan" else DEEP)+"/chat/completions",timeout,credential(provider),body)
    u=normalized_usage(data.get("usage"));actual=data.get("model");choices=data.get("choices") or []
    # 不记录隐藏推理。返回已收到的计量，即使正文或实际模型随后被拒绝。
    content=choices[0].get("message",{}).get("content","") if choices and choices[0].get("finish_reason")=="stop" else ""
    return content,u,data.get("reasoning_effort"),actual


def _worker(sender,arguments):
    try:sender.send(("ok",_invoke(*arguments)))
    except Exception as e:
        sender.send(("not_sent" if isinstance(e,NotSent) else "error",str(e) if isinstance(e,Stop) else "供应商请求失败"))
    finally:sender.close()

def invoke(model,reason,messages,timeout,out_limit):
    if model["provider"]=="codex":return _invoke(model,reason,messages,timeout,out_limit)
    # 读超时不能限制慢速分块响应，独立网络工作进程提供整次调用的截止时间。
    ctx=multiprocessing.get_context("spawn")
    reader,sender=ctx.Pipe(duplex=False)
    worker=ctx.Process(target=_worker,args=(sender,(model,reason,messages,timeout,out_limit)))
    worker.start();sender.close()
    try:
        if not reader.poll(timeout):raise Stop("供应商请求超过总时限，未自动重发")
        kind,value=reader.recv()
        if kind=="not_sent":raise NotSent(value)
        if kind!="ok":raise Stop(value)
        return value
    except EOFError:raise Stop("工作进程中断，请求结果未知")
    finally:
        reader.close()
        if worker.is_alive():worker.terminate()
        worker.join(1)
        if worker.is_alive():worker.kill();worker.join()
