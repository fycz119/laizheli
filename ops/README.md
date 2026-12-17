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

## NewsNow 备份 / 校验 / 监控（P0-3 / P0-4）

> 范围：本仓库只补 **NewsNow** 侧（`/opt/newsnow`、`/opt/newsnow-data`、Docker volume `newsnow_data`、`/etc/caddy/Caddyfile` 等）。Sensing-agent 的 PostgreSQL/文件备份由 `Sensing-agent/scripts` 自己的备份/监控脚本负责，**不要重复备份 Sensing DB**，也不要在 NewsNow 脚本里修改 Sensing 的生产文件或数据。Sensing 的翻译缓存目录 `sensing-i18n/` 属于 NewsNow 数据目录，随 `DATA_DIR` 一起备份。

### 新增文件

| 文件 | 用途 |
| --- | --- |
| `ops/newsnow-backup.sh` | 备份 `DATA_DIR`、`SRC_DIR`、Docker volume SQLite（在线一致备份）、可选 `CONFIG_PATHS`；校验、异地钩子、轮转、告警 |
| `ops/newsnow-verify.sh` | 校验最新/指定备份集合：SHA-256、大小、年龄、tar 列表、SQLite `integrity_check`/核心表计数；`DRILL=1` 临时目录恢复演练 |
| `ops/newsnow-monitoring.sh` | 只读监控：容器状态/health、显式 URL、digest/translation/backup 鲜度、磁盘；失败告警 |
| `ops/newsnow-backup.service/.timer`、`ops/newsnow-monitoring.service/.timer` | 每日备份、每 10 分钟监控 |
| `ops/newsnow-ops.env.example` | 环境变量模板（不含真实 secrets） |
| `ops/test-newsnow-ops.sh` | 非破坏性测试：临时目录 + 假 Docker wrapper，不连接生产 |

### 默认路径与策略

| 项 | 默认值 | 说明 |
| --- | --- | --- |
| `DATA_DIR` | `/opt/newsnow-data` | 打包 archive/summaries/jobs/raw/digest.json/sensing-i18n 等；默认 `EXCLUDE="venv .venv __pycache__"`（venv 可重建，`EXCLUDE=""` 可全量） |
| `SRC_DIR` | `/opt/newsnow` | 默认排除 `node_modules dist .git` 及 `.env` / `.env.*` / `*.pem` / `*.key`；`EXTRA_INCLUDE_SECRETS=1` 才包含并打印告警（应仅配合加密/离线存储） |
| `CONFIG_PATHS` | 空（建议 `/etc/caddy/Caddyfile`） | 按绝对路径归档为相对根目录路径，解压时可安全指向临时目录 |
| `VOLUME_NAME` / `VOLUME` | `newsnow_data` | 通过临时容器（默认镜像 `python:3.12-alpine`）挂载 volume 只读，用 Python `sqlite3.Connection.backup()` 做在线一致性备份，再生成 `newsnow-volume.tar.gz`；**不直接拷贝正在写入的 SQLite 文件，不停止容器** |
| `VOLUME_DB_NAME` | `db.sqlite3` | volume 内 SQLite 相对路径 |
| `BACKUP_DIR` | `/var/backups/newsnow` | 每次生成一个集合目录 `newsnow-<UTC时间>/`，含 `manifest.txt`、`SHA256SUMS` 和各 `.tar.gz` |
| `BACKUP_KEEP` / `KEEP` | `14` | 轮转只保留最新 N 个集合；建议 14–30 |
| `BACKUP_MIN_FREE_MB` | `1024` | 备份前磁盘剩余空间下限 |
| `BACKUP_MAX_AGE_HOURS` | `26` | 校验/监控的备份最大年龄（每日备份留 2h 余量） |
| `OFFSITE_CMD` | 空 | 在**轮转前**执行，环境变量提供 `NEWSNOW_BACKUP_SET`、`NEWSNOW_BACKUP_DIR`、`NEWSNOW_BACKUP_FILES`、`BACKUP_SET_DIR` 等；失败则本次备份返回非 0、保留新备份并跳过轮转 |
| `ALERT_CMD` | 空 | 通过 `bash -c` 执行，带 `NEWSNOW_ALERT_SOURCE/STATUS/MESSAGE`；备份成功+失败都告警，监控默认失败告警（`ALERT_ON_SUCCESS=1` 可开成功心跳）；`DRY_RUN=1` 抑制告警 |
| `PUBLIC_URLS` / `LOCAL_URLS` | 空 | 只检查显式列出的 URL，不主动扫描内部地址；默认不检查任何 URL |
| `MONITOR_SERVICES` | `newsnow` | `docker compose ps -q` + `docker inspect` 检查服务容器 running/health |
| `DIGEST_MAX_AGE_HOURS` | `2` | `digest.json` mtime 鲜度 + JSON 结构校验 |
| `TRANSLATION_MAX_AGE_HOURS` | `4` | `sensing-i18n/*.json` JSON 校验；优先看 `sensing-i18n/.last_run`（`sensing-translate.service` 的 `ExecStartPost` 每次成功运行更新）年龄，标记缺失/无效时回退到最新 JSON mtime 并告警（缓存无内容变化时不会重写，不会误报） |
| `SQLITE_CORE_TABLES` | `cache` | 校验时要求存在的核心表（表名来自代码 `server/database/cache.ts`；若启用登录/用户表可设 `cache user`，不存在的表不要写） |
| `DISK_PATHS` / `DISK_MIN_FREE_MB` | `/ $BACKUP_DIR` / `1024` | 监控磁盘剩余空间 |
| `LOG_FILE` / `MONITOR_LOG_FILE` | `/var/log/newsnow-backup.log` / `/var/log/newsnow-monitoring.log` | 脚本同时写 stdout，systemd 下进入 journal；`DRY_RUN=1` 不写日志/锁/备份 |
| `LOCK_FILE` | `/run/lock/newsnow-backup.lock` | `flock -n` 防并发 |

