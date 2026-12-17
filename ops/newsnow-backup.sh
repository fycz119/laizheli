#!/usr/bin/env bash
# NewsNow backup: DATA_DIR tarball, SRC_DIR tarball, SQLite Docker volume online
# backup, optional config paths, validation, offsite hook, retention and alerts.
# Non-destructive to source/data/volume; only writes inside BACKUP_DIR (+ LOG_FILE/LOCK_FILE).
set -euo pipefail
umask 077

if [[ -n "${NEWSNOW_OPS_ENV:-}" ]]; then
  [[ -r "$NEWSNOW_OPS_ENV" ]] || { echo "ERROR: cannot read NEWSNOW_OPS_ENV=$NEWSNOW_OPS_ENV" >&2; exit 1; }
  set -a
  # shellcheck disable=SC1090
  . "$NEWSNOW_OPS_ENV"
  set +a
fi

BACKUP_DIR="${BACKUP_DIR:-/var/backups/newsnow}"
BACKUP_PREFIX="${BACKUP_PREFIX:-newsnow-}"
BACKUP_KEEP="${BACKUP_KEEP:-${KEEP:-14}}"
BACKUP_MIN_FREE_MB="${BACKUP_MIN_FREE_MB:-1024}"
DATA_DIR="${DATA_DIR:-/opt/newsnow-data}"
SRC_DIR="${SRC_DIR:-/opt/newsnow}"
EXCLUDE="${EXCLUDE:-venv .venv __pycache__}"
SRC_EXCLUDE="${SRC_EXCLUDE:-}"
CONFIG_PATHS="${CONFIG_PATHS:-}"
VOLUME_NAME="${VOLUME_NAME:-${VOLUME:-newsnow_data}}"
VOLUME_DB_NAME="${VOLUME_DB_NAME:-db.sqlite3}"
VOLUME_HELPER_IMAGE="${VOLUME_HELPER_IMAGE:-python:3.12-alpine}"
DOCKER_CMD="${DOCKER_CMD:-docker}"
SKIP_VOLUME="${SKIP_VOLUME:-0}"
EXTRA_INCLUDE_SECRETS="${EXTRA_INCLUDE_SECRETS:-0}"
OFFSITE_CMD="${OFFSITE_CMD:-}"
ALERT_CMD="${ALERT_CMD:-}"
LOG_FILE="${LOG_FILE:-/var/log/newsnow-backup.log}"
LOCK_FILE="${LOCK_FILE:-/run/lock/newsnow-backup.lock}"
DRY_RUN="${DRY_RUN:-0}"

STAGING=""
SET_DIR=""
SET_NAME=""
ALERT_DONE=0
MANIFEST_FILE_LINES=""
MANIFEST_EXTRA=""
declare -a ARTIFACTS=()
LOG_READY=0

is_true() {
  case "${1:-}" in
    1|true|TRUE|yes|YES|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

log() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) [newsnow-backup] $*"
  printf '%s\n' "$line"
  if ! is_true "$DRY_RUN" && [[ -n "$LOG_FILE" ]]; then
    if [[ "$LOG_READY" -eq 0 ]]; then
      mkdir -p -- "$(dirname -- "$LOG_FILE")" 2>/dev/null || true
      LOG_READY=1
    fi
    printf '%s\n' "$line" >>"$LOG_FILE" 2>/dev/null || true
  fi
}

cleanup_staging() {
  if [[ -n "$STAGING" && -d "$STAGING" ]]; then
    rm -rf -- "$STAGING"
  fi
  STAGING=""
}

alert_once() {
  local status="$1" message="$2"
  if [[ "$ALERT_DONE" -eq 1 ]]; then return 0; fi
  ALERT_DONE=1
  if is_true "$DRY_RUN"; then
    log "DRY_RUN: would call ALERT_CMD status=$status message=$message"
    return 0
  fi
  if [[ -z "$ALERT_CMD" ]]; then return 0; fi
  log "ALERT_CMD status=$status message=$message"
  if NEWSNOW_ALERT_SOURCE="newsnow-backup" \
     NEWSNOW_ALERT_STATUS="$status" \
     NEWSNOW_ALERT_MESSAGE="$message" \
     NEWSNOW_BACKUP_DIR="$BACKUP_DIR" \
     NEWSNOW_BACKUP_SET="${SET_DIR:-}" \
     NEWSNOW_BACKUP_SET_NAME="${SET_NAME:-}" \
     bash -c "$ALERT_CMD"; then
    return 0
  fi
  log "WARN: ALERT_CMD failed (status=$status)"
  return 0
}

