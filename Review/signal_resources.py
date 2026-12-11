import ctypes
import json
import os
import plistlib
import re
import subprocess
import time
from functools import lru_cache
from pathlib import Path
from policy import NotSent

def output(*args):
    # 探针失败时保留未知读数，由资源策略决定是否暂停。
    try:return subprocess.check_output(args,stderr=subprocess.PIPE,timeout=3).decode(errors="replace")
    except (OSError,subprocess.SubprocessError):return ""

def sysval(key):
    return output("/usr/sbin/sysctl","-n",key).strip()

@lru_cache(1)
def hw():
    return {"chip":sysval("machdep.cpu.brand_string"),"ramGiB":round(int(sysval("hw.memsize") or 0)/2**30),
            "cpu":int(sysval("hw.ncpu") or 0)}

def thermal():
    try:
        ctypes.CDLL("/System/Library/Frameworks/Foundation.framework/Foundation")
        objc=ctypes.CDLL("/usr/lib/libobjc.A.dylib")
        for name in ("objc_getClass","sel_registerName"):
            f=getattr(objc,name);f.argtypes=[ctypes.c_char_p];f.restype=ctypes.c_void_p
        ptr=ctypes.cast(objc.objc_msgSend,ctypes.c_void_p).value
        send=ctypes.CFUNCTYPE(ctypes.c_void_p,ctypes.c_void_p,ctypes.c_void_p)(ptr)
        obj=send(objc.objc_getClass(b"NSProcessInfo"),objc.sel_registerName(b"processInfo"))
        val=ctypes.CFUNCTYPE(ctypes.c_long,ctypes.c_void_p,ctypes.c_void_p)(ptr)(obj,objc.sel_registerName(b"thermalState"))
        return val if val in range(4) else None
    except (OSError,ValueError,AttributeError):return None

def professional_apps():
    # 只按名字识别专业软件。验证本进程在表中，才接受「未运行」。
    names = ("Logic Pro", "Final Cut Pro", "Pro Tools", "Ableton Live")
    rows = output("/usr/bin/pgrep", "-a", "-l", "-U", str(os.getuid()), ".")
    processes = {}
    for line in rows.splitlines():
        parts = line.split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            processes[int(parts[0])] = Path(parts[1].strip()).name
    if os.getpid() not in processes:
        return None
    return [name for name in names if name in processes.values()]

def sample():
    free=re.search(r"free percentage:\s*(\d+)%",output("/usr/bin/memory_pressure","-Q"))
    level=sysval("kern.memorystatus_vm_pressure_level")
    swap=re.search(r"used\s*=\s*([\d.]+)([KMGT])",sysval("vm.swapusage"))
    battery=output("/usr/bin/pmset","-g","batt");pct=re.search(r"(\d+)%",battery)
    apps=professional_apps()
    # IOAccelerator 的公开性能字典在不同平台上可缺省。
    gpu=None
    try:
        data=plistlib.loads(subprocess.check_output(["/usr/sbin/ioreg","-a","-r","-c","IOAccelerator","-d","1"],stderr=subprocess.PIPE,timeout=2))
        for dev in data:
            stats=dev.get("PerformanceStatistics",{})
            for key in ("Device Utilization %","GPU Activity(%)"):
                if isinstance(stats.get(key),(int,float)):gpu=stats[key];break
    except (OSError,ValueError,subprocess.SubprocessError,plistlib.InvalidFileException):pass
    return dict(hw(),time=time.time(),freePercent=int(free[1]) if free else None,
                pressure=int(level) if level.isdigit() else None,swapMiB=round(float(swap[1])*{"K":1/1024,"M":1,"G":1024,"T":2**20}[swap[2]],1) if swap else None,
                thermal=thermal(),temperatureC=None,gpuPercent=gpu,battery=int(pct[1]) if pct else None,
                onBattery=("Battery Power" in battery) if battery else None,
                logicOpen=("Logic Pro" in apps) if apps is not None else None,recording=None,proApps=apps)

def allowance(policy,reading,starting_swap=None):
    r=policy["resources"]
    if (reading["freePercent"] is None or reading["freePercent"]<r["minFreePercent"] or reading["pressure"] in (2,4)
            or reading["thermal"] is not None and reading["thermal"]>=r["maxThermal"]):raise NotSent("资源保护已暂停推理：内存压力或热状态")
    if starting_swap is not None and reading["swapMiB"] is not None and reading["swapMiB"]-starting_swap>=r["swapGrowthMiB"]:raise NotSent("交换内存增长超过策略阈值")
    if r["protectLogic"] and reading["logicOpen"] is None:
        raise NotSent("无法核实 Logic Pro 运行状态，录音保护已暂停本地推理")
    if r["protectLogic"] and reading["logicOpen"] and reading["recording"] is not False:raise NotSent("Logic Pro 已打开，录音状态未知或正在录音，保护策略已暂停本地推理")
    if reading["onBattery"] and (r["pauseOnBattery"] or (reading["battery"] or 0)<r["minBatteryPercent"]):raise NotSent("电池资源策略已暂停本地推理")
    size=min(policy["contextTokens"],r["maxLocalContext"])
    if reading["freePercent"]<r["minFreePercent"]+12:size=max(512,size//2)
    return size