备份集合文件名：`newsnow-data.tar.gz`、`newsnow-src.tar.gz`、`newsnow-volume.tar.gz`（未 `SKIP_VOLUME=1` 时）、`newsnow-config.tar.gz`（配置了 `CONFIG_PATHS` 时）、`manifest.txt`、`SHA256SUMS`。所有文件在临时目录完成打包、`tar -tzf`、SHA-256 校验后才原子发布，失败不会留下半个集合、也不会删除旧备份。

### 访问日志/告警/翻译标记（P0-4 补充）

- **Caddy 访问日志**：`caddy/Caddyfile` 已加入三站点 JSON 访问日志（`/var/log/caddy/access-{main,sensing,api}.log`）；`format filter` 对 `request>remote_ip`/`request>client_ip` 做 `/24`（IPv4）/`/64`（IPv6）掩码，对 Cookie 做 SHA-256 截断、删除 Authorization、删除 `token` 查询参数；Caddy 内置 `roll_size 100MiB`/`roll_keep 5`，不依赖 logrotate。修改后备份旧文件、`caddy validate`、`systemctl reload caddy`；用带 `Cookie`/`Authorization`/`?token=` 的请求验证日志不泄露明文。
- **翻译运行标记**：`ops/sensing-translate.service` 增加 `ExecStartPost=/usr/bin/touch /opt/newsnow-data/sensing-i18n/.last_run`；`newsnow-monitoring.sh` 优先检查 `.last_run` 年龄，标记缺失/无效时回退到最新 JSON mtime 并告警；这样“缓存已最新但不重写文件”不会再被误报为 stale，测试 59 项覆盖 fallback/marker stale。
- **告警插件**：`/usr/local/bin/laizheli-alert` 把 `success/failure` 写到 `/var/log/laizheli-alerts.log`，可选 `LAZHEILI_ALERT_WEBHOOK_URL` 发送 JSON；在 `/etc/newsnow-ops.env`/`/etc/sensing-ops.env`（0600）设 `ALERT_CMD='/usr/local/bin/laizheli-alert'`。真实外部渠道（Telegram/邮件/Webhook）的 URL/token 只放环境文件，不提交 Git；用临时日志做一次强制失败测试，确认调用。

### VPS 安装命令（示例路径，按实际环境调整）

