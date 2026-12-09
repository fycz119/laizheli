#!/usr/bin/env python3
"""每小时：汇总当日资讯 -> Kilo CLI 挑选<=10条并按5指标打分 -> 脚本计算加权总分排序 -> 写 digest.json。

加权平均：总分 = 0.35*影响力 + 0.20*新颖性 + 0.20*热度 + 0.15*可信度 + 0.10*实用性（各指标 0-10）。
加权求和在本脚本内完成，保证确定性；Kilo 只负责挑选、翻译摘要与单项打分。
失败时保留上一版 digest.json，不影响线上展示。
"""
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone

DATA = "/opt/newsnow-data"
CST = timezone(timedelta(hours=8))
MAX_CANDIDATES = 250
MAX_PICKS = 10
KILO_TIMEOUT = 600

WEIGHTS = {"impact": 0.35, "novelty": 0.20, "heat": 0.20, "credibility": 0.15, "utility": 0.10}
METRIC_ZH = {"impact": "影响力", "novelty": "新颖性", "heat": "热度", "credibility": "可信度", "utility": "实用性"}
SOURCE_ZH = {
    "kr36": "36氪快讯", "qbitai": "量子位", "techcrunch": "TechCrunch", "verge": "The Verge",
    "openai": "OpenAI 官方", "googleai": "Google AI 官方", "huggingface": "Hugging Face 博客",
    "mittr": "MIT 科技评论", "hackernews": "Hacker News", "producthunt": "Product Hunt",
    "github-trending-today": "GitHub 今日趋势", "reddit-localllama": "r/LocalLLaMA",
    "reddit-machinelearning": "r/MachineLearning", "reddit-artificial": "r/artificial",
    "reddit-openai": "r/OpenAI", "reddit-singularity": "r/singularity",
    "reddit-stablediffusion": "r/StableDiffusion",
}

PROMPT_TMPL = """你是一名 AI 行业资深编辑。下面是今天（北京时间 {date}）从科技媒体、官方博客、Reddit 社区、GitHub/Product Hunt 等渠道收集的资讯列表，每行格式为 [序号] (来源) 标题。

请挑选最多 {max_picks} 条最重要的信息。优先：重大模型/产品发布、重要行业动态、有价值的开源项目、高质量社区讨论；剔除重复话题、广告和无实质内容的条目。同一事件只保留一条。

对每条入选信息：
1. 用简体中文改写标题（不超过 40 字，外文需翻译，保留关键专有名词）；
2. 写一句话中文摘要（不超过 80 字）；
3. 按 5 个指标打分，取值 0-10 的整数：
   - impact: 对 AI 行业的影响力
   - novelty: 新颖性/信息增量
   - heat: 社区讨论热度
   - credibility: 来源可信度（官方 > 权威媒体 > 社区传闻）
   - utility: 对开发者/独立开发者的实用价值

只输出一个 JSON 数组，不要输出任何其他文字、解释或 markdown 代码块。格式：
[{{"idx": 序号, "title": "中文标题", "summary": "一句话摘要", "scores": {{"impact": 8, "novelty": 7, "heat": 6, "credibility": 9, "utility": 5}}}}]

资讯列表：
{lines}
"""


def log(msg):
    print(f"{datetime.now(CST).isoformat()} {msg}", flush=True)


def load_candidates(today):
    path = os.path.join(DATA, "archive", f"{today}.json")
    with open(path, encoding="utf-8") as f:
        items = list(json.load(f).values())
    # 标题归一化去重（不同源转发同一消息）
    seen, uniq = set(), []
    for it in sorted(items, key=lambda x: x.get("first_seen") or 0, reverse=True):
        key = re.sub(r"\s+", "", it["title"].lower())[:80]
        if key in seen:
            continue
        seen.add(key)
        uniq.append(it)
    return uniq[:MAX_CANDIDATES]


