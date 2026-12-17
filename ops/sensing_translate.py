#!/usr/bin/env python3
"""Translate Sensing public intelligence outputs into Simplified Chinese.

Reads the read-only Sensing public API on localhost, calls the free Kilo CLI,
and caches translations in /opt/newsnow-data/sensing-i18n/<kind>.json so the
newsnow server can merge *_zh fields into its /api/sensing proxy responses.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from datetime import datetime, timedelta, timezone

API = os.environ.get("SENSING_PUBLIC_API", "http://127.0.0.1:8000/api/public")
BASE = os.environ.get("NEWSNOW_DATA_DIR", "/opt/newsnow-data")
OUT = os.path.join(BASE, "sensing-i18n")
CST = timezone(timedelta(hours=8))
KILO_TIMEOUT = 300
BRIEFING_LIMIT = int(os.environ.get("BRIEFING_LIMIT", "4"))
EVENT_LIMIT = int(os.environ.get("EVENT_LIMIT", "60"))
TREND_LIMIT = int(os.environ.get("TREND_LIMIT", "20"))
STARTUP_LIMIT = int(os.environ.get("STARTUP_LIMIT", "30"))
OPPORTUNITY_LIMIT = int(os.environ.get("OPPORTUNITY_LIMIT", "20"))
RESEARCH_LIMIT = int(os.environ.get("RESEARCH_LIMIT", "2"))
CHUNK_CHARS = 2600
FIELD_MAX = {
    "summary": 700,
    "description": 800,
    "rationale_text": 500,
    "detail_text": 500,
    "risks_text": 400,
    "validation_text": 400,
}

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def log(msg):
    print(f"{datetime.now(CST).isoformat()} {msg}", flush=True)


def api_get(path):
    url = f"{API}{path}"
    req = urllib.request.Request(url, headers={"Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=40) as r:
        return json.loads(r.read().decode("utf-8"))


def cache_path(kind):
    return os.path.join(OUT, f"{kind}.json")


def load_cache(kind):
    try:
        with open(cache_path(kind), encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("items"), dict):
            return data
    except Exception:
        pass
    return {"version": 1, "updated": int(time.time()), "items": {}}


def save_cache(kind, data):
    os.makedirs(OUT, exist_ok=True)
    data["updated"] = int(time.time())
    path = cache_path(kind)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=1)
    os.replace(tmp, path)


def hash_fields(src):
    raw = json.dumps(src, ensure_ascii=False, sort_keys=True)
    return hashlib.sha1(raw.encode("utf-8")).hexdigest()


def clean_output(text):
    text = ANSI_RE.sub("", text or "")
    lines = []
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("> code"):
            continue
        lines.append(line)
    return "\n".join(lines).strip()


def run_kilo(prompt):
    prompt_file = os.path.join(BASE, "sensing_translate_prompt.txt")
    with open(prompt_file, "w", encoding="utf-8") as f:
        f.write(prompt)
    cmd = (
        'export NVM_DIR=/root/.nvm; . "$NVM_DIR/nvm.sh" >/dev/null 2>&1; '
        'cd /opt/laizheli 2>/dev/null || cd /root; '
        f'kilo run "$(cat {prompt_file})"'
    )
    r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, timeout=KILO_TIMEOUT)
    if r.returncode != 0:
        raise RuntimeError(f"kilo exit {r.returncode}: {(r.stderr or r.stdout)[-300:]}")
    return clean_output(r.stdout or "")


def extract_json(text, opener):
    text = ANSI_RE.sub("", text or "")
    m = re.search(r"```(?:json)?\s*([\[{].*?[\]}])\s*```", text, re.S)
    raw = m.group(1) if m else None
    if raw is None:
        s = text.find(opener)
        e = text.rfind("]" if opener == "[" else "}")
        if s == -1 or e <= s:
            raise ValueError(f"no JSON in kilo output: {text[-200:]}")
        raw = text[s:e + 1]
    return json.loads(raw)


BATCH_PROMPT = """你是专业科技编辑。请把下面 JSON 数组里的文本翻译成简体中文。
要求：
- 保留公司名、产品名、模型名、URL、数字和专有名词（必要时保留英文原名）。
- 不添加原文没有的信息，不解释，不总结。
- 输入字段名以 _zh 结尾，输出必须保持相同的 JSON 结构、相同的 i 和字段名。
- 只输出 JSON 数组，不要输出任何其他文字或 markdown 代码块。