```bash
# 1) 环境文件（只写真实告警/异地命令，权限 600；不要提交到 Git）
sudo install -m 600 /opt/newsnow/ops/newsnow-ops.env.example /etc/newsnow-ops.env
sudoedit /etc/newsnow-ops.env      # 至少确认路径；按需填 ALERT_CMD / OFFSITE_CMD / PUBLIC_URLS

# 2) 脚本可执行（如果通过 Git 检出到 /opt/newsnow）
sudo chmod +x /opt/newsnow/ops/newsnow-backup.sh \
  /opt/newsnow/ops/newsnow-verify.sh /opt/newsnow/ops/newsnow-monitoring.sh

# 3) 安装 systemd unit（示例 unit 中 ExecStart 指向 /opt/newsnow/ops/...；路径不同请改 unit）
sudo install -m 644 /opt/newsnow/ops/newsnow-backup.service /etc/systemd/system/
sudo install -m 644 /opt/newsnow/ops/newsnow-backup.timer /etc/systemd/system/
sudo install -m 644 /opt/newsnow/ops/newsnow-monitoring.service /etc/systemd/system/
sudo install -m 644 /opt/newsnow/ops/newsnow-monitoring.timer /etc/systemd/system/
sudo systemctl daemon-reload

# 4) 先 dry-run / 手工验证（不写备份、不发告警）
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env DRY_RUN=1 /opt/newsnow/ops/newsnow-backup.sh
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env /opt/newsnow/ops/newsnow-backup.sh
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env /opt/newsnow/ops/newsnow-verify.sh --json
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env DRILL=1 /opt/newsnow/ops/newsnow-verify.sh
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env DRY_RUN=1 /opt/newsnow/ops/newsnow-monitoring.sh

# 5) 启用定时器
sudo systemctl enable --now newsnow-backup.timer newsnow-monitoring.timer
systemctl list-timers --all | grep -E 'newsnow-(backup|monitoring)'
# 查看 journal / 文件日志
journalctl -u newsnow-backup.service -n 100 --no-pager
sudo tail -n 100 /var/log/newsnow-backup.log /var/log/newsnow-monitoring.log
```

注意：unit 中的 `/opt/newsnow`、`/opt/newsnow-data`、`/var/backups/newsnow` 是当前 VPS 的示例路径；如果生产路径不同，修改 `/etc/newsnow-ops.env` 并同步调整 unit 的 `ExecStart`。`NEWSNOW_OPS_ENV` 仅用于手工运行时加载环境文件；systemd 通过 `EnvironmentFile=-/etc/newsnow-ops.env` 注入。

### 校验与恢复演练

```bash
# 校验最新集合；或指定名称/路径
/opt/newsnow/ops/newsnow-verify.sh
/opt/newsnow/ops/newsnow-verify.sh newsnow-20261217T033000Z
JSON=1 /opt/newsnow/ops/newsnow-verify.sh            # stdout 纯 JSON，供监控采集
DRILL=1 /opt/newsnow/ops/newsnow-verify.sh            # 临时目录解包全部 tar + DB 完整性
KEEP_TMP=1 DRILL=1 /opt/newsnow/ops/newsnow-verify.sh # 保留临时恢复目录用于检查
```

`DRILL=1` 只在 `mktemp -d` 中解包 `newsnow-data/src/config/volume`，在临时 SQLite 上执行 `PRAGMA integrity_check` 和核心表计数，结束后清理（`KEEP_TMP=1` 除外）；不会碰 `/opt/newsnow-data`、`/opt/newsnow` 或运行中的 volume。校验失败也会清理临时文件并返回非 0。

### 恢复步骤（先恢复到临时目录/新卷，不直接覆盖生产）

1. **数据目录**（示例）：
   ```bash
   setdir=/var/backups/newsnow/newsnow-<timestamp>
   tmp=$(mktemp -d)
   tar -xzf "$setdir/newsnow-data.tar.gz" -C "$tmp"
   # 检查 $tmp/archive、summaries、jobs、sensing-i18n、digest.json 等
   ```
   确认无误后，生产恢复前先对当前 `/opt/newsnow-data` 再做一次备份/移走保留；停止相关写入（`newsnow` 容器、`newsnow-summary.service`、`sensing-translate.timer` 等），将旧目录改名保留，把恢复内容放回 `/opt/newsnow-data` 并核对权限/属主，再启动服务。不要在运行中覆盖。
2. **源码/配置**：解包到临时目录检查后再替换；`.env`/密钥默认不在源码备份中，按现有 secret 管理方式注入。Caddyfile 恢复后执行 `caddy validate --config /etc/caddy/Caddyfile && systemctl reload caddy`（或现有 reload 方式）。
3. **SQLite volume**：优先恢复到**新 volume** 验证后再切换，保留旧 volume 回滚：
   ```bash
   setdir=/var/backups/newsnow/newsnow-<timestamp>
   newvol=newsnow_data_restore_$(date -u +%Y%m%dT%H%M%SZ)
   docker volume create "$newvol"
   docker run --rm --network none -v "$newvol:/data" -v "$setdir:/backup:ro" \
     --entrypoint sh python:3.12-alpine -c 'tar -xzf /backup/newsnow-volume.tar.gz -C /data'
   # 用临时容器/副本对 /data/db.sqlite3 做 PRAGMA integrity_check 与表计数；确认后再停止 newsnow，
   # 先备份当前 volume，再按 compose/override 切换 volume 或恢复旧卷，重启并验收。
   ```
   恢复前不要删除旧 volume/数据；切换前确认 `docs/DEPLOYMENT.md` 中的回切步骤。若必须停 writer，记录停机窗口并先备份当前 volume。
4. **恢复演练记录**：每季度至少执行一次 `DRILL=1`（可保留临时目录核对文件）并记录耗时/行数/表计数，按实际结果更新 RPO/RTO。

### RPO / RTO（NewsNow 侧）

- 默认每日 03:30 备份 + 保留 14 份：文件/数据/volume **RPO ≤ 24h**（`BACKUP_MAX_AGE_HOURS=26` 给 2h 余量）。需要更短 RPO 时提高 `newsnow-backup.timer` 频率（如每小时）并相应增大 `BACKUP_KEEP`（例如 48–72）；异地副本 RPO 取决于 `OFFSITE_CMD` 执行频率与目的地。
- 目标 **RTO ≤ 1–2h**：从本地备份恢复到临时目录/新卷验证，再按上述步骤切换；实际耗时以演练为准。
- Sensing 的 PostgreSQL RPO/RTO 由 Sensing 自己的备份脚本/runbook 负责（计划建议 DB ≤1h、文件 ≤24h），本脚本不重复。

### 回滚与限制

- 这些改动只新增运维脚本/unit/文档，不修改 NewsNow 应用代码；回滚：Git `git revert <commit>`（或切回上一提交），停止并禁用 `newsnow-backup.timer` / `newsnow-monitoring.timer`，移除 `/etc/systemd/system/newsnow-*.service|timer` 后 `systemctl daemon-reload`；已生成备份不受影响。
- 备份默认不加密；需要加密/异地请在 `OFFSITE_CMD` 中做（如 rclone crypt / age / restic），并妥善保护 `ALERT_CMD` / webhook URL；不要把 `.env`、密钥、备份或数据库提交到 Git（`.gitignore` 已忽略 `.env*`、`.data`、`*.bak*` 等）。
- SQLite 在线备份依赖临时镜像（默认 `python:3.12-alpine`，需本地已有或可拉取；无法拉取时用 `VOLUME_HELPER_IMAGE` 指向本地 python3+sqlite3 镜像）。volume 以只读方式挂载后用 SQLite backup API 备份；极少数 WAL 只读打开受限场景可能失败并告警，不会退化为直接拷贝正在写入的 DB 文件。
- 监控脚本只检查显式 `PUBLIC_URLS`/`LOCAL_URLS`，默认空；容器检查依赖 `/opt/newsnow/docker-compose.yml`（或配置的 `COMPOSE_CMD`）；`sensing-i18n` 鲜度按最新缓存文件 mtime 判断（内容长期无变化时 mtime 不变，可调大阈值或按需改为其它状态源）。
- 未包含日志轮转（`newsnow-backup.log`/`newsnow-monitoring.log`），生产可按需配置 logrotate；未自动加密/上传；未自动覆盖生产恢复；`ALERT_CMD`/`OFFSITE_CMD` 为运维自备命令，脚本只传递环境变量和状态。
