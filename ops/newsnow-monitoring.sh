#!/usr/bin/env bash
# Read-only NewsNow production monitoring: containers, explicit URLs, digest and
# translation freshness, backup age, disk space. Alerts via ALERT_CMD on failure
# (optional success heartbeat). DRY_RUN=1 suppresses alerts and returns 0.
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
BACKUP_MAX_AGE_HOURS="${BACKUP_MAX_AGE_HOURS:-26}"
DATA_DIR="${DATA_DIR:-/opt/newsnow-data}"
SRC_DIR="${SRC_DIR:-/opt/newsnow}"
DIGEST_FILE="${DIGEST_FILE:-$DATA_DIR/digest.json}"
DIGEST_MAX_AGE_HOURS="${DIGEST_MAX_AGE_HOURS:-2}"
TRANSLATION_DIR="${TRANSLATION_DIR:-$DATA_DIR/sensing-i18n}"
TRANSLATION_MAX_AGE_HOURS="${TRANSLATION_MAX_AGE_HOURS:-4}"
TRANSLATION_LAST_RUN="${TRANSLATION_LAST_RUN:-$TRANSLATION_DIR/.last_run}"
DISK_PATHS="${DISK_PATHS:-/ $BACKUP_DIR}"
DISK_MIN_FREE_MB="${DISK_MIN_FREE_MB:-1024}"
DOCKER_CMD="${DOCKER_CMD:-docker}"
COMPOSE_CMD="${COMPOSE_CMD:-docker compose -f $SRC_DIR/docker-compose.yml}"
MONITOR_SERVICES="${MONITOR_SERVICES:-newsnow}"
PUBLIC_URLS="${PUBLIC_URLS:-}"
LOCAL_URLS="${LOCAL_URLS:-}"
URL_TIMEOUT_SEC="${URL_TIMEOUT_SEC:-10}"
ALERT_CMD="${ALERT_CMD:-}"
ALERT_ON_SUCCESS="${ALERT_ON_SUCCESS:-0}"
MONITOR_LOG_FILE="${MONITOR_LOG_FILE:-/var/log/newsnow-monitoring.log}"
DRY_RUN="${DRY_RUN:-0}"

declare -a FAILURES=()
LOG_READY=0

is_true() {
  case "${1:-}" in
    1|true|TRUE|yes|YES|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

log() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) [newsnow-monitoring] $*"
  printf '%s\n' "$line"
  if ! is_true "$DRY_RUN" && [[ -n "$MONITOR_LOG_FILE" ]]; then
    if [[ "$LOG_READY" -eq 0 ]]; then
      mkdir -p -- "$(dirname -- "$MONITOR_LOG_FILE")" 2>/dev/null || true
      LOG_READY=1
    fi
    printf '%s\n' "$line" >>"$MONITOR_LOG_FILE" 2>/dev/null || true
  fi
}

record_failure() {
  local message="$*"
  log "ERROR: $message"
  FAILURES+=("$message")
}

parse_cmd() {
  local raw="$1"
  local -n out_arr="$2"
  out_arr=()
  if [[ -n "$raw" ]]; then
    read -r -a out_arr <<<"$raw"
  fi
}

send_alert() {
  local status="$1" message="$2"
  if is_true "$DRY_RUN"; then
    log "DRY_RUN: ALERT_CMD suppressed (status=$status message=$message)"
    return 0
  fi
  if [[ -z "$ALERT_CMD" ]]; then return 0; fi
  log "ALERT_CMD status=$status message=$message"
  if NEWSNOW_ALERT_SOURCE="newsnow-monitoring" \
     NEWSNOW_ALERT_STATUS="$status" \
     NEWSNOW_ALERT_MESSAGE="$message" \
     NEWSNOW_MONITOR_SERVICES="$MONITOR_SERVICES" \
     bash -c "$ALERT_CMD"; then
    return 0
  fi
  log "WARN: ALERT_CMD failed (status=$status)"
  return 0
}

check_containers() {
  local -a docker_arr=()
  local -a compose_arr=()
  local -a services=()
  local svc out cid info status health
  parse_cmd "$DOCKER_CMD" docker_arr
  parse_cmd "$COMPOSE_CMD" compose_arr
  if [[ "${#docker_arr[@]}" -eq 0 ]]; then
    record_failure "DOCKER_CMD is empty"
    return 0
  fi
  if [[ "${#compose_arr[@]}" -eq 0 ]]; then
    record_failure "COMPOSE_CMD is empty"
    return 0
  fi
  if ! command -v "${docker_arr[0]}" >/dev/null 2>&1; then
    record_failure "Docker command not found: ${docker_arr[0]}"
    return 0
  fi
  if ! command -v "${compose_arr[0]}" >/dev/null 2>&1; then
    record_failure "Compose command not found: ${compose_arr[0]}"
    return 0
  fi
  if [[ -z "$MONITOR_SERVICES" ]]; then
    log "MONITOR_SERVICES is empty; skipping container checks"
    return 0
  fi
  read -r -a services <<<"$MONITOR_SERVICES"
  for svc in "${services[@]}"; do
    if ! out="$("${compose_arr[@]}" ps -q "$svc" 2>/dev/null)"; then
      record_failure "compose ps failed for service: $svc"
      continue
    fi
    cid="$(printf '%s\n' "$out" | head -n 1 | tr -d '[:space:]')"
    if [[ -z "$cid" ]]; then
      record_failure "service has no container via compose ps: $svc"
      continue
    fi
    if ! info="$("${docker_arr[@]}" inspect \
      --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
      "$cid" 2>/dev/null)"; then
      record_failure "docker inspect failed for service $svc (container $cid)"
      continue
    fi
    status="${info%%|*}"
    health="${info#*|}"
    log "container service=$svc status=$status health=$health"
    if [[ "$status" != "running" ]]; then
      record_failure "container $svc is not running (status=$status)"
    fi
    if [[ -n "$health" && "$health" != "none" && "$health" != "healthy" ]]; then
      record_failure "container $svc health=$health"
    fi
  done
}

