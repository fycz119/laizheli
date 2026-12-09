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

crontab：
```
*/10 * * * * /opt/newsnow-warm.sh >> /var/log/newsnow-warm.log 2>&1
7 * * * * /opt/newsnow-digest.sh >> /var/log/newsnow-digest.log 2>&1
```

依赖：宿主机 nvm + Kilo CLI（免费模型）、/opt/newsnow-data/venv（trafilatura）。
数据目录 /opt/newsnow-data 以 rw 挂载进容器 /usr/app/digest-data。
