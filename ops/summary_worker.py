#!/usr/bin/env python3
"""NewsNow AI 总结 worker（懒汉式）：消费 jobs/ 队列 -> 抓网页提取正文(trafilatura) -> Kilo 总结 -> 写 summaries/<key>.json。

单进程顺序消费，systemd 常驻。任务文件在开始处理时即删除：
若中途崩溃，状态回到 none，用户可重新触发，不会卡死在 pending。

URL 策略（与 server/utils/summary.ts 保持一致，纵深防御，不信任 job 文件）：
- 默认只抓取站点来源注册表内的域名（shared/sources.json + shared/pre-sources.ts），可用
  SUMMARY_ALLOWED_HOSTS 追加；只有显式设置 SUMMARY_ALLOW_ANY_PUBLIC_URL=1 才允许任意公网 URL。
- 始终拒绝非 http/https、userinfo、超长 URL、非允许端口；DNS 解析后所有地址都必须是公网 IP，
  拒绝私有/环回/链路本地/唯一本地/多播/保留/云元数据地址；每跳重定向重新校验，最多 3 跳。
- 解析后直接连接已校验的 IP（HTTPS 仍用原始域名做 SNI/证书校验），避免 DNS rebinding。
"""
import glob
import hashlib
import http.client
import ipaddress
import json
import os
import re
import socket
import subprocess
import time
import traceback
from collections import namedtuple
from datetime import datetime, timedelta, timezone
from urllib.parse import urljoin, urlsplit

BASE = "/opt/newsnow-data"
JOBS = os.path.join(BASE, "jobs")
SUMMARIES = os.path.join(BASE, "summaries")
CST = timezone(timedelta(hours=8))
POLL_SEC = 2
FETCH_TIMEOUT = 25
KILO_TIMEOUT = 300


def _env_int(name, default, minimum=0):
    try:
        value = int(os.environ.get(name, ""))
    except (TypeError, ValueError):
        return default
    return value if value >= minimum else default


MAX_HTML = _env_int("SUMMARY_MAX_HTML_BYTES", 3 * 1024 * 1024, 1)
MAX_URL_LENGTH = _env_int("SUMMARY_MAX_URL_LENGTH", 2048, 1)
MAX_REDIRECTS = _env_int("SUMMARY_MAX_REDIRECTS", 3, 0)
PROMPT_ARTICLE_CHARS = _env_int("SUMMARY_PROMPT_ARTICLE_CHARS", 6000, 1)
# 只保留有限原文摘录；设为 0 则完全不存原文，只存摘要
STORE_ARTICLE_CHARS = _env_int("SUMMARY_STORE_ARTICLE_CHARS", 1200, 0)
FETCH_TIMEOUT = _env_int("SUMMARY_FETCH_TIMEOUT", FETCH_TIMEOUT, 1)
# 总结结构版本：库里版本低于此值时，接口判定为过期并触发重新生成
SCHEMA_VERSION = 3

DEFAULT_UA = "Mozilla/5.0 (compatible; newsnow-ai/1.0)"
REDLIB_HOSTS = ("redlib.tiekoetter.com",)
SECOND_LEVEL_SUFFIXES = {
    "ac.cn", "ac.uk", "co.in", "co.jp", "co.kr", "co.nz", "co.uk",
    "com.au", "com.br", "com.cn", "com.hk", "com.sg", "com.tw",
    "edu.cn", "gov.cn", "ne.jp", "net.au", "net.cn", "net.nz",
    "org.au", "org.cn", "org.uk",
}
REDIRECT_STATUSES = {301, 302, 303, 307, 308}
NAT64_PREFIX = ipaddress.ip_network("64:ff9b::/96")
NAT64_LOCAL = ipaddress.ip_network("64:ff9b:1::/48")

ValidatedURL = namedtuple("ValidatedURL", "url parts host port ip addresses")


class UrlRejected(ValueError):
    def __init__(self, reason, host=None):
        super().__init__(reason)
        self.reason = reason
        self.host = host


class FetchError(RuntimeError):
    pass


def log(msg):
    print(f"{datetime.now(CST).isoformat()} {msg}", flush=True)


def _env_bool(name):
    return os.environ.get(name, "").strip().lower() in ("1", "true", "yes", "on")


