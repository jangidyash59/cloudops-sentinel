#!/usr/bin/env bash
#
# CloudOps Sentinel - host health check & auto-remediation.
# Runs every minute from cron (/etc/cron.d/cloudops-sentinel).
#
#   Checks   application /health endpoint (deep check), container state, root disk, memory
#   Actions  restart the app container, clean up disk, open/act/resolve incidents,
#            publish custom CloudWatch metrics (AppHealthy, ResponseTimeMs, AutoRestarts, ...)
#   Guard    restart budget (MAX_RESTARTS per RESTART_WINDOW seconds) stops restart loops:
#            once exhausted, the incident is escalated to critical and a human is paged.
#
# Every setting can be overridden from the environment (see defaults below), which is also
# how the script is exercised locally without Docker or AWS (RESTART_CMD, PUSH_METRICS=false).
set -uo pipefail

SENTINEL_HOME="${SENTINEL_HOME:-/opt/cloudops-sentinel}"
# shellcheck source=/dev/null
[[ -f "$SENTINEL_HOME/sentinel.env" ]] && source "$SENTINEL_HOME/sentinel.env"

APP_URL="${APP_URL:-http://127.0.0.1/health}"
COMPOSE_FILE="${COMPOSE_FILE:-$SENTINEL_HOME/docker-compose.yml}"
APP_SERVICE="${APP_SERVICE:-app}"
RESTART_CMD="${RESTART_CMD:-}"          # override the restart action (used for local testing)
STATE_DIR="${STATE_DIR:-/var/lib/cloudops-sentinel}"
LOG_DIR="${LOG_DIR:-/var/log/cloudops-sentinel}"
LOG_FILE="${LOG_FILE:-$LOG_DIR/health-check.log}"
INCIDENT_CLI="${INCIDENT_CLI:-$SENTINEL_HOME/scripts/incident.py}"
export INCIDENT_LOG="${INCIDENT_LOG:-$LOG_DIR/incidents.jsonl}"

HTTP_TIMEOUT="${HTTP_TIMEOUT:-5}"              # seconds before a probe counts as failed
FAILURE_THRESHOLD="${FAILURE_THRESHOLD:-2}"    # consecutive failures before remediation
MAX_RESTARTS="${MAX_RESTARTS:-3}"              # restart budget ...
RESTART_WINDOW="${RESTART_WINDOW:-1800}"       # ... per this many seconds
RECOVERY_WAIT="${RECOVERY_WAIT:-30}"           # seconds to wait for recovery after restart
SLOW_RESPONSE_MS="${SLOW_RESPONSE_MS:-2000}"
DISK_THRESHOLD="${DISK_THRESHOLD:-85}"
MEMORY_THRESHOLD="${MEMORY_THRESHOLD:-90}"
MEMORY_RESTART_AFTER="${MEMORY_RESTART_AFTER:-5}"  # consecutive high-memory checks before restart
CHAOS_DIR="${CHAOS_DIR:-/var/tmp/cloudops-sentinel-chaos}"
CHECK_DISK="${CHECK_DISK:-true}"
CHECK_MEMORY="${CHECK_MEMORY:-true}"
METRIC_NAMESPACE="${METRIC_NAMESPACE:-CloudOpsSentinel}"
PUSH_METRICS="${PUSH_METRICS:-auto}"
HOST_NAME="$(hostname)"

mkdir -p "$STATE_DIR" "$(dirname "$LOG_FILE")"

# ------------------------------------------------------------------------------ helpers
log() {  # log LEVEL MESSAGE  -> file, and stderr when run interactively
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) [$1] $2"
  echo "$line" >> "$LOG_FILE"
  [[ -t 2 || "${VERBOSE:-false}" == "true" ]] && echo "$line" >&2
  return 0
}

get_counter() { cat "$STATE_DIR/counter.$1" 2>/dev/null || echo 0; }
set_counter() { echo "$2" > "$STATE_DIR/counter.$1"; }

# ---- metrics: collected during the run, published in one PutMetricData call
METRICS=()
add_metric() {  # add_metric NAME VALUE UNIT
  METRICS+=("{\"MetricName\":\"$1\",\"Value\":$2,\"Unit\":\"$3\",\"Dimensions\":[{\"Name\":\"InstanceId\",\"Value\":\"${INSTANCE_ID:-unknown}\"}]}")
}

