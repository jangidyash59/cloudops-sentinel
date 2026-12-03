#!/usr/bin/env bash
#
# CloudOps Sentinel - on-instance install / redeploy (idempotent).
# Called by user_data on first boot and by scripts/deploy.sh (via SSM) on every release.
set -euo pipefail

SENTINEL_HOME="${SENTINEL_HOME:-/opt/cloudops-sentinel}"
cd "$SENTINEL_HOME"
# shellcheck source=/dev/null
source "$SENTINEL_HOME/sentinel.env"
LOG_DIR=/var/log/cloudops-sentinel
STATE_DIR=/var/lib/cloudops-sentinel
DASH_DIR="$STATE_DIR/grafana-dashboards"
CWA_CONFIG=/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json

echo "==> directories & permissions"
mkdir -p "$LOG_DIR" "$STATE_DIR" "$DASH_DIR" "$SENTINEL_HOME/data"
touch "$LOG_DIR/incidents.jsonl" "$LOG_DIR/health-check.log" "$LOG_DIR/backup.log"
chmod 644 "$LOG_DIR"/*.log "$LOG_DIR/incidents.jsonl"
chown -R 10001:10001 "$SENTINEL_HOME/data"   # app container runs as UID 10001
chmod +x "$SENTINEL_HOME"/scripts/*.sh "$SENTINEL_HOME"/scripts/*.py

echo "==> CloudWatch agent"
# Free Tier: the slim agent config only sends the 3 metrics the alarms need (10 custom metrics are free).
CWA_SRC=monitoring/cloudwatch-agent.json
[[ "${FREE_TIER:-false}" == "true" ]] && CWA_SRC=monitoring/cloudwatch-agent.free.json
sed "s|__LOG_PREFIX__|$LOG_GROUP_PREFIX|g" "$CWA_SRC" > "$CWA_CONFIG"
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
  -a fetch-config -m ec2 -s -c "file:$CWA_CONFIG"

echo "==> Grafana dashboards"
for f in monitoring/grafana/dashboards/*.json; do
  sed -e "s|__INSTANCE_ID__|$INSTANCE_ID|g" \
      -e "s|__AWS_REGION__|$AWS_REGION|g" \
      -e "s|__LOG_PREFIX__|$LOG_GROUP_PREFIX|g" "$f" > "$DASH_DIR/$(basename "$f")"
done

echo "==> compose environment"
GRAFANA_ADMIN_PASSWORD=$(aws ssm get-parameter --region "$AWS_REGION" --name "$GRAFANA_PASSWORD_PARAM" \
                           --with-decryption --query Parameter.Value --output text)
umask 077
cat > "$SENTINEL_HOME/.env" <<ENV
AWS_REGION=$AWS_REGION
APP_LOG_GROUP=$LOG_GROUP_PREFIX/app
APP_VERSION=$(cat "$SENTINEL_HOME/VERSION" 2>/dev/null || echo dev)
ENABLE_CHAOS=$ENABLE_CHAOS
GRAFANA_ADMIN_PASSWORD=$GRAFANA_ADMIN_PASSWORD
GRAFANA_DASHBOARDS_DIR=$DASH_DIR
FREE_TIER=${FREE_TIER:-false}
APP_MEM_LIMIT=$([[ "${FREE_TIER:-false}" == "true" ]] && echo 384m || echo 768m)
GRAFANA_MEM_LIMIT=$([[ "${FREE_TIER:-false}" == "true" ]] && echo 320m || echo 384m)
ENV
umask 022

echo "==> containers"
docker compose up -d --build --remove-orphans
docker image prune -f >/dev/null

echo "==> cron jobs"
cat > /etc/cron.d/cloudops-sentinel <<CRON
# Managed by CloudOps Sentinel install.sh
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin
* * * * * root $SENTINEL_HOME/scripts/health_check.sh >/dev/null 2>&1
0 2 * * * root $SENTINEL_HOME/scripts/backup.sh >> $LOG_DIR/backup.log 2>&1
5 0 * * * root set -a; . $SENTINEL_HOME/sentinel.env; python3 $SENTINEL_HOME/scripts/incident.py report --days 1 --upload >> $LOG_DIR/backup.log 2>&1
CRON
chmod 644 /etc/cron.d/cloudops-sentinel

echo "==> logrotate"
cat > /etc/logrotate.d/cloudops-sentinel <<ROT
$LOG_DIR/health-check.log $LOG_DIR/backup.log {
    daily
    rotate 14
    compress
    missingok
    notifempty
    copytruncate
}
ROT

echo "==> waiting for application"
for _ in $(seq 1 30); do
  if curl -fsS -m 3 http://127.0.0.1/health >/dev/null 2>&1; then
    echo "application healthy"
    break
  fi
  sleep 3
done

echo "==> initial backup"
"$SENTINEL_HOME/scripts/backup.sh" >> "$LOG_DIR/backup.log" 2>&1 || echo "WARN: initial backup failed (see $LOG_DIR/backup.log)"

echo "==> install complete"