fail() {
  local message="$*"
  log "ERROR: $message"
  alert_once "failure" "$message"
  exit 1
}

on_exit() {
  local rc=$?
  if [[ "$rc" -ne 0 ]]; then
    alert_once "failure" "backup failed unexpectedly (exit $rc)"
  fi
  cleanup_staging
}
trap on_exit EXIT

parse_cmd() {
  local raw="$1"
  local -n out_arr="$2"
  out_arr=()
  if [[ -n "$raw" ]]; then
    read -r -a out_arr <<<"$raw"
  fi
}

record_artifact() {
  local file="$1" name entries="" size sha
  name="$(basename -- "$file")"
  if [[ "$name" == *.tar.gz ]]; then
    local count
    if ! count="$(tar -tzf "$file" | wc -l)"; then
      fail "tar validation failed: $name"
    fi
    count="${count//[[:space:]]/}"
    if [[ ! "$count" =~ ^[0-9]+$ ]] || [[ "$count" -le 0 ]]; then
      fail "tar archive is empty or unreadable: $name"
    fi
    entries="$count"
  fi
  if ! size="$(stat -c %s -- "$file")"; then
    fail "cannot stat artifact: $name"
  fi
  if [[ ! "$size" =~ ^[0-9]+$ ]] || [[ "$size" -le 0 ]]; then
    fail "artifact is empty: $name"
  fi
  if ! sha="$(sha256sum -- "$file" | awk '{print $1}')"; then
    fail "sha256sum failed: $name"
  fi
  if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
    fail "invalid sha256 for: $name"
  fi
  printf '%s  %s\n' "$sha" "$name" >>"$STAGING/SHA256SUMS"
  ARTIFACTS+=("$name")
  if [[ -n "$entries" ]]; then
    MANIFEST_FILE_LINES+="file $name size=$size sha256=$sha entries=$entries"$'\n'
    log "artifact=$name size=$size sha256=$sha entries=$entries"
  else
    MANIFEST_FILE_LINES+="file $name size=$size sha256=$sha"$'\n'
    log "artifact=$name size=$size sha256=$sha"
  fi
}

rotate_old_backups() {
  local keep="$1"
  local -a all_sets=()
  local count remove_count target i
  mapfile -t all_sets < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name "${BACKUP_PREFIX}*" -printf '%p\n' 2>/dev/null | LC_ALL=C sort)
  count=${#all_sets[@]}
  if (( count <= keep )); then
    log "rotation: $count set(s) present, keep=$keep"
    return 0
  fi
  remove_count=$((count - keep))
  log "rotation: $count set(s) present, keep=$keep, removing $remove_count oldest"
  for ((i = 0; i < remove_count; i++)); do
    target="${all_sets[$i]}"
    if [[ "$target" == "$SET_DIR" ]]; then
      log "WARN: not removing current backup set: $target"
      continue
    fi
    log "rotation: removing old backup $target"
    rm -rf -- "$target" || fail "failed to remove old backup: $target"
  done
}

VOLUME_PY="$(cat <<'PY'
import json
import os
import sqlite3
import sys
import tarfile

def die(msg):
    print("ERROR: " + str(msg), file=sys.stderr)
    sys.exit(2)

data_dir = "/data"
out_dir = "/out"
db_rel = os.environ.get("VOLUME_DB_NAME", "db.sqlite3").strip().lstrip("/")
if not db_rel:
    die("VOLUME_DB_NAME is empty")
src_db = os.path.join(data_dir, db_rel)
if not os.path.isfile(src_db):
    die("SQLite database not found in volume: " + src_db)

backup_db = os.path.join(out_dir, "db.sqlite3")
src = None
dst = None
try:
    src = sqlite3.connect("file:" + src_db + "?mode=ro", uri=True, timeout=30)
    src.execute("PRAGMA busy_timeout = 30000")
    dst = sqlite3.connect(backup_db, timeout=30)
    src.backup(dst)
    dst.commit()
    try:
        dst.execute("PRAGMA journal_mode = DELETE")
        dst.commit()
    except sqlite3.Error:
        pass
except Exception as exc:
    die("SQLite online backup failed: " + str(exc))
finally:
    if dst is not None:
        dst.close()
    if src is not None:
        src.close()

chk = None
try:
    chk = sqlite3.connect(backup_db, timeout=30)
    rows = [row[0] for row in chk.execute("PRAGMA integrity_check").fetchall()]
    if rows != ["ok"]:
        die("backup SQLite integrity_check failed: " + repr(rows))
    tables = [
        row[0]
        for row in chk.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
        ).fetchall()
    ]
    counts = {}
    for table in tables:
        quoted = '"' + table.replace('"', '""') + '"'
        counts[table] = chk.execute("SELECT COUNT(*) FROM " + quoted).fetchone()[0]
except sqlite3.Error as exc:
    die("SQLite backup verification failed: " + str(exc))
finally:
    if chk is not None:
        chk.close()

with open(os.path.join(out_dir, "volume-db-meta.txt"), "w", encoding="utf-8") as fh:
    fh.write("tables=" + ",".join(tables) + "\n")
    fh.write("counts=" + json.dumps(counts, separators=(",", ":")) + "\n")

skip = {db_rel, db_rel + "-wal", db_rel + "-shm", db_rel + "-journal"}

def filter_member(ti):
    name = ti.name[2:] if ti.name.startswith("./") else ti.name
    for skipped in skip:
        if name == skipped or name.startswith(skipped + "/"):
            return None
    return ti

arc_path = os.path.join(out_dir, "newsnow-volume.tar.gz")
try:
    with tarfile.open(arc_path, "w:gz") as tf:
        tf.add(backup_db, arcname=db_rel)
        for entry in sorted(os.listdir(data_dir)):
            tf.add(os.path.join(data_dir, entry), arcname=entry, recursive=True, filter=filter_member)
except Exception as exc:
    die("failed to create volume archive: " + str(exc))
PY
)"

main() {
  local ts base_name suffix
  local -a src_patterns=()
  local -a src_exclude_args=()
  local -a config_args=()
  local -a config_norm=()
  local -a docker_arr=()
  local check_dir free_mb path pattern
  local created_epoch created_utc includes_secrets=0 volume_included=0 volout

  if ! [[ "$BACKUP_KEEP" =~ ^[0-9]+$ ]] || [[ "$BACKUP_KEEP" -lt 1 ]]; then
    fail "BACKUP_KEEP must be a positive integer (got: $BACKUP_KEEP)"
  fi
  if ! [[ "$BACKUP_MIN_FREE_MB" =~ ^[0-9]+$ ]]; then
    fail "BACKUP_MIN_FREE_MB must be a non-negative integer (got: $BACKUP_MIN_FREE_MB)"
  fi

  for cmd in tar sha256sum df stat awk wc du date flock; do
    command -v "$cmd" >/dev/null 2>&1 || fail "required command not found: $cmd"
  done

  parse_cmd "$DOCKER_CMD" docker_arr
  if [[ "${#docker_arr[@]}" -eq 0 ]]; then
    fail "DOCKER_CMD is empty"
  fi

  if ! is_true "$SKIP_VOLUME"; then
    command -v "${docker_arr[0]}" >/dev/null 2>&1 || fail "Docker command not found: ${docker_arr[0]}"
  fi

  [[ -d "$DATA_DIR" ]] || fail "DATA_DIR not found: $DATA_DIR"
  [[ -d "$SRC_DIR" ]] || fail "SRC_DIR not found: $SRC_DIR"

  local backup_norm="${BACKUP_DIR%/}"
  local protected_norm
  for protected_norm in "$DATA_DIR" "$SRC_DIR"; do
    protected_norm="${protected_norm%/}"
    if [[ "$backup_norm" == "$protected_norm" || "$backup_norm" == "$protected_norm"/* ]]; then
      fail "refusing to use BACKUP_DIR inside/equal to protected directory: $BACKUP_DIR"
    fi
  done

  if [[ -n "$CONFIG_PATHS" ]]; then
    read -r -a config_args <<<"$CONFIG_PATHS"
    for path in "${config_args[@]}"; do
      [[ "$path" == /* ]] || fail "CONFIG_PATHS entries must be absolute paths: $path"
      [[ -r "$path" ]] || fail "CONFIG_PATHS entry not readable: $path"
      config_norm+=("${path#/}")
    done
  fi

  if ! is_true "$DRY_RUN"; then
    mkdir -p -- "$(dirname -- "$LOCK_FILE")" 2>/dev/null || true
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
      fail "another backup is already running (lock: $LOCK_FILE)"
    fi
    log "lock acquired: $LOCK_FILE"
  else
    log "DRY_RUN: not writing lock/log/backup files"
  fi

  if [[ ! -d "$BACKUP_DIR" ]]; then
    if is_true "$DRY_RUN"; then
      check_dir="$(dirname -- "$BACKUP_DIR")"
      while [[ ! -d "$check_dir" && "$check_dir" != "/" ]]; do
        check_dir="$(dirname -- "$check_dir")"
      done
    else
      mkdir -p -- "$BACKUP_DIR" || fail "cannot create BACKUP_DIR: $BACKUP_DIR"
      check_dir="$BACKUP_DIR"
    fi
  else
    check_dir="$BACKUP_DIR"
  fi
  if ! free_mb="$(df -Pm -- "$check_dir" | awk 'NR==2 {print $4}')"; then
    fail "df failed for: $check_dir"
  fi
  if [[ ! "$free_mb" =~ ^[0-9]+$ ]] || [[ "$free_mb" -lt "$BACKUP_MIN_FREE_MB" ]]; then
    fail "insufficient free space on $check_dir: ${free_mb:-unknown} MB < ${BACKUP_MIN_FREE_MB} MB"
  fi
  log "free space on $check_dir: ${free_mb} MB (min ${BACKUP_MIN_FREE_MB} MB)"

  if is_true "$SKIP_VOLUME"; then
    log "WARNING: SKIP_VOLUME=1, Docker volume backup will be skipped"
  fi
  if is_true "$EXTRA_INCLUDE_SECRETS"; then
    log "WARNING: EXTRA_INCLUDE_SECRETS=1, SRC_DIR archive may include .env/keys; store backups encrypted/offline"
  fi
  if ! is_true "$DRY_RUN" && ! is_true "$SKIP_VOLUME"; then
    if ! "${docker_arr[@]}" volume inspect "$VOLUME_NAME" >/dev/null 2>&1; then
      fail "Docker volume not found: $VOLUME_NAME"
    fi
  fi

  if is_true "$DRY_RUN"; then
    log "DRY_RUN plan: DATA_DIR=$DATA_DIR EXCLUDE=[$EXCLUDE] SRC_DIR=$SRC_DIR CONFIG_PATHS=[$CONFIG_PATHS]"
    log "DRY_RUN plan: VOLUME=$VOLUME_NAME DB=$VOLUME_DB_NAME SKIP_VOLUME=$SKIP_VOLUME EXTRA_INCLUDE_SECRETS=$EXTRA_INCLUDE_SECRETS BACKUP_KEEP=$BACKUP_KEEP"
    log "DRY_RUN complete: no files were written"
    return 0
  fi

  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  base_name="${BACKUP_PREFIX}${ts}"
  SET_NAME="$base_name"
  suffix=1
  while [[ -e "$BACKUP_DIR/$SET_NAME" || -e "$BACKUP_DIR/.tmp-$SET_NAME" ]]; do
    SET_NAME="${base_name}-${suffix}"
    suffix=$((suffix + 1))
  done
  if ! STAGING="$(mktemp -d "$BACKUP_DIR/.tmp-${SET_NAME}.XXXXXX")"; then
    fail "cannot create staging directory in $BACKUP_DIR"
  fi
  log "starting backup set=$SET_NAME staging=$STAGING"

  # DATA_DIR
  local -a data_tar_args=()
  if [[ -n "$EXCLUDE" ]]; then
    local -a data_patterns=()
    read -r -a data_patterns <<<"$EXCLUDE"
    for pattern in "${data_patterns[@]}"; do
      data_tar_args+=("--exclude=$pattern")
    done
  fi
  if ((${#data_tar_args[@]})); then
    tar -C "$DATA_DIR" "${data_tar_args[@]}" -czf "$STAGING/newsnow-data.tar.gz" . || fail "failed to archive DATA_DIR: $DATA_DIR"
  else
    tar -C "$DATA_DIR" -czf "$STAGING/newsnow-data.tar.gz" . || fail "failed to archive DATA_DIR: $DATA_DIR"
  fi
  record_artifact "$STAGING/newsnow-data.tar.gz"

  # SRC_DIR
  src_patterns=(node_modules dist .git)
  if ! is_true "$EXTRA_INCLUDE_SECRETS"; then
    src_patterns+=(.env ".env.*" "*.pem" "*.key")
  fi
  if [[ -n "$SRC_EXCLUDE" ]]; then
    local -a extra_src_patterns=()
    read -r -a extra_src_patterns <<<"$SRC_EXCLUDE"
    src_patterns+=("${extra_src_patterns[@]}")
  fi
  for pattern in "${src_patterns[@]}"; do
    src_exclude_args+=("--exclude=$pattern")
  done
  tar -C "$SRC_DIR" "${src_exclude_args[@]}" -czf "$STAGING/newsnow-src.tar.gz" . || fail "failed to archive SRC_DIR: $SRC_DIR"
  record_artifact "$STAGING/newsnow-src.tar.gz"

  # Optional config files (archived relative to / so extraction can target a temp dir)
  if ((${#config_norm[@]})); then
    tar -C / -czf "$STAGING/newsnow-config.tar.gz" "${config_norm[@]}" || fail "failed to archive CONFIG_PATHS"
    record_artifact "$STAGING/newsnow-config.tar.gz"
  fi

  # Docker volume with SQLite online backup
  if is_true "$SKIP_VOLUME"; then
    volume_included=0
    log "WARNING: volume backup skipped (SKIP_VOLUME=1)"
  else
    volume_included=1
    volout="$STAGING/.volume"
    mkdir -p -- "$volout"
    if ! "${docker_arr[@]}" run --rm --network none \
      --user "$(id -u):$(id -g)" \
      -v "${VOLUME_NAME}:/data:ro" \
      -v "${volout}:/out" \
      -e "VOLUME_DB_NAME=${VOLUME_DB_NAME}" \
      --entrypoint python3 "$VOLUME_HELPER_IMAGE" -c "$VOLUME_PY"; then
      fail "Docker volume backup failed for volume=$VOLUME_NAME (image=$VOLUME_HELPER_IMAGE)"
    fi
    [[ -f "$volout/newsnow-volume.tar.gz" ]] || fail "volume helper did not produce newsnow-volume.tar.gz"
    if [[ -f "$volout/volume-db-meta.txt" ]]; then
      while IFS='=' read -r key value; do
        case "$key" in
          tables) MANIFEST_EXTRA+="volume_db_tables=$value"$'\n' ;;
          counts) MANIFEST_EXTRA+="volume_db_counts=$value"$'\n' ;;
        esac
      done <"$volout/volume-db-meta.txt"
    fi
    mv -- "$volout/newsnow-volume.tar.gz" "$STAGING/newsnow-volume.tar.gz" || fail "cannot move volume archive"
    rm -rf -- "$volout"
    record_artifact "$STAGING/newsnow-volume.tar.gz"
  fi

  # Manifest + self-check before publishing the set
  created_epoch="$(date +%s)"
  created_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if is_true "$EXTRA_INCLUDE_SECRETS"; then includes_secrets=1; fi
  {
    printf 'format=1\n'
    printf 'set_name=%s\n' "$SET_NAME"
    printf 'created_utc=%s\n' "$created_utc"
    printf 'created_epoch=%s\n' "$created_epoch"
    printf 'data_dir=%s\n' "$DATA_DIR"
    printf 'src_dir=%s\n' "$SRC_DIR"
    printf 'volume_name=%s\n' "$VOLUME_NAME"
    printf 'volume_db_name=%s\n' "$VOLUME_DB_NAME"
    printf 'volume_included=%s\n' "$volume_included"
    printf 'includes_secrets=%s\n' "$includes_secrets"
    printf 'offsite_configured=%s\n' "$([[ -n "$OFFSITE_CMD" ]] && echo 1 || echo 0)"
    printf '%s' "$MANIFEST_FILE_LINES"
    printf '%s' "$MANIFEST_EXTRA"
  } >"$STAGING/manifest.txt"

  if ! (cd "$STAGING" && sha256sum -c SHA256SUMS >/dev/null); then
    fail "SHA256SUMS self-check failed"
  fi

  SET_DIR="$BACKUP_DIR/$SET_NAME"
  mv -- "$STAGING" "$SET_DIR" || fail "cannot publish backup set: $SET_DIR"
  STAGING=""
  log "backup set published: $SET_DIR"

  # Offsite hook runs before local rotation so it can copy/upload the new set.
  if [[ -n "$OFFSITE_CMD" ]]; then
    log "running OFFSITE_CMD for $SET_DIR"
    if ! NEWSNOW_BACKUP_DIR="$BACKUP_DIR" \
         NEWSNOW_BACKUP_SET="$SET_DIR" \
         NEWSNOW_BACKUP_SET_NAME="$SET_NAME" \
         BACKUP_DIR="$BACKUP_DIR" \
         BACKUP_SET_DIR="$SET_DIR" \
         NEWSNOW_BACKUP_FILES="${ARTIFACTS[*]}" \
         bash -c "$OFFSITE_CMD"; then
      fail "OFFSITE_CMD failed; new backup retained at $SET_DIR and rotation skipped"
    fi
    log "OFFSITE_CMD completed"
  else
    log "OFFSITE_CMD not configured; skipping offsite copy"
  fi

  rotate_old_backups "$BACKUP_KEEP"

  local total_size
  total_size="$(du -sk "$SET_DIR" | awk '{print $1}')"
  log "backup complete: set=$SET_DIR files=${ARTIFACTS[*]} size_kb=${total_size}"
  alert_once "success" "backup ok: $SET_DIR files=${ARTIFACTS[*]} size_kb=${total_size}"
}

main "$@"