resolve_push_mode() {
  if [[ "$PUSH_METRICS" == "auto" ]]; then
    if command -v aws >/dev/null 2>&1 && [[ -n "${INSTANCE_ID:-}" ]]; then PUSH_METRICS=true; else PUSH_METRICS=false; fi
  fi
}

flush_metrics() {
  (( ${#METRICS[@]} == 0 )) && return 0
  local payload
  payload="[$(IFS=,; echo "${METRICS[*]}")]"
  if [[ "$PUSH_METRICS" != "true" ]]; then
    log DEBUG "metrics (not pushed): $payload"
    return 0
  fi
  aws cloudwatch put-metric-data --region "${AWS_REGION:-}" --namespace "$METRIC_NAMESPACE" \
      --metric-data "$payload" >/dev/null 2>>"$LOG_FILE" \
    || log WARN "failed to publish CloudWatch metrics"
}

# ---- incidents: one open incident per check key (app, latency, disk, memory)
incident_id_for() { cat "$STATE_DIR/incident.$1" 2>/dev/null || true; }

open_incident() {  # open_incident KEY SEVERITY CATEGORY TITLE DETAILS  (idempotent)
  local key=$1 id
  id=$(incident_id_for "$key")
  [[ -n "$id" ]] && return 0
  if id=$(python3 "$INCIDENT_CLI" open --severity "$2" --category "$3" --title "$4" \
            --details "$5" --source health_check 2>>"$LOG_FILE"); then
    echo "$id" > "$STATE_DIR/incident.$key"
    log WARN "opened $id: $4"
  else
    log ERROR "could not record incident for $key"
  fi
}

incident_action() {  # incident_action KEY TEXT
  local id; id=$(incident_id_for "$1")
  [[ -z "$id" ]] && return 0
  python3 "$INCIDENT_CLI" action --id "$id" --text "$2" 2>>"$LOG_FILE"
  log INFO "$id: $2"
}

escalate_incident() {  # escalate_incident KEY REASON   (once per incident)
  local id; id=$(incident_id_for "$1")
  [[ -z "$id" || -f "$STATE_DIR/escalated.$1" ]] && return 0
  python3 "$INCIDENT_CLI" escalate --id "$id" --severity critical --reason "$2" 2>>"$LOG_FILE"
  touch "$STATE_DIR/escalated.$1"
  log ERROR "$id escalated to critical: $2"
}

resolve_incident() {  # resolve_incident KEY RESOLUTION
  local id; id=$(incident_id_for "$1")
  [[ -z "$id" ]] && return 0
  python3 "$INCIDENT_CLI" resolve --id "$id" --resolution "$2" 2>>"$LOG_FILE"
  rm -f "$STATE_DIR/incident.$1" "$STATE_DIR/escalated.$1"
  log INFO "resolved $id: $2"
}

# ---- restart budget
restart_budget_ok() {
  local file="$STATE_DIR/restarts" cutoff
  cutoff=$(( $(date +%s) - RESTART_WINDOW ))
  touch "$file"
  awk -v c="$cutoff" '$1 >= c' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
  (( $(wc -l < "$file") < MAX_RESTARTS ))
}
restarts_in_window() { wc -l < "$STATE_DIR/restarts" 2>/dev/null || echo 0; }
record_restart() { date +%s >> "$STATE_DIR/restarts"; }

# ---- container control
container_running() {
  [[ -n "$RESTART_CMD" ]] && return 0  # non-Docker runtime (local testing)
  local cid
  cid=$(docker compose -f "$COMPOSE_FILE" ps -q "$APP_SERVICE" 2>/dev/null)
  [[ -n "$cid" && "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)" == "true" ]]
}

# fd 9 (the run lock) is closed for children: a long-lived process started by the
# restart would otherwise inherit it and block every later run.
restart_app() {
  if [[ -n "$RESTART_CMD" ]]; then
    bash -c "$RESTART_CMD" >>"$LOG_FILE" 2>&1 9>&-
  elif container_running; then
    docker compose -f "$COMPOSE_FILE" restart "$APP_SERVICE" >>"$LOG_FILE" 2>&1 9>&-
  else
    docker compose -f "$COMPOSE_FILE" up -d "$APP_SERVICE" >>"$LOG_FILE" 2>&1 9>&-
  fi
}

summarize_health_body() {  # "failed checks: application (simulated hang); disk (91.2%)"
  python3 - "$STATE_DIR/last_health.json" 2>/dev/null <<'PY' || head -c 200 "$STATE_DIR/last_health.json" 2>/dev/null
import json, sys
checks = json.load(open(sys.argv[1])).get("checks", {})
failed = [f"{k} ({v.get('error') or str(v.get('used_percent')) + '%'})"
          for k, v in checks.items() if v.get("status") != "ok"]
print("failed checks: " + "; ".join(failed) if failed else "unhealthy response")
PY
}

# ---- probe: sets HTTP_CODE and LATENCY_MS
probe() {
  local start end
  start=$(date +%s%3N)
  HTTP_CODE=$(curl -s -o "$STATE_DIR/last_health.json" -w '%{http_code}' \
                   --max-time "$HTTP_TIMEOUT" "$APP_URL" 2>/dev/null) || true
  [[ -z "$HTTP_CODE" ]] && HTTP_CODE="000"
  end=$(date +%s%3N)
  LATENCY_MS=$(( end - start ))
}

wait_for_recovery() {  # returns 0 once healthy, sets RECOVERED_AFTER seconds
  local waited=0
  while (( waited < RECOVERY_WAIT )); do
    sleep 3; waited=$(( waited + 3 ))
    probe
    if [[ "$HTTP_CODE" == "200" ]]; then RECOVERED_AFTER=$waited; return 0; fi
  done
  return 1
}

# ------------------------------------------------------------------------------ checks
check_app() {
  probe

  if [[ "$HTTP_CODE" == "200" ]]; then
    add_metric AppHealthy 1 Count
    add_metric ResponseTimeMs "$LATENCY_MS" Milliseconds
    set_counter app_failures 0
    rm -f "$STATE_DIR/suppressed.app"
    resolve_incident app "Health endpoint returned 200 (${LATENCY_MS}ms)"

    if (( LATENCY_MS > SLOW_RESPONSE_MS )); then
      open_incident latency medium performance \
        "Slow responses on $HOST_NAME: ${LATENCY_MS}ms (threshold ${SLOW_RESPONSE_MS}ms)" \
        "Health endpoint healthy but slow. Check CPU, load, and upstream dependencies."
    else
      resolve_incident latency "Response time back to ${LATENCY_MS}ms"
    fi
    log INFO "app healthy (${LATENCY_MS}ms)"
    return 0
  fi

  add_metric AppHealthy 0 Count
  local failures reason
  failures=$(( $(get_counter app_failures) + 1 ))
  set_counter app_failures "$failures"

  if ! container_running; then
    reason="container '$APP_SERVICE' is not running"
  elif [[ "$HTTP_CODE" == "000" ]]; then
    reason="no response within ${HTTP_TIMEOUT}s"
  else
    reason="HTTP $HTTP_CODE, $(summarize_health_body | tr -d '\n')"
  fi
  log WARN "health check failed ($failures/$FAILURE_THRESHOLD): $reason"
  (( failures < FAILURE_THRESHOLD )) && return 0

  open_incident app high app_down "Application unhealthy on $HOST_NAME" "$reason"

  if ! restart_budget_ok; then
    if [[ ! -f "$STATE_DIR/suppressed.app" ]]; then
      escalate_incident app "Restart budget exhausted ($MAX_RESTARTS restarts in ${RESTART_WINDOW}s). Auto-remediation suppressed; manual intervention required. Last error: $reason"
      touch "$STATE_DIR/suppressed.app"
    fi
    add_metric RemediationSuppressed 1 Count
    log ERROR "restart budget exhausted - not restarting"
    return 0
  fi

  log WARN "restarting '$APP_SERVICE'"
  if restart_app; then
    record_restart
    add_metric AutoRestarts 1 Count
    incident_action app "Auto-remediation: restarted '$APP_SERVICE' ($(restarts_in_window)/$MAX_RESTARTS in window). Cause: $reason"
  else
    incident_action app "Auto-remediation: restart command FAILED (see health-check log)"
    return 0
  fi

  if wait_for_recovery; then
    set_counter app_failures 0
    resolve_incident app "Recovered ${RECOVERED_AFTER}s after automatic restart"
  else
    log WARN "still unhealthy ${RECOVERY_WAIT}s after restart; will retry next run"
  fi
}

cleanup_disk() {
  # Only paths that are known to be safe to purge on this host.
  rm -rf "${CHAOS_DIR:?}"/* 2>/dev/null
  if command -v docker >/dev/null 2>&1; then
    docker image prune -f >/dev/null 2>&1
    docker builder prune -f >/dev/null 2>&1
  fi
  command -v journalctl >/dev/null 2>&1 && journalctl --vacuum-size=200M >/dev/null 2>&1
  find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' \) -mtime +7 -delete 2>/dev/null
  command -v apt-get >/dev/null 2>&1 && apt-get clean >/dev/null 2>&1
  return 0
}

disk_used() { df -P / | awk 'NR==2 { gsub("%", "", $5); print $5 }'; }

check_disk() {
  local used after
  used=$(disk_used)
  if (( used < DISK_THRESHOLD )); then
    resolve_incident disk "Disk usage back to ${used}%"
    return 0
  fi
  open_incident disk high disk_pressure "Root volume at ${used}% on $HOST_NAME (threshold ${DISK_THRESHOLD}%)" \
    "Largest dirs: $(du -xsh /var/* 2>/dev/null | sort -rh | head -3 | tr '\n' ' ')"
  cleanup_disk
  after=$(disk_used)
  incident_action disk "Auto-remediation: disk cleanup (docker prune, journal vacuum, old logs, apt cache, chaos files): ${used}% -> ${after}%"
  if (( after < DISK_THRESHOLD )); then
    resolve_incident disk "Cleanup reduced usage to ${after}%"
  else
    escalate_incident disk "Cleanup insufficient (${after}%). Expand the EBS volume or remove data manually."
  fi
}

check_memory() {
  local total avail used n
  read -r total avail < <(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {print t, a}' /proc/meminfo)
  used=$(( (total - avail) * 100 / total ))
  if (( used < MEMORY_THRESHOLD )); then
    set_counter mem_high 0
    resolve_incident memory "Memory usage back to ${used}%"
    return 0
  fi
  n=$(( $(get_counter mem_high) + 1 ))
  set_counter mem_high "$n"
  open_incident memory medium memory_pressure "Memory at ${used}% on $HOST_NAME (threshold ${MEMORY_THRESHOLD}%)" \
    "Top processes by memory: $(ps -eo comm,%mem --sort=-%mem | sed -n '2,4p' | tr -s ' ' | tr '\n' ';')"
  log WARN "memory ${used}% ($n consecutive checks)"
  if (( n == MEMORY_RESTART_AFTER )); then
    if restart_budget_ok && restart_app; then
      record_restart
      add_metric AutoRestarts 1 Count
      incident_action memory "Auto-remediation: memory above threshold for $n checks; restarted '$APP_SERVICE' to release memory"
    else
      escalate_incident memory "Sustained memory pressure and restart not possible (budget exhausted or restart failed)"
    fi
  fi
}

# ------------------------------------------------------------------------------ main
exec 9>"$STATE_DIR/health_check.lock"
if ! flock -n 9; then
  log WARN "previous health check still running; skipping"
  exit 0
fi

if [[ -z "${INSTANCE_ID:-}" ]] && command -v curl >/dev/null 2>&1; then
  TOKEN=$(curl -s -m 2 -X PUT http://169.254.169.254/latest/api/token \
            -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null) || true
  [[ -n "${TOKEN:-}" ]] && INSTANCE_ID=$(curl -s -m 2 -H "X-aws-ec2-metadata-token: $TOKEN" \
            http://169.254.169.254/latest/meta-data/instance-id 2>/dev/null) || true
fi
resolve_push_mode

check_app
[[ "$CHECK_DISK" == "true" ]] && check_disk
[[ "$CHECK_MEMORY" == "true" ]] && check_memory
flush_metrics
exit 0
