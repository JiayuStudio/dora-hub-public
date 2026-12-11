import json
import re
import subprocess
from pathlib import Path

from policy import EFFORT, SENSITIVE, NotSent, Stop, dump
from signal_external import VERSION, _library, _usage

PROVIDER = "codex-subscription"
ROUTE = re.compile(r"official/[0-9a-fA-F-]{36}/[A-Za-z0-9][A-Za-z0-9_.-]{0,127}")
SUBSCRIPTION_PEERS = (PROVIDER, "codex")
BRIDGE = Path(__file__).resolve().parents[2] / "MacOS/APIBridge"


def _worker(payload, timeout):
    try:
        process = subprocess.run([str(BRIDGE), "--signal-official-review", str(_library())],
                                 input=dump(payload).encode(), stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, timeout=timeout)
    except OSError:
        raise NotSent("本机官方审核桥不可用，尚未派发审核") from None
    except subprocess.TimeoutExpired:
        raise Stop("固定官方账号审核超过总时限，未自动重发") from None
    try:
        if process.returncode or len(process.stdout) > 2_000_000:
            raise ValueError
        reply = json.loads(process.stdout)
        if not isinstance(reply, dict):
            raise ValueError
    except ValueError:
        raise Stop("官方审核桥回执无效，未自动重发") from None
    if reply.get("ok") is True:
        return reply.get("data")
    note = reply.get("message")
    if not isinstance(note, str) or not 0 < len(note) <= 150 or SENSITIVE.search(note):
        note = "官方审核桥未返回可用回执"
    if reply.get("sent") is False:
        raise NotSent(note)
    raise Stop(note)


def catalog():
    try:
        values = _worker({"action": "catalog"}, 5)
    except Stop:
        return []
    rows = []
    for row in values if isinstance(values, list) else ():
        if not isinstance(row, dict):
            continue
        model, version = row.get("id"), row.get("version")
        if (not isinstance(model, str) or not ROUTE.fullmatch(model) or SENSITIVE.search(model)
                or not isinstance(version, str) or not VERSION.fullmatch(version)):
            continue
        upstream = model.split("/", 2)[-1]
        supported = row.get("efforts")
        if not isinstance(supported, list) or row.get("upstreamModel") != upstream:
            continue
        efforts = [level for level in EFFORT if level in supported]
        if not efforts:
            continue
        family = next((part for part in ("sol", "astra") if part in upstream.lower().split("-")), "other")
        labels = {key: row.get(key) for key in ("name", "channelName")}
        labels = {key: value for key, value in labels.items()
                  if isinstance(value, str) and 0 < len(value) <= 150 and not SENSITIVE.search(value)}
        rows.append(dict(labels, provider=PROVIDER, id=model, upstreamModel=upstream, family=family, efforts=efforts,
                         version=version, vendor="OpenAI", billing="subscription", tools="environment disabled",
                         source="saved account catalog", pin="provider-id", status="account_catalog"))
    return rows


def invoke(model, reason, messages, settings, call, schema):
    data = _worker({"action": "invoke", "id": model["id"], "version": model["version"],
                    "reason": reason, "messages": messages, "timeout": settings["timeout"],
                    "call": call, "schema": schema}, settings["timeout"] + 35)
    if not isinstance(data, dict):
        raise Stop("官方审核桥回执无效，未自动重发")
    actual = model["id"] if data.get("actual") == model["id"] else None
    effort = data.get("effort")
    return data.get("text"), _usage(data.get("usage")), effort if effort in EFFORT else None, actual
