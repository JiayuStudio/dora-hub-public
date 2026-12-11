import hashlib
import json
import os
import resource
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from policy import check, Stop, dump
from signal_context import inside

MANIFEST={
 "files":("workspace","snapshotOnly","none"),"search":("workspace","none","none"),"docs":("workspace","none","none"),
 "git":("workspace","none","none"),"shell":("workspace","temporary","none"),"compile":("workspace","temporary","none"),
 "test":("workspace","temporary","none"),"browser":("guestDOM","memory","loopback"),"computer":("ownedWindow","memory","none"),
 "mcp":("approvedLocalProcess","temporary","none"),"skills":("workspace","none","none"),"hooks":("approvedLocalProcess","temporary","none")}
def inventory():
    return {k:dict(permission=p,persistence=s,transfer=t,internet=False) for k,(p,s,t) in MANIFEST.items()}

def profile(root):
    # 从默认拒绝开始。子进程继承同一策略，不能读取用户凭据、宿主工作树或连网。
    path=dump(str(root.resolve()))
    roots=['/System','/usr','/bin','/sbin','/Library/Developer/CommandLineTools','/Library/Apple','/private/var/db/dyld']
    read=" ".join("(subpath "+dump(x)+")" for x in roots)
    return ('(version 1)(deny default)(import "dyld-support.sb")(allow process-fork process-exec process-info* sysctl-read signal)'
            '(allow file-read-metadata)(allow file-read* '+read+' (subpath '+path+') (subpath "/dev"))'
            '(allow file-write* (subpath '+path+') (literal "/dev/null"))(deny network*)')

def sandbox_run(root,argv,timeout=25,stdin=None):
    root=root.resolve()
    def caps():
        resource.setrlimit(resource.RLIMIT_FSIZE,(8<<20,8<<20))
        resource.setrlimit(resource.RLIMIT_CPU,(max(1,timeout),max(2,timeout+1)))
    with tempfile.TemporaryFile() as out,tempfile.TemporaryFile() as err:
        proc=subprocess.Popen(["/usr/bin/sandbox-exec","-p",profile(root),*argv],cwd=root,env={"PATH":"/usr/bin:/bin","HOME":str(root),
            "TMPDIR":str(root),"LC_ALL":"C","PYTHONDONTWRITEBYTECODE":"1","GIT_CONFIG_NOSYSTEM":"1","GIT_CONFIG_GLOBAL":"/dev/null",
            "GIT_TERMINAL_PROMPT":"0","GIT_ALLOW_PROTOCOL":""},start_new_session=True,preexec_fn=caps,
            stdin=subprocess.PIPE,stdout=out,stderr=err)
        try:proc.communicate((stdin or "").encode(),timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid,signal.SIGKILL);proc.wait();raise Stop("工具执行超时，已终止")
        finally:
            try:os.killpg(proc.pid,signal.SIGKILL)
            except ProcessLookupError:pass
        out.seek(0);err.seek(0)
        return {"exit":proc.returncode,"stdout":out.read(48000).decode(errors="replace"),"stderr":err.read(12000).decode(errors="replace")}

# 同一探针分别在工具和模型的实际限制内运行，只尝试本机回环地址。
IP_GUARD_CHECK = """import errno, socket, sys
for family, address in ((socket.AF_INET, '127.0.0.1'), (socket.AF_INET6, '::1')):
    try:
        with socket.socket(family) as probe:
            code = probe.connect_ex((address, 1))
    except OSError as error:
        code = error.errno
    if code not in (errno.EACCES, errno.EPERM):
        sys.exit(2)
if len(sys.argv) > 1:
    with socket.socket(socket.AF_UNIX) as local:
        local.bind(sys.argv[1])
"""

def offline_checks(backend, model_profile):
    python = "/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
    git = "/Library/Developer/CommandLineTools/usr/bin/git"
    checks = dict(toolGuard=False, modelGuard=False, python=False, git=False, backend=False)
    with tempfile.TemporaryDirectory(prefix="signal-ready-", dir="/tmp") as temp:
        root = Path(temp).resolve()
        sock = root / "model.sock"
        argv = [python, "-I", "-B", "-c", IP_GUARD_CHECK]
        fence = ["/usr/bin/sandbox-exec", "-p", model_profile(sock)]
        env = {"HOME": str(root), "TMPDIR": str(root), "PATH": "/usr/bin:/bin", "HF_HUB_OFFLINE": "1"}
        try:
            checks["python"] = sandbox_run(root, [python, "-I", "-B", "-V"], 6)["exit"] == 0
            checks["git"] = sandbox_run(root, [git, "--version"], 6)["exit"] == 0
            checks["toolGuard"] = sandbox_run(root, argv, 6)["exit"] == 0
            checks["modelGuard"] = subprocess.run(fence + argv + [str(sock)], cwd=root, env=env,
                                                  capture_output=True, timeout=6).returncode == 0
            if backend and checks["modelGuard"]:
                checks["backend"] = subprocess.run(fence + [str(backend), "--version"], cwd=root, env=env,
                                                   capture_output=True, timeout=10).returncode == 0
        except (OSError, Stop, subprocess.SubprocessError):
            pass
    checks["networkGuard"] = checks["toolGuard"] and checks["modelGuard"]
    return checks

