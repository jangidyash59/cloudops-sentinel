#!/usr/bin/env bash
#
# Backup & restore demo: SHA-256-verified archives, tamper detection, verified restore.
#
# Runs the real scripts/backup.sh and scripts/restore.sh against the app running in Docker.
# The only stand-in is the `aws` CLI: a small shim (generated below, first on PATH) maps
#   aws s3 cp / aws s3 ls      -> a local directory that plays the S3 bucket
#   aws cloudwatch put-metric-data -> a metrics log
# so the scripts run unchanged, with no AWS account and no cost (same idea as the mocked
# provider in `terraform test`). On EC2 the real CLI writes to the encrypted S3 bucket.
#
#   1. write data through the API
#   2. backup.sh  -> SQLite online snapshot + incident log + config -> tar.gz + .sha256 -> "S3"
#   3. data loss  -> every row deleted
#   4. tampered backup -> restore.sh refuses it (checksum mismatch), data untouched
#   5. restore.sh latest -> verify SHA-256, stop app, keep old data, restore, start, health check
#   6. data is back; the restore is recorded as a resolved "recovery" incident
#
# Exits non-zero if any expected outcome is missing (used in CI).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8767}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/sentinel-backup-demo.XXXXXX")"

export SENTINEL_HOME="$ROOT"
export COMPOSE_FILE="$ROOT/docker-compose.local.yml"
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-sentinel-backup-demo}"
export LOCAL_PORT="$PORT" LOCAL_DATA_DIR="$WORK/data" LOCAL_LOG_DIR="$WORK/logs"
LOCAL_UID="$(id -u)"; LOCAL_GID="$(id -g)"
export LOCAL_UID LOCAL_GID APP_VERSION="backup-demo"
export DATA_DIR="$WORK/data" LOG_DIR="$WORK/logs" INCIDENT_LOG="$WORK/logs/incidents.jsonl"
export APP_URL="http://127.0.0.1:$PORT/health"
export S3_BUCKET="cloudops-sentinel-demo-backups" AWS_REGION="ap-south-1" INSTANCE_ID="docker-demo"
export FAKE_S3_ROOT="$WORK/s3" METRICS_LOG="$WORK/metrics.log"
mkdir -p "$WORK/data" "$WORK/logs" "$WORK/s3" "$WORK/bin"
touch "$INCIDENT_LOG" "$METRICS_LOG"

BASE="http://127.0.0.1:$PORT"
HOST_NAME="$(hostname)"
BUCKET_DIR="$FAKE_S3_ROOT/$S3_BUCKET/backups/$HOST_NAME"
dc() { docker compose -f "$COMPOSE_FILE" "$@"; }
cleanup() { dc down --remove-orphans >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT

# ---- the aws CLI stand-in (only the calls backup.sh / restore.sh make)
cat > "$WORK/bin/aws" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
map() { [[ "$1" == s3://* ]] && echo "$FAKE_S3_ROOT/${1#s3://}" || echo "$1"; }
case "$1 $2" in
  "s3 cp")
    src=$(map "$3"); dst=$(map "$4"); mkdir -p "$(dirname "$dst")"; cp "$src" "$dst" ;;
  "s3 ls")
    dir=$(map "$3")
    [[ -d "$dir" ]] && find "$dir" -maxdepth 1 -type f -printf '%TY-%Tm-%Td %TH:%TM:%.2TS %s %f\n' | sort -k4 ;;
  "cloudwatch put-metric-data")
    shift 2; echo "put-metric-data $*" >> "$METRICS_LOG" ;;
  *) echo "aws shim: unsupported call: $*" >&2; exit 2 ;;
esac
SH
chmod +x "$WORK/bin/aws"
export PATH="$WORK/bin:$PATH"

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
note() { printf '\033[2m    %s\033[0m\n' "$*"; }
item_count() { curl -fsS "$BASE/api/items" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))'; }
wait_healthy() {
  for _ in $(seq 1 60); do curl -fs -m 2 "$BASE/health" >/dev/null && return 0; sleep 1; done
  echo "app did not become healthy"; dc logs --tail 50 app; exit 1
}