输入：
{payload}
"""

MD_PROMPT = """你是专业科技编辑。请把下面 Markdown 内容翻译成简体中文。
要求：
- 保留 Markdown 标题、列表、粗体、链接等结构；链接的 URL 保持不变。
- 保留公司名、产品名、模型名、数字和专有名词（必要时保留英文原名）。
- 不添加原文没有的信息，不解释，不总结。
- 只输出翻译后的 Markdown，不要代码块，不要任何额外说明。

原文：
{content}
"""


def translate_batch(kind, items, fields, id_field="id", batch_size=8):
    """Translate fields for items and cache results keyed by item id.

    Output translation keys are field + '_zh'. Items whose source hash is
    unchanged keep their previous translation.
    """
    cache = load_cache(kind)
    existing = cache["items"]
    pending = []
    for item in items:
        item_id = item.get(id_field)
        if not item_id:
            continue
        src = {}
        for f in fields:
            v = item.get(f)
            if v in (None, ""):
                continue
            text = json.dumps(v, ensure_ascii=False) if isinstance(v, (dict, list)) else str(v)
            max_len = FIELD_MAX.get(f)
            if max_len and len(text) > max_len:
                text = f"{text[:max_len].rstrip()}…"
            src[f] = text
        if not src:
            continue
        digest = hash_fields(src)
        old = existing.get(item_id)
        if old and old.get("_hash") == digest:
            continue
        pending.append((item_id, digest, src, old))

    if not pending:
        log(f"[{kind}] up to date ({len(items)} items)")
        return

    def process_chunk(chunk):
        payload = []
        for idx, (_item_id, _digest, src, _old) in enumerate(chunk):
            row = {"i": idx}
            for k, v in src.items():
                row[f"{k}_zh"] = v
            payload.append(row)
        prompt = BATCH_PROMPT.format(payload=json.dumps(payload, ensure_ascii=False, indent=1))
        try:
            raw = run_kilo(prompt)
            parsed = extract_json(raw, "[")
            by_i = {}
            if isinstance(parsed, list):
                for obj in parsed:
                    if isinstance(obj, dict) and "i" in obj:
                        by_i[int(obj["i"])] = obj
            elif isinstance(parsed, dict):
                for k, v in parsed.items():
                    try:
                        by_i[int(k)] = v
                    except Exception:
                        pass
            if not by_i:
                raise ValueError("empty translation result")
            for idx, (item_id, digest, src, old) in enumerate(chunk):
                tr = by_i.get(idx)
                if not isinstance(tr, dict):
                    log(f"[{kind}] missing translation for {item_id}")
                    continue
                merged = dict(old or {})
                merged["_hash"] = digest
                for k in src:
                    val = tr.get(f"{k}_zh")
                    if val is not None:
                        merged[f"{k}_zh"] = str(val).strip()
                existing[item_id] = merged
            save_cache(kind, cache)
            log(f"[{kind}] translated {len(chunk)} items ({len(existing)} cached)")
        except Exception as e:
            if len(chunk) > 1:
                mid = len(chunk) // 2
                log(f"[{kind}] chunk of {len(chunk)} failed ({e}); splitting")
                process_chunk(chunk[:mid])
                process_chunk(chunk[mid:])
            else:
                log(f"[{kind}] item {chunk[0][0]} failed: {e}")

    # Keep existing translations for partial field sets: only translate missing/changed fields.
    for start in range(0, len(pending), batch_size):
        process_chunk(pending[start:start + batch_size])


def translate_markdown(text, max_chars=CHUNK_CHARS):
    text = (text or "").strip()
    if not text:
        return ""
    blocks = text.split("\n\n")
    chunks, current = [], ""
    for block in blocks:
        if current and len(current) + len(block) + 2 > max_chars:
            chunks.append(current)
            current = block
        else:
            current = f"{current}\n\n{block}" if current else block
    if current:
        chunks.append(current)
    out = []
    for i, chunk in enumerate(chunks):
        prompt = MD_PROMPT.format(content=chunk)
        translated = run_kilo(prompt)
        out.append(translated)
        log(f"  markdown chunk {i + 1}/{len(chunks)} translated ({len(chunk)} chars)")
    return "\n\n".join(out)


def translate_briefings():
    if BRIEFING_LIMIT <= 0:
        return
    kind = "briefings"
    cache = load_cache(kind)
    items = api_get(f"/briefings?limit={BRIEFING_LIMIT}")
    for item in items:
        item_id = item["id"]
        try:
            detail = api_get(f"/briefings/{item_id}")
        except Exception as e:
            log(f"[briefings] detail {item_id} failed: {e}")
            continue
        src = {"title": detail.get("title") or "", "markdown": detail.get("markdown") or ""}
        digest = hash_fields(src)
        old = cache["items"].get(item_id)
        if old and old.get("_hash") == digest:
            continue
        try:
            row = {"i": 0, "title_zh": src["title"]}
            if src["title"]:
                parsed = extract_json(run_kilo(BATCH_PROMPT.format(payload=json.dumps([row], ensure_ascii=False))), "[")
                if isinstance(parsed, list) and parsed:
                    title_zh = str(parsed[0].get("title_zh") or src["title"]).strip()
                else:
                    title_zh = src["title"]
            else:
                title_zh = ""
            markdown_zh = translate_markdown(src["markdown"])
            cache["items"][item_id] = {
                "_hash": digest,
                "title_zh": title_zh,
                "markdown_zh": markdown_zh,
            }
            save_cache(kind, cache)
            log(f"[briefings] translated {item_id}: {title_zh[:60]}")
        except Exception as e:
            log(f"[briefings] {item_id} failed: {e}")


def translate_research():
    if RESEARCH_LIMIT <= 0:
        return
    kind = "research"
    cache = load_cache(kind)
    items = api_get(f"/research?limit={RESEARCH_LIMIT}")
    for item in items:
        item_id = item["id"]
        try:
            detail = api_get(f"/research/{item_id}")
        except Exception as e:
            log(f"[research] detail {item_id} failed: {e}")
            continue
        src = {
            "title": detail.get("title") or "",
            "question": detail.get("question") or "",
            "markdown": detail.get("markdown") or "",
        }
        digest = hash_fields(src)
        old = cache["items"].get(item_id)
        if old and old.get("_hash") == digest:
            continue
        try:
            row = {"i": 0, "title_zh": src["title"], "question_zh": src["question"]}
            parsed = extract_json(run_kilo(BATCH_PROMPT.format(payload=json.dumps([row], ensure_ascii=False))), "[")
            title_zh, question_zh = src["title"], src["question"]
            if isinstance(parsed, list) and parsed:
                title_zh = str(parsed[0].get("title_zh") or title_zh).strip()
                question_zh = str(parsed[0].get("question_zh") or question_zh).strip()
            markdown_zh = translate_markdown(src["markdown"])
            cache["items"][item_id] = {
                "_hash": digest,
                "title_zh": title_zh,
                "question_zh": question_zh,
                "markdown_zh": markdown_zh,
            }
            save_cache(kind, cache)
            log(f"[research] translated {item_id}: {title_zh[:60]}")
        except Exception as e:
            log(f"[research] {item_id} failed: {e}")


def flat(value):
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    if isinstance(value, (int, float, bool)):
        return str(value)
    if isinstance(value, list):
        return "；".join(flat(v) for v in value if flat(v))
    if isinstance(value, dict):
        return "；".join(f"{k}：{flat(v)}" for k, v in value.items() if flat(v))
    return str(value)


def main():
    started = time.time()
    log("sensing translation cycle started")
    try:
        if EVENT_LIMIT > 0:
            translate_batch("events", api_get(f"/events?limit={EVENT_LIMIT}"), ["title", "summary"], batch_size=4)
    except Exception as e:
        log(f"[events] failed: {e}")
    try:
        trends = api_get(f"/trends?limit={TREND_LIMIT}") if TREND_LIMIT > 0 else []
        for t in trends:
            t["rationale_text"] = flat(t.get("rationale"))
            t["classification_text"] = t.get("classification") or ""
        translate_batch("trends", trends, ["topic", "rationale_text", "classification_text"], batch_size=5)
    except Exception as e:
        log(f"[trends] failed: {e}")
    try:
        startups = api_get(f"/startups?limit={STARTUP_LIMIT}") if STARTUP_LIMIT > 0 else []
        for s in startups:
            s["detail_text"] = flat(s.get("detail"))
        translate_batch("startups", startups, ["product", "market", "detail_text"], batch_size=5)
    except Exception as e:
        log(f"[startups] failed: {e}")
    try:
        opps = api_get(f"/opportunities?limit={OPPORTUNITY_LIMIT}") if OPPORTUNITY_LIMIT > 0 else []
        for o in opps:
            o["risks_text"] = flat(o.get("risks"))
            o["validation_text"] = flat(o.get("validation_experiments"))
        translate_batch("opportunities", opps, ["title", "description", "risks_text", "validation_text"], batch_size=4)
    except Exception as e:
        log(f"[opportunities] failed: {e}")
    try:
        translate_briefings()
    except Exception as e:
        log(f"[briefings] failed: {e}")
    try:
        translate_research()
    except Exception as e:
        log(f"[research] failed: {e}")
    log(f"sensing translation cycle done in {round(time.time() - started, 1)}s")


if __name__ == "__main__":
    main()