def _url_hash(url):
    return hashlib.sha1(str(url).encode("utf-8", "replace")).hexdigest()[:12]


def _normalize_host(host):
    if not host:
        return ""
    host = host.strip().lower().rstrip(".")
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    if len(host) > 253 or re.search(r"[\s\x00-\x1f\x7f]", host) or "%" in host or host.startswith(".") or ".." in host:
        raise UrlRejected("invalid_host", host)
    try:
        host = host.encode("idna").decode("ascii")
    except UnicodeError:
        raise UrlRejected("invalid_host", host)
    return host


def _ip_address(host):
    try:
        return ipaddress.ip_address(host)
    except ValueError:
        return None


def is_safe_ip(value):
    try:
        ip = ipaddress.ip_address(str(value).split("%", 1)[0])
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address):
        if ip.ipv4_mapped is not None:
            ip = ip.ipv4_mapped
        elif int(ip) < 2**32:  # IPv4-compatible ::/96
            return False
        elif ip in NAT64_PREFIX:
            return is_safe_ip(str(ipaddress.IPv4Address(int(ip) & 0xFFFFFFFF)))
        elif ip in NAT64_LOCAL:
            return False
    return ip.is_global and not ip.is_multicast


def _add_host_variants(target, value):
    if not value:
        return
    value = str(value).strip()
    if "://" in value:
        try:
            value = urlsplit(value).hostname or ""
        except ValueError:
            return
    else:
        value = value.split("/", 1)[0]
    try:
        host = _normalize_host(value)
    except UrlRejected:
        return
    if not host or _ip_address(host) is not None:
        return
    target.add(host)
    labels = host.split(".")
    if len(labels) < 2:
        return
    if labels[0] == "www" and len(labels) > 2:
        target.add(".".join(labels[1:]))
    last2 = ".".join(labels[-2:])
    if last2 in SECOND_LEVEL_SUFFIXES and len(labels) >= 3:
        target.add(".".join(labels[-3:]))
    else:
        target.add(last2)


def _registry_paths():
    env = os.environ.get("SUMMARY_SOURCES_JSON", "").strip()
    if env:
        return [p.strip() for p in env.split(",") if p.strip()]
    here = os.path.dirname(os.path.abspath(__file__))
    return [
        os.path.join(here, "..", "shared", "sources.json"),
        os.path.join(here, "..", "shared", "pre-sources.ts"),
        # The host worker often runs from /opt/newsnow-data, where ../shared
        # resolves to /opt/shared. Keep the production registry path explicit.
        "/opt/newsnow/shared/sources.json",
        "/opt/newsnow/shared/pre-sources.ts",
        "/opt/laizheli/shared/sources.json",
        "/opt/laizheli/shared/pre-sources.ts",
    ]


def load_allowed_hosts(extra=()):
    hosts = set()
    for path in _registry_paths():
        try:
            with open(path, encoding="utf-8") as f:
                text = f.read()
        except OSError:
            continue
        if path.endswith(".json"):
            try:
                data = json.loads(text)
            except ValueError:
                continue
            if isinstance(data, dict):
                for value in data.values():
                    if isinstance(value, dict):
                        _add_host_variants(hosts, value.get("home"))
        else:
            for url in re.findall(r"""\bhome\s*:\s*['"]([^'"]+)['"]""", text):
                _add_host_variants(hosts, url)
    for token in re.split(r"[,\s]+", os.environ.get("SUMMARY_ALLOWED_HOSTS", "")):
        _add_host_variants(hosts, token)
    for value in extra:
        _add_host_variants(hosts, value)
    return hosts


def _host_allowed(host, allowed):
    if host in allowed:
        return True
    return any(host.endswith("." + base) for base in allowed)


def _allowed_ports():
    raw = os.environ.get("SUMMARY_ALLOWED_PORTS", "80,443")
    ports = set()
    for token in re.split(r"[,\s]+", raw):
        try:
            port = int(token)
        except ValueError:
            continue
        if 0 < port < 65536:
            ports.add(port)
    return ports or {80, 443}


def _blocked_hostname(host):
    return (
        host == "localhost"
        or host.endswith(".localhost")
        or host.endswith(".local")
        or host.endswith(".internal")
        or host.endswith(".home.arpa")
        or "." not in host
    )


