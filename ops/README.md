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

## 总结 URL 策略（SSRF 防护）

`/api/summary` 与 `summary_worker.py` 都执行同一套默认拒绝策略：

- 默认只允许站点来源注册表内的域名（`shared/sources.json` + `shared/pre-sources.ts` 的 `home` 域名及其子域/可注册域）；`SUMMARY_ALLOWED_HOSTS` 可追加逗号分隔域名。
- 只有显式设置 `SUMMARY_ALLOW_ANY_PUBLIC_URL=1` 才允许任意公网 URL；开启后仍拒绝私有/环回/链路本地/唯一本地/多播/保留/云元数据 IP，并每跳重定向重新校验。
- 始终拒绝非 http/https、URL userinfo、超长 URL 与非常用端口（默认仅 80/443）；DNS 解析后所有地址必须为公网 IP，worker 直接连接已校验 IP（HTTPS 保留原始域名的 SNI/证书校验）以防 DNS rebinding。
- 重定向默认最多 3 跳；抓取超时默认 25s、HTML 最大 3 MiB。
- “原文摘录”默认最多存 1200 字符（`SUMMARY_STORE_ARTICLE_CHARS`，设为 `0` 则不存原文）。旧版本摘要会自动失效并按需重新生成。

worker 相关环境变量：`SUMMARY_SOURCES_JSON`（默认自动读取同仓库 `../shared/sources.json` 与 `../shared/pre-sources.ts`、内置 `/opt/newsnow/shared/...`；生产 worker 常位于 `/opt/newsnow-data`，其 `../shared` 会落到 `/opt/shared`，所以内置生产路径很重要，也可显式指定逗号分隔的注册表文件；`/opt/laizheli` 仅兼容旧部署）、`SUMMARY_ALLOWED_HOSTS`、`SUMMARY_ALLOW_ANY_PUBLIC_URL`、`SUMMARY_ALLOWED_PORTS`、`SUMMARY_MAX_URL_LENGTH`、`SUMMARY_MAX_REDIRECTS`、`SUMMARY_FETCH_TIMEOUT`、`SUMMARY_MAX_HTML_BYTES`、`SUMMARY_STORE_ARTICLE_CHARS`。Node API 其余同名环境变量生效（注册表已编译进服务，无需 `SUMMARY_SOURCES_JSON`）。

拒绝会写日志 `summary url rejected: reason=... host=... hash=...`（只记 hash，不记录完整 URL/query/userinfo），可接入告警排查。
