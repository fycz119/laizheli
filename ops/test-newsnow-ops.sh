#!/usr/bin/env bash
# Non-destructive tests for NewsNow ops scripts using temp dirs + fake docker.
# Never touches production data/volumes/database.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_BIN="$ROOT/ops/newsnow-backup.sh"
VERIFY_BIN="$ROOT/ops/newsnow-verify.sh"
MONITOR_BIN="$ROOT/ops/newsnow-monitoring.sh"

PASSED=0
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/newsnow-ops-test.XXXXXX")"
SERVER_PID=""
CASE=""
CASE_LOG=""

cleanup() {
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

pass() {
  PASSED=$((PASSED + 1))
  printf 'PASS: %s\n' "$*"
}

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  if [[ -n "$CASE" && -f "$CASE_LOG" ]]; then
    printf '%s\n' "--- last command output ---" >&2
    cat "$CASE_LOG" >&2
  fi
  exit 1
}

must_succeed() {
  local desc="$1"
  shift
  if "$@" >"$CASE_LOG" 2>&1; then
    pass "$desc"
  else
    fail_test "$desc (expected success)"
  fi
}

must_fail() {
  local desc="$1"
  shift
  if "$@" >"$CASE_LOG" 2>&1; then
    fail_test "$desc (expected non-zero)"
  else
    pass "$desc"
  fi
}

assert_file() {
  [[ -f "$1" ]] || fail_test "expected file: $1"
}

assert_not_exists() {
  [[ ! -e "$1" ]] || fail_test "expected not to exist: $1"
}

assert_contains() {
  local file="$1" needle="$2"
  grep -Fq -- "$needle" "$file" || fail_test "expected '$needle' in $file"
}

assert_not_contains() {
  local file="$1" needle="$2"
  if grep -Fq -- "$needle" "$file"; then
    fail_test "did not expect '$needle' in $file"
  fi
}

latest_set() {
  find "$1" -mindepth 1 -maxdepth 1 -type d -name 'newsnow-*' -printf '%f\n' | LC_ALL=C sort | tail -n 1
}

# Fake docker: handles volume inspect, run (executes the helper Python code against
# FAKE_VOLUME_DIR instead of a real volume), inspect and compose ps.
write_fake_docker() {
  local target="$1"
  cat >"$target" <<'PY'
#!/usr/bin/env python3
import os
import subprocess
import sys

args = sys.argv[1:]
if args[:2] == ["volume", "inspect"]:
    name = args[2] if len(args) > 2 else ""
    expected = os.environ.get("FAKE_VOLUME_NAME", "newsnow_data")
    data_dir = os.environ.get("FAKE_VOLUME_DIR", "")
    if os.environ.get("FAKE_VOLUME_MISSING") == "1" or name != expected or not os.path.isdir(data_dir):
        sys.exit(1)
    print(name)
    sys.exit(0)

if args and args[0] == "run":
    if os.environ.get("FAKE_DOCKER_RUN_FAIL") == "1":
        print("fake docker run forced failure", file=sys.stderr)
        sys.exit(1)
    data_dir = os.environ.get("FAKE_VOLUME_DIR", "")
    expected_vol = os.environ.get("FAKE_VOLUME_NAME", "newsnow_data")
    out_dir = None
    code = None
    env = os.environ.copy()
    i = 0
    while i < len(args):
        if args[i] == "-v":
            spec = args[i + 1]
            i += 2
            if spec.endswith(":/data:ro"):
                if spec.split(":", 1)[0] != expected_vol:
                    print("fake docker wrong volume: " + spec, file=sys.stderr)
                    sys.exit(3)
            elif spec.endswith(":/out"):
                out_dir = spec.rsplit(":", 1)[0]
            continue
        if args[i] == "-e":
            key, value = args[i + 1].split("=", 1)
            env[key] = value
            i += 2
            continue
        if args[i] == "-c":
            code = args[i + 1]
            i += 2
            continue
        i += 1
    if not data_dir or out_dir is None or code is None:
        print("fake docker: missing arguments", file=sys.stderr)
        sys.exit(2)
    code = code.replace('data_dir = "/data"', "data_dir = " + repr(data_dir))
    code = code.replace('out_dir = "/out"', "out_dir = " + repr(out_dir))
    result = subprocess.run([sys.executable, "-c", code], env=env)
    sys.exit(result.returncode)

if args and args[0] == "compose":
    if os.environ.get("FAKE_COMPOSE_FAIL") == "1":
        sys.exit(1)
    if os.environ.get("FAKE_COMPOSE_EMPTY") == "1":
        sys.exit(0)
    svc = ""
    if "ps" in args:
        svc = args[-1]
    allowed = os.environ.get("FAKE_COMPOSE_SERVICES", "newsnow").split()
    if svc not in allowed:
        sys.exit(0)
    print(os.environ.get("FAKE_CONTAINER_ID", "cid-newsnow"))
    sys.exit(0)

if args and args[0] == "inspect":
    if os.environ.get("FAKE_INSPECT_FAIL") == "1":
        sys.exit(1)
    status = os.environ.get("FAKE_CONTAINER_STATUS", "running")
    health = os.environ.get("FAKE_CONTAINER_HEALTH", "none")
    print(status + "|" + health)
    sys.exit(0)

print("fake docker: unsupported args: " + repr(args), file=sys.stderr)
sys.exit(2)
PY
  chmod +x "$target"
}

make_db() {
  local db="$1"
  python3 - "$db" <<'PY'
import sqlite3
import sys

con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE cache (id TEXT PRIMARY KEY, updated INTEGER, data TEXT)")
con.execute("INSERT INTO cache VALUES ('digest', 1, '[]')")
con.execute("CREATE TABLE user (id TEXT PRIMARY KEY, email TEXT, data TEXT, type TEXT, created INTEGER, updated INTEGER)")
con.execute("INSERT INTO user VALUES ('u1', 'u@example.com', '', 'github', 1, 1)")
con.commit()
con.close()
PY
}

setup_fixture() {
  local name="$1"
  CASE="$TMP_ROOT/$name"
  CASE_LOG="$CASE/case.log"
  mkdir -p "$CASE"/{data/{archive,summaries,jobs,sensing-i18n,venv,raw},src/{node_modules,dist,.git,server},volume,config,backups,tmpdir}
  printf 'archive item\n' >"$CASE/data/archive/2026-12-17.json"
  printf 'summary\n' >"$CASE/data/summaries/s1.json"
  printf 'raw\n' >"$CASE/data/raw/r1.json"
  printf 'venv\n' >"$CASE/data/venv/v1"
  printf '{"updated":1,"items":[]}\n' >"$CASE/data/digest.json"
  printf '{"version":1,"updated":1,"items":{}}\n' >"$CASE/data/sensing-i18n/events.json"
  printf 'package\n' >"$CASE/src/package.json"
  printf 'server\n' >"$CASE/src/server/app.ts"
  printf 'SECRET=do-not-backup\n' >"$CASE/src/.env"
  printf 'SECRET=local\n' >"$CASE/src/.env.local"
  printf 'key\n' >"$CASE/src/secret.pem"
  printf 'nm\n' >"$CASE/src/node_modules/m.js"
  printf 'dist\n' >"$CASE/src/dist/d.js"
  printf 'git\n' >"$CASE/src/.git/HEAD"
  printf 'Caddy config\n' >"$CASE/config/Caddyfile"
  printf 'docker-compose fixture\n' >"$CASE/src/docker-compose.yml"
  printf 'other volume file\n' >"$CASE/volume/other.txt"
  make_db "$CASE/volume/db.sqlite3"

  export CASE CASE_LOG
  export DATA_DIR="$CASE/data"
  export SRC_DIR="$CASE/src"
  export BACKUP_DIR="$CASE/backups"
  export LOG_FILE="$CASE/backup.log"
  export MONITOR_LOG_FILE="$CASE/monitor.log"
  export LOCK_FILE="$CASE/backup.lock"
  export TMPDIR="$CASE/tmpdir"
  export DOCKER_CMD="$FAKE_DOCKER"
  export COMPOSE_CMD="$FAKE_DOCKER compose -f $CASE/src/docker-compose.yml"
  export CONFIG_PATHS="$CASE/config/Caddyfile"
  export VOLUME_NAME="newsnow_data"
  export VOLUME_DB_NAME="db.sqlite3"
  export VOLUME_HELPER_IMAGE="python:3.12-alpine"
  export EXCLUDE="venv .venv __pycache__"
  export SRC_EXCLUDE=""
  export SKIP_VOLUME=0
  export EXTRA_INCLUDE_SECRETS=0
  export BACKUP_KEEP=14
  export BACKUP_MAX_AGE_HOURS=26
  export BACKUP_MIN_FREE_MB=1
  export DIGEST_FILE="$CASE/data/digest.json"
  export DIGEST_MAX_AGE_HOURS=2
  export TRANSLATION_DIR="$CASE/data/sensing-i18n"
  export TRANSLATION_MAX_AGE_HOURS=4
  export SQLITE_CORE_TABLES="cache"
  export REQUIRED_DATA_PATHS="archive summaries jobs sensing-i18n"
  export VERIFY_ALLOW_MISSING_VOLUME=0
  export DRILL=0
  export KEEP_TMP=0
  export DISK_PATHS="/ $CASE/backups"
  export DISK_MIN_FREE_MB=1
  export MONITOR_SERVICES="newsnow"
  export PUBLIC_URLS=""
  export LOCAL_URLS=""
  export URL_TIMEOUT_SEC=2
  export OFFSITE_CMD=""
  export ALERT_ON_SUCCESS=0
  export ALERT_CMD="printf '%s|%s\n' \"\$NEWSNOW_ALERT_STATUS\" \"\$NEWSNOW_ALERT_MESSAGE\" >> '$CASE/alerts.log'"
  export DRY_RUN=0
  export FAKE_VOLUME_DIR="$CASE/volume"
  export FAKE_VOLUME_NAME="newsnow_data"
  export FAKE_VOLUME_MISSING=0
  export FAKE_DOCKER_RUN_FAIL=0
  export FAKE_CONTAINER_ID="cid-newsnow"
  export FAKE_CONTAINER_STATUS="running"
  export FAKE_CONTAINER_HEALTH="none"
  export FAKE_COMPOSE_EMPTY=0
  export FAKE_COMPOSE_FAIL=0
  export FAKE_INSPECT_FAIL=0
  export FAKE_COMPOSE_SERVICES="newsnow"
  rm -f "$CASE/alerts.log"
}

start_http_server() {
  local port_file="$TMP_ROOT/http.port"
  python3 - "$port_file" >/dev/null 2>&1 <<'PY' &
import http.server
import socketserver
import sys

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/ok":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok")
        elif self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "/ok")
            self.end_headers()
        else:
            self.send_response(500)
            self.end_headers()

    def log_message(self, *args):
        pass

class Server(socketserver.TCPServer):
    allow_reuse_address = True

srv = Server(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    fh.write(str(srv.server_address[1]))
srv.serve_forever()
PY
  SERVER_PID=$!
  local i
  for i in $(seq 1 50); do
    if [[ -s "$port_file" ]]; then
      HTTP_PORT="$(cat "$port_file")"
      return 0
    fi
    sleep 0.1
  done
  fail_test "HTTP test server failed to start"
}

check_manifest_value() {
  local manifest="$1" key="$2" expected="$3"
  local actual
  actual="$(awk -F= -v k="$key" '$1==k { print $2; exit }' "$manifest")"
  [[ "$actual" == "$expected" ]] || fail_test "manifest $key=$actual, expected $expected"
}

refresh_case_files() {
  touch "$CASE/data/digest.json" "$CASE/data/sensing-i18n/events.json" "$CASE/data/sensing-i18n/.last_run"
}

FAKE_DOCKER="$TMP_ROOT/fake-docker"
write_fake_docker "$FAKE_DOCKER"
start_http_server
BASE_URL="http://127.0.0.1:${HTTP_PORT}"

# Syntax checks.
CASE="$TMP_ROOT"
CASE_LOG="$TMP_ROOT/early.log"
for script in "$BACKUP_BIN" "$VERIFY_BIN" "$MONITOR_BIN"; do
  must_succeed "bash -n $(basename "$script")" bash -n "$script"
done

# 1. Normal backup + verify + drill.
setup_fixture normal
must_succeed "backup normal (data/src/volume/config)" "$BACKUP_BIN"
SET_NAME="$(latest_set "$CASE/backups")"
SET_DIR="$CASE/backups/$SET_NAME"
[[ -n "$SET_NAME" ]] || fail_test "normal backup did not create set"
assert_file "$SET_DIR/newsnow-data.tar.gz"
assert_file "$SET_DIR/newsnow-src.tar.gz"
assert_file "$SET_DIR/newsnow-volume.tar.gz"
assert_file "$SET_DIR/newsnow-config.tar.gz"
assert_file "$SET_DIR/manifest.txt"
assert_file "$SET_DIR/SHA256SUMS"
check_manifest_value "$SET_DIR/manifest.txt" volume_included 1
check_manifest_value "$SET_DIR/manifest.txt" includes_secrets 0
assert_not_contains "$CASE_LOG" "WARNING: SKIP_VOLUME=1"
tar -tzf "$SET_DIR/newsnow-data.tar.gz" >"$CASE/data.list"
assert_contains "$CASE/data.list" "./archive/2026-12-17.json"
assert_contains "$CASE/data.list" "./summaries/s1.json"
assert_contains "$CASE/data.list" "./jobs/"
assert_contains "$CASE/data.list" "./sensing-i18n/events.json"
assert_not_contains "$CASE/data.list" "venv"
tar -tzf "$SET_DIR/newsnow-src.tar.gz" >"$CASE/src.list"
assert_contains "$CASE/src.list" "./package.json"
assert_contains "$CASE/src.list" "./server/app.ts"
assert_not_contains "$CASE/src.list" ".env"
assert_not_contains "$CASE/src.list" "secret.pem"
assert_not_contains "$CASE/src.list" "node_modules"
assert_not_contains "$CASE/src.list" "dist/"
assert_not_contains "$CASE/src.list" ".git"
tar -tzf "$SET_DIR/newsnow-volume.tar.gz" >"$CASE/volume.list"
assert_contains "$CASE/volume.list" "db.sqlite3"
assert_contains "$CASE/volume.list" "other.txt"
tar -tzf "$SET_DIR/newsnow-config.tar.gz" >"$CASE/config.list"
assert_contains "$CASE/config.list" "Caddyfile"
assert_file "$CASE/backup.log"
assert_contains "$CASE/backup.log" "backup complete"
assert_file "$CASE/alerts.log"
assert_contains "$CASE/alerts.log" "success|backup ok"
must_succeed "verify latest backup" "$VERIFY_BIN"
must_succeed "verify explicit set name" "$VERIFY_BIN" "$SET_NAME"
must_succeed "verify core tables cache+user" env SQLITE_CORE_TABLES="cache user" "$VERIFY_BIN" "$SET_DIR"
must_fail "verify rejects missing configured core table" env SQLITE_CORE_TABLES="cache missing_table" "$VERIFY_BIN" "$SET_DIR"
if JSON_OUT="$(env JSON=1 "$VERIFY_BIN" "$SET_DIR" 2>"$CASE/verify.err")"; then
  python3 - "$JSON_OUT" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
assert data["status"] == "ok", data
assert data["sha256"] == "ok", data
assert data["sqlite"]["integrity"] == "ok", data
assert data["sqlite"]["tables"]["cache"] == 1, data
assert data["drill"] is False, data
PY
  pass "verify JSON output is machine-readable"
else
  fail_test "verify JSON output exited non-zero"
fi
must_succeed "verify DRILL=1 restore to temp" env DRILL=1 "$VERIFY_BIN" "$SET_DIR"
if [[ -n "$(find "$CASE/tmpdir" -mindepth 1 -print -quit)" ]]; then
  fail_test "DRILL left temporary files after success"
fi
pass "DRILL cleans temp dir after success"
env DRILL=1 KEEP_TMP=1 "$VERIFY_BIN" "$SET_DIR" >"$CASE_LOG" 2>&1 || fail_test "DRILL KEEP_TMP=1 failed"
if [[ -z "$(find "$CASE/tmpdir" -mindepth 1 -print -quit)" ]]; then
  fail_test "DRILL KEEP_TMP=1 did not keep temp dir"
fi
rm -rf -- "${CASE:?}/tmpdir"/* "${CASE:?}/tmpdir"/.[!.]* 2>/dev/null || true
pass "DRILL KEEP_TMP=1 retains temp dir"

# 2. EXTRA_INCLUDE_SECRETS=1 includes secrets and warns.
setup_fixture secrets
must_succeed "backup EXTRA_INCLUDE_SECRETS=1" env EXTRA_INCLUDE_SECRETS=1 "$BACKUP_BIN"
SET_DIR="$CASE/backups/$(latest_set "$CASE/backups")"
assert_contains "$CASE_LOG" "WARNING: EXTRA_INCLUDE_SECRETS=1"
check_manifest_value "$SET_DIR/manifest.txt" includes_secrets 1
tar -tzf "$SET_DIR/newsnow-src.tar.gz" >"$CASE/src.list"
assert_contains "$CASE/src.list" "./.env"
assert_contains "$CASE/src.list" "./secret.pem"
must_succeed "verify secrets backup" "$VERIFY_BIN" "$SET_DIR"

# 3. SKIP_VOLUME=1 warns; verify requires explicit allowance.
setup_fixture skip
must_succeed "backup SKIP_VOLUME=1" env SKIP_VOLUME=1 "$BACKUP_BIN"
SET_DIR="$CASE/backups/$(latest_set "$CASE/backups")"
assert_contains "$CASE_LOG" "WARNING: SKIP_VOLUME=1"
check_manifest_value "$SET_DIR/manifest.txt" volume_included 0
assert_not_exists "$SET_DIR/newsnow-volume.tar.gz"
must_fail "verify rejects missing volume by default" "$VERIFY_BIN" "$SET_DIR"
must_succeed "verify allows missing volume when explicitly configured" env VERIFY_ALLOW_MISSING_VOLUME=1 "$VERIFY_BIN" "$SET_DIR"

# 4. Retention rotation.
setup_fixture rotate
must_succeed "rotation backup #1" "$BACKUP_BIN"
FIRST_DIR="$(find "$CASE/backups" -mindepth 1 -maxdepth 1 -type d | LC_ALL=C sort | head -n 1)"
sleep 1
must_succeed "rotation backup #2" env BACKUP_KEEP=2 "$BACKUP_BIN"
sleep 1
must_succeed "rotation backup #3" env BACKUP_KEEP=2 "$BACKUP_BIN"
SET_COUNT="$(find "$CASE/backups" -mindepth 1 -maxdepth 1 -type d -name 'newsnow-*' | wc -l)"
[[ "$SET_COUNT" -eq 2 ]] || fail_test "rotation kept $SET_COUNT sets, expected 2"
[[ ! -e "$FIRST_DIR" ]] || fail_test "rotation did not remove oldest set $FIRST_DIR"
assert_contains "$CASE_LOG" "rotation: removing old backup"
must_succeed "verify latest after rotation" "$VERIFY_BIN"

# 5. OFFSITE_CMD runs before rotation; failure preserves backup and skips rotation.
setup_fixture offsite
must_succeed "offsite baseline backup #1" env BACKUP_KEEP=2 "$BACKUP_BIN"
sleep 1
must_succeed "offsite backup #2 runs before rotation" env BACKUP_KEEP=1 OFFSITE_CMD='mkdir -p "$CASE/offsite"; cp -a "$NEWSNOW_BACKUP_SET" "$CASE/offsite/"; find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d | wc -l > "$CASE/offsite/count_at_offsite"; printf "%s\n" "$NEWSNOW_BACKUP_FILES" > "$CASE/offsite/files.txt"' "$BACKUP_BIN"
assert_file "$CASE/offsite/count_at_offsite"
[[ "$(tr -d '[:space:]' <"$CASE/offsite/count_at_offsite")" == "2" ]] || fail_test "OFFSITE_CMD did not run before rotation (expected 2 sets present)"
assert_contains "$CASE/offsite/files.txt" "newsnow-volume.tar.gz"
[[ "$(find "$CASE/backups" -mindepth 1 -maxdepth 1 -type d -name 'newsnow-*' | wc -l)" -eq 1 ]] || fail_test "rotation after offsite did not keep 1 set"

setup_fixture offsitefail
must_succeed "offsite failure baseline backup" env BACKUP_KEEP=2 "$BACKUP_BIN"
sleep 1
must_fail "offsite failure returns non-zero" env BACKUP_KEEP=1 OFFSITE_CMD='exit 1' "$BACKUP_BIN"
assert_contains "$CASE_LOG" "OFFSITE_CMD failed"
SET_COUNT="$(find "$CASE/backups" -mindepth 1 -maxdepth 1 -type d -name 'newsnow-*' | wc -l)"
[[ "$SET_COUNT" -eq 2 ]] || fail_test "offsite failure should retain old+new sets without rotation (got $SET_COUNT)"
assert_contains "$CASE/alerts.log" "failure|OFFSITE_CMD failed"
if find "$CASE/backups" -maxdepth 1 -type d -name '.tmp-*' -print -quit | grep -q .; then
  fail_test "offsite failure left staging directory"
fi
pass "offsite failure keeps new backup, old backups and cleans staging"

# 6. Failure paths preserve old backups, alert, clean staging.
setup_fixture failure
must_succeed "failure baseline backup" "$BACKUP_BIN"
BASELINE_DIR="$CASE/backups/$(latest_set "$CASE/backups")"
rm -f "$CASE/alerts.log"
must_fail "backup fails when docker helper fails" env FAKE_DOCKER_RUN_FAIL=1 "$BACKUP_BIN"
assert_contains "$CASE/alerts.log" "failure|"
[[ -d "$BASELINE_DIR" ]] || fail_test "failed backup removed previous backup"
[[ "$(find "$CASE/backups" -mindepth 1 -maxdepth 1 -type d -name 'newsnow-*' | wc -l)" -eq 1 ]] || fail_test "failed backup published a partial set"
if find "$CASE/backups" -maxdepth 1 -type d -name '.tmp-*' -print -quit | grep -q .; then
  fail_test "failed backup left staging directory"
fi
must_fail "backup fails when volume is missing" env FAKE_VOLUME_MISSING=1 "$BACKUP_BIN"
must_fail "backup fails when DATA_DIR is missing" env DATA_DIR="$CASE/no-data" "$BACKUP_BIN"
must_fail "backup fails when free space is below threshold" env BACKUP_MIN_FREE_MB=999999999 "$BACKUP_BIN"
[[ -d "$BASELINE_DIR" ]] || fail_test "failure paths removed old backup"
must_succeed "old backup still verifies after failures" "$VERIFY_BIN" "$BASELINE_DIR"

# 7. DRY_RUN writes nothing and does not alert.
setup_fixture dryrun
DRY_BACKUPS="$CASE/should-not-exist"
must_succeed "backup DRY_RUN=1 succeeds" env DRY_RUN=1 BACKUP_DIR="$DRY_BACKUPS" LOG_FILE="$CASE/dry.log" LOCK_FILE="$CASE/dry.lock" "$BACKUP_BIN"
assert_contains "$CASE_LOG" "DRY_RUN complete: no files were written"
assert_not_exists "$DRY_BACKUPS"
assert_not_exists "$CASE/dry.log"
assert_not_exists "$CASE/dry.lock"
assert_not_exists "$CASE/alerts.log"

# 8. flock prevents concurrent backup.
setup_fixture flock
flock "$CASE/backup.lock" sleep 5 &
FLOCK_PID=$!
sleep 0.3
must_fail "concurrent backup blocked by flock" "$BACKUP_BIN"
assert_contains "$CASE_LOG" "another backup is already running"
assert_file "$CASE/alerts.log"
assert_contains "$CASE/alerts.log" "failure|"
[[ "$(find "$CASE/backups" -mindepth 1 -maxdepth 1 -type d -name 'newsnow-*' | wc -l)" -eq 0 ]] || fail_test "blocked backup created a set"
kill "$FLOCK_PID" 2>/dev/null || true
wait "$FLOCK_PID" 2>/dev/null || true

# 9. Verify failure cases: stale, corrupt checksum, missing file, corrupt SQLite, cleanup.
setup_fixture verifyfail
must_succeed "verifyfail baseline backup" "$BACKUP_BIN"
GOOD_SET="$CASE/backups/$(latest_set "$CASE/backups")"

cp -a "$GOOD_SET" "$CASE/backups/newsnow-stale"
sed -i "s/^created_epoch=.*/created_epoch=1/" "$CASE/backups/newsnow-stale/manifest.txt"
must_fail "verify rejects stale backup" env BACKUP_MAX_AGE_HOURS=1 "$VERIFY_BIN" "$CASE/backups/newsnow-stale"
assert_contains "$CASE_LOG" "stale"

cp -a "$GOOD_SET" "$CASE/backups/newsnow-corrupt"
printf 'x' >>"$CASE/backups/newsnow-corrupt/newsnow-data.tar.gz"
must_fail "verify rejects checksum corruption" "$VERIFY_BIN" "$CASE/backups/newsnow-corrupt"
assert_contains "$CASE_LOG" "sha256 mismatch"

cp -a "$GOOD_SET" "$CASE/backups/newsnow-missing"
rm -f "$CASE/backups/newsnow-missing/newsnow-src.tar.gz"
must_fail "verify rejects missing archive" "$VERIFY_BIN" "$CASE/backups/newsnow-missing"
assert_contains "$CASE_LOG" "missing"

cp -a "$GOOD_SET" "$CASE/backups/newsnow-baddb"
BAD_TMP="$CASE/bad-volume"
mkdir -p "$BAD_TMP"
tar -xzf "$GOOD_SET/newsnow-volume.tar.gz" -C "$BAD_TMP"
printf 'this is not a valid sqlite database' >"$BAD_TMP/db.sqlite3"
tar -czf "$CASE/backups/newsnow-baddb/newsnow-volume.tar.gz" -C "$BAD_TMP" db.sqlite3
BAD_SHA="$(sha256sum "$CASE/backups/newsnow-baddb/newsnow-volume.tar.gz" | awk '{print $1}')"
BAD_SIZE="$(stat -c %s "$CASE/backups/newsnow-baddb/newsnow-volume.tar.gz")"
BAD_ENTRIES="$(tar -tzf "$CASE/backups/newsnow-baddb/newsnow-volume.tar.gz" | wc -l | tr -d '[:space:]')"
python3 - "$CASE/backups/newsnow-baddb" "$BAD_SHA" "$BAD_SIZE" "$BAD_ENTRIES" <<'PY'
import pathlib
import sys

set_dir = pathlib.Path(sys.argv[1])
sha, size, entries = sys.argv[2], sys.argv[3], sys.argv[4]
manifest = set_dir / "manifest.txt"
lines = []
for line in manifest.read_text().splitlines():
    if line.startswith("file newsnow-volume.tar.gz "):
        line = f"file newsnow-volume.tar.gz size={size} sha256={sha} entries={entries}"
    lines.append(line)
manifest.write_text("\n".join(lines) + "\n")
sums = set_dir / "SHA256SUMS"
new_sums = []
for line in sums.read_text().splitlines():
    if line.endswith("  newsnow-volume.tar.gz"):
        line = f"{sha}  newsnow-volume.tar.gz"
    new_sums.append(line)
sums.write_text("\n".join(new_sums) + "\n")
PY
must_fail "verify rejects corrupt SQLite database" "$VERIFY_BIN" "$CASE/backups/newsnow-baddb"
assert_contains "$CASE_LOG" "SQLite verification failed"
if [[ -n "$(find "$CASE/tmpdir" -mindepth 1 -print -quit)" ]]; then
  fail_test "failed verify left temporary files"
fi
pass "failed verify cleans temporary files"
if JSON_FAIL="$(env JSON=1 "$VERIFY_BIN" "$CASE/backups/newsnow-baddb" 2>/dev/null)"; then
  fail_test "verify JSON failure unexpectedly returned 0"
else
  python3 - "$JSON_FAIL" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
assert data["status"] == "error", data
PY
  pass "verify failure emits JSON error for monitoring"
fi

# 10. Monitoring: normal, failures, DRY_RUN.
setup_fixture monitoring
must_succeed "monitoring baseline backup" "$BACKUP_BIN"
rm -f "$CASE/alerts.log"
refresh_case_files
must_succeed "monitoring all checks pass" env LOCAL_URLS="$BASE_URL/ok" "$MONITOR_BIN"
assert_file "$CASE/monitor.log"
assert_contains "$CASE/monitor.log" "OK: all monitoring checks passed"
assert_not_exists "$CASE/alerts.log"

rm -f "$CASE/alerts.log"
mv "$CASE/data/sensing-i18n/.last_run" "$CASE/last_run.saved"
must_succeed "monitoring falls back to file mtime when marker missing" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "falling back to file mtime"
mv "$CASE/last_run.saved" "$CASE/data/sensing-i18n/.last_run"

rm -f "$CASE/alerts.log"
must_fail "monitoring detects unhealthy container" env FAKE_CONTAINER_HEALTH=unhealthy LOCAL_URLS="$BASE_URL/ok" "$MONITOR_BIN"
assert_contains "$CASE/alerts.log" "failure|"
assert_contains "$CASE_LOG" "health=unhealthy"

rm -f "$CASE/alerts.log"
must_fail "monitoring detects stopped container" env FAKE_CONTAINER_STATUS=exited "$MONITOR_BIN"
assert_contains "$CASE_LOG" "is not running"

rm -f "$CASE/alerts.log"
must_fail "monitoring detects missing compose container" env FAKE_COMPOSE_EMPTY=1 "$MONITOR_BIN"
assert_contains "$CASE_LOG" "no container via compose ps"

rm -f "$CASE/alerts.log"
must_fail "monitoring detects failing public URL" env PUBLIC_URLS="$BASE_URL/fail" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "URL check failed"
assert_contains "$CASE/alerts.log" "failure|"

rm -f "$CASE/alerts.log"
must_fail "monitoring detects unreachable local URL" env LOCAL_URLS="http://127.0.0.1:1/" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "status=000"

rm -f "$CASE/alerts.log"
touch -d '3 hours ago' "$CASE/data/digest.json"
must_fail "monitoring detects stale digest" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "digest is stale"
refresh_case_files

rm -f "$CASE/alerts.log"
printf 'not json' >"$CASE/data/digest.json"
must_fail "monitoring detects invalid digest JSON" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "digest JSON invalid"
printf '{"updated":1,"items":[]}\n' >"$CASE/data/digest.json"
refresh_case_files

rm -f "$CASE/alerts.log"
touch -d '5 hours ago' "$CASE/data/sensing-i18n/.last_run"
must_fail "monitoring detects stale translation cache" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "translation cache is stale"
refresh_case_files

rm -f "$CASE/alerts.log"
printf 'not json' >"$CASE/data/sensing-i18n/events.json"
must_fail "monitoring detects invalid translation JSON" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "translation cache JSON invalid"
printf '{"version":1,"updated":1,"items":{}}\n' >"$CASE/data/sensing-i18n/events.json"
refresh_case_files

rm -f "$CASE/alerts.log"
cp "$CASE/backups/$(latest_set "$CASE/backups")/manifest.txt" "$CASE/manifest.good"
sed -i 's/^created_epoch=.*/created_epoch=1/' "$CASE/backups/$(latest_set "$CASE/backups")/manifest.txt"
must_fail "monitoring detects stale backup" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "backup is stale"
cp "$CASE/manifest.good" "$CASE/backups/$(latest_set "$CASE/backups")/manifest.txt"
refresh_case_files

rm -f "$CASE/alerts.log"
must_fail "monitoring detects low disk space" env DISK_MIN_FREE_MB=999999999 "$MONITOR_BIN"
assert_contains "$CASE_LOG" "low disk space"

rm -f "$CASE/alerts.log"
rm -rf "$CASE/backups"
must_fail "monitoring detects missing backup directory" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "backup directory missing"
mkdir -p "$CASE/backups"

rm -f "$CASE/alerts.log"
must_succeed "monitoring DRY_RUN suppresses alert and returns 0 on failure" env DRY_RUN=1 FAKE_CONTAINER_HEALTH=unhealthy MONITOR_LOG_FILE="$CASE/dry-monitor.log" "$MONITOR_BIN"
assert_contains "$CASE_LOG" "DRY_RUN: suppressing failure exit code"
assert_not_exists "$CASE/alerts.log"
assert_not_exists "$CASE/dry-monitor.log"

must_succeed "recreate backup for final monitoring check" "$BACKUP_BIN"
rm -f "$CASE/alerts.log"
refresh_case_files
must_succeed "monitoring optional success alert" env ALERT_ON_SUCCESS=1 "$MONITOR_BIN"
assert_contains "$CASE/alerts.log" "success|monitoring ok"

printf 'ALL TESTS PASSED (%d checks)\n' "$PASSED"