def _resolve(host, port):
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError) as e:
        raise UrlRejected("dns_lookup_failed", host) from e
    addresses = []
    for info in infos:
        addr = str(info[4][0]).split("%", 1)[0]
        if addr and addr not in addresses:
            addresses.append(addr)
    return addresses


def validate_url(url, extra_allowed_hosts=()):
    if not isinstance(url, str) or not url:
        raise UrlRejected("empty")
    if len(url) > MAX_URL_LENGTH:
        raise UrlRejected("too_long")
    try:
        parts = urlsplit(url)
        raw_host = parts.hostname
    except ValueError as e:
        raise UrlRejected("parse") from e
    scheme = parts.scheme.lower()
    if scheme not in ("http", "https"):
        raise UrlRejected("scheme", raw_host)
    host = _normalize_host(raw_host)
    if parts.username is not None or parts.password is not None or "@" in parts.netloc:
        raise UrlRejected("userinfo", host)
    if not host:
        raise UrlRejected("invalid_host", host)
    try:
        port = parts.port
    except ValueError as e:
        raise UrlRejected("port", host) from e
    if port is None:
        port = 443 if scheme == "https" else 80
    if port not in _allowed_ports():
        raise UrlRejected("port", host)

    allow_any = _env_bool("SUMMARY_ALLOW_ANY_PUBLIC_URL")
    allowed = load_allowed_hosts(extra_allowed_hosts)
    ip = _ip_address(host)
    if ip is not None:
        if not is_safe_ip(str(ip)):
            raise UrlRejected("blocked_ip", host)
        if not allow_any and not _host_allowed(host, allowed):
            raise UrlRejected("host_not_allowed", host)
        return ValidatedURL(url, parts, host, port, str(ip), (str(ip),))

    if not allow_any and not _host_allowed(host, allowed):
        raise UrlRejected("host_not_allowed", host)
    if _blocked_hostname(host):
        raise UrlRejected("blocked_host", host)
    addresses = _resolve(host, port)
    if not addresses:
        raise UrlRejected("dns_lookup_failed", host)
    for addr in addresses:
        if not is_safe_ip(addr):
            raise UrlRejected("blocked_ip", host)
    return ValidatedURL(url, parts, host, port, addresses[0], tuple(addresses))


class _PinnedHTTPConnection(http.client.HTTPConnection):
    def __init__(self, host, port, ip, **kwargs):
        super().__init__(host, port, **kwargs)
        self._connect_ip = ip

    def connect(self):
        self.sock = socket.create_connection((self._connect_ip, self.port), self.timeout)


class _PinnedHTTPSConnection(http.client.HTTPSConnection):
    def __init__(self, host, port, ip, **kwargs):
        super().__init__(host, port, **kwargs)
        self._connect_ip = ip

    def connect(self):
        sock = socket.create_connection((self._connect_ip, self.port), self.timeout)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)


def _open_connection(validated):
    if validated.parts.scheme.lower() == "https":
        return _PinnedHTTPSConnection(validated.host, validated.port, validated.ip, timeout=FETCH_TIMEOUT)
    return _PinnedHTTPConnection(validated.host, validated.port, validated.ip, timeout=FETCH_TIMEOUT)


def safe_fetch(url, user_agent=DEFAULT_UA, extra_allowed_hosts=()):
    current = url
    for redirects in range(MAX_REDIRECTS + 1):
        validated = validate_url(current, extra_allowed_hosts=extra_allowed_hosts)
        conn = _open_connection(validated)
        try:
            target = validated.parts.path or "/"
            if validated.parts.query:
                target += "?" + validated.parts.query
            conn.request("GET", target, headers={
                "User-Agent": user_agent,
                "Accept": "text/html,application/xhtml+xml",
                "Accept-Encoding": "identity",
                "Connection": "close",
            })
            resp = conn.getresponse()
            if resp.status in REDIRECT_STATUSES:
                location = resp.getheader("Location")
                if not location:
                    raise UrlRejected("redirect_no_location", validated.host)
                if redirects >= MAX_REDIRECTS:
                    raise UrlRejected("too_many_redirects", validated.host)
                current = urljoin(current, location)
                continue
            if resp.status >= 400:
                raise FetchError(f"http {resp.status}")
            charset = resp.headers.get_content_charset() or "utf-8"
            data = resp.read(MAX_HTML + 1)
            if len(data) > MAX_HTML:
                data = data[:MAX_HTML]
            return data.decode(charset, errors="replace")
        finally:
            conn.close()
    raise UrlRejected("too_many_redirects")


