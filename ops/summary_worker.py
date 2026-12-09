#!/usr/bin/env python3
"""NewsNow AI 总结 worker（懒汉式）：消费 jobs/ 队列 -> 抓网页提取正文(trafilatura) -> Kilo 总结 -> 写 summaries/<key>.json。

单进程顺序消费，systemd 常驻。任务文件在开始处理时即删除：
若中途崩溃，状态回到 none，用户可重新触发，不会卡死在 pending。
"""
import glob
import json
import os
import re
import subprocess
import time
import traceback
import urllib.request
from datetime import datetime, timedelta, timezone

BASE = "/opt/newsnow-data"
JOBS = os.path.join(BASE, "jobs")
SUMMARIES = os.path.join(BASE, "summaries")
CST = timezone(timedelta(hours=8))
POLL_SEC = 2
FETCH_TIMEOUT = 25
KILO_TIMEOUT = 300
MAX_HTML = 3 * 1024 * 1024
PROMPT_ARTICLE_CHARS = 6000
STORE_ARTICLE_CHARS = 4000
# 总结结构版本：库里版本低于此值时，接口判定为过期并触发重新生成
SCHEMA_VERSION = 2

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


def log(msg):
    print(f"{datetime.now(CST).isoformat()} {msg}", flush=True)


def fetch_article(url):
    fetch_url, ua = url, "Mozilla/5.0 (compatible; newsnow-ai/1.0)"
    # Reddit 官方封机房 IP，走 Redlib 镜像 + 特定 UA（与站内抓取一致）
    if re.match(r"https?://(www\.)?reddit\.com", url):
        fetch_url = re.sub(r"https?://(www\.)?reddit\.com", "https://redlib.tiekoetter.com", url)
        ua = "newsnow-ai-rss/1.0"
    req = urllib.request.Request(fetch_url, headers={
        "User-Agent": ua,
        "Accept": "text/html,application/xhtml+xml",
        "Accept-Encoding": "identity",
    })
    with urllib.request.urlopen(req, timeout=FETCH_TIMEOUT) as r:
        html = r.read(MAX_HTML).decode("utf-8", errors="replace")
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


def parse_summary(text):
    m = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, re.S)
    raw = m.group(1) if m else None
    if raw is None:
        s, e = text.find("{"), text.rfind("}")
        if s == -1 or e <= s:
            raise ValueError(f"no JSON in kilo output: {text[-200:]}")
        raw = text[s:e + 1]
    d = json.loads(raw)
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


def process(job):
    key, url = job["key"], job["url"]
    title, source = job.get("title") or "", job.get("source") or ""
    t0 = time.time()
    article, based_on = "", "article"
    try:
        article = fetch_article(url)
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
    write_result(key, {
        "status": "ready",
        "version": SCHEMA_VERSION,
        "url": url, "title": title, "source": source,
        "tldr": tldr, "points": points, "impact": impact, "deepdive": deepdive,
        "based_on": based_on,
        "article": article[:STORE_ARTICLE_CHARS] if based_on == "article" else "",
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
    log("summary worker started")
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