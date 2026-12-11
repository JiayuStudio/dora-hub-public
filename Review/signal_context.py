import ctypes
import errno
import functools
import hashlib
import os
import shutil
import stat
import tempfile
from pathlib import Path
from public_paths import LIBRARY
from policy import Stop, check, digest, dump, safe_text, target_name

FIELDS=("requirements","authorizations","prohibitions","decisions","rejected","acceptance")
def capsule(raw,contract):
    check(isinstance(raw,dict) and set(raw)==set(FIELDS),"胶囊需要原始需求、授权、禁止事项、决策、否决方案和验收标准")
    value={}
    for k in FIELDS:
        lines=raw[k];check(isinstance(lines,list) and len(lines)<=200,"胶囊字段须为文本列表")
        value[k]=[safe_text(s,32000,"上下文条款") for s in lines]
    check(value["requirements"] and value["acceptance"],"缺少需求或验收标准，请先补全")
    safe_text(dump(value),500000,"上下文胶囊")
    return {"schema":1,"id":digest(value),"origin":contract.get("thread") or None,"content":value}
def legacy_capsule(c):
    return capsule(dict(requirements=[c["goal"]],authorizations=[],prohibitions=[],decisions=[],rejected=[],acceptance=[dump(x) for x in c["checks"]]),c)

def page(cap,query,offset,limit):
    check(isinstance(query,str) and len(query)<=200 and isinstance(offset,int) and offset>=0,"分页查询无效")
    check(isinstance(limit,int) and 128<=limit<=65536,"分页大小无效")
    records=[]
    for k in FIELDS:
        for i,line in enumerate(cap["content"][k]):
            if not query or query.casefold() in (k+" "+line).casefold():
                records.append(k+"["+str(i)+"] "+line)
    source="\n".join(records);out=source[offset:offset+limit]
    while len(out.encode())>limit:out=out[:max(1,len(out)*3//4)]
    return {"capsule":cap["id"],"text":out,"next":offset+len(out) if offset+len(out)<len(source) else None}

def brief(cap,max_bytes):
    # 授权和禁止条件永不自动删减。原始事实保留在只读胶囊内。
    required={k:cap["content"][k] for k in ("requirements","authorizations","prohibitions","decisions","rejected","acceptance")}
    if len(dump(required).encode())<=max_bytes:return required
    critical={k:required[k] for k in ("requirements","authorizations","prohibitions","acceptance","rejected")}
    refs={"capsule":cap["id"],"pages":[]}
    for i,line in enumerate(required["decisions"]):
        refs["pages"].append({"field":"decisions","index":i,"bytes":len(line.encode())})
    critical["historyIndex"]=refs
    critical["historyPolicy"]="Historical decision text is paged. If a listed decision is needed to act, stop and request its page."
    check(len(dump(critical).encode())<=max_bytes,"必要约束超过上下文窗口，须先分页核对并缩小契约")
    return critical

@functools.lru_cache(maxsize=1)
def darwin_getxattr():
    # CLT Python 在 Darwin 上使用系统 ABI 读取扩展属性。
    native = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).getxattr
    native.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p,
                       ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
    native.restype = ctypes.c_ssize_t
    return native


def require_unclassified(path):
    # 只读取属性是否存在。读取出错时关闭导入。
    attribute = "org.codexteam.private"
    if hasattr(os, "getxattr"):
        try:
            os.getxattr(path, attribute)
        except OSError as error:
            if error.errno in (getattr(errno, "ENOATTR", 93), errno.ENODATA):
                return
            raise Stop("无法读取保密属性，未导入工程") from None
    else:
        size = darwin_getxattr()(os.fsencode(path), attribute.encode(), None, 0, 0, 0)
        if size < 0:
            if ctypes.get_errno() in (getattr(errno, "ENOATTR", 93), errno.ENODATA):
                return
            raise Stop("无法读取保密属性，未导入工程")
    raise Stop("保密资料不能进入普通工作区")


def ordinary(path):
    p=Path(path).expanduser().resolve()
    library = LIBRARY.resolve()
    workspace = library / "Workspace - Side"
    if p == library or library in p.parents:
        check(p == workspace or workspace in p.parents, "仅公开版的工作区可用作审核工程")
    protected=[library / "profiles", Path.home()/".codex",Path.home()/".ssh",Path.home()/"Library/Keychains"]
    check(not any(p==x or x in p.parents or p in x.parents for x in protected),"该路径不属于可导入的普通工程范围")
    for item in (p,*p.parents):
        require_unclassified(item)
    if p.is_file():
        with p.open("rb") as f:check(f.read(17)!=b"SIGNAL-PRIVATE-1\n","保密成果不能导入普通工程")
    return p

def inside(root,name):
    name=target_name(name);f=root/name
    check(f.resolve()==f and root in f.parents,"文件路径经过符号链接")
    return f

def branch(store,ident,source,files):
    root=ordinary(source);check(root.is_dir(),"请选择现存项目目录")
    # macOS 临时目录通常通过 /var -> /private/var。所有路径在安全检查前
    # 统一到真实路径，避免把合法的临时工程误判成符号链接路径。
    parent=store.root.resolve()/"branches"
    check(not parent.is_symlink(),"分支目录不能是链接")
    parent.mkdir(mode=0o700,exist_ok=True)
    dest=parent/ident
    check(not dest.exists() and root!=dest.parent and root not in dest.parents,"不能在项目内部递归建立快照")
    scratch=Path(tempfile.mkdtemp(dir=dest.parent,prefix=".snapshot-")).resolve()
    try:
        size=0
        def inaccessible(_error):
            raise Stop("存在不可读的工程目录，未建立基线")
        for folder,dirs,names in os.walk(root,followlinks=False,onerror=inaccessible):
            here=Path(folder);rel=here.relative_to(root)
            (scratch/rel).mkdir(parents=True,exist_ok=True)
            dirs[:]=[d for d in dirs if d!=".git"]
            for d in dirs:
                check(not (here/d).is_symlink(),"目录含符号链接，须选取自包含工程："+str(rel/d));ordinary(here/d)
            for name in names:
                src=here/name
                check(not src.is_symlink(),"工程含符号链接，须选取自包含工程："+str(rel/name))
                check(src.is_file(),"项目含非常规文件，请选择较小的工程目录")
                ordinary(src)
                size+=src.stat().st_size;check(size<=2*1024**3,"工程快照超过 2 GiB，请选择任务所需子工程")
                out=scratch/rel/name;out.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(src,out)
        baseline={}
        for name,value in files.items():
            src=inside(root,name);dst=inside(scratch,name)
            if src.exists():
                check(src.read_bytes()==value.encode() and dst.read_bytes()==src.read_bytes(),"基线与工作树不同："+name)
                baseline[name]=hashlib.sha256(value.encode()).hexdigest()
            else:
                check(value=="","缺失文件只能以空内容建单");baseline[name]=None
        scratch.rename(dest)
        return {"source":str(root),"path":str(dest),"baseline":baseline,"bytes":size}
    finally:
        if scratch.exists():shutil.rmtree(scratch)
