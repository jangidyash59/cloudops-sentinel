#!/usr/bin/env bash
#
# CloudOps Sentinel - application backup to S3 (cron: daily 02:00 UTC).
#
# Bundles a consistent SQLite snapshot, the incident log and the runtime config into a
# timestamped tar.gz with a SHA-256 checksum and a manifest, uploads both to
#   s3://$S3_BUCKET/backups/<host>/
# and publishes BackupSuccess / BackupSizeBytes metrics. A failure opens an incident.
#
# Usage: backup.sh [--dry-run]
set -Eeuo pipefail

SENTINEL_HOME="${SENTINEL_HOME:-/opt/cloudops-sentinel}"
# shellcheck source=/dev/null
[[ -f "$SENTINEL_HOME/sentinel.env" ]] && source "$SENTINEL_HOME/sentinel.env"

DATA_DIR="${DATA_DIR:-$SENTINEL_HOME/data}"
LOG_DIR="${LOG_DIR:-/var/log/cloudops-sentinel}"
export INCIDENT_LOG="${INCIDENT_LOG:-$LOG_DIR/incidents.jsonl}"
INCIDENT_CLI="${INCIDENT_CLI:-$SENTINEL_HOME/scripts/incident.py}"
METRIC_NAMESPACE="${METRIC_NAMESPACE:-CloudOpsSentinel}"
HOST_NAME="$(hostname)"
DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [$1] $2"; }

put_metric() {  # put_metric NAME VALUE UNIT
  [[ "$DRY_RUN" == "true" || -z "${INSTANCE_ID:-}" ]] && return 0
  aws cloudwatch put-metric-data --region "$AWS_REGION" --namespace "$METRIC_NAMESPACE" \
    --metric-name "$1" --value "$2" --unit "$3" --dimensions "InstanceId=$INSTANCE_ID" || true
}

on_failure() {
  local line=$1
  log ERROR "backup failed at line $line"
  put_metric BackupSuccess 0 Count
  local id
  id=$(python3 "$INCIDENT_CLI" open --severity high --category backup_failure \
        --title "Backup to S3 failed on $HOST_NAME" \
        --details "backup.sh failed at line $line. See $LOG_DIR/backup.log" --source backup 2>/dev/null) || true
  [[ -n "${id:-}" ]] && log ERROR "opened incident $id"
  exit 1
}
trap 'on_failure $LINENO' ERR

[[ -n "${S3_BUCKET:-}" || "$DRY_RUN" == "true" ]] || { log ERROR "S3_BUCKET not set"; exit 1; }

TS="$(date -u +%Y%m%dT%H%M%SZ)"
NAME="cloudops-sentinel-${HOST_NAME}-${TS}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/$NAME"
mkdir -p "$STAGE/data" "$STAGE/logs" "$STAGE/config"

# 1. Consistent database snapshot (online backup API - safe while the app is writing).
if [[ -f "$DATA_DIR/app.db" ]]; then
  python3 - "$DATA_DIR/app.db" "$STAGE/data/app.db" <<'PY'
import sqlite3, sys
src = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
dst = sqlite3.connect(sys.argv[2])
with dst:
    src.backup(dst)
rows = dst.execute("SELECT count(*) FROM sqlite_master WHERE type='table'").fetchone()[0]
dst.close(); src.close()
print(f"sqlite snapshot ok ({rows} tables)")
PY
else
  log WARN "no database at $DATA_DIR/app.db - backing up config and logs only"
fi

# 2. Incident history and config (no secrets: Grafana password lives in SSM).
[[ -f "$INCIDENT_LOG" ]] && cp "$INCIDENT_LOG" "$STAGE/logs/"
for f in "$SENTINEL_HOME/docker-compose.yml" "$SENTINEL_HOME/sentinel.env"; do
  [[ -f "$f" ]] && cp "$f" "$STAGE/config/"
done

cat > "$STAGE/manifest.json" <<JSON
{
  "name": "$NAME",
  "created_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "host": "$HOST_NAME",
  "instance_id": "${INSTANCE_ID:-unknown}",
  "files": $(cd "$STAGE" && find . -type f ! -name manifest.json | sort | python3 -c 'import json,sys; print(json.dumps([l.strip()[2:] for l in sys.stdin]))')
}
JSON

# 3. Archive + checksum.
tar -czf "$WORK/$NAME.tar.gz" -C "$WORK" "$NAME"
( cd "$WORK" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256" )
SIZE=$(stat -c %s "$WORK/$NAME.tar.gz")
log INFO "created $NAME.tar.gz ($SIZE bytes)"

if [[ "$DRY_RUN" == "true" ]]; then
  OUT="${BACKUP_OUTPUT_DIR:-/tmp}"
  cp "$WORK/$NAME.tar.gz" "$WORK/$NAME.tar.gz.sha256" "$OUT/"
  log INFO "dry run: archive copied to $OUT/$NAME.tar.gz (not uploaded)"
  exit 0
fi

# 4. Upload (SSE-S3). Bucket versioning + lifecycle rules handle retention.
DEST="s3://$S3_BUCKET/backups/$HOST_NAME"
aws s3 cp "$WORK/$NAME.tar.gz" "$DEST/$NAME.tar.gz" --sse AES256 --only-show-errors
aws s3 cp "$WORK/$NAME.tar.gz.sha256" "$DEST/$NAME.tar.gz.sha256" --sse AES256 --only-show-errors
log INFO "uploaded to $DEST/$NAME.tar.gz"

put_metric BackupSuccess 1 Count
# Size is informational only; skipped on the Free Tier to stay within 10 custom metrics.
[[ "${FREE_TIER:-false}" == "true" ]] || put_metric BackupSizeBytes "$SIZE" Bytes
