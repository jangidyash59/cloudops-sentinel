#!/usr/bin/env bash
#
# CloudOps Sentinel - restore application state from an S3 backup.
#
# Usage:
#   restore.sh --list                 list available backups for this host
#   restore.sh latest [--yes]         restore the newest backup
#   restore.sh <backup-file> [--yes]  restore a specific backup (name from --list)
#   restore.sh --from-host <host> latest   restore another host's backup (e.g. after replacement)
#
# Steps: download -> verify SHA-256 -> stop app -> keep current data as data.pre-restore-<ts>
#        -> extract -> start app -> verify /health. Recorded as a "recovery" incident.
set -Eeuo pipefail

SENTINEL_HOME="${SENTINEL_HOME:-/opt/cloudops-sentinel}"
# shellcheck source=/dev/null
[[ -f "$SENTINEL_HOME/sentinel.env" ]] && source "$SENTINEL_HOME/sentinel.env"
DATA_DIR="${DATA_DIR:-$SENTINEL_HOME/data}"
COMPOSE_FILE="${COMPOSE_FILE:-$SENTINEL_HOME/docker-compose.yml}"
APP_URL="${APP_URL:-http://127.0.0.1/health}"
export INCIDENT_LOG="${INCIDENT_LOG:-/var/log/cloudops-sentinel/incidents.jsonl}"
INCIDENT_CLI="${INCIDENT_CLI:-$SENTINEL_HOME/scripts/incident.py}"
SOURCE_HOST="$(hostname)"
ASSUME_YES=false
TARGET=""

while (( $# )); do
  case "$1" in
    --list) TARGET="--list" ;;
    --yes|-y) ASSUME_YES=true ;;
    --from-host) SOURCE_HOST="$2"; shift ;;
    -h|--help) sed -n '3,13p' "$0"; exit 0 ;;
    *) TARGET="$1" ;;
  esac
  shift
done
[[ -n "$TARGET" ]] || { sed -n '3,13p' "$0"; exit 1; }
: "${S3_BUCKET:?S3_BUCKET not set}"
PREFIX="s3://$S3_BUCKET/backups/$SOURCE_HOST/"

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [$1] $2"; }

list_backups() { aws s3 ls "$PREFIX" | awk '{print $4}' | grep '\.tar\.gz$' | sort; }

if [[ "$TARGET" == "--list" ]]; then
  echo "Backups in $PREFIX:"
  aws s3 ls "$PREFIX" --human-readable | grep '\.tar\.gz$' | sort
  exit 0
fi

if [[ "$TARGET" == "latest" ]]; then
  FILE=$(list_backups | tail -1)
  [[ -n "$FILE" ]] || { log ERROR "no backups found in $PREFIX"; exit 1; }
else
  FILE="$(basename "$TARGET")"
fi
log INFO "selected backup: $FILE"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
aws s3 cp "$PREFIX$FILE" "$WORK/$FILE" --only-show-errors
aws s3 cp "$PREFIX$FILE.sha256" "$WORK/$FILE.sha256" --only-show-errors
( cd "$WORK" && sha256sum -c "$FILE.sha256" ) || { log ERROR "checksum mismatch - aborting"; exit 1; }
tar -xzf "$WORK/$FILE" -C "$WORK"
EXTRACTED="$WORK/${FILE%.tar.gz}"
log INFO "manifest: $(tr -d '\n' < "$EXTRACTED/manifest.json")"

if [[ "$ASSUME_YES" != "true" ]]; then
  read -r -p "This stops the app and replaces $DATA_DIR. Continue? [y/N] " answer
  [[ "$answer" =~ ^[Yy]$ ]] || { echo "aborted"; exit 1; }
fi

IID=$(python3 "$INCIDENT_CLI" open --severity medium --category recovery \
        --title "Restore from backup $FILE" --details "Operator-initiated restore on $(hostname)" --source restore)

docker compose -f "$COMPOSE_FILE" stop app
TS="$(date -u +%Y%m%dT%H%M%SZ)"
if [[ -d "$DATA_DIR" ]]; then
  mv "$DATA_DIR" "$DATA_DIR.pre-restore-$TS"
  python3 "$INCIDENT_CLI" action --id "$IID" --text "Previous data kept at $DATA_DIR.pre-restore-$TS"
fi
mkdir -p "$DATA_DIR"
cp -a "$EXTRACTED/data/." "$DATA_DIR/"
# The app container runs as UID 10001 on the instance (restore runs as root there).
[[ $EUID -eq 0 ]] && chown -R "${APP_UID:-10001}:${APP_UID:-10001}" "$DATA_DIR"
python3 "$INCIDENT_CLI" action --id "$IID" --text "Data restored from s3 backup $FILE"
docker compose -f "$COMPOSE_FILE" up -d app

for _ in $(seq 1 20); do
  if curl -fsS -m 3 "$APP_URL" >/dev/null 2>&1; then
    python3 "$INCIDENT_CLI" resolve --id "$IID" --resolution "Restore complete; application healthy"
    log INFO "restore complete - application healthy (incident $IID)"
    exit 0
  fi
  sleep 3
done
python3 "$INCIDENT_CLI" escalate --id "$IID" --severity high --reason "Application not healthy 60s after restore"
log ERROR "application not healthy after restore - investigate (incident $IID)"
exit 1
