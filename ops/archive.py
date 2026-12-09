#!/usr/bin/env python3
"""把 warm 脚本抓到的各源最新条目归档到当日资讯库（北京时间按天分文件，URL 去重）。"""
import glob
import json
import os
import time
from datetime import datetime, timedelta, timezone

DATA = "/opt/newsnow-data"
RAW = os.path.join(DATA, "raw")
ARCH = os.path.join(DATA, "archive")
CST = timezone(timedelta(hours=8))


def main():
    today = datetime.now(CST).strftime("%Y-%m-%d")
    os.makedirs(ARCH, exist_ok=True)
    path = os.path.join(ARCH, f"{today}.json")
    try:
        with open(path, encoding="utf-8") as f:
            items = json.load(f)
    except Exception:
        items = {}

    now_ms = int(time.time() * 1000)
    added = 0
    for fp in sorted(glob.glob(os.path.join(RAW, "*.json"))):
        sid = os.path.basename(fp)[:-5]
        try:
            with open(fp, encoding="utf-8") as f:
                resp = json.load(f)
        except Exception:
            continue
        for it in resp.get("items") or []:
            url = it.get("url")
            title = (it.get("title") or "").strip()
            if not url or not title or url in items:
                continue
            items[url] = {
                "title": title,
                "url": url,
                "source": sid,
                "pubDate": it.get("pubDate"),
                "first_seen": now_ms,
            }
            added += 1

    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(items, f, ensure_ascii=False)
    os.replace(tmp, path)

    # 只保留最近 7 天归档
    for fp in glob.glob(os.path.join(ARCH, "*.json")):
        name = os.path.basename(fp)[:-5]
        try:
            d = datetime.strptime(name, "%Y-%m-%d").replace(tzinfo=CST)
            if (datetime.now(CST) - d).days > 7:
                os.remove(fp)
        except Exception:
            pass

    print(f"{datetime.now(CST).isoformat()} archived +{added}, total {len(items)}")


if __name__ == "__main__":
    main()