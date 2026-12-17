# 部署与运维手册（NewsNow / laizheli.cloud）

本文件补充 NewsNow 生产部署相关的备份、恢复演练、监控与回滚；应用功能/开发说明见仓库根 `README.md`，Sensing 翻译与摘要 worker 说明见 `ops/README.md`。

> 生产路径示例（以当前 VPS 为准，可按环境调整）：
> - NewsNow 源码/配置：`/opt/newsnow`
> - NewsNow 数据：`/opt/newsnow-data`（archive / summaries / jobs / raw / digest.json / sensing-i18n / venv 等）
> - Docker volume：`newsnow_data`（SQLite `db.sqlite3`，容器内 `/usr/app/.data`）
> - 备份目录：`/var/backups/newsnow`
> - 环境文件：`/etc/newsnow-ops.env`（root 可读，权限 600，不进入 Git）
> - Caddy 配置：`/etc/caddy/Caddyfile`

## 1. NewsNow 与 Sensing 的边界

- **NewsNow 侧**由本仓库的 `ops/newsnow-backup.sh`、`ops/newsnow-verify.sh`、`ops/newsnow-monitoring.sh` 负责：
  - 备份 `/opt/newsnow-data`（含 `sensing-i18n/` 翻译缓存）、`/opt/newsnow` 源码、Docker volume `newsnow_data` 的 SQLite 在线一致备份、可选 `CONFIG_PATHS`（如 `/etc/caddy/Caddyfile`）。
  - 校验备份集合与临时目录恢复演练；监控 NewsNow 容器、显式 URL、digest/翻译/备份鲜度与磁盘。
- **Sensing-agent 侧**（PostgreSQL、pgvector、其应用代码/配置/用户数据）已有独立的 `Sensing-agent/scripts/backup.sh`、`restore.sh` 及监控脚本；**不要在 NewsNow 脚本里重复备份 Sensing DB**，也不要在本任务中修改 Sensing 的生产代码/数据。两者共用同一台 VPS 磁盘时，请确保各自的备份目录、保留策略和异地副本都覆盖到。
- Redis/broker/cache 可按需重建；Sensing 的 beat schedule 等元数据按 Sensing 自己的 runbook 处理。

## 2. 文件与策略

| 文件 | 说明 |
| --- | --- |
| `ops/newsnow-backup.sh` | 创建时间戳集合 `BACKUP_DIR/newsnow-<UTC>/`：`newsnow-data.tar.gz`、`newsnow-src.tar.gz`、`newsnow-volume.tar.gz`（默认）、可选 `newsnow-config.tar.gz`、`manifest.txt`、`SHA256SUMS` |
| `ops/newsnow-verify.sh` | 校验最新或指定集合：`tar -tzf`、SHA-256、大小、年龄、必需数据目录；Python sqlite3 校验 `db.sqlite3` 的 `PRAGMA integrity_check` 与核心表计数；`DRILL=1` 临时目录恢复全部归档 |
| `ops/newsnow-monitoring.sh` | 只读检查：compose 服务容器的 running/health、显式 `PUBLIC_URLS`/`LOCAL_URLS`、digest mtime+JSON、`sensing-i18n` mtime+JSON、最新备份年龄、磁盘空间；失败非 0 并调用 `ALERT_CMD` |
| `ops/newsnow-ops.env.example` | 所有可配置变量模板（不含真实 secrets） |
| `ops/newsnow-backup.service/.timer` | 每日 03:30（带随机延迟）自动备份，`Persistent=true` |
| `ops/newsnow-monitoring.service/.timer` | 每 10 分钟监控（`OnBootSec=3min`、`OnUnitActiveSec=10min`） |
| `ops/test-newsnow-ops.sh` | 临时目录 + 假 Docker wrapper 的非破坏性测试 |

默认策略：

- `DATA_DIR=/opt/newsnow-data`，默认 `EXCLUDE="venv .venv __pycache__"`（包含 archive/summaries/jobs/raw/digest.json/sensing-i18n 等）。
- `SRC_DIR=/opt/newsnow`，默认排除 `node_modules`、`dist`、`.git`、`.env`、`.env.*`、`*.pem`、`*.key`；只有显式 `EXTRA_INCLUDE_SECRETS=1` 才包含密钥/环境文件并打印告警，此时必须确保备份目的地加密/离线。
- volume SQLite 通过临时 Python Alpine 容器（默认 `python:3.12-alpine`，可配 `VOLUME_HELPER_IMAGE`）只读挂载 `newsnow_data`，用 Python sqlite3 的在线备份 API 生成一致快照，再把快照与其它 volume 文件打成 `newsnow-volume.tar.gz`；**不使用直接拷贝正在写入的 SQLite 文件作为主备份，不需要停止 writer**。如果确实需要停 writer 做特殊维护，必须先记录停机窗口、手动备份当前 volume，并准备回滚步骤。
- `BACKUP_KEEP=14`（建议 14–30）按时间保留最近 N 个集合；`BACKUP_MIN_FREE_MB=1024`；`BACKUP_MAX_AGE_HOURS=26`。
- 每次备份先在 `BACKUP_DIR/.tmp-*` 中完成打包、`tar -tzf` 与 SHA-256 自检，再原子移动到最终集合；失败会清理临时目录、保留旧备份、返回非 0 并告警。
- `OFFSITE_CMD` 在本地轮转**之前**执行，环境变量含 `NEWSNOW_BACKUP_SET`、`NEWSNOW_BACKUP_DIR`、`NEWSNOW_BACKUP_FILES`、`BACKUP_SET_DIR`；失败时新备份保留、轮转跳过、任务失败告警。
- `ALERT_CMD` 由 `bash -c` 执行，环境变量 `NEWSNOW_ALERT_SOURCE`、`NEWSNOW_ALERT_STATUS=success|failure`、`NEWSNOW_ALERT_MESSAGE`；备份成功/失败都调用，监控默认仅失败调用（`ALERT_ON_SUCCESS=1` 可开启成功心跳）。`DRY_RUN=1` 抑制所有告警。
- 备份/监控日志同时输出到 stdout（systemd 下进入 journal）和 `LOG_FILE`/`MONITOR_LOG_FILE`；`DRY_RUN=1` 不写日志/锁/备份，只读。
- `flock -n`（`LOCK_FILE`）防止备份并发；`BACKUP_MIN_FREE_MB` 不足时在写入前失败。

## 3. VPS 安装与启用

以下命令假设仓库检出在 `/opt/newsnow`，备份/监控脚本随仓库一起发布；如果实际路径不同，请同步修改 unit 的 `ExecStart` 和 `/etc/newsnow-ops.env` 中的路径。

```bash
# 环境变量（模板无真实 secrets；安装后手工编辑）
sudo install -m 600 /opt/newsnow/ops/newsnow-ops.env.example /etc/newsnow-ops.env
sudoedit /etc/newsnow-ops.env
# 至少核对：BACKUP_DIR、DATA_DIR、SRC_DIR、VOLUME_NAME、CONFIG_PATHS、
#           DIGEST_FILE、TRANSLATION_DIR、COMPOSE_CMD、DISK_PATHS、
#           ALERT_CMD、OFFSITE_CMD、PUBLIC_URLS、LOCAL_URLS

# 脚本权限
sudo chmod +x /opt/newsnow/ops/newsnow-backup.sh \
  /opt/newsnow/ops/newsnow-verify.sh /opt/newsnow/ops/newsnow-monitoring.sh

# systemd unit / timer
sudo install -m 644 /opt/newsnow/ops/newsnow-backup.service /etc/systemd/system/
sudo install -m 644 /opt/newsnow/ops/newsnow-backup.timer /etc/systemd/system/
sudo install -m 644 /opt/newsnow/ops/newsnow-monitoring.service /etc/systemd/system/
sudo install -m 644 /opt/newsnow/ops/newsnow-monitoring.timer /etc/systemd/system/
sudo systemctl daemon-reload
```

首次启用前手工验证：

```bash
# 1) dry-run：检查路径/工具/磁盘/配置，不写任何备份/日志/锁，不发告警
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env DRY_RUN=1 /opt/newsnow/ops/newsnow-backup.sh

# 2) 首次真实备份（会写 /var/backups/newsnow，不修改 /opt/newsnow* 或 volume）
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env /opt/newsnow/ops/newsnow-backup.sh

# 3) 校验（默认只读，临时目录仅用于解出 SQLite 检查）
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env /opt/newsnow/ops/newsnow-verify.sh
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env JSON=1 /opt/newsnow/ops/newsnow-verify.sh

# 4) 恢复演练（只在临时目录/临时 DB；不碰生产）
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env DRILL=1 /opt/newsnow/ops/newsnow-verify.sh

# 5) 监控 dry-run 与真实运行；故障测试可临时把 PUBLIC_URLS 指向不可达地址或用测试 webhook
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env DRY_RUN=1 /opt/newsnow/ops/newsnow-monitoring.sh
sudo env NEWSNOW_OPS_ENV=/etc/newsnow-ops.env /opt/newsnow/ops/newsnow-monitoring.sh

# 6) 启用定时器
sudo systemctl enable --now newsnow-backup.timer newsnow-monitoring.timer
systemctl list-timers --all | grep -E 'newsnow-(backup|monitoring)'
journalctl -u newsnow-backup.service -n 100 --no-pager
journalctl -u newsnow-monitoring.service -n 100 --no-pager
```

环境变量完整清单见 `ops/newsnow-ops.env.example`。在 `/etc/newsnow-ops.env` 中配置真实 `ALERT_CMD`（如 webhook/Telegram/邮件命令）后，可用一次手工失败或 `DRY_RUN=0` 的测试确认告警可达；不要把 webhook URL/token 写入 Git、日志或提交信息。

## 4. 校验、恢复演练与恢复步骤

### 校验与演练

```bash
# 最新集合 / 指定名称或路径
/opt/newsnow/ops/newsnow-verify.sh
/opt/newsnow/ops/newsnow-verify.sh newsnow-20261217T033000Z
/opt/newsnow/ops/newsnow-verify.sh /var/backups/newsnow/newsnow-20261217T033000Z

# 供监控采集的 JSON 输出（失败也输出 error JSON 并返回非 0）
JSON=1 /opt/newsnow/ops/newsnow-verify.sh

# 恢复演练：临时目录解包 data/src/config/volume，在临时 SQLite 上 integrity_check+表计数
DRILL=1 /opt/newsnow/ops/newsnow-verify.sh
KEEP_TMP=1 DRILL=1 /opt/newsnow/ops/newsnow-verify.sh  # 保留临时目录供人工检查
```

- `SQLITE_CORE_TABLES` 默认 `cache`（来自 `server/database/cache.ts`，`cache` 表始终创建）。如生产已初始化登录/`user` 表，可设 `SQLITE_CORE_TABLES="cache user"`；不要配置生产中不存在的表名，否则校验会按缺失核心表失败。
- `REQUIRED_DATA_PATHS` 默认要求 DATA_DIR 归档含 `archive summaries jobs sensing-i18n`；确认生产实际目录后可按需调整。
- 校验默认只读，不在备份集合或生产目录写文件；`DRILL` 及 SQLite 检查只使用 `mktemp -d`（`TMPDIR` 可配），结束后自动清理（`KEEP_TMP=1` 保留，失败时只要未设 `KEEP_TMP=1` 也会清理）。

### tar 恢复（先到临时目录）

```bash
setdir=/var/backups/newsnow/newsnow-<UTC>
tmp=$(mktemp -d)
tar -xzf "$setdir/newsnow-data.tar.gz" -C "$tmp"
# 检查 $tmp/archive、$tmp/summaries、$tmp/jobs、$tmp/sensing-i18n、$tmp/digest.json 等
# 需要恢复生产时：先备份/移走当前目录，停止写入服务后再切换，不在运行中覆盖
```

源码/配置同理解包到临时目录；`.env`/密钥默认不在源码归档中，恢复后按现有 secret 管理方式注入；Caddyfile 恢复后先 `caddy validate --config /etc/caddy/Caddyfile` 再 reload。

### SQLite volume 恢复（新卷验证后再切换）

```bash
setdir=/var/backups/newsnow/newsnow-<UTC>
newvol=newsnow_data_restore_$(date -u +%Y%m%dT%H%M%SZ)
docker volume create "$newvol"
docker run --rm --network none -v "$newvol:/data" -v "$setdir:/backup:ro" \
  --entrypoint sh python:3.12-alpine -c 'tar -xzf /backup/newsnow-volume.tar.gz -C /data'
# 用临时容器/副本对 /data/db.sqlite3 做 PRAGMA integrity_check 与核心表计数；
# 确认无误后停止 newsnow，先备份当前 volume，再通过 compose/override 切换 volume 或恢复旧卷。
```

不要在服务运行中直接覆盖现网 `newsnow_data`/`/opt/newsnow-data`；保留旧 volume 和旧数据目录，以便切换失败时立即回切。

## 4.1 访问日志/告警/翻译标记（P0-4 补充）