check_urls() {
  local -a url_arr=()
  local all_urls url code
  all_urls="${PUBLIC_URLS} ${LOCAL_URLS}"
  read -r -a url_arr <<<"$all_urls"
  if ((${#url_arr[@]} == 0)); then
    log "no PUBLIC_URLS/LOCAL_URLS configured; skipping URL checks"
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    record_failure "curl not found (required for URL checks)"
    return 0
  fi
  for url in "${url_arr[@]}"; do
    if ! code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time "$URL_TIMEOUT_SEC" "$url" 2>/dev/null)"; then
      code="000"
    fi
    log "url=$url status=$code"
    if [[ ! "$code" =~ ^[23][0-9][0-9]$ ]]; then
      record_failure "URL check failed: $url (status=$code)"
    fi
  done
}

check_age() {
  local label="$1" ts="$2" max_hours="$3"
  local now age_sec age_hours
  now="$(date +%s)"
  age_sec=$((now - ts))
  if ((age_sec < 0)); then age_sec=0; fi
  age_hours="$(awk -v s="$age_sec" 'BEGIN { printf "%.2f", s / 3600 }')"
  if ! awk -v s="$age_sec" -v h="$max_hours" 'BEGIN { exit !(s <= h * 3600) }'; then
    record_failure "$label is stale: ${age_hours}h > ${max_hours}h"
    return 1
  fi
  return 0
}

check_digest() {
  local mtime age_hours
  if [[ ! -f "$DIGEST_FILE" ]]; then
    record_failure "digest file missing: $DIGEST_FILE"
    return 0
  fi
  if ! mtime="$(stat -c %Y -- "$DIGEST_FILE")"; then
    record_failure "cannot stat digest file: $DIGEST_FILE"
    return 0
  fi
  age_hours="$(awk -v s="$(( $(date +%s) - mtime ))" 'BEGIN { if (s < 0) s = 0; printf "%.2f", s / 3600 }')"
  log "digest file=$DIGEST_FILE age_hours=$age_hours max_hours=$DIGEST_MAX_AGE_HOURS"
  check_age "digest" "$mtime" "$DIGEST_MAX_AGE_HOURS" || true
  if command -v python3 >/dev/null 2>&1; then
    if ! python3 - "$DIGEST_FILE" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict) or not isinstance(data.get("items"), list):
        raise ValueError("expected object with items list")
except Exception as exc:
    print(f"ERROR: invalid digest JSON: {exc}", file=sys.stderr)
    sys.exit(1)
PY
    then
      record_failure "digest JSON invalid: $DIGEST_FILE"
    fi
  else
    log "WARN: python3 not found; skipping digest JSON validation"
  fi
}

check_translation() {
  local -a files=()
  local file mtime newest=0 newest_file="" age_hours last_run_epoch=0 last_run_valid=0
  if [[ ! -d "$TRANSLATION_DIR" ]]; then
    record_failure "translation cache directory missing: $TRANSLATION_DIR"
    return 0
  fi
  shopt -s nullglob
  files=("$TRANSLATION_DIR"/*.json)
  shopt -u nullglob
  if ((${#files[@]} == 0)); then
    record_failure "translation cache has no *.json files: $TRANSLATION_DIR"
    return 0
  fi
  for file in "${files[@]}"; do
    if command -v python3 >/dev/null 2>&1; then
      if ! python3 - "$file" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict) or not isinstance(data.get("items"), dict):
        raise ValueError("expected object with items mapping")
except Exception as exc:
    print(f"ERROR: invalid translation JSON: {exc}", file=sys.stderr)
    sys.exit(1)
PY
      then
        record_failure "translation cache JSON invalid: $file"
        continue
      fi
    fi
    if ! mtime="$(stat -c %Y -- "$file")"; then
      record_failure "cannot stat translation cache: $file"
      continue
    fi
    if ((mtime > newest)); then
      newest="$mtime"
      newest_file="$file"
    fi
  done
  if [[ -f "$TRANSLATION_LAST_RUN" ]]; then
    if last_run_epoch="$(stat -c %Y -- "$TRANSLATION_LAST_RUN" 2>/dev/null)" && [[ "$last_run_epoch" =~ ^[0-9]+$ ]]; then
      last_run_valid=1
      age_hours="$(awk -v s="$(( $(date +%s) - last_run_epoch ))" 'BEGIN { if (s < 0) s = 0; printf "%.2f", s / 3600 }')"
      log "translation last_run=$TRANSLATION_LAST_RUN age_hours=$age_hours max_hours=$TRANSLATION_MAX_AGE_HOURS"
      check_age "translation cache" "$last_run_epoch" "$TRANSLATION_MAX_AGE_HOURS" || true
    else
      log "WARN: translation last run marker invalid: $TRANSLATION_LAST_RUN; falling back to file mtime"
    fi
  else
    log "WARN: translation last run marker missing: $TRANSLATION_LAST_RUN; falling back to file mtime"
  fi

  if ((last_run_valid == 0)); then
    if ((newest > 0)); then
      age_hours="$(awk -v s="$(( $(date +%s) - newest ))" 'BEGIN { if (s < 0) s = 0; printf "%.2f", s / 3600 }')"
      log "translation files=${#files[@]} newest=$newest_file age_hours=$age_hours max_hours=$TRANSLATION_MAX_AGE_HOURS"
      check_age "translation cache" "$newest" "$TRANSLATION_MAX_AGE_HOURS" || true
    fi
  fi
}

check_backup() {
  local -a sets=()
  local latest_path manifest created_epoch age_hours
  if [[ ! -d "$BACKUP_DIR" ]]; then
    record_failure "backup directory missing: $BACKUP_DIR"
    return 0
  fi
  mapfile -t sets < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name "${BACKUP_PREFIX}*" -printf '%f\n' 2>/dev/null | LC_ALL=C sort)
  if ((${#sets[@]} == 0)); then
    record_failure "no backup sets found in $BACKUP_DIR"
    return 0
  fi
  latest_path="$BACKUP_DIR/${sets[${#sets[@]}-1]}"
  manifest="$latest_path/manifest.txt"
  if [[ ! -f "$manifest" ]]; then
    record_failure "latest backup set missing manifest.txt: $latest_path"
    return 0
  fi
  if [[ ! -f "$latest_path/SHA256SUMS" ]]; then
    record_failure "latest backup set missing SHA256SUMS: $latest_path"
    return 0
  fi
  created_epoch="$(awk -F= '$1=="created_epoch" { print $2; exit }' "$manifest")"
  if [[ ! "$created_epoch" =~ ^[0-9]+$ ]]; then
    log "WARN: created_epoch missing/invalid in $manifest; falling back to manifest mtime"
    created_epoch="$(stat -c %Y -- "$manifest")"
  fi
  age_hours="$(awk -v s="$(( $(date +%s) - created_epoch ))" 'BEGIN { if (s < 0) s = 0; printf "%.2f", s / 3600 }')"
  log "backup set=$latest_path age_hours=$age_hours max_hours=$BACKUP_MAX_AGE_HOURS"
  check_age "backup" "$created_epoch" "$BACKUP_MAX_AGE_HOURS" || true
}

check_disk() {
  local -a paths=()
  local p free_mb
  declare -A seen=()
  if [[ -z "$DISK_PATHS" ]]; then
    log "DISK_PATHS is empty; skipping disk checks"
    return 0
  fi
  read -r -a paths <<<"$DISK_PATHS"
  for p in "${paths[@]}"; do
    [[ -n "$p" ]] || continue
    if [[ -n "${seen[$p]:-}" ]]; then continue; fi
    seen["$p"]=1
    if [[ ! -e "$p" ]]; then
      record_failure "disk check path missing: $p"
      continue
    fi
    if ! free_mb="$(df -Pm -- "$p" | awk 'NR==2 {print $4}')"; then
      record_failure "df failed for path: $p"
      continue
    fi
    if [[ ! "$free_mb" =~ ^[0-9]+$ ]]; then
      record_failure "df returned invalid value for $p: $free_mb"
      continue
    fi
    log "disk path=$p free_mb=$free_mb min_free_mb=$DISK_MIN_FREE_MB"
    if ((free_mb < DISK_MIN_FREE_MB)); then
      record_failure "low disk space on $p: ${free_mb} MB < ${DISK_MIN_FREE_MB} MB"
    fi
  done
}

main() {
  log "starting monitoring checks (dry_run=$DRY_RUN)"
  check_containers
  check_urls
  check_digest
  check_translation
  check_backup
  check_disk
  if ((${#FAILURES[@]} > 0)); then
    local message summary
    summary=""
    for message in "${FAILURES[@]}"; do
      if [[ -n "$summary" ]]; then summary+="; "; fi
      summary+="$message"
    done
    log "FAILED: $summary"
    send_alert "failure" "$summary"
    if is_true "$DRY_RUN"; then
      log "DRY_RUN: suppressing failure exit code and alerts"
      exit 0
    fi
    exit 1
  fi
  log "OK: all monitoring checks passed"
  if is_true "$ALERT_ON_SUCCESS"; then
    send_alert "success" "monitoring ok"
  fi
  exit 0
}

main "$@"
