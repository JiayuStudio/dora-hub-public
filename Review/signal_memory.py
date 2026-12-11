import hashlib
import http.client
import json
import os
import re
import stat
from pathlib import Path
from urllib.parse import unquote, urlencode, urlsplit

from policy import Stop, check, safe_text
from public_paths import LIBRARY

CONFIGURATION = LIBRARY / "openviking-connections/main.json"
MAX_REFERENCE = 4096


def source_uri(value, scopes=None):
    check(isinstance(value, str) and 10 < len(value.encode()) <= 1500 and not any(ord(c) < 32 or ord(c) == 127 for c in value), "OpenViking 来源地址无效")
    uri = urlsplit(value)
    check(uri.scheme == "viking" and not uri.query and not uri.fragment and not uri.username and
          (value.startswith("viking://resources/") or re.match(r"^viking://user/[A-Za-z0-9_.-]+/(memories|resources)/", value)), "该来源不在已授权的 OpenViking 归档范围")
    names = [unquote(x) for x in uri.path[1:].split("/")]
    check(all(name and name not in (".", "..") and not any(c in name for c in ("/", "\\", "%"))
              and not any(ord(c) < 32 or ord(c) == 127 for c in name) for name in names), "OpenViking 来源路径无效")
    check(scopes is None or any(value.startswith(root + "/") for root in scopes), "该来源不在此连接的归档范围")
    return value


class MemoryHTTPError(Stop):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class MemoryClient:
    def __init__(self, configuration=CONFIGURATION, port=None, timeout=14):
        self.configuration = configuration
        self.expected_port = port
        self.port = None
        self.user = None
        self.key = None
        self.timeout = timeout

    def _key(self):
        if self.key is not None:
            return self.key
        try:
            with os.fdopen(os.open(self.configuration, os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as file:
                info = os.fstat(file.fileno())
                check(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_mode & 0o077 == 0,
                      "OpenViking 归档凭据的所有权或权限无效")
                cfg = json.loads(file.read(16384))
        except FileNotFoundError:
            raise Stop("尚未配置 OpenViking 的既有归档访问") from None
        except (OSError, ValueError):
            raise Stop("无法读取 OpenViking 归档配置") from None
        check(isinstance(cfg, dict), "OpenViking 连接配置无效")
        try:
            addr = urlsplit(cfg.get("url", ""))
            port = addr.port
        except (TypeError, ValueError):
            raise Stop("OpenViking 回环地址无效") from None
        check(addr.scheme == "http" and addr.hostname == "127.0.0.1" and port and not addr.username and not addr.password
              and not addr.query and not addr.fragment and addr.path in ("", "/")
              and self.expected_port in (None, port), "OpenViking 归档配置必须使用指定的本机回环地址")
        self.port = port
        key = cfg.get("api_key")
        check(isinstance(key, str) and re.fullmatch(r"[\x21-\x7e]{1,1024}", key), "OpenViking 归档凭据格式无效")
        self.key = key
        return key

    def _request(self, path, *, key=None, body=None):
        # HTTPConnection 直接访问 IPv4 回环，无代理和跳转处理。
        check(self.port is not None, "尚未选择 OpenViking 连接")
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=self.timeout)
        headers = {"Accept": "application/json"}
        if key is not None:
            headers["X-API-Key"] = key
        try:
            if body is not None:
                headers["Content-Type"] = "application/json"
                conn.request("POST", path, json.dumps(body, ensure_ascii=False).encode(), headers)
            else:
                conn.request("GET", path, headers=headers)
            response = conn.getresponse()
            if response.status in (401, 403):
                raise Stop("OpenViking 归档身份未获授权")
            if 300 <= response.status < 400:
                raise Stop("OpenViking 响应重定向，已停止本次请求")
            if response.status == 503:
                raise MemoryHTTPError(response.status, "OpenViking 依赖暂不可用")
            if response.status != 200:
                raise MemoryHTTPError(response.status, f"OpenViking 请求失败（HTTP {response.status}）")
            data = response.read(262145)
            check(len(data) <= 262144, "OpenViking 回执过大，请缩小选区")
        except (OSError, http.client.HTTPException):
            raise Stop("本机 OpenViking 连接失败或超时") from None
        finally:
            conn.close()
        try:
            obj = json.loads(data)
        except (ValueError, UnicodeError):
            raise Stop("OpenViking 回执格式无效") from None
        check(isinstance(obj, dict), "OpenViking 回执格式无效")
        return obj

    def _result(self, path, key, body=None):
        reply = self._request(path, key=key, body=body)
        check(reply.get("status") == "ok" and reply.get("result") is not None, "OpenViking 未返回有效结果")
        return reply["result"]

    def _archive(self):
        key = self._key()
        status = self._request("/health", key=key)
        user = status.get("user_id")
        check(status.get("auth_mode") == "api_key" and status.get("role") == "user"
              and isinstance(user, str) and user not in (".", "..") and re.fullmatch(r"[A-Za-z0-9_.-]{1,128}", user),
              "OpenViking 需要可识别用户的归档 API Key")
        self.user = user
        return key

    @property
    def resources(self):
        return ("viking://resources", f"viking://user/{self.user}/resources")

    @property
    def memories(self):
        return f"viking://user/{self.user}/memories"

    def status(self):
        version = ""
        try:
            self._key()
            health = self._request("/health")
            reported = health.get("version")
            check(isinstance(reported, str) and re.fullmatch(r"[\w.+-]{1,32}", reported), "无法确认 OpenViking 服务版本")
            version = reported
            check(health.get("healthy") is True and health.get("auth_mode") == "api_key", "OpenViking 服务须使用 API Key 授权")
            self._archive()
            check(self._request("/ready").get("status") == "ready", "OpenViking 依赖尚未就绪")
            return {"ready": True, "version": version}
        except Stop as error:
            return {"ready": False, "version": version, "message": str(error)}

    def search(self, query):
        query = safe_text(query, 1000, "OpenViking 检索词").strip()
        key = self._archive()
        result = self._result("/api/v1/search/find", key, {"query": query, "target_uri": [*self.resources, self.memories], "limit": 8})
        check(isinstance(result, dict), "OpenViking 检索回执格式无效")
        items = {}
        for roots, kind in ((self.resources, "resources"), ((self.memories,), "memories")):
            rows = result.get(kind, [])
            check(isinstance(rows, list), "OpenViking 检索条目格式无效")
            for row in rows[:8]:
                if not isinstance(row, dict):
                    continue
                try:
                    uri = source_uri(row.get("uri"))
                except (Stop, ValueError):
                    continue
                if (any(uri.startswith(root + "/") for root in roots)
                        and row.get("is_leaf", True) is not False
                        and (row.get("level") in (None, 2) or "." in uri.rsplit("/",1)[-1])):
                    items[uri] = {"uri": uri, "title": unquote(uri.rsplit("/", 1)[-1])}
        return {"items": list(items.values())}

    def read(self, uri):
        source_uri(uri)
        key = self._archive()
        uri = source_uri(uri, (*self.resources, self.memories))
        query = urlencode({"uri": uri, "offset": 0, "limit": 120})
        result = self._result("/api/v1/content/read?" + query, key)
        if isinstance(result, dict):
            result = result.get("content")
        check(isinstance(result, str), "OpenViking 未返回原文")
        text = result.encode()[:MAX_REFERENCE].decode(errors="ignore")
        safe_text(text, MAX_REFERENCE, "OpenViking 引用片段")
        return {"uri": uri, "title": unquote(uri.rsplit("/", 1)[-1]), "text": text,
                "digest": hashlib.sha256(text.encode()).hexdigest()}