- **Caddy 访问日志**：`caddy/Caddyfile` 已加入三站点 JSON 访问日志（`/var/log/caddy/access-{main,sensing,api}.log`）；`format filter` 掩码 `remote_ip`/`client_ip`（IPv4 /24、IPv6 /64）、对 Cookie 做 SHA-256 截断、删除 Authorization、删除 `token` 查询参数；Caddy 内置 `roll_size 100MiB`/`roll_keep 5`。修改前备份 `/etc/caddy/Caddyfile`，`caddy validate` 后 `systemctl reload caddy`；用带 `Cookie`/`Authorization`/`?token=` 的请求验证日志不泄露明文。
- **翻译运行标记**：`ops/sensing-translate.service` 增加 `ExecStartPost=/usr/bin/touch /opt/newsnow-data/sensing-i18n/.last_run`；`newsnow-monitoring.sh` 优先检查 `.last_run` 年龄，标记缺失/无效时回退到最新 JSON mtime 并告警。这样“缓存已最新但不重写文件”不会误报 stale；测试 59 项覆盖 fallback/marker stale。
- **告警插件**：`/usr/local/bin/laizheli-alert` 写 `/var/log/laizheli-alerts.log`，可选 `LAZHEILI_ALERT_WEBHOOK_URL` 发送 JSON；在 `/etc/newsnow-ops.env`/`/etc/sensing-ops.env`（0600）设 `ALERT_CMD='/usr/local/bin/laizheli-alert'`。真实外部渠道的 URL/token 只放环境文件，不提交 Git；用临时日志做一次强制失败测试。

## 5. RPO / RTO 与告警验收

- 默认每日 03:30 备份，`BACKUP_KEEP=14`：NewsNow 文件/数据/volume 的 RPO ≤ 24h（监控阈值 26h 留余量），RTO 目标 ≤ 1–2h（以实际恢复演练为准）。需要更短 RPO 可把 `newsnow-backup.timer` 调为每小时并提高 `BACKUP_KEEP`/异地频率。
- Sensing 的 PostgreSQL 备份 RPO/RTO 由 `Sensing-agent` 自己脚本负责（计划建议 DB ≤1h、文件 ≤24h），NewsNow 脚本不重复其 DB 备份。
- 验收：`systemctl list-timers` 可见备份/监控定时器；手工执行 backup/verify/DRILL/monitoring 成功；故意让监控失败（例如临时把 `PUBLIC_URLS` 指向不可达地址、停止测试容器/或通过测试环境）确认 `ALERT_CMD` 被调用且日志可查询；确认 `DRY_RUN=1` 不写文件、不告警、监控仍返回 0。

## 6. 回滚

- 本次只新增 NewsNow 运维脚本/unit/文档，不修改 NewsNow 应用代码；回滚脚本/配置：切回上一提交（`git revert <commit>` 或 `git checkout <previous-good-commit>`），停止并禁用 `newsnow-backup.timer` 与 `newsnow-monitoring.timer`，移除已安装的 `/etc/systemd/system/newsnow-*.service|timer` 后 `systemctl daemon-reload`。
- 已生成的 `/var/backups/newsnow/*` 备份不因回滚脚本而删除；如不再需要可按人工确认后清理。
- 生产应用回滚仍按部署流程执行（保留当前配置/override 和 secrets）；数据库/数据恢复使用上一节“先临时验证、保留旧卷/旧目录、失败回切”的流程。

## 7. secrets 与限制

- 不要把备份、SQLite 数据库、`.env`/密钥、`/etc/newsnow-ops.env` 中的真实值提交到 Git；`EXTRA_INCLUDE_SECRETS=1` 仅在备份目的地加密/离线时使用，并注意日志告警中不要泄露消息内容以外的敏感信息。
- 备份默认不加密、不自动上传；异地/加密通过 `OFFSITE_CMD` 实现（如 rclone crypt/age/restic），失败会告警并跳过轮转。
- SQLite 在线备份需要临时镜像可用（默认 `python:3.12-alpine`，可用 `VOLUME_HELPER_IMAGE` 覆盖为本地 python3+sqlite3 镜像）；只读挂载下极少数 WAL 场景可能无法在线打开，此时任务失败告警而不会退化为复制活跃 DB 文件。
- 监控只检查显式 URL，默认不扫描任何内部/公网地址；容器检查依赖 `COMPOSE_CMD` 指向生产 compose 文件；翻译缓存优先看 `sensing-i18n/.last_run`（服务成功运行时更新）的年龄，标记缺失/无效时回退到最新 JSON mtime 并告警，内容长期不变时不会因 mtime 误报 stale，可按需调大 `TRANSLATION_MAX_AGE_HOURS`。
- 不包含备份/监控日志轮转与自动生产恢复；Caddy 访问日志由 Caddy 内置 roll 处理，日志/告警命令与异地命令由部署环境配置。
