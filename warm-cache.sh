#!/bin/bash
# 预热 NewsNow 全部信息源缓存；服务端按各源 interval 决定是否真正抓取
for id in kr36 qbitai techcrunch verge openai googleai huggingface mittr hackernews producthunt github-trending-today reddit-localllama reddit-machinelearning reddit-artificial reddit-openai reddit-singularity reddit-stablediffusion; do
  curl -s --max-time 40 "http://127.0.0.1:4444/api/s?id=$id" -o /dev/null
  sleep 2
done
echo "$(date -Is) warm done"