def native(args):
    helper=Path(__file__).resolve().parents[2]/"MacOS/SignalWorkbench"
    if not helper.is_file():helper=Path(__file__).resolve().parents[1]/"build/SignalWorkbench"
    check(helper.is_file(),"本机未安装受控工作台")
    result=subprocess.run([str(helper)],input=dump(args),timeout=40,text=True,capture_output=True)
    check(result.returncode==0,"本机工作台未完成")
    data=json.loads(result.stdout);check(data.get("ok"),data.get("error","工作台未完成"));return data

def run(tool,params,files,policy,branch=None):
    check(tool in MANIFEST and tool in policy["tools"],"工具未获此任务授权")
    check(isinstance(params,dict),"工具参数无效")
    if tool=="computer":
        operations=params.get("actions",[]);check(isinstance(operations,list) and len(operations)<=40,"工作台动作过多")
        return native({"tool":tool,"actions":operations})
    if tool=="browser":
        name=params.get("file");check(name in files and len(files[name].encode())<120000,"网页须来自当前快照")
        return native({"tool":tool,"html":files[name],"selector":params.get("selector","body"),"click":params.get("click","")})
    if tool in ("files","skills","docs","search"):
        if tool=="files" and "file" not in params:return {"files":sorted(files)}
        if tool in ("search","docs") and "query" in params:
            q=params["query"];check(isinstance(q,str) and 0<len(q)<=250,"检索词无效")
            return {"matches":[{"file":name,"line":i,"text":line[:300]} for name,v in files.items() for i,line in enumerate(v.splitlines(),1) if q.casefold() in line.casefold()][:100]}
        name=params.get("file");check(name in files,"文件未包含在任务快照内");return {"file":name,"text":files[name][:40000]}
    with tempfile.TemporaryDirectory(prefix="signal-tool-",dir="/tmp") as temp:
        root=Path(temp).resolve()
        if branch:shutil.copytree(branch,root,dirs_exist_ok=True,symlinks=True)
        for name,body in files.items():
            f=inside(root,name);f.parent.mkdir(parents=True,exist_ok=True);f.write_bytes(body.encode())
        if tool=="git":
            op=params.get("action","status");check(op in ("status","diff","ls-files"),"Git 操作须为只读")
            if not (root/".git").exists():
                init=sandbox_run(root,["/Library/Developer/CommandLineTools/usr/bin/git","init","-q"]);check(init["exit"]==0,"临时 Git 工作区初始化失败")
            cmd=["/Library/Developer/CommandLineTools/usr/bin/git","--no-pager","-c","core.hooksPath=/dev/null",op]
        else:
            name=params.get("file");check(name in files,"执行入口必须来自当前任务快照")
            f=inside(root,name);rel="./"+str(f.relative_to(root))
            if tool=="compile":
                if f.suffix==".py":cmd=["/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python","-I","-B","-m","py_compile",rel]
                elif f.suffix in (".c",".cc",".cpp"):cmd=["/Library/Developer/CommandLineTools/usr/bin/clang","-fsyntax-only",rel]
                else:raise Stop("尚未登记该语言的编译器")
            elif tool=="shell":cmd=["/bin/sh",rel]
            elif tool in ("test","hooks"):cmd=["/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python","-I","-B",rel]
            elif tool=="mcp":
                check(f.suffix==".py","本地 MCP 入口须为经过选择的 Python 文件")
                name=params.get("name");check(isinstance(name,str) and name.isidentifier(),"MCP 工具名无效")
                # 标准 stdio 的三个请求只进入本机受限子进程。
                msgs=[{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"SIGNAL","version":"3.5"},"capabilities":{}}},
                      {"jsonrpc":"2.0","method":"notifications/initialized"},
                      {"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}},
                      {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":name,"arguments":params.get("arguments",{})}}]
                reply=sandbox_run(root,["/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python","-I","-B",rel],stdin="\n".join(map(dump,msgs))+"\n")
                check(reply["exit"]==0,"本地 MCP 退出异常");frames={f["id"]:f.get("result") for f in map(json.loads,reply["stdout"].splitlines()) if "id" in f}
                check(any(x.get("name")==name for x in (frames.get(2) or {}).get("tools",[])) and frames.get(3),"本地 MCP 未确认该工具")
                return frames[3]
            else:raise Stop("工具入口无效")
        return sandbox_run(root,cmd)

