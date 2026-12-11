import copy
import hashlib
import json
import os
import re
import stat
import tempfile
import time
from pathlib import Path
from public_paths import LIBRARY

from policy import EFFORT, ROLES, Stop, check, defaults, digest, dump, effort, integer, safe_text, target_name
from registry import resolve
from signal_external import MODEL_ID as CHANNEL_MODEL_ID, REVIEWERS, WORKERS, custom_enabled, distinct_generator, distinct_models, distinct_vendors, is_external_api
from signal_official import PROVIDER as OFFICIAL, SUBSCRIPTION_PEERS, catalog as official_catalog
from signal_policy import CLOUD, base, effective, merge, validate
import signal_context as context

MODEL_ID = "signal-review/standard"
ROUTE_ID = re.compile(r"signal-review/(?:standard|[0-9a-f]{32})")


def _profile_path(route_id):
    check(isinstance(route_id, str) and ROUTE_ID.fullmatch(route_id), "审核组合标识无效")
    return model_root() / (route_id.split("/")[1] + ".json")


def profiles():
    rows = []
    for path in sorted(model_root().glob("*.json")):
        route_id = "signal-review/" + path.stem
        if not ROUTE_ID.fullmatch(route_id):
            continue
        try:
            row = _read(path)
            if row["id"] == route_id:
                rows.append({key: row[key] for key in ("id", "name", "mode", "level", "enabled")})
        except Stop:
            continue
    return sorted(rows, key=lambda row: (row["id"] != MODEL_ID, row["name"], row["id"]))

RUN_PREFIX = "signal/review-run/"
AUTOMATIC_RUN_PREFIX = "signal/review-automatic/"
FORMATS = ("Online", "Hybrid", "Offline")
WORK_PREFIX = re.compile(r"^(?:执行|工作)并审核\s*[:：]\s*")
REVIEW_BUDGETS = {"L3": 131072, "L4": 131072, "L5": 163840}


def _upgrade_default_budgets(policy):
    """只有整组限制仍为旧默认时，编辑草稿才采用新配置。"""
    settings = policy["roles"]
    if (policy["contextTokens"] != 4096 or policy["cost"]["maxTokens"] != 160000 or
            any((settings[role]["budgetMode"], settings[role]["budget"], settings[role]["maxOutput"],
                 settings[role]["timeout"], settings[role]["concurrency"]) != ("reserve", 48000, 4096, 120, 1)
                for role in REVIEWERS)):
        return
    policy["contextTokens"] = 16384
    policy["cost"]["maxTokens"] = 425984
    for role, budget in REVIEW_BUDGETS.items():
        settings[role].update(budget=budget, maxOutput=8192, timeout=240 if role == "L5" else 180)



def model_root():
    library = os.environ.get("TEAM_MODEL_LIBRARY")
    if library:
        return Path(library) / "review-models"
    root = Path(os.environ.get("TEAM_REVIEW_HOME", str(LIBRARY / "signal-v35")))
    return (root.parent if root.name == "signal-v35" else root / "library") / "review-models"