PROMPT_TMPL = """你是一名 AI 行业资深编辑。请阅读下面这篇资讯，用简体中文输出一份结构化总结。

标题：{title}
来源：{source}
链接：{url}
{body_label}
{body}

只输出一个 JSON 对象，不要输出任何其他文字或 markdown 代码块，格式：
{{"tldr": "一句话概述，不超过60字", "points": ["要点1，不超过50字", "要点2", "要点3"], "impact": "对行业/开发者的影响或为什么重要，不超过80字", "deepdive": [{{"point": "概念或难点名称，不超过16字", "detail": "通俗讲解，不超过100字"}}]}}

要求：
- points 给 3-5 条，覆盖核心事实（谁、做了什么、关键数字/版本/价格等）。
- deepdive 给 3-4 条「重难点讲解」：挑出普通读者可能看不懂的关键概念、技术术语、型号/基准名、行业背景或隐含前提，用大白话讲清「它是什么、为什么重要或难在哪」。
- deepdive 不要复述 points 里已经说清的事实，要补充理解所需的知识。
- 如果正文信息不足以支撑某条讲解，就少给几条，不要凭空编造。"""


def fetch_article(url):
    fetch_url, ua, extra = url, DEFAULT_UA, ()
    # Reddit 官方封机房 IP，走 Redlib 镜像 + 特定 UA（与站内抓取一致）
    if re.match(r"^https?://(?:www\.)?reddit\.com(?:[/:]|$)", url, re.I):
        fetch_url = re.sub(r"^https?://(?:www\.)?reddit\.com", "https://redlib.tiekoetter.com", url, count=1, flags=re.I)
        ua = "newsnow-ai-rss/1.0"
        extra = REDLIB_HOSTS
    html = safe_fetch(fetch_url, user_agent=ua, extra_allowed_hosts=extra)
    import trafilatura
    text = trafilatura.extract(
        html, url=url, favor_precision=True,
        include_comments=False, include_tables=False,
    )
    return (text or "").strip()


def run_kilo(prompt):
    pf = os.path.join(BASE, "summary_prompt.txt")
    with open(pf, "w", encoding="utf-8") as f:
        f.write(prompt)
    cmd = (
        'export NVM_DIR=/root/.nvm; . "$NVM_DIR/nvm.sh" >/dev/null 2>&1; '
        'cd /opt/laizheli 2>/dev/null || cd /root; '
        f'kilo run "$(cat {pf})"'
    )
    r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, timeout=KILO_TIMEOUT)
    if r.returncode != 0:
        raise RuntimeError(f"kilo exit {r.returncode}: {(r.stderr or r.stdout)[-300:]}")
    return r.stdout or ""


def _extract_summary_json(text):
    """Return the first JSON object that looks like a summary.

    Models often emit a JSON object followed by trailing text or another JSON
    value. json.loads on the whole output fails with "Extra data"; raw_decode
    at the first object avoids that, and scanning handles preamble objects.
    """
    dec = json.JSONDecoder()
    idx = text.find("{")
    while idx != -1:
        try:
            obj, _ = dec.raw_decode(text[idx:])
        except ValueError:
            idx = text.find("{", idx + 1)
            continue
        if isinstance(obj, dict) and any(k in obj for k in ("tldr", "points", "impact", "deepdive")):
            return obj
        idx = text.find("{", idx + 1)
    raise ValueError(f"no summary JSON in kilo output: {text[-200:]}")


