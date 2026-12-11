import json
import os
import re
import subprocess
from pathlib import Path
from public_paths import LIBRARY

from policy import EFFORT, SENSITIVE, NotSent, Stop, dump, normalized_usage

REVIEWERS = ("L3", "L4", "L5")
WORKERS = ("L2", "L2B")
EXACT_ROLES = (*WORKERS, *REVIEWERS)
CUSTOM_PROVIDER = re.compile(r"custom-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
MODEL_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:/-]{0,191}")
VERSION = re.compile(r"[0-9a-f]{64}")
VENDORS = (
    ("OpenAI", r"(?:gpt|chatgpt|codex|o[1-9][0-9]*)(?:[-.]|$)"),
    ("Anthropic", r"claude(?:[-.]|$)"),
    ("Google", r"(?:gemini|gemma)(?:[-.]|$)"),
    ("DeepSeek", r"deepseek(?:[-.]|$)"),
    ("StepFun", r"step(?:-?[0-9]|fun)"),
    ("Alibaba", r"(?:qwen|qwq|qvq)(?:[-.0-9]|$)"),
    ("Moonshot", r"(?:kimi|moonshot)(?:[-.]|$)"),
    ("Zhipu", r"(?:glm|chatglm)(?:[-.0-9]|$)"),
    ("MiniMax", r"(?:minimax|abab)(?:[-.0-9]|$)"),
    ("xAI", r"grok(?:[-.]|$)"),
    ("Meta", r"llama(?:[-.0-9]|$)"),
    ("Mistral", r"(?:mistral|mixtral|codestral|magistral)(?:[-.0-9]|$)"),
    ("ByteDance", r"(?:doubao|seed)(?:[-.0-9]|$)"),
    ("IBM", r"granite(?:[-.]|$)"),
    ("PrismML", r"(?:ternary-)?bonsai(?:[-.]|$)"),
)


def is_custom(provider):
    return isinstance(provider, str) and CUSTOM_PROVIDER.fullmatch(provider) is not None


def is_external_api(provider):
    return provider in ("juapi", "cehwa", "nowcoding") or is_custom(provider)


def custom_enabled(policy):
    return policy["network"]["cloud"]


def identity(model_id):
    # 路由、注册空间及发布后缀不能把同名模型变成另一个独立审核者。
    slug = model_id.strip().casefold().split("/")[-1]
    if slug.startswith("ft:"):
        slug = slug.split(":", 2)[1]
    slug = slug.split(":", 1)[0].replace("_", "-")
    slug = re.sub(r"@[0-9a-f]{8,64}$", "", slug)
    slug = re.sub(r"(?:@|-)(?:20\d{2}[-.](?:0[1-9]|1[0-2])[-.](?:0[1-9]|[12]\d|3[01])|20\d{6})$", "", slug)
    slug = re.sub(r"[-.](?:latest|preview|stable|thinking|reasoning)$", "", slug)
    match = re.fullmatch(r"(claude)-(opus|sonnet|haiku)-(\d+)-(\d+)", slug)
    if match:
        slug = "-".join((match[1], match[2], match[3] + "." + match[4]))
    vendor = next((name for name, pattern in VENDORS if re.match(pattern, slug)), None)
    return vendor, slug


def distinct_vendors(first, second):
    return all(row.get("vendor") not in ("Unknown", None) for row in (first, second)) and first["vendor"] != second["vendor"]


def distinct_models(first, second):
    # 仅比较审核候选。旧订阅模式保留原有固定 ID，路由别名按模型标识合并。
    if first["provider"] == "local" or second["provider"] == "local":
        return True
    a, b = (row.get("id") or row["model"] for row in (first, second))
    if (first["provider"], a) == (second["provider"], b):
        return False
    left, right = identity(first.get("upstreamModel") or a), identity(second.get("upstreamModel") or b)
    if left[1] == right[1]:
        return False
    if is_external_api(first["provider"]) or is_external_api(second["provider"]):
        # 外部 API 端点没有可验证的上游映射。同厂商 ID 不能证明独立。
        vendors = [canonical[0] or (None if is_external_api(row["provider"]) else row.get("vendor"))
                   for canonical, row in ((left, first), (right, second))]
        return all(vendor and vendor != "Unknown" for vendor in vendors) and vendors[0] != vendors[1]
    return True


def distinct_generator(model, generator):
    if model["provider"] == generator["provider"] == "gguf":
        local_route = "signal/local/" + model.get("family", "")
        if generator["model"].casefold() == local_route:
            return False
    if not distinct_models(model, generator):
        return False
    return identity(model.get("id") or model["model"])[1] != identity(generator["model"])[1]


def _library():
    configured = os.environ.get("TEAM_MODEL_LIBRARY")
    if configured:
        return Path(configured)
    home = LIBRARY
    review = Path(os.environ.get("TEAM_REVIEW_HOME", str(home / "signal-v35")))
    return review.parent if review.name == "signal-v35" else review / "library"


def _worker(payload, timeout):
    worker = Path(__file__).resolve().parents[2] / "MacOS/APIBridge"
    try:
        result = subprocess.run([str(worker), "--signal-custom-review", str(_library())],
                                input=dump(payload).encode(), stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=timeout)
    except OSError:
        raise NotSent("本机外部 API 审核桥不可用，尚未提交推理") from None
    except subprocess.TimeoutExpired:
        raise Stop("外部 API 调用超过总时限，未自动重发") from None
    try:
        if result.returncode != 0 or len(result.stdout) > 2_000_000:
            raise ValueError
        value = json.loads(result.stdout)
        if not isinstance(value, dict):
            raise ValueError
    except ValueError:
        raise Stop("外部 API 审核桥回执无效，未自动重发") from None
    if value.get("ok") is True:
        return value.get("data")
    if value.get("sent") is False:
        raise NotSent("外部 API 渠道、模型或固定端点已变化，尚未提交推理")
    raise Stop("外部 API 请求未取得回执，未自动重发")


def catalog():
    try:
        values = _worker({"action": "catalog"}, 5)
    except Stop:
        return []
    results = []
    if not isinstance(values, list):
        return results
    for row in values:
        if not isinstance(row, dict):
            continue
        provider, model, version = (row.get(k) for k in ("provider", "id", "version"))
        if (not is_external_api(provider) or not isinstance(model, str) or not MODEL_ID.fullmatch(model) or SENSITIVE.search(model)
                or not isinstance(version, str) or not VERSION.fullmatch(version)):
            continue
        vendor, family = identity(model)
        if family == "codex-auto-review" or model.casefold().startswith("signal-review/"):
            continue
        labels = {key: value for key in ("name", "channelName")
                  if isinstance(value := row.get(key), str) and value.strip() and len(value.encode()) <= 512 and not SENSITIVE.search(value)}
        results.append({"provider": provider, "id": model, "version": version, "family": family,
                        "vendor": vendor or "Unknown", **labels,
                        "efforts": [e for e in EFFORT if e in row.get("efforts", [])] if isinstance(row.get("efforts"), list) else [],
                        "billing": "custom", "tools": "none", "images": row.get("images") is True, "source": "team-api-channel",
                        "pin": "provider-id", "status": "account_catalog"})
    return results


def _usage(data):
    values = dict(data) if isinstance(data, dict) else {}
    # Chat 与 Responses 使用不同字段报告缓存和推理 Token。
    for chat, responses, counter, normalized in (
        ("prompt_tokens_details", "input_tokens_details", "cached_tokens", "cachedInputTokens"),
        ("completion_tokens_details", "output_tokens_details", "reasoning_tokens", "reasoningOutputTokens"),
    ):
        if not isinstance(values.get(chat), dict):
            values.pop(chat, None)
        if isinstance(values.get(responses), dict):
            values[normalized] = values[responses].get(counter)
    return normalized_usage(values)


def invoke(model, reason, messages, timeout, max_output):
    data = _worker({"action": "invoke", "provider": model["provider"], "id": model["id"],
                    "version": model["version"], "reason": reason, "messages": messages,
                    "timeout": timeout, "maxOutput": max_output}, timeout + 2)
    if not isinstance(data, dict):
        raise Stop("外部 API 审核桥回执无效，未自动重发")
    actual = data.get("actual")
    if not isinstance(actual, str) or not MODEL_ID.fullmatch(actual) or SENSITIVE.search(actual):
        actual = None
    effort = data.get("effort")
    return data.get("text"), _usage(data.get("usage")), effort if effort in EFFORT else None, actual
