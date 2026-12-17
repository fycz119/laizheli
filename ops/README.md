# 运维脚本（laizheli.cloud 定制）

仓库外的运行位置与本目录副本的对应关系：

| 文件 | 部署位置 | 触发方式 |
| --- | --- | --- |
| newsnow-warm.sh | /opt/newsnow-warm.sh | cron 每 10 分钟：预热信息源缓存 + 归档当日资讯 |
| archive.py | /opt/newsnow-data/archive.py | 由 warm 脚本调用 |
| newsnow-digest.sh | /opt/newsnow-digest.sh | cron 每小时第 7 分：生成今日精选评分榜 |
| digest.py | /opt/newsnow-data/digest.py | 由 digest 脚本调用（Kilo CLI 打分，加权排序） |
| summary_worker.py | /opt/newsnow-data/summary_worker.py | systemd 常驻：消费详情页 AI 总结任务队列 |
| newsnow-summary.service | /etc/systemd/system/newsnow-summary.service | systemctl enable --now newsnow-summary |
| sensing_translate.py | /opt/newsnow-data/sensing_translate.py | 由 sensing-translate.service 定时调用：把 Sensing 公开数据翻译为中文并缓存到 sensing-i18n/ |
| sensing-translate.service | /etc/systemd/system/sensing-translate.service | systemd timer 每 2 小时触发一次（oneshot） |
| sensing-translate.timer | /etc/systemd/system/sensing-translate.timer | systemctl enable --now sensing-translate.timer |

crontab：
```
*/10 * * * * /opt/newsnow-warm.sh >> /var/log/newsnow-warm.log 2>&1
7 * * * * /opt/newsnow-digest.sh >> /var/log/newsnow-digest.log 2>&1
```

依赖：宿主机 nvm + Kilo CLI（免费模型）、/opt/newsnow-data/venv（trafilatura）。
数据目录 /opt/newsnow-data 以 rw 挂载进容器 /usr/app/digest-data。

Sensing 中文翻译：
```
systemctl enable --now sensing-translate.timer
systemctl start sensing-translate.service   # 首次立即执行（可后台运行）
journalctl -u sensing-translate.service -f  # 查看进度
```
翻译结果按类型写入 `/opt/newsnow-data/sensing-i18n/<kind>.json`，newsnow 的 `/api/sensing/*` 代理会自动把 `*_zh` 字段合并进响应；未翻译的条目自动回退英文原文。
