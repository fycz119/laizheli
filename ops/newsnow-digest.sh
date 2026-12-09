#!/bin/bash
# 每小时生成「今日精选」：flock 防止上一轮未跑完时重叠
exec flock -n /tmp/newsnow-digest.lock python3 /opt/newsnow-data/digest.py