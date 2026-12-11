import argparse
import fcntl
import hashlib
import json
import os
import re
import pwd
import subprocess
import sys
from pathlib import Path
from urllib.request import Request, urlopen

from signal_local import LIB, backend
from public_paths import selected_tool


def catalog():
    return json.loads(Path(__file__).with_name("signal-models.json").read_text())


def target(root, pin):
    return root / "signal-models" / pin["repo"] / pin["revision"] / pin["file"]


def native_activity(root):
    try:
        with (root / "signal-local-model.lock").open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return json.load(lock)
    except (OSError, ValueError):
        pass
    return {}


def native_rows(root, pins):
    active = native_activity(root)
    rows = []
    for pin in pins:
        name = pin["file"]
        path = target(root, pin)
        partial = path.with_suffix(".partial")
        partial_size = partial.stat().st_size if partial.is_file() else 0
        installed = path.is_file() and not path.is_symlink() and path.stat().st_size == pin["bytes"]
        if installed:
            status = "已下载" if pin["family"] == "projector" else "已下载 · 按需加载"
        elif partial_size:
            status = "下载缓存"
        elif path.exists():
            status = "文件大小或类型不符"
        else:
            status = "未下载"
        if active.get("file") == name:
            status = active["phase"]
        rows.append(dict(id=name, title=name.removesuffix(".gguf"), detail=pin["repo"], size=pin["bytes"],
                         status=status, action=None if installed else "download",
                         progress=min(1, partial_size / pin["bytes"]) if partial_size and not installed else None))
    return rows


def download(root, pin, source=None):
    destination = target(root, pin)
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    partial = destination.with_suffix(".partial")
    url = source or "https://huggingface.co/{repo}/resolve/{revision}/{file}".format(**pin)
    with partial.with_suffix(".download-lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("该模型正在另一个窗口下载。") from None
        if destination.is_file() and not destination.is_symlink() and destination.stat().st_size == pin["bytes"]:
            return
        size = pin["bytes"]
        if partial.is_symlink() or partial.exists() and partial.stat().st_size > size:
            partial.unlink()
        with partial.open("a+b") as output:
            start = output.tell()
            if start < size:
                headers = {"Range": f"bytes={start}-"} if start else {}
                with urlopen(Request(url, headers=headers), timeout=45) as response:
                    if response.status == 206:
                        segment = response.headers.get("Content-Range", "")
                        if segment != f"bytes {start}-{size - 1}/{size}":
                            raise ValueError("下载范围与固定版本不符。")
                    elif response.status == 200:
                        output.truncate(0)
                        output.seek(0)
                    else:
                        raise ValueError("下载源未提供模型文件。")
                    while True:
                        data = response.read(1024 * 1024)
                        if not data:
                            break
                        if output.tell() + len(data) > size:
                            raise ValueError("下载内容超出登记大小。")
                        output.write(data)
            if output.tell() != size:
                raise ValueError("下载中断，可在模型页继续下载。")
            output.seek(0)
            digest = hashlib.sha256()
            for chunk in iter(lambda: output.read(4 * 1024 * 1024), b""):
                digest.update(chunk)
            if digest.hexdigest() != pin["sha256"]:
                partial.unlink()
                raise ValueError("权重校验失败，请重新下载。")
            os.fsync(output.fileno())
        os.replace(partial, destination)


LMS = selected_tool(LIB, "lms")


def run_lms(args, timeout=20, data=False):
    if LMS is None:
        raise ValueError("尚未安装 LM Studio 命令行工具 lms。")
    # The owner explicitly connected LM Studio. Its CLI resolves its installed model inventory using the real home.
    env = dict(os.environ, HOME=pwd.getpwuid(os.getuid()).pw_dir)
    result = subprocess.run([str(LMS), *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE if data else subprocess.DEVNULL,
                            stderr=subprocess.PIPE, timeout=timeout, text=True, env=env)
    if result.returncode:
        # 只把有限的错误摘要送到控制台。
        message = (result.stderr or result.stdout or "").strip()
        raise ValueError(message[-700:] or "LM Studio 操作未完成。")
    if data:
        return json.loads(result.stdout)


def lms_running():
    return subprocess.run(["/usr/bin/pgrep", "-u", str(os.getuid()), "-x", "LM Studio|llmster"],
                          stdout=subprocess.DEVNULL).returncode == 0


def lm_inventory():
    entries = run_lms(["ls", "--json"], data=True)
    if any(row.get("variants") for row in entries):
        groups = run_lms(["ls", "--json", "--variants"], data=True)
        replacements = {group["model"]["modelKey"]: group["variants"] for group in groups}
        entries = [variant for row in entries for variant in replacements.get(row["modelKey"], [row])]
    return entries, run_lms(["ps", "--json"], data=True)


def lm_rows(files, instances):
    rows = []
    for model in files:
        if model.get("deviceIdentifier"):
            continue
        key = model["modelKey"]
        name = model.get("displayName", key)
        quant = (model.get("quantization") or {}).get("name", "")
        title = " · ".join(filter(None, (name, quant)))
        loaded = [m for m in instances if not m.get("deviceIdentifier") and m.get("path") == model["path"]]
        # lms load 根据模型键选设备。存在相同键的远端候选时不发布歧义操作。
        unique = len([f for f in files if f["modelKey"] == key]) == 1
        for item in loaded or [None]:
            ident = item["identifier"] if item else key
            status = "已加载" if item else "已下载"
            if item and item.get("status") == "generating":
                status = "推理中"
            action = ("unload" if item else "load") if unique else None
            if item and sum(i["identifier"] == ident for i in instances) != 1:
                action = None
            rows.append(dict(id=("instance/" if item else "file/") + ident, title=title, detail=ident, resource=model["path"],
                             size=model["sizeBytes"], status=status, action=action))
    return rows


def status():
    info = dict(native=native_rows(LIB, catalog()), runtime=backend(LIB, prepared_only=True) is not None, studio=[],
                studioInstalled=LMS is not None, notice=None)
    if LMS is not None and lms_running():
        try:
            info["studio"] = lm_rows(*lm_inventory())
        except (ValueError, OSError, subprocess.SubprocessError) as error:
            info["notice"] = "LM Studio 状态暂不可用。" + str(error)
    elif LMS is not None:
        info["notice"] = "打开 LM Studio 可查看已下载和已加载的模型。"
    return info


def studio_action(operation, ident):
    if not lms_running():
        raise ValueError("请先打开 LM Studio。")
    rows = lm_rows(*lm_inventory())
    row = next((row for row in rows if row["id"] == ident and row["action"] == operation), None)
    if not row or row["detail"].startswith("-"):
        raise ValueError("本机模型状态已变化，请刷新。")
    if operation == "load":
        run_lms(["load", row["detail"], "--yes"], timeout=240)
    else:
        run_lms(["unload", row["detail"]], timeout=90)
    refreshed = [item for item in run_lms(["ps", "--json"], data=True) if not item.get("deviceIdentifier")]
    if operation == "unload" and any(item["identifier"] == row["detail"] for item in refreshed):
        raise ValueError("LM Studio 尚未释放该实例。")
    if operation == "load" and not any(item["path"] == row["resource"] for item in refreshed):
        raise ValueError("LM Studio 尚未报告该模型已加载。")


def studio_download(repo):
    repo = (repo or "").strip()
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*/[a-zA-Z0-9][a-zA-Z0-9_.-]*", repo):
        raise ValueError("请输入 Hugging Face 模型的作者名/仓库名。")
    if not lms_running():
        raise ValueError("请先打开 LM Studio。")
    run_lms(["get", "https://huggingface.co/" + repo, "--gguf", "--yes"], timeout=86400)
    files, _ = lm_inventory()
    prefix = repo.casefold() + "/"
    if not any(not row.get("deviceIdentifier") and row["path"].casefold().startswith(prefix) for row in files):
        raise ValueError("LM Studio 已结束下载操作，尚未在本机目录确认该仓库的权重。")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=["status", "download", "studio-download", "load", "unload"])
    parser.add_argument("identifier", nargs="?")
    args = parser.parse_args()
    if args.operation == "status":
        print(json.dumps(status(), ensure_ascii=False))
    elif args.operation == "download":
        pin = next((p for p in catalog() if p["file"] == args.identifier), None)
        if not pin:
            raise ValueError("固定清单里没有该模型。")
        download(LIB, pin)
    elif args.operation == "studio-download":
        studio_download(args.identifier)
    else:
        studio_action(args.operation, args.identifier)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