step "Starting the app container on :$PORT"
dc up -d --build app
wait_healthy

step "1. Writing application data"
for name in invoice-1001 invoice-1002 invoice-1003; do
  curl -fsS -X POST "$BASE/api/items" -H 'content-type: application/json' \
       -d "{\"name\":\"$name\",\"description\":\"demo record\"}"; echo
done
BEFORE=$(item_count); note "items in database: $BEFORE"

step "2. backup.sh -> tar.gz + .sha256 -> s3://$S3_BUCKET/backups/$HOST_NAME/"
"$ROOT/scripts/backup.sh"
aws s3 ls "s3://$S3_BUCKET/backups/$HOST_NAME/"
BACKUP=$(aws s3 ls "s3://$S3_BUCKET/backups/$HOST_NAME/" | awk '{print $4}' | grep '\.tar\.gz$' | tail -1)
note "checksum file: $(cat "$BUCKET_DIR/$BACKUP.sha256")"
note "archive contents:"; tar -tzf "$BUCKET_DIR/$BACKUP" | sed 's/^/      /'

step "3. Data loss: every row deleted"
for id in $(curl -fsS "$BASE/api/items" | python3 -c 'import json,sys; print(" ".join(str(i["id"]) for i in json.load(sys.stdin)))'); do
  curl -fsS -X DELETE "$BASE/api/items/$id"
done
LOST=$(item_count); note "items in database: $LOST"

step "4. A corrupted backup is refused (bytes changed, checksum file unchanged)"
TAMPERED="${BACKUP/$(echo "$BACKUP" | grep -o '[0-9]\{8\}T[0-9]\{6\}Z')/19990101T000000Z}"
cp "$BUCKET_DIR/$BACKUP" "$BUCKET_DIR/$TAMPERED"
printf 'corruption' | dd of="$BUCKET_DIR/$TAMPERED" bs=1 seek=200 conv=notrunc status=none
sed "s/$BACKUP/$TAMPERED/" "$BUCKET_DIR/$BACKUP.sha256" > "$BUCKET_DIR/$TAMPERED.sha256"
if "$ROOT/scripts/restore.sh" "$TAMPERED" --yes; then TAMPER_REFUSED=0; else TAMPER_REFUSED=1; fi
note "restore of tampered archive refused: $([[ $TAMPER_REFUSED == 1 ]] && echo yes || echo NO); items still: $(item_count)"

step "5. restore.sh latest"
"$ROOT/scripts/restore.sh" latest --yes
wait_healthy
AFTER=$(item_count); note "items in database: $AFTER"
for d in "$WORK"/data.pre-restore-*; do note "previous data kept at $d"; done

step "Incident log and metrics"
python3 "$ROOT/scripts/incident.py" list
cat "$METRICS_LOG"

step "Verifying outcomes"
python3 - "$INCIDENT_LOG" "$METRICS_LOG" "$BEFORE" "$LOST" "$AFTER" "$TAMPER_REFUSED" <<'PY'
import json, sys
events = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
metrics = open(sys.argv[2]).read()
before, lost, after, refused = map(int, sys.argv[3:7])
recovery = [e for e in events if e.get("category") == "recovery" and e["event"] == "opened"]
resolved = {e["incident_id"] for e in events if e["event"] == "resolved"}
checks = {
    "backup published BackupSuccess=1": "--metric-name BackupSuccess --value 1" in metrics,
    "data was really lost before the restore": before == 3 and lost == 0,
    "tampered archive refused (SHA-256 mismatch)": refused == 1,
    "restore brought back every row": after == before,
    "restore recorded as a resolved recovery incident": len(recovery) == 1 and recovery[0]["incident_id"] in resolved,
}
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
sys.exit(0 if all(checks.values()) else 1)
PY
