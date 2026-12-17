#!/usr/bin/env bash
# Verify a NewsNow backup set (latest by default, or an explicit set path/name).
# Read-only with respect to production/backup set; uses a temporary directory for
# extracted SQLite verification and optional DRILL restore checks.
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
VOLUME_DB_NAME="${VOLUME_DB_NAME:-db.sqlite3}"
SQLITE_CORE_TABLES="${SQLITE_CORE_TABLES:-cache}"
REQUIRED_DATA_PATHS="${REQUIRED_DATA_PATHS:-archive summaries jobs sensing-i18n}"
REQUIRED_SRC_PATHS="${REQUIRED_SRC_PATHS:-package.json}"
VERIFY_ALLOW_MISSING_VOLUME="${VERIFY_ALLOW_MISSING_VOLUME:-0}"
DRILL="${DRILL:-0}"
KEEP_TMP="${KEEP_TMP:-0}"

JSON_MODE=0
if [[ -n "${JSON:-}" ]] && [[ "${JSON}" != "0" ]]; then JSON_MODE=1; fi
SET_ARG=""

TMP_WORK=""

is_true() {
  case "${1:-}" in
    1|true|TRUE|yes|YES|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

json_escape() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"
  else
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '"%s"' "$s"
  fi
}

log() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) [newsnow-verify] $*"
  if [[ "$JSON_MODE" -eq 1 ]]; then
    printf '%s\n' "$line" >&2
  else
    printf '%s\n' "$line"
  fi
}

fail() {
  local message="$*"
  log "ERROR: $message"
  if [[ "$JSON_MODE" -eq 1 ]]; then
    printf '{"status":"error","error":%s}\n' "$(json_escape "$message")"
  fi
  exit 1
}

cleanup_tmp() {
  if [[ -n "$TMP_WORK" && -d "$TMP_WORK" ]]; then
    if is_true "$KEEP_TMP"; then
      log "keeping temp directory: $TMP_WORK"
    else
      rm -rf -- "$TMP_WORK"
    fi
  fi
  TMP_WORK=""
}
trap cleanup_tmp EXIT

ensure_tmp() {
  if [[ -z "$TMP_WORK" ]]; then
    TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/newsnow-verify.XXXXXX")" || fail "cannot create temp directory"
  fi
}

usage() {
  cat <<'EOF'
Usage: newsnow-verify.sh [--json] [--drill] [SET_PATH_OR_NAME]

Environment:
  BACKUP_DIR (default /var/backups/newsnow), BACKUP_PREFIX (default newsnow-),
  BACKUP_MAX_AGE_HOURS (default 26), VOLUME_DB_NAME (default db.sqlite3),
  SQLITE_CORE_TABLES (default cache), REQUIRED_DATA_PATHS,
  VERIFY_ALLOW_MISSING_VOLUME=1 to allow sets made with SKIP_VOLUME=1,
  DRILL=1/--drill restore all archives into a temp dir,
  KEEP_TMP=1 keep temp dir, JSON=1/--json machine-readable stdout.
EOF
}

parse_args() {
  while (($#)); do
    case "$1" in
      --json) JSON_MODE=1 ;;
      --drill) DRILL=1 ;;
      -h|--help) usage; exit 0 ;;
      --) shift; if (($#)); then [[ -z "$SET_ARG" ]] || fail "multiple backup sets specified"; SET_ARG="$1"; shift; fi ;;
      -*) fail "unknown option: $1" ;;
      *)
        [[ -z "$SET_ARG" ]] || fail "multiple backup sets specified"
        SET_ARG="$1"
        ;;
    esac
    shift
  done
}

parse_args "$@"

is_true "$DRILL" && DRILL=1 || DRILL=0
is_true "$KEEP_TMP" && KEEP_TMP=1 || KEEP_TMP=0

for cmd in tar sha256sum stat awk date find python3; do
  command -v "$cmd" >/dev/null 2>&1 || fail "required command not found: $cmd"
done

if ! [[ "$BACKUP_MAX_AGE_HOURS" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  fail "BACKUP_MAX_AGE_HOURS must be numeric (got: $BACKUP_MAX_AGE_HOURS)"
fi
if ! awk -v h="$BACKUP_MAX_AGE_HOURS" 'BEGIN { exit !(h > 0) }'; then
  fail "BACKUP_MAX_AGE_HOURS must be > 0"
fi

# Resolve target set.
SET_PATH=""
if [[ -n "$SET_ARG" ]]; then
  if [[ -d "$SET_ARG" ]]; then
    SET_PATH="$SET_ARG"
  elif [[ -d "$BACKUP_DIR/$SET_ARG" ]]; then
    SET_PATH="$BACKUP_DIR/$SET_ARG"
  else
    fail "backup set not found: $SET_ARG"
  fi
else
  [[ -d "$BACKUP_DIR" ]] || fail "BACKUP_DIR not found: $BACKUP_DIR"
  sets=()
  mapfile -t sets < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name "${BACKUP_PREFIX}*" -printf '%f\n' 2>/dev/null | LC_ALL=C sort)
  if ((${#sets[@]} == 0)); then
    fail "no backup sets found in $BACKUP_DIR matching ${BACKUP_PREFIX}*"
  fi
  SET_PATH="$BACKUP_DIR/${sets[${#sets[@]}-1]}"
fi
SET_PATH="$(cd -- "$SET_PATH" && pwd -P)" || fail "cannot access backup set: $SET_ARG"
log "verifying set: $SET_PATH"

[[ -f "$SET_PATH/manifest.txt" ]] || fail "missing manifest.txt in $SET_PATH"
[[ -f "$SET_PATH/SHA256SUMS" ]] || fail "missing SHA256SUMS in $SET_PATH"

declare -A META=()
declare -a FILE_ENTRIES=()
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ -z "$line" ]] && continue
  if [[ "$line" == file\ * ]]; then
    FILE_ENTRIES+=("$line")
  elif [[ "$line" == *=* ]]; then
    META["${line%%=*}"]="${line#*=}"
  else
    fail "invalid manifest.txt line: $line"
  fi
done <"$SET_PATH/manifest.txt"

[[ -n "${META[created_epoch]:-}" ]] || fail "manifest.txt missing created_epoch"
[[ "${META[created_epoch]}" =~ ^[0-9]+$ ]] || fail "manifest.txt created_epoch is not an integer"
[[ -n "${META[volume_included]:-}" ]] || fail "manifest.txt missing volume_included"
if [[ "${META[volume_included]}" != "0" && "${META[volume_included]}" != "1" ]]; then
  fail "manifest.txt volume_included must be 0 or 1"
fi

now="$(date +%s)"
created="${META[created_epoch]}"
age_sec=$((now - created))
if ((age_sec < 0)); then age_sec=0; fi
age_hours="$(awk -v s="$age_sec" 'BEGIN { printf "%.2f", s / 3600 }')"
log "age=${age_hours}h (max ${BACKUP_MAX_AGE_HOURS}h) created_utc=${META[created_utc]:-unknown}"
if ! awk -v s="$age_sec" -v h="$BACKUP_MAX_AGE_HOURS" 'BEGIN { exit !(s <= h * 3600) }'; then
  fail "backup set is stale: ${age_hours}h > ${BACKUP_MAX_AGE_HOURS}h"
fi

if ((${#FILE_ENTRIES[@]} == 0)); then
  fail "manifest.txt lists no files"
fi

# Verify SHA256SUMS and build map.
declare -A SHA_MAP=()
declare -A FILE_SIZES=()
declare -A FILE_ENTRY_COUNTS=()
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ -z "$line" ]] && continue
  hash=""
  name=""
  read -r hash name _ <<<"$line"
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || fail "invalid SHA256SUMS hash for: ${name:-$line}"
  [[ -n "$name" && "$name" != */* && "$name" != "." && "$name" != ".." ]] || fail "invalid filename in SHA256SUMS: $line"
  [[ -f "$SET_PATH/$name" ]] || fail "missing backup file: $name"
  actual_sha="$(sha256sum -- "$SET_PATH/$name" | awk '{print $1}')" || fail "sha256sum failed: $name"
  if [[ "$actual_sha" != "$hash" ]]; then
    fail "sha256 mismatch: $name (expected $hash, got $actual_sha)"
  fi
  [[ -z "${SHA_MAP[$name]:-}" ]] || fail "duplicate SHA256SUMS entry: $name"
  SHA_MAP["$name"]="$hash"
  log "sha256 ok: $name"
done <"$SET_PATH/SHA256SUMS"

# Verify manifest file entries, sizes and checksums.
for line in "${FILE_ENTRIES[@]}"; do
  tag="" name="" size_kv="" sha_kv="" entries_kv=""
  read -r tag name size_kv sha_kv entries_kv <<<"$line"
  [[ "$tag" == "file" ]] || fail "invalid manifest file line: $line"
  [[ -n "$name" && "$name" != */* && "$name" != "." && "$name" != ".." ]] || fail "invalid manifest filename: $line"
  [[ "$size_kv" == size=* ]] || fail "manifest missing size for: $name"
  [[ "$sha_kv" == sha256=* ]] || fail "manifest missing sha256 for: $name"
  expected_size="${size_kv#size=}"
  expected_sha="${sha_kv#sha256=}"
  [[ "$expected_size" =~ ^[0-9]+$ ]] && [[ "$expected_size" -gt 0 ]] || fail "invalid manifest size for: $name"
  [[ -f "$SET_PATH/$name" ]] || fail "manifest file missing on disk: $name"
  actual_size="$(stat -c %s -- "$SET_PATH/$name")" || fail "cannot stat: $name"
  if [[ "$actual_size" != "$expected_size" ]]; then
    fail "size mismatch: $name (expected $expected_size, got $actual_size)"
  fi
  [[ "${SHA_MAP[$name]:-}" == "$expected_sha" ]] || fail "manifest/SHA256SUMS mismatch or missing checksum: $name"
  FILE_SIZES["$name"]="$actual_size"
  if [[ -n "$entries_kv" ]]; then
    [[ "$entries_kv" == entries=* ]] || fail "invalid manifest entries field for: $name"
    value="${entries_kv#entries=}"
    [[ "$value" =~ ^[0-9]+$ ]] || fail "invalid manifest entries count for: $name"
    FILE_ENTRY_COUNTS["$name"]="$value"
  fi
done

for name in "${!SHA_MAP[@]}"; do
  [[ -n "${FILE_SIZES[$name]:-}" ]] || fail "file in SHA256SUMS not listed in manifest: $name"
done

[[ -n "${FILE_SIZES[newsnow-data.tar.gz]:-}" ]] || fail "required archive missing: newsnow-data.tar.gz"
[[ -n "${FILE_SIZES[newsnow-src.tar.gz]:-}" ]] || fail "required archive missing: newsnow-src.tar.gz"
if [[ "${META[volume_included]}" == "1" ]]; then
  [[ -n "${FILE_SIZES[newsnow-volume.tar.gz]:-}" ]] || fail "volume archive missing from manifest (volume_included=1)"
else
  if is_true "$VERIFY_ALLOW_MISSING_VOLUME"; then
    log "WARN: set has volume_included=0 (created with SKIP_VOLUME=1); allowed by VERIFY_ALLOW_MISSING_VOLUME=1"
  else
    fail "backup set has no volume backup (volume_included=0); set VERIFY_ALLOW_MISSING_VOLUME=1 to allow"
  fi
fi

ensure_tmp

# Validate every tar archive and compare entry counts.
declare -A TAR_ENTRIES=()
while IFS= read -r name; do
  [[ "$name" == *.tar.gz ]] || continue
  tar_file="$SET_PATH/$name"
  [[ -f "$tar_file" ]] || fail "archive missing: $name"
  count="$(tar -tzf "$tar_file" | wc -l)" || fail "tar -tzf failed: $name"
  count="${count//[[:space:]]/}"
  [[ "$count" =~ ^[0-9]+$ ]] && [[ "$count" -gt 0 ]] || fail "tar archive empty or unreadable: $name"
  if [[ -n "${FILE_ENTRY_COUNTS[$name]:-}" && "${FILE_ENTRY_COUNTS[$name]}" != "$count" ]]; then
    fail "tar entry count mismatch for $name (manifest ${FILE_ENTRY_COUNTS[$name]}, actual $count)"
  fi
  TAR_ENTRIES["$name"]="$count"
  log "tar ok: $name entries=$count"
done < <(printf '%s\n' "${!FILE_SIZES[@]}" | LC_ALL=C sort)

# DATA_DIR archive: stream listing to temp and verify required paths.
DATA_ENTRIES="${TAR_ENTRIES[newsnow-data.tar.gz]:-0}"
tar -tzf "$SET_PATH/newsnow-data.tar.gz" >"$TMP_WORK/data-list.txt" || fail "cannot list newsnow-data.tar.gz"
declare -A DATA_FOUND=()
if [[ -n "$REQUIRED_DATA_PATHS" ]]; then
  read -r -a required_data_arr <<<"$REQUIRED_DATA_PATHS"
  while IFS= read -r entry; do
    entry="${entry#./}"
    for req in "${required_data_arr[@]}"; do
      if [[ "$entry" == "$req" || "$entry" == "$req/"* ]]; then
        DATA_FOUND["$req"]=1
      fi
    done
  done <"$TMP_WORK/data-list.txt"
  for req in "${required_data_arr[@]}"; do
    if [[ -z "${DATA_FOUND[$req]:-}" ]]; then
      fail "DATA_DIR archive missing required path: $req"
    fi
  done
  log "data archive paths ok: ${required_data_arr[*]}"
fi

# SQLite volume check (extract to temp; never touch production).
SQLITE_META="null"
if [[ -n "${FILE_SIZES[newsnow-volume.tar.gz]:-}" ]]; then
  vol_tar="$SET_PATH/newsnow-volume.tar.gz"
  db_rel="${VOLUME_DB_NAME#/}"
  [[ -n "$db_rel" ]] || fail "VOLUME_DB_NAME is empty"
  tar -tzf "$vol_tar" >"$TMP_WORK/volume-list.txt" || fail "cannot list newsnow-volume.tar.gz"
  found_db_entry=""
  while IFS= read -r entry; do
    norm="${entry#./}"
    if [[ "$norm" == "$db_rel" ]]; then
      found_db_entry="$entry"
      break
    fi
  done <"$TMP_WORK/volume-list.txt"
  [[ -n "$found_db_entry" ]] || fail "volume archive missing SQLite database: $db_rel"

  if [[ "$DRILL" -eq 1 ]]; then
    restore_dir="$TMP_WORK/restore"
    mkdir -p -- "$restore_dir/data" "$restore_dir/src" "$restore_dir/volume" "$restore_dir/config"
    tar -xzf "$SET_PATH/newsnow-data.tar.gz" -C "$restore_dir/data" || fail "DRILL restore failed: newsnow-data.tar.gz"
    tar -xzf "$SET_PATH/newsnow-src.tar.gz" -C "$restore_dir/src" || fail "DRILL restore failed: newsnow-src.tar.gz"
    tar -xzf "$vol_tar" -C "$restore_dir/volume" || fail "DRILL restore failed: newsnow-volume.tar.gz"
    if [[ -n "${FILE_SIZES[newsnow-config.tar.gz]:-}" ]]; then
      tar -xzf "$SET_PATH/newsnow-config.tar.gz" -C "$restore_dir/config" || fail "DRILL restore failed: newsnow-config.tar.gz"
      if [[ -z "$(find "$restore_dir/config" -type f -print -quit)" ]]; then
        fail "DRILL config restore produced no files"
      fi
    fi
    if [[ -n "$REQUIRED_DATA_PATHS" ]]; then
      for req in "${required_data_arr[@]}"; do
        [[ -e "$restore_dir/data/$req" ]] || fail "DRILL restored DATA_DIR missing: $req"
      done
    fi
    if [[ -n "$REQUIRED_SRC_PATHS" ]]; then
      read -r -a required_src_arr <<<"$REQUIRED_SRC_PATHS"
      for req in "${required_src_arr[@]}"; do
        [[ -e "$restore_dir/src/$req" ]] || fail "DRILL restored SRC_DIR missing: $req"
      done
    fi
    db_path="$restore_dir/volume/$db_rel"
    [[ -f "$db_path" ]] || fail "DRILL restored volume missing SQLite database: $db_rel"
    log "DRILL extracted archives under temp dir (production untouched)"
  else
    mkdir -p -- "$TMP_WORK/sqlite/$(dirname -- "$db_rel")"
    tar -xzf "$vol_tar" -C "$TMP_WORK/sqlite" -- "$found_db_entry" || fail "cannot extract SQLite database from volume archive"
    db_path="$TMP_WORK/sqlite/$db_rel"
    if [[ ! -f "$db_path" ]]; then
      # Handle archives where the discovered entry had a ./ prefix.
      db_path="$TMP_WORK/sqlite/$found_db_entry"
    fi
    [[ -f "$db_path" ]] || fail "extracted SQLite database not found"
  fi

  verify_copy="$TMP_WORK/verified-db.sqlite3"
  if ! SQLITE_META="$(python3 - "$db_path" "$verify_copy" "$SQLITE_CORE_TABLES" <<'PY'
import json
import sqlite3
import sys

path = sys.argv[1]
copy_path = sys.argv[2]
core = [name for name in sys.argv[3].split() if name]
src = None
dst = None
con = None
try:
    # Copy the extracted backup DB via Python sqlite3 backup API into the temp
    # directory, then run integrity/count checks on the temp copy only.
    src = sqlite3.connect(path, timeout=30)
    dst = sqlite3.connect(copy_path, timeout=30)
    src.backup(dst)
    dst.commit()
finally:
    if dst is not None:
        dst.close()
    if src is not None:
        src.close()
try:
    con = sqlite3.connect(copy_path, timeout=30)
    rows = [row[0] for row in con.execute("PRAGMA integrity_check").fetchall()]
    if rows != ["ok"]:
        raise RuntimeError("PRAGMA integrity_check failed: " + repr(rows))
    tables = [
        row[0]
        for row in con.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
        ).fetchall()
    ]
    counts = {}
    for table in tables:
        quoted = '"' + table.replace('"', '""') + '"'
        counts[table] = con.execute("SELECT COUNT(*) FROM " + quoted).fetchone()[0]
    missing = [name for name in core if name not in counts]
    if missing:
        raise RuntimeError("missing core tables: " + ",".join(missing))
    print(json.dumps({"integrity": "ok", "tables": counts}, separators=(",", ":")))
except Exception as exc:
    print("ERROR: " + str(exc), file=sys.stderr)
    sys.exit(1)
finally:
    if con is not None:
        con.close()
PY
  )"; then
    fail "SQLite verification failed for $db_rel"
  fi
  log "sqlite ok: $SQLITE_META"
fi

if [[ "$JSON_MODE" -eq 1 ]]; then
  printf '{"status":"ok","set":%s,"age_hours":%s,"max_age_hours":%s,"files":%d,"sha256":"ok","data_entries":%s,"sqlite":%s,"drill":%s}\n' \
    "$(json_escape "$SET_PATH")" "$age_hours" "$BACKUP_MAX_AGE_HOURS" "${#FILE_ENTRIES[@]}" "$DATA_ENTRIES" "$SQLITE_META" \
    "$([[ "$DRILL" -eq 1 ]] && echo true || echo false)"
else
  log "RESULT status=ok set=$SET_PATH age_hours=$age_hours files=${#FILE_ENTRIES[@]} data_entries=$DATA_ENTRIES sqlite=$SQLITE_META drill=$DRILL"
fi
