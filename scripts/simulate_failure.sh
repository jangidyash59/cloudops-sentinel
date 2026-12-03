#!/usr/bin/env bash
#
# CloudOps Sentinel - failure injection for demos and alarm testing.
# Run on the instance (via SSM session). Each scenario lists what should detect / fix it.
#
#   crash            process exits         -> Docker restart policy restarts it (seconds)
#   hang             readiness fails       -> health_check restarts container (~2 min), incident opened+resolved
#   stop             container stopped     -> health_check starts it (~2 min)
#   restart-loop     hang 4x in a row      -> restart budget exhausted, incident escalated to critical, alarm
#   latency [ms]     slow responses        -> latency incident + ResponseTimeMs alarm
#   errors [n]       burst of HTTP 500s    -> AppErrorCount metric filter + alarm
#   cpu [seconds]    all vCPUs at 100%     -> CPUUtilization alarm
#   memory [mb]      memory leak           -> mem_used_percent alarm, health_check restart after 5 checks
#   disk [percent]   fill root volume      -> health_check cleanup + disk alarm
#   reset            undo all injections
set -euo pipefail

SENTINEL_HOME="${SENTINEL_HOME:-/opt/cloudops-sentinel}"
BASE_URL="${BASE_URL:-http://127.0.0.1}"
COMPOSE_FILE="${COMPOSE_FILE:-$SENTINEL_HOME/docker-compose.yml}"
CHAOS_DIR="${CHAOS_DIR:-/var/tmp/cloudops-sentinel-chaos}"

post() { curl -fsS -X POST "$BASE_URL$1" && echo; }
usage() { sed -n '3,16p' "$0"; exit 1; }

scenario="${1:-}"; arg="${2:-}"
case "$scenario" in
  crash)   post /chaos/crash ;;
  hang)    post /chaos/unhealthy; echo "Readiness now failing. Watch: tail -f /var/log/cloudops-sentinel/health-check.log" ;;
  stop)    docker compose -f "$COMPOSE_FILE" stop app ;;
  restart-loop)
    echo "Re-injecting the hang after every restart to exhaust the restart budget (Ctrl-C to stop)"
    for i in 1 2 3 4 5 6 7 8; do
      until curl -fsS -m 2 -X POST "$BASE_URL/chaos/unhealthy" >/dev/null 2>&1; do sleep 2; done
      echo "[$i] hang injected at $(date -u +%H:%M:%S)"; sleep 75
    done ;;
  latency) post "/chaos/latency?ms=${arg:-3000}" ;;
  errors)  n="${arg:-20}"; for _ in $(seq 1 "$n"); do curl -s -o /dev/null -X POST "$BASE_URL/chaos/error"; done; echo "sent $n failing requests" ;;
  cpu)     post "/chaos/cpu?seconds=${arg:-600}" ;;
  memory)  post "/chaos/memory?mb=${arg:-512}" ;;
  disk)
    target="${arg:-90}"
    mkdir -p "$CHAOS_DIR"
    read -r total used < <(df -P -B1 / | awk 'NR==2 {print $2, $3}')
    need=$(( total * target / 100 - used ))
    if (( need <= 0 )); then echo "disk already above ${target}%"; exit 0; fi
    fallocate -l "$need" "$CHAOS_DIR/fill-$(date +%s).img"
    df -h / ;;
  reset)
    post /chaos/reset || true
    rm -rf "${CHAOS_DIR:?}"/*
    docker compose -f "$COMPOSE_FILE" up -d app ;;
  *) usage ;;
esac
