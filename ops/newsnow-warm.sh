#!/bin/bash
# 预热 NewsNow 全部信息源缓存，并把结果落盘归档为当日资讯库
mkdir -p /opt/newsnow-data/raw
for id in kr36 qbitai techcrunch verge openai googleai huggingface mittr hackernews producthunt github-trending-today reddit-localllama reddit-machinelearning reddit-artificial reddit-openai reddit-singularity reddit-stablediffusion; do
  curl -s --max-time 40 "http://127.0.0.1:4444/api/s?id=$id" -o "/opt/newsnow-data/raw/$id.json.tmp" \
    && mv "/opt/newsnow-data/raw/$id.json.tmp" "/opt/newsnow-data/raw/$id.json"
  sleep 2
done
python3 /opt/newsnow-data/archive.py
echo "$(date -Is) warm done"