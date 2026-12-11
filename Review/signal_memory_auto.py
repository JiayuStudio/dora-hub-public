import fcntl
import hashlib
import json
import os
import re
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent))
from policy import Stop, check
from signal_memory import CONFIGURATION, MemoryClient, MemoryHTTPError, source_uri
from public_paths import LIBRARY

HEX = re.compile(r"[0-9a-f]{64}\Z")
SECRET = re.compile(
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----|\b(?:sk-[A-Za-z0-9_-]{16,}|AKIA[A-Z0-9]{16}|"
    r"gh[pousr]_[A-Za-z0-9_]{24,}|github_pat_[A-Za-z0-9_]{24,}|xox[baprs]-[A-Za-z0-9-]{16,}|"
    r"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,})\b|"
    r"\bBearer\s+[A-Za-z0-9._~+/-]{12,}|(?:api[_ -]?key|access[_ -]?token|refresh[_ -]?token|"
    r"password|client[_ -]?secret|密钥|口令|密码)\s*[\"'\x60]?\s*[:=：]\s*[\"'\x60]?[^\s\"'\x60,，;]{8,}", re.I
)


def checked_identifier(value):
    check(isinstance(value, str) and HEX.fullmatch(value), "回合范围无效")
    return value


def clip(text, maximum):
    return text.encode()[:maximum].decode(errors="ignore").strip()


def checked_text(value):
    check(isinstance(value, str) and value.strip(), "回合缺少文字")
    check(len(value.encode()) <= 384_000 and "\0" not in value, "回合文字超过归档上限")
    check(not SECRET.search(value), "回合含凭据特征，已略过")
    return value.strip()


def atomic_json(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, prefix=".memory-", delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(value, file, ensure_ascii=False)
            file.flush()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def receipt(root, name, **fields):
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    atomic_json(root / (name + ".json"), dict(at=time.time(), **fields))


def record_source(row, roots):
    if not isinstance(row, dict) or row.get("is_leaf", True) is False:
        return None
    try:
        uri = source_uri(row.get("uri"))
    except (Stop, ValueError):
        return None
    if not any(uri.startswith(root + "/") for root in roots):
        return None
    return uri


def recall(client, args):
    query = clip(checked_text(args.get("prompt")), 1200)
    key = client._archive()
    project = client.resources[1] + "/dora-hub-public/" + checked_identifier(args.get("scope"))
    current = project + "/turn-" + checked_identifier(args.get("key")) + ".md"
    sources = []
    # 独立检索项目与既有用户记忆，避免尚未写过的项目影响现有记忆召回。
    for roots in ((project,), (client.memories,)):
        try:
            result = client._result("/api/v1/search/find", key, {
                "query": query, "target_uri": list(roots), "limit": 3, "score_threshold": 0.42,
                "level": 2, "read_content": True
            })
        except MemoryHTTPError as error:
            if error.status == 404 or sources:
                continue
            raise
        if not isinstance(result, dict):
            continue
        for row in result.get("resources", []) + result.get("memories", []):
            uri = record_source(row, roots)
            text = row.get("content") if uri else None
            if uri != current and isinstance(text, str) and text.strip() and not SECRET.search(text):
                sources.append({"uri": uri, "text": clip(text, 1200)})
                if len(sources) >= 3:
                    return sources
    return sources


def enqueue(root, args, connection):
    key = checked_identifier(args.get("key"))
    scope = checked_identifier(args.get("scope"))
    prompt, answer = (checked_text(args.get(field)) for field in ("prompt", "answer"))
    pending = root / "pending"
    pending.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = pending / (key + ".json")
    atomic_json(path, {"scope": scope, "key": key, "prompt": prompt, "answer": answer, "connection": connection})
    return path


def flush(client, root, connection, immediate=None):
    pending = root / "pending"
    if not pending.is_dir():
        return
    with (root / "write.lock").open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        entries = sorted(pending.glob("*.json"), key=lambda p: p.name)
        if immediate in entries:
            entries.remove(immediate)
            entries.insert(0, immediate)
        if not entries:
            return
        key = client._archive()
        archive = client.resources[1] + "/dora-hub-public"
        sent = 0
        for path in entries:
            entry = json.loads(path.read_text())
            if entry.get("connection") != connection:
                continue
            if sent == 4:
                break
            sent += 1
            project = archive + "/" + checked_identifier(entry["scope"])
            uri = project + "/turn-" + checked_identifier(entry["key"]) + ".md"
            content = "# Codex 回合\n\n## 用户输入\n\n" + entry["prompt"] + "\n\n## 最终回复\n\n" + entry["answer"] + "\n"
            for folder in (archive, project):
                try:
                    client._result("/api/v1/fs/mkdir", key, {"uri": folder})
                except MemoryHTTPError as error:
                    if error.status != 409:
                        raise
            result = client._result("/api/v1/content/write", key, {
                "uri": uri, "content": content, "mode": "create",
                "processing_mode": "vectors_only", "wait": True
            })
            check(isinstance(result, dict) and result.get("uri") == uri, "OpenViking 未确认本轮写入")
            check(result.get("vector_status") not in {"failed", "error"}, "OpenViking 尚未完成向量索引")
            path.unlink(missing_ok=True)
            receipt(root, "write", count=1, uri=uri)


def run(root, action, args, client=None):
    if not (root / "enabled").is_file() or not CONFIGURATION.is_file():
        return {}
    client = client or MemoryClient(timeout=1.1 if action == "recall" else 18)
    try:
        key = client._key()
        connection = hashlib.sha256(f"http://127.0.0.1:{client.port}\0{key}".encode()).hexdigest()
        if action in ("capture", "recall") and args.get("connection") != connection:
            return {}
    except Stop as error:
        receipt(root, "read" if action == "recall" else "write", count=0, issue=str(error))
        return {}
    if action == "recall":
        try:
            sources = recall(client, args)
        except Stop as error:
            receipt(root, "read", count=0, issue=str(error))
            return {}
        receipt(root, "read", count=len(sources))
        return {"sources": sources}
    immediate = None
    if action == "capture":
        try:
            immediate = enqueue(root, args, connection)
        except Stop as error:
            receipt(root, "write", count=0, issue=str(error))
            return {}
    elif action != "flush":
        return {}
    try:
        flush(client, root, connection, immediate)
    except (Stop, OSError, ValueError) as error:
        receipt(root, "write", count=0, issue=str(error) if isinstance(error, Stop) else "回合仍在本机等待写入")
    return {}


if __name__ == "__main__":
    os.umask(0o077)
    action = sys.argv[1]
    if Path(sys.argv[2]).resolve() != LIBRARY.resolve():
        raise SystemExit("资料目录无效")
    root = LIBRARY / "openviking-auto"
    result = run(root, action, json.load(sys.stdin) if action in {"recall", "capture"} else {})
    print(json.dumps(result, ensure_ascii=False), flush=True)