def parse_summary(text):
    d = _extract_summary_json(text)
    tldr = str(d.get("tldr") or "").strip()
    points = [str(p).strip() for p in (d.get("points") or []) if str(p).strip()][:5]
    impact = str(d.get("impact") or "").strip()
    deepdive = []
    for x in (d.get("deepdive") or [])[:4]:
        if isinstance(x, dict):
            point = str(x.get("point") or "").strip()
            detail = str(x.get("detail") or "").strip()
        else:  # 兼容模型输出成 "名称：讲解" 字符串
            point, _, detail = str(x).strip().partition("：")
        if point and detail:
            deepdive.append({"point": point[:40], "detail": detail[:300]})
    if not tldr and not points:
        raise ValueError("empty summary fields")
    return tldr, points, impact, deepdive


def write_result(key, data):
    os.makedirs(SUMMARIES, exist_ok=True)
    tmp = os.path.join(SUMMARIES, f"{key}.json.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=1)
    os.replace(tmp, os.path.join(SUMMARIES, f"{key}.json"))


def _reject_result(key, url, exc):
    log(f"[{key}] rejected url: reason={exc.reason} host={exc.host or '-'} hash={_url_hash(url)}")
    write_result(key, {
        "status": "failed", "version": SCHEMA_VERSION,
        "error": "url rejected", "created": int(time.time() * 1000),
    })


def process(job):
    key, url = job["key"], job["url"]
    title, source = job.get("title") or "", job.get("source") or ""
    t0 = time.time()
    try:
        validate_url(url)
    except UrlRejected as e:
        _reject_result(key, url, e)
        return
    article, based_on = "", "article"
    try:
        article = fetch_article(url)
    except UrlRejected as e:
        _reject_result(key, url, e)
        return
    except Exception as e:
        log(f"[{key}] fetch failed: {e}")
    if len(article) < 200:
        based_on = "title"
        body_label = "（正文抓取失败，请仅基于标题和来源推断，措辞保守，不要编造细节）"
        body = "无正文"
    else:
        body_label = "正文："
        body = article[:PROMPT_ARTICLE_CHARS]
    prompt = PROMPT_TMPL.format(title=title, source=source, url=url, body_label=body_label, body=body)
    tldr, points, impact, deepdive = parse_summary(run_kilo(prompt))
    stored_article = ""
    if based_on == "article" and STORE_ARTICLE_CHARS > 0:
        stored_article = article[:STORE_ARTICLE_CHARS]
    write_result(key, {
        "status": "ready",
        "version": SCHEMA_VERSION,
        "url": url, "title": title, "source": source,
        "tldr": tldr, "points": points, "impact": impact, "deepdive": deepdive,
        "based_on": based_on,
        "article": stored_article,
        "created": int(time.time() * 1000),
        "model": "kilo-auto/free",
        "elapsed": round(time.time() - t0, 1),
    })
    log(f"[{key}] ready v{SCHEMA_VERSION} ({based_on}, {round(time.time() - t0, 1)}s, deepdive={len(deepdive)}): {tldr[:50]}")


def cleanup():
    cutoff = time.time() - 30 * 86400
    for fp in glob.glob(os.path.join(SUMMARIES, "*.json")):
        try:
            if os.path.getmtime(fp) < cutoff:
                os.remove(fp)
        except OSError:
            pass


def main():
    os.makedirs(JOBS, exist_ok=True)
    os.makedirs(SUMMARIES, exist_ok=True)
    cleanup()
    log(f"summary worker started (allow_any_public={_env_bool('SUMMARY_ALLOW_ANY_PUBLIC_URL')}, allowed_hosts={len(load_allowed_hosts())})")
    while True:
        jobs = sorted(glob.glob(os.path.join(JOBS, "*.json")), key=os.path.getmtime)
        if not jobs:
            time.sleep(POLL_SEC)
            continue
        fp = jobs[0]
        try:
            with open(fp, encoding="utf-8") as f:
                job = json.load(f)
            os.remove(fp)  # 先删任务再处理：崩溃时回到 none 而非永久 pending
        except Exception:
            try:
                os.remove(fp)
            except OSError:
                pass
            continue
        key = job.get("key") or ""
        try:
            process(job)
        except Exception as e:
            log(f"[{key}] FAILED: {e}\n{traceback.format_exc(limit=3)}")
            try:
                write_result(key, {
                    "status": "failed", "url": job.get("url"), "title": job.get("title"),
                    "error": str(e)[:300], "created": int(time.time() * 1000),
                })
            except Exception:
                pass


if __name__ == "__main__":
    main()