def _atomic(path, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    check(not path.parent.is_symlink() and path.parent.stat().st_uid == os.getuid(), "审核模型目录归属无效")
    fd, name = tempfile.mkstemp(prefix=".review-model-", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(dump(value))
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def _configuration(policy):
    cfg = defaults()
    cfg.update(roles=copy.deepcopy(policy["roles"]), maxRework=policy["workflow"]["rework"])
    return cfg


def _default(api, mode, route_id=MODEL_ID):
    policy = effective(api.s, mode, "default")["policy"]
    level = 2
    policy["cost"].update(allowMetered=False, maxUSD=0.0)
    if mode != "Offline" and not policy["cost"]["allowMetered"]:
        # 默认使用订阅组合。关闭按量时仍可从目录查看 DeepSeek。
        role = policy["roles"]["L4"]
        if role["provider"] == "deepseek":
            fallback = next((f for f in role["fallbacks"] if f["provider"] != "deepseek"), None)
            if fallback:
                role.update(fallback)
                role["fallbacks"] = [f for f in role["fallbacks"] if f != fallback]
    if mode != "Offline":
        _upgrade_default_budgets(policy)
        available = official_catalog()
        for role, family in (("L3", "sol"), ("L5", "astra")):
            settings = policy["roles"][role]
            if (settings["provider"], settings["family"], settings["model"]) != ("codex", family, "") or any(row["provider"] not in ("local", "gguf") for row in settings["fallbacks"]):
                continue
            choices = [row for row in available if row["family"] == family]
            if choices:
                first = choices[0]
                settings.update(provider=OFFICIAL, family=family, model=first["id"])
                mirror = next((row for row in choices if row["id"] != first["id"] and
                               row["upstreamModel"] == first["upstreamModel"]), None)
                alternate = next((row for row in choices if row["upstreamModel"] != first["upstreamModel"]), None)
                backups = [{"provider": OFFICIAL, "family": family, "model": row["id"]}
                           for row in (mirror, alternate) if row]
                settings["fallbacks"] = backups + settings["fallbacks"]
    return {"schema": 1, "id": route_id, "name": "Token·Bridge 审核", "enabled": False,
            "level": level, "mode": mode, "config": _configuration(policy), "policy": policy,
            "revision": "", "updatedAt": None, "resolved": {}}


def _read(path):
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        check(value["schema"] == 1 and ROUTE_ID.fullmatch(value["id"]) and value["mode"] in FORMATS
              and type(value["enabled"]) is bool and 1 <= value["level"] <= 4
              and type(value.get("workConfigured", False)) is bool
              and isinstance(value["config"], dict) and isinstance(value["resolved"], dict),
              "审核模型版本不受支持")
        safe_text(value["name"], 60, "审核模型名称")
        validate(value["policy"], value["mode"])
        check(value["config"] == _configuration(value["policy"]), "审核模型岗位与策略不一致")
        check(re.fullmatch(r"[0-9a-f]{64}", value["revision"]) is not None
              and value["revision"] == digest(dict(value, revision="")), "审核模型校验失败")
        return value
    except (OSError, ValueError, KeyError, TypeError):
        raise Stop("审核模型文件损坏，请恢复有效历史版本") from None


def published_work_profile(mode):
    path = model_root() / "standard.json"
    if mode not in FORMATS or not path.is_file():
        return None
    profile = _read(path)
    return profile if profile["mode"] == mode and profile.get("workConfigured") else None


def work_policy_layer(profile):
    if profile is None:
        return None
    rules = profile["policy"]
    return {"roles": {role: rules["roles"][role] for role in (*WORKERS, *REVIEWERS)},
            "cost": rules["cost"], "contextTokens": rules["contextTokens"],
            "workflow": {key: rules["workflow"][key] for key in ("reviews", "arbitration", "rework")}}


def check_work_pins(profile, policy, catalog):
    if profile is None:
        return
    for role in (*WORKERS, *REVIEWERS):
        saved = profile["policy"]["roles"][role]
        applied = policy["roles"][role]
        saved_selectors = {(row["provider"], row["model"]) for row in (saved, *saved["fallbacks"])}
        frozen = {_identity(row) for row in profile["resolved"][role]}
        for selector in (applied, *applied["fallbacks"]):
            provider, model_id = selector["provider"], selector["model"]
            if (provider, model_id) not in saved_selectors or not (provider == OFFICIAL or is_external_api(provider)):
                continue
            # 仅校验发布时确有固定回执的同一个候选。范围策略可独立选择其他模型。
            if not any((source, name) == (provider, model_id) for source, name, _ in frozen):
                continue
            model = resolve(selector, catalog)
            check(model is not None and _identity(model) in frozen, role + " 固定渠道或模型已变化，请重新发布工作设置")


def read_profile(api, mode=None, route_id=MODEL_ID):
    path = _profile_path(route_id)
    active = api.mode()
    check(mode is None or mode in FORMATS, "审核模型运行模式无效")
    check(active in FORMATS, "普通审核入口不接受保密任务")
    saved = _read(path) if path.is_file() else _default(api, mode or active, route_id)
    check(saved["id"] == route_id, "审核组合身份不符")
    if mode is not None and mode != saved["mode"]:
        return dict(_default(api, mode, route_id), name=saved["name"], enabled=saved["enabled"], revision=saved["revision"])
    return saved


def editable_profile(api, mode=None, route_id=MODEL_ID):
    profile = read_profile(api, mode, route_id)
    if profile["mode"] != "Offline":
        profile = copy.deepcopy(profile)
        _upgrade_default_budgets(profile["policy"])
        profile["config"] = _configuration(profile["policy"])
    return profile


def _identity(model):
    return tuple(model.get(k) for k in ("provider", "id", "version"))


def _paid(policy):
    return policy["cost"]["allowMetered"] and policy["cost"]["maxUSD"] > 0


def preview_profile(api, args):
    route_id = args.get("id", MODEL_ID)
    _profile_path(route_id)
    mode = args.get("mode")
    check(mode in FORMATS, "审核模型运行模式无效")
    name = safe_text(args.get("name"), 60, "审核模型名称").strip()
    enabled = args.get("enabled")
    check(type(enabled) is bool, "发布开关无效")
    work_configured = args.get("workConfigured", False)
    check(type(work_configured) is bool, "工作模型配置开关无效")
    level = integer(args.get("level"), 1, 4, "审核等级")
    policy = base(mode)
    merge(policy, args.get("policy"), "review", {})
    policy["workflow"]["reviews"] = 1 if level == 1 else 2
    validate(policy, mode)
    cfg = _configuration(policy)
    catalog = api.catalog(mode)
    resolved = {}
    active = {"L3", "L4"} if level >= 2 else {"L3"}
    if policy["workflow"]["arbitration"] != "human" and (level >= 2 or policy["workflow"]["arbitration"] == "always"):
        active.add("L5")
    for role in ROLES:
        row = cfg["roles"][role]
        choices = []
        for index, selector in enumerate((row, *row["fallbacks"])):
            provider = selector["provider"]
            work_exact = role in WORKERS and (provider == OFFICIAL or is_external_api(provider))
            model = resolve(selector, catalog)
            if not model:
                if (enabled or work_configured) and work_exact:
                    raise Stop(role + " 所选工作模型已离开渠道目录，请重新选择")
                if enabled and index == 0 and role in active and selector["provider"] == OFFICIAL:
                    raise Stop(role + " 所选官方账号模型已离开该账号目录，请重新选择")
                continue
            if _identity(model) in [_identity(x) for x in choices]:
                continue
            if role in REVIEWERS or work_exact:
                if is_external_api(provider) and not custom_enabled(policy):
                    check(not (enabled or work_configured) or not work_exact, role + " 外部工作模型需要云模型权限")
                    continue
                if provider == "deepseek" and not _paid(policy):
                    continue
                if (provider in CLOUD or is_external_api(provider)) and not policy["network"]["cloud"]:
                    check(not (enabled or work_configured) or not work_exact, role + " 云工作模型需要开启云模型权限")
                    continue
                try:
                    check(model["provider"] not in SUBSCRIPTION_PEERS or row["budgetMode"] == "reserve",
                          "官方订阅审核仅提供额度预留")
                    check(not is_external_api(model["provider"]) or model["efforts"] or
                          row["reasoning"] != "fixed" or row["fixed"] == "none", "此模型未声明可用推理档位")
                    effort(row, model, level)
                except Stop as exc:
                    if ((enabled or work_configured) and work_exact) or (enabled and (index == 0 and role in active and not is_external_api(provider))):
                        raise Stop(role + " " + str(exc)) from None
                    continue
            record = {k: model.get(k) for k in ("provider", "id", "version", "family", "billing", "vendor", "efforts", "tools", "images")}
            if is_external_api(model["provider"]) or model["provider"] == OFFICIAL:
                record.update(name=model.get("name"), channelName=model.get("channelName"))
            if model["provider"] == OFFICIAL:
                record["upstreamModel"] = model["upstreamModel"]
            choices.append(record)
        resolved[role] = choices
    if enabled:
        required = ["L3"] + (["L4"] if level >= 2 else [])
        for role in required:
            check({"snapshot", "evidence"} <= set(cfg["roles"][role]["permissions"]), role + " 需要读取快照和证据的权限")
            check(resolved[role], role + " 暂无已授权且兼容的审核模型。请检查目录、渠道授权或美元限额")
        if level >= 2:
            check(any(distinct_vendors(a, b) for a in resolved["L3"] for b in resolved["L4"]),
                  "主审核和独立复核需要两个不同厂商")
        if policy["workflow"]["arbitration"] != "human" and (level >= 2 or policy["workflow"]["arbitration"] == "always"):
            check(resolved["L5"], "仲裁暂无可用模型，请设置备用模型或使用人工仲裁")
            if any(x["provider"] != "local" for x in resolved["L5"]):
                check({"snapshot", "evidence"} <= set(cfg["roles"]["L5"]["permissions"]), "L5 需要读取快照和证据的权限")
        resolved = policy_candidates(resolved, level, policy)
    profile = {"schema": 1, "id": route_id, "name": name, "enabled": enabled, "level": level,
               "mode": mode, "config": cfg, "policy": policy, "resolved": resolved, "revision": "", "updatedAt": None}
    if work_configured:
        profile["workConfigured"] = True
    return profile


def policy_candidates(pins, level, policy):
    """复核与仲裁候选按工作流权限收敛，避免首审消耗唯一可用的组合。"""
    candidates = {role: list(rows) for role, rows in pins.items()}
    workflow = policy["workflow"]
    reverse = level >= 2 and workflow["reviews"] == 2
    arbitrate = workflow["arbitration"] != "human" and (reverse or level >= 3 or workflow["arbitration"] == "always")

    def can_arbitrate(*used):
        return not arbitrate or any(all(distinct_models(model, row) for row in used) for model in candidates["L5"])

    if reverse:
        pairs = [(_identity(a), _identity(b)) for a in candidates["L3"] for b in candidates["L4"]
                 if distinct_vendors(a, b) and can_arbitrate(a, b)]
        check(pairs, "当前模型组合缺少独立复核或未参与过审核的仲裁候选")
        for index, role in enumerate(("L3", "L4")):
            allowed = {pair[index] for pair in pairs}
            candidates[role] = [row for row in candidates[role] if _identity(row) in allowed]
    else:
        candidates["L3"] = [row for row in candidates["L3"] if can_arbitrate(row)]
        candidates["L4"] = []
        check(candidates["L3"], "当前模型组合缺少独立仲裁候选")
    if not arbitrate:
        candidates["L5"] = []
    return candidates


def _resolved_pins(profile, catalog):
    rows = {_identity(model): model for model in catalog["models"]}
    return {role: [rows[_identity(saved)] for saved in profile["resolved"].get(role, [])
                   if _identity(saved) in rows] for role in ROLES}


def pinned_models(profile, catalog):
    pins = _resolved_pins(profile, catalog)
    check(all(pins[role] for role in (["L3","L4"] if profile["level"] >= 2 else ["L3"])),
          "发布时固定的审核模型版本已离开目录，请在 Team 更新审核模型")
    return policy_candidates(pins, profile["level"], profile["policy"])


def _publish(previous, value):
    if previous["revision"]:
        _atomic(model_root() / "history" / (previous["revision"] + ".json"), previous)
    value.update(updatedAt=time.time(), revision="")
    value["revision"] = digest(value)
    _atomic(_profile_path(value["id"]), value)
    return value


def save_profile(api, args):
    with api.s.lock:
        previous = read_profile(api, route_id=args.get("id", MODEL_ID))
        check(args.get("previous") == previous["revision"], "审核模型已变化，请重新载入")
        return _publish(previous, preview_profile(api, args))


def versions(route_id=MODEL_ID):
    _profile_path(route_id)
    rows = []
    for path in (model_root() / "history").glob("*.json"):
        try:
            value = _read(path)
            if value["id"] == route_id:
                rows.append({k: value[k] for k in ("revision", "name", "updatedAt")})
        except Stop:
            continue
    return sorted(rows, key=lambda row: row["updatedAt"], reverse=True)[:30]


def rollback(api, args):
    with api.s.lock:
        current = read_profile(api, route_id=args.get("id", MODEL_ID))
        check(args.get("previous") == current["revision"], "审核模型已变化，请重新载入")
        revision = args.get("revision")
        check(isinstance(revision, str) and re.fullmatch(r"[0-9a-f]{64}", revision), "历史版本无效")
        value = _read(model_root() / "history" / (revision + ".json"))
        check(value["revision"] == revision and value["id"] == current["id"], "历史版本身份不符")
        return _publish(current, value)


def read_file(root, name):
    name = target_name(name)
    path = context.inside(root, name)
    context.ordinary(path)
    with os.fdopen(os.open(path, os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        check(stat.S_ISREG(os.fstat(stream.fileno()).st_mode), "审核对象须为常规文件")
        return stream.read(96001)


def baseline_matches(task):
    try:
        if task["directReview"].get("selection") == "answer":
            name = "审核文本.md"
            value = task["contract"]["files"].get(name)
            return isinstance(value, str) and hashlib.sha256(value.encode()).hexdigest() == task["directReview"].get("answerDigest")
        root = context.ordinary(task["directReview"]["workspace"])
        baseline = task["directReview"].get("baseline")
        if baseline is None:
            baseline = {row["file"]: row["value"] for row in task["contract"]["checks"]}
        return all(hashlib.sha256(read_file(root, name)).hexdigest() == digest_value
                   for name, digest_value in baseline.items())
    except (OSError, Stop):
        return False


def _generators(args):
    values = args.get("generators", [])
    check(isinstance(values, list) and len(values) <= 32, "生成模型记录无效")
    models = []
    for row in values:
        check(isinstance(row, dict) and set(row) == {"provider", "model"}, "生成模型记录无效")
        provider, model = row["provider"], row["model"]
        check((provider in (*CLOUD, "gguf", "juapi", "nowcoding", "openai", "cehwa") or is_external_api(provider))
              and isinstance(model, str) and CHANNEL_MODEL_ID.fullmatch(model), "生成模型记录无效")
        if row not in models:
            models.append(row)
    return models


def _automatic_profile(profile, catalog, generators, cloud_allowed, repair=False):
    configured = profile["level"]
    check(configured < 4, "R4 需人工授权，未发起后台审核")
    policy = copy.deepcopy(profile["policy"])
    policy["network"]["cloud"] &= cloud_allowed
    policy["cost"].update(allowMetered=False, maxUSD=0.0)
    floor = profile["config"]["floors"][profile["config"]["mode"]]
    pins = _resolved_pins(profile, catalog)

    def allowed(model, role, level):
        provider = model["provider"]
        local = provider in ("local", "gguf") and model["billing"] == "local"
        subscription = (provider in ("step-plan", *SUBSCRIPTION_PEERS)
                        and model["billing"] == "subscription" and policy["network"]["cloud"])
        external = is_external_api(provider) and custom_enabled(policy)
        if not (local or subscription or external) or not all(distinct_generator(model, row) for row in generators):
            return False
        settings = profile["config"]["roles"][role]
        if provider != "local" and not {"snapshot", "evidence"} <= set(settings["permissions"]):
            return False
        try:
            effort(settings, model, level)
        except Stop:
            return False
        return True

    for level in (configured, 1) if configured > 1 and not repair else (configured,):
        if level < floor:
            continue
        policy["workflow"]["reviews"] = 1 if level == 1 else 2
        candidates = {role: [model for model in pins[role] if allowed(model, role, level)]
                      if role in REVIEWERS else pins[role] for role in ROLES}
        try:
            resolved = policy_candidates(candidates, level, policy)
        except Stop:
            continue
        return dict(profile, level=level, policy=policy, config=_configuration(policy), resolved=resolved)
    raise Stop("后台审核缺少已授权且独立的审核模型")


def direct_run(api, args, *, work_intent=False, answer_intent=False, automatic=False):
    store = api.s
    key = args.get("key")
    check(isinstance(key, str) and re.fullmatch(r"[0-9a-f]{64}", key), "直接审核请求标识无效")
    repair = automatic and args.get("repair") is True
    if automatic:
        fields = {"text", "key", "conversation", "profile", "answer", "generators"}
        if repair:
            fields |= {"repair", "worker", "effort"}
        check(set(args) - {"id"} == fields, "后台审核只接受最终回复、审核目标和实际工作模型")
    run_kind = (AUTOMATIC_RUN_PREFIX if automatic else RUN_PREFIX) + key
    with store.lock:
        check(api.mode() in FORMATS, "普通审核入口不接受保密任务")
        if existing := store.head(run_kind):
            task = store.task(existing["task"])
            if automatic:
                check(isinstance(args["conversation"], str)
                      and task["contract"]["thread"].lower() == args["conversation"].lower(),
                      "审核任务属于另一条 Codex 对话")
            return _task_receipt(task, reused=True)
        profile = read_profile(api, route_id=args.get("id", MODEL_ID))
        check(profile["enabled"] and profile["revision"], "审核模型尚未发布，请先在 SIGNAL 中启用")
        revision = args.get("profile")
        cloud_allowed = profile["policy"]["network"]["cloud"]
        if automatic and profile["revision"] != revision:
            check(isinstance(revision, str) and re.fullmatch(r"[0-9a-f]{64}", revision), "后台审核版本无效")
            archived = _read(model_root() / "history" / (revision + ".json"))
            check(archived["enabled"] and archived["revision"] == revision and archived["id"] == profile["id"],
                  "本轮固定的后台审核版本已不可用")
            profile = archived
        check(revision == profile["revision"], "审核模型刚刚更新，请重新发送本轮请求")
        check(profile["enabled"] and api.mode() == profile["mode"], "请先切换到审核模型的 " + profile["mode"] + " 模式")
        generators = _generators(args)
        if automatic:
            check(len(args["generators"]) == len(generators) == 1, "后台审核需要唯一的实际工作模型")
        text = safe_text(args.get("text"), 24000, "审核需求").strip()
        command = WORK_PREFIX.match(text)
        if command and args.get("workProtocol") != 1:
            raise Stop("当前 Codex 连接使用旧版 Team。请通过新版 Team 重开后再执行并审核")
        check(not work_intent or command, "请在对话开头输入「执行并审核：」")
        work = command if work_intent else None
        if work:
            check(profile.get("workConfigured"), "请在 Token·Bridge 选择工作模型并更新到 Codex")
            check(args.get("selection") == "explicit", "执行并审核须明确指定当前工作区内的现有文本文件")
            text = safe_text(text[work.end():], 24000, "执行目标")
        clean = {}
        if answer_intent:
            check(not work_intent and not {"cwd", "files", "selection"}.intersection(args), "对话文本与文件选区须分别提交")
            check(isinstance(args.get("conversation"), str) and re.fullmatch(
                r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", args["conversation"]), "无法核对原对话标识")
            clean["审核文本.md"] = safe_text(args.get("answer"), 24000 if repair else 8000, "审核文本")
            launch = {"selection": "answer", "answerDigest": hashlib.sha256(clean["审核文本.md"].encode()).hexdigest()}
        else:
            cwd = args.get("cwd")
            check(isinstance(cwd, str) and cwd, "无法确认当前 Codex 工作区")
            root = context.ordinary(cwd)
            check(root.is_dir(), "当前 Codex 工作区不存在")
            files = args.get("files")
            check(isinstance(files, dict) and 1 <= len(files) <= 24, "当前选区没有可审核文本")
            selection = args.get("selection", "explicit")
            check(selection in ("explicit", "git"), "不支持的文件选区")
            for name, value in files.items():
                name = target_name(name)
                value = safe_text(value, 96000, "审核文件", True)
                try:
                    contents = read_file(root, name)
                except OSError:
                    raise Stop("选区文件不可读：" + name) from None
                check(contents == value.encode(), "选区文件已变化：" + name)
                clean[name] = value
            launch = {"workspace": str(root), "selection": selection}
        baseline = {name: hashlib.sha256(value.encode()).hexdigest() for name, value in clean.items()}
        if work:
            checks = [{"file": name, "type": {".py": "pythonSyntax", ".json": "json"}.get(Path(name).suffix.lower(), "text")}
                      for name in clean]
        elif repair:
            checks = [{"file": "审核文本.md", "type": "text"}]
        else:
            checks = [{"file": name, "type": "sha256", "value": sha} for name, sha in baseline.items()]
        catalog = None
        if automatic:
            configured = profile["level"]
            check(configured < 4, "R4 需人工授权，未发起后台审核")
            catalog = api.catalog(profile["mode"])
            profile = _automatic_profile(profile, catalog, generators, cloud_allowed, repair)
            launch.update(automatic=True, configuredLevel=configured)
            if repair:
                check(profile.get("workConfigured"), "请先发布工作模型")
                selected = args["worker"]
                check(isinstance(selected, dict) and set(selected) == {"provider", "id"}, "返工模型标识无效")
                candidates = profile["resolved"]
                writer = next((m for role in WORKERS for m in candidates[role]
                               if all(m[k] == selected[k] for k in selected)), None)
                check(writer and writer["provider"] == generators[0]["provider"] and
                      (writer["id"] == generators[0]["model"] or
                       writer["provider"] == "gguf" and "signal/local/" + writer["family"] == generators[0]["model"]),
                      "返工须使用本轮已固定的工作模型")
                check(writer["billing"] in ("local", "subscription", "custom"), "后台返工未获此付费渠道授权")
                if writer["provider"] not in ("gguf", "local"):
                    check(profile["policy"]["network"]["cloud"], "当前策略禁止联机返工")
                if is_external_api(writer["provider"]):
                    check(custom_enabled(profile["policy"]), "当前策略未授权此自定义渠道")
                launch["repair"] = True
        title = "Codex 后台审核" if automatic else ("Codex 回复审核" if answer_intent else
                                                  ("Codex 执行并审核" if work else "Codex 直接审核"))
        contract = {"title": title, "goal": text, "files": clean, "checks": checks,
                    "risk": 1, "level": profile["level"], "thread": args.get("conversation", "")}
        capsule = {"requirements": [text],
                   "authorizations": ["只在独立快照中提出修改" if work or repair else "只读审核选区", "使用已发布的模型和预算"],
                   "prohibitions": ["修改原项目", "发送完整 Codex 对话", "自动采用成果"],
                   "decisions": ["变更归属未经证实", "SHA-256 只验证选区基线。"],
                   "rejected": [], "acceptance": ["每项问题须附级别、位置、复现步骤和证据编号"]}
        launch.update(profile=profile["revision"], model=profile["id"])
        if work:
            launch.update(work=True, baseline=baseline)
        binding = {"directReview": launch}
        if generators:
            binding["reviewGenerators"] = generators
        payload = {"contract": contract, "capsule": capsule, "runMode": profile["mode"],
                   "mode": profile["config"]["mode"]}

        def prepare(task):
            check(task["level"] == profile["level"], "本轮风险高于已发布审核等级，请发布 R4 审核模型后重试")
            if generators:
                pins = task["pins"]
                for role in REVIEWERS:
                    pins[role] = [m for m in pins[role] if all(distinct_generator(m, source) for source in generators)]
                check(pins["L3"] and (task["level"] == 1 or pins["L4"]), "当前候选与生成模型重合，或缺少可验证的独立审核者")
                task["pins"] = policy_candidates(pins, task["level"], profile["policy"])
            if work:
                for role in WORKERS:
                    task["pins"][role] = [m for m in task["pins"][role] if
                                          (m["provider"] != "deepseek" or _paid(profile["policy"])) and
                                          (not is_external_api(m["provider"]) or custom_enabled(profile["policy"]))]
                workers = task["pins"]["L2"]
                check(workers and _identity(workers[0]) == _identity(profile["resolved"]["L2"][0]),
                      "已发布的主工作模型已离开目录，请更新到 Codex")
                settings = task["config"]["roles"]["L2"]
                selected = args.get("effort")
                if selected is not None:
                    check(isinstance(selected, str) and selected in EFFORT, "本轮工作模型推理档位无效")
                    if selected != "none" or workers[0]["efforts"]:
                        check(selected in workers[0]["efforts"], "本轮推理档位不受工作模型支持")
                        effort(settings, workers[0], task["level"], selected)
                        task["overrides"]["L2"] = selected
                        task["pins"]["L2"] = [m for m in workers if selected in m["efforts"]]
                        launch["effort"] = selected
                task["stage"] = "L2"
            else:
                if repair:
                    store.event(task["id"], "成稿回执", {"role": "L2", "model": writer["id"],
                                "provider": writer["provider"], "snapshot": task["snapshot"]})
                api.e.begin_review(task)
            if repair:
                task["pins"]["L2"] = [writer]
                task["pins"]["L2B"] = []
                requested = args["effort"]
                if isinstance(requested, str) and requested in writer["efforts"]:
                    effort(task["config"]["roles"]["L2"], writer, task["level"], requested)
                    task["overrides"]["L2"] = requested
            roles = (*WORKERS, *REVIEWERS) if work or repair else REVIEWERS
            task["allowed"] = sorted({m["provider"] for role in roles for m in task["pins"][role]
                                      if m["provider"] != "local"})
            if work:
                api.e.guard_work_review(task, workers[0])
            # 选择、冻结与去重共用一个事务，服务重启不重复提交。
            store.version(run_kind, {"task": task["id"]})
            if task["state"] == "draft":
                api.e.messages(task, task["stage"])
                official_work = work and any(m["provider"] == OFFICIAL for role in WORKERS for m in task["pins"][role])
                if "deepseek" not in task["allowed"] and not official_work and task["level"] < 4:
                    task["state"] = "ready"
                else:
                    task["error"] = "请在审核浮窗确认本轮渠道授权"
            event = {key: value for key, value in launch.items() if key not in ("workspace", "baseline", "answerDigest")}
            if automatic:
                store.event(task["id"], "Codex 后台审核", dict(event, level=task["level"]))
            else:
                store.event(task["id"], "Codex 执行并审核" if work else "直接审核", event)

        ident = api.create(payload, binding, profile=profile, prepare=prepare, catalog=catalog)["id"]
        return _task_receipt(store.task(ident), reused=False)


def _task_receipt(task, *, reused):
    receipt = {"id": task["id"], "state": task["state"], "reused": reused}
    if task["directReview"].get("automatic"):
        receipt.update(level=task["level"], configuredLevel=task["directReview"]["configuredLevel"])
    return receipt


def invalidate_changed(store, task):
    if task["state"] in ("complete", "final_approval", "blocked") and not task.get("reviewStale") and not baseline_matches(task):
        with store.tx():
            task.update(state="blocked", reviews={}, evidence=[], reviewStale=True,
                        error="选区内容已变化。请在 Codex 重新审核")
            store.save(task)
            store.event(task["id"], "审核失效", {"snapshot": task["snapshot"]})


def result(store, ident, wait=0, conversation=None):
    deadline = time.monotonic() + integer(wait, 0, 20, "审核等待时间")
    while True:
        with store.lock:
            task = store.task(ident)
            check(task.get("directReview"), "该任务不是 Codex 直接审核")
            if conversation is not None:
                thread = task["contract"]["thread"]
                check(isinstance(conversation, str) and thread and conversation.lower() == thread.lower(),
                      "审核任务属于另一条 Codex 对话")
            if task["state"] not in ("ready", "running") or time.monotonic() >= deadline:
                invalidate_changed(store, task)
                view = store.view(task)
                run = task["directReview"]
                response = {k: view[k] for k in ("id", "state", "stage", "level", "snapshot", "error",
                                                "reviews", "evidence", "rework", "calls", "totals", "conflict", "reviewHistory")} | {
                    "profile": run["profile"], "files": view["fileNames"], "conversation": view["thread"],
                    "selection": run.get("selection", "explicit")}
                if run.get("automatic"):
                    response.update(automatic=True, configuredLevel=run["configuredLevel"])
                if run.get("repair") and task["state"] == "complete" and task["rework"]:
                    response["answer"] = store.files(task)["审核文本.md"]
                if run.get("work"):
                    response["work"] = True
                    if task["state"] == "complete":
                        response["proposedFiles"] = {name: value for name, value in store.files(task).items()
                                                     if value != task["contract"]["files"][name]}
                return response
        time.sleep(min(0.35, max(0, deadline - time.monotonic())))