def run_kilo(prompt):
    prompt_file = os.path.join(DATA, "prompt.txt")
    with open(prompt_file, "w", encoding="utf-8") as f:
        f.write(prompt)
    cmd = (
        'export NVM_DIR=/root/.nvm; . "$NVM_DIR/nvm.sh" >/dev/null 2>&1; '
        'cd /opt/laizheli 2>/dev/null || cd /root; '
        f'kilo run "$(cat {prompt_file})"'
    )
    r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, timeout=KILO_TIMEOUT)
    out = r.stdout or ""
    if r.returncode != 0:
        raise RuntimeError(f"kilo exit {r.returncode}: {(r.stderr or out)[-500:]}")
    return out


def extract_json(text):
    # 优先整体截取 [ ... ]，兼容模型偶发包裹代码块/前后废话
    m = re.search(r"```(?:json)?\s*(\[.*?\])\s*```", text, re.S)
    if m:
        return json.loads(m.group(1))
    start, end = text.find("["), text.rfind("]")
    if start == -1 or end <= start:
        raise ValueError(f"no JSON array in kilo output: {text[-300:]}")
    return json.loads(text[start:end + 1])


def clamp(v):
    try:
        return max(0.0, min(10.0, float(v)))
    except Exception:
        return 0.0


def main():
    today = datetime.now(CST).strftime("%Y-%m-%d")
    candidates = load_candidates(today)
    if len(candidates) < 3:
        log(f"only {len(candidates)} candidates today, keep previous digest")
        return

    lines = "\n".join(
        f"[{i}] ({SOURCE_ZH.get(it['source'], it['source'])}) {it['title'][:160]}"
        for i, it in enumerate(candidates)
    )
    prompt = PROMPT_TMPL.format(date=today, max_picks=MAX_PICKS, lines=lines)
    log(f"candidates={len(candidates)}, prompt_chars={len(prompt)}, calling kilo...")

    picks = extract_json(run_kilo(prompt))
    if not isinstance(picks, list) or not picks:
        raise ValueError("kilo returned empty picks")

    rows, used = [], set()
    for p in picks:
        try:
            idx = int(p["idx"])
        except Exception:
            continue
        if not (0 <= idx < len(candidates)) or idx in used:
            continue
        scores = {k: clamp((p.get("scores") or {}).get(k)) for k in WEIGHTS}
        total = round(sum(WEIGHTS[k] * scores[k] for k in WEIGHTS), 1)
        used.add(idx)
        rows.append((total, scores, p, candidates[idx]))

    if not rows:
        raise ValueError("no valid picks after validation")

    rows.sort(key=lambda r: r[0], reverse=True)
    rows = rows[:MAX_PICKS]

    items = []
    for total, scores, p, orig in rows:
        breakdown = " · ".join(f"{METRIC_ZH[k]} {scores[k]:g}" for k in WEIGHTS)
        src = SOURCE_ZH.get(orig["source"], orig["source"])
        hover = (
            f"{(p.get('summary') or '').strip()}\n"
            f"来源：{src}｜原标题：{orig['title'][:120]}\n"
            f"评分：{breakdown}\n"
            f"加权总分 {total:g}（权重 35/20/20/15/10）"
        )
        items.append({
            "id": orig["url"],
            "title": (p.get("title") or orig["title"]).strip()[:60],
            "url": orig["url"],
            "pubDate": orig.get("pubDate") or orig.get("first_seen"),
            "extra": {
                "info": f"综合 {total:g}",
                "hover": hover,
                "date": orig.get("pubDate") or orig.get("first_seen"),
            },
        })

    out = {"updated": int(time.time() * 1000), "date": today, "items": items}
    tmp = os.path.join(DATA, "digest.json.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False, indent=1)
    os.replace(tmp, os.path.join(DATA, "digest.json"))
    log(f"digest updated: {len(items)} items, top={items[0]['title']} ({rows[0][0]})")


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        log(f"FAILED: {e}")
        sys.exit(1)