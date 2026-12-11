#!/usr/bin/python3
import json
import sys
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
from policy import Stop, dump
from service import rpc, serve

if __name__=="__main__":
    try:
        command=sys.argv[1]
        if command=="serve":serve()
        else:
            args=json.load(sys.stdin) if not sys.stdin.isatty() else {}
            print(dump({"ok":True,"data":rpc(command,args,start="--connected-only" not in sys.argv[2:])}))
    except (Stop,ValueError,IndexError,OSError) as e:
        print(dump({"ok":False,"error":str(e) if isinstance(e,Stop) else "本地请求无效"}));sys.exit(1)

