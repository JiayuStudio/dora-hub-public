"""Install user-selected extensions in one public Codex profile. No bundled services."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import uuid
from urllib.parse import urlsplit


NAME = re.compile(r"[A-Za-z0-9_-]{1,80}\Z")
START = "# Dora Hub Public MCP "
END = "# End Dora Hub Public MCP "
def check(value, message):
    if not value:
        raise ValueError(message)


def ensure_directory(path):
    check(path == path.resolve(), "资料目录指向了其他位置。")
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    check(path.is_dir(), "资料路径不是目录。")


def regular(path):
    if path.exists() or path.is_symlink():
        info = path.lstat()
        check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "配置须为独立的普通文件。")


def read_config(profile):
    path = profile / "config.toml"
    regular(path)
    return path.read_text() if path.is_file() else ""


def write_config(profile, data):
    with tempfile.NamedTemporaryFile(mode="w", dir=profile, delete=False, encoding="utf-8") as out:
        tmp = Path(out.name)
        try:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
            os.replace(tmp, profile / "config.toml")
        finally:
            if tmp.exists():
                tmp.unlink()


def sections(config):
    """Ranges include only sections explicitly installed by this application."""
    active = None
    result = {}
    cursor = 0
    for line in config.splitlines(keepends=True):
        marker = line.strip()
        if marker.startswith(START):
            name = marker[len(START):]
            check(active is None and NAME.fullmatch(name) and name not in result, "MCP 配置标记冲突，请检查 config.toml。")
            active = (name, cursor)
        elif marker.startswith(END):
            check(active and active[0] == marker[len(END):], "MCP 配置标记不完整。")
            result[active[0]] = (active[1], cursor + len(line))
            active = None
        cursor += len(line)
    check(active is None, "MCP 配置标记不完整。")
    return result


def string(value):
    check(isinstance(value, str) and not any(ord(ch) < 32 for ch in value), "配置字段必须是单行文字。")
    return json.dumps(value, ensure_ascii=False)


def toml_map(value):
    check(isinstance(value, dict), "环境变量或请求头须为键值表。")
    return "{ " + ", ".join(string(k) + " = " + string(v) for k, v in value.items()) + " }"


def server_block(name, server):
    check(NAME.fullmatch(name) and isinstance(server, dict), "MCP 名称可使用字母、数字、短横线或下划线。")
    check(("command" in server) != ("url" in server), "请选择 stdio 命令或 HTTP 地址。")
    mapped = {}
    if "command" in server:
        check(isinstance(server["command"], str) and server["command"].strip(), "缺少可执行命令。")
        allowed = {"type", "command", "args", "env", "cwd"}
        check(server.get("type", "stdio") == "stdio", "命令仅支持 stdio。")
        for key in ("command", "cwd"):
            if key in server:
                mapped[key] = string(server[key])
        if "args" in server:
            check(isinstance(server["args"], list), "args 须为列表。")
            mapped["args"] = "[" + ", ".join(string(v) for v in server["args"]) + "]"
        if "env" in server:
            mapped["env"] = toml_map(server["env"])
    else:
        allowed = {"url", "type", "headers", "http_headers", "env_http_headers", "bearer_token_env_var"}
        check(server.get("type", "http") in ("http", "streamable-http", "streamableHttp"), "仅支持 Streamable HTTP。")
        url = urlsplit(server["url"])
        check(url.hostname and url.scheme in ("http", "https") and not url.username and not url.password,
              "请输入 HTTP(S) MCP 地址，认证可使用 headers 或 bearer_token_env_var。")
        mapped["url"] = string(server["url"])
        check(not ("headers" in server and "http_headers" in server), "headers 与 http_headers 只能填写一项。")
        for key in ("headers", "http_headers", "env_http_headers"):
            if key in server:
                mapped["http_headers" if key == "headers" else key] = toml_map(server[key])
        if "bearer_token_env_var" in server:
            mapped["bearer_token_env_var"] = string(server["bearer_token_env_var"])
    check(not set(server) - allowed, "此 MCP 含未支持字段，请使用 stdio 或 Streamable HTTP 标准配置。")
    return "\n".join([START + name, '[mcp_servers.' + string(name) + ']',
                     *(key + " = " + value for key, value in mapped.items()), END + name, ""])


def import_mcp(profile, source):
    data = json.loads(source.read_text())
    check(isinstance(data, dict), "配置须为 JSON 对象。")
    items = data.get("mcpServers", data.get("mcp_servers"))
    check(isinstance(items, dict) and items, "缺少 mcpServers 字典。")
    config = read_config(profile)
    managed = sections(config)
    additions = []
    for name, server in items.items():
        block = server_block(name, server)
        # Codex supports both quoted keys and dotted table declarations.
        quoted = r"(?:[\"']" + re.escape(name) + r"[\"']|" + re.escape(name) + ")"
        conflict = re.search(r"(?m)^\s*(?:\[\s*)?mcp_servers\s*\.\s*" + quoted + r"\s*[.\]=]", config)
        check(name not in managed and not conflict, "同名 MCP 已存在：" + name)
        additions.append(block)
    write_config(profile, config.rstrip("\n") + "\n\n" + "\n".join(additions))


def skill_directory(profile):
    return profile / "skills"


def import_skill(profile, source):
    check(source.is_dir() and not source.is_symlink(), "请选择含 SKILL.md 的技能目录。")
    source = source.resolve()
    dest_root = skill_directory(profile)
    check(source != profile and source not in profile.parents and profile not in source.parents, "请选择资料目录外的源文件夹。")
    ensure_directory(dest_root)
    for node in (source, *source.rglob("*")):
        mode = node.lstat().st_mode
        check(stat.S_ISREG(mode) or stat.S_ISDIR(mode), "技能目录须只包含文件和文件夹。")
    manifest = source / "SKILL.md"
    check(manifest.is_file(), "选定目录中缺少 SKILL.md。")
    raw = manifest.read_text()
    parts = re.split(r"(?m)^---[ \t]*\r?$", raw, maxsplit=2)
    check(len(parts) == 3 and not parts[0].strip(), "SKILL.md 缺少 YAML 文档头。")
    match = re.search(r"(?m)^name:\s*[\"']?([a-z0-9][a-z0-9-]{0,63})[\"']?\s*$", parts[1])
    check(match and re.search(r"(?m)^description:[ \t]*\S", parts[1]), "技能须含 name（小写字母、数字和短横线）及 description。")
    name = match.group(1)
    check(not name.endswith("-") and "--" not in name, "技能名称不能以短横线结尾或含连续短横线。")
    dest = dest_root / name
    check(not dest.exists() and not dest.is_symlink(), "同名技能已存在：" + name)
    with tempfile.TemporaryDirectory(dir=profile) as staging:
        incoming = Path(staging) / name
        shutil.copytree(source, incoming)
        incoming.rename(dest)


def inventory(profile):
    blocks = sections(read_config(profile))
    root = skill_directory(profile)
    check(not root.is_symlink(), "技能目录不允许链接到其他资料。")
    skills = sorted(p.name for p in root.iterdir() if NAME.fullmatch(p.name) and not p.is_symlink() and
                    (p / "SKILL.md").is_file()) if root.is_dir() else []
    return {"services": sorted(blocks), "skills": skills}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--library", required=True, type=Path)
    parser.add_argument("--profile", choices=["primary", "side"], required=True)
    parser.add_argument("action", choices=["status", "import-mcp", "remove-mcp", "import-skill", "remove-skill"])
    parser.add_argument("value", nargs="?")
    args = parser.parse_args()
    os.umask(0o077)
    base = args.library.resolve()
    profile = base / ("home/.codex" if args.profile == "primary" else "Side/home/.codex")
    ensure_directory(profile)
    lock_path = profile / ".dora-extensions.lock"
    regular(lock_path)
    with lock_path.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        config_file = profile / "config.toml"
        regular(config_file)
        if not config_file.exists():
            try:
                with config_file.open("x") as output:
                    output.write('cli_auth_credentials_store = "file"\nmcp_oauth_credentials_store = "file"\n'
                                 'skills.bundled.enabled = false\n')
                    if args.profile == "side":
                        output.write('sandbox_mode = "workspace-write"\n')
            except FileExistsError:
                pass
        if args.action.startswith("import-"):
            check(args.value, "请选择导入内容。")
            if args.action == "import-mcp":
                import_mcp(profile, Path(args.value))
            else:
                import_skill(profile, Path(args.value))
        elif args.action.startswith("remove-"):
            name = args.value or ""
            check(NAME.fullmatch(name), "请选择已导入项目。")
            if args.action == "remove-mcp":
                config = read_config(profile)
                ranges = sections(config)
                check(name in ranges, "未找到该 MCP。")
                start, end = ranges[name]
                write_config(profile, config[:start] + config[end:])
            else:
                check(name in inventory(profile)["skills"], "未找到该技能。")
                archive = profile / ".dora-removed-skills"
                ensure_directory(archive)
                (skill_directory(profile) / name).rename(archive / (name + "-" + uuid.uuid4().hex))
        print(json.dumps(inventory(profile), ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError) as exc:
        print(json.dumps({"error": str(exc)}, ensure_ascii=False))
        sys.exit(1)
