#!/usr/bin/env bash
#
# Docker end-to-end demo: failure injection -> detection -> auto-remediation -> incident log -> MTTR report.
#
# Runs the real app image under Docker Compose and the real scripts/health_check.sh in its
# production mode (it restarts the container with `docker compose restart` / `up -d`, exactly as
# on EC2). Only AWS is left out: metrics are logged instead of pushed (PUSH_METRICS=false).
#
#   1. crash         process exits             -> Docker restart policy brings it back
#   2. hang          /health 503, liveness OK  -> health_check: 2 failures, incident, restart, resolve
#   3. stop          container stopped         -> health_check: "not running", docker compose up -d
#   4. latency       slow but healthy          -> latency incident opened, resolved after reset
#   5. restart-loop  hang again after restart  -> restart budget (3 / 30 min) exhausted,
#                                                 incident escalated to critical, no more restarts
#   6. operator fix  chaos reset               -> incident resolved, MTTR report
#
# Exits non-zero if any expected outcome is missing (used in CI).
# Usage: scripts/demo_docker.sh [--keep]     (--keep leaves the container running afterwards)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEEP=false; [[ "${1:-}" == "--keep" ]] && KEEP=true
PORT="${PORT:-8766}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/sentinel-docker-demo.XXXXXX")"

export SENTINEL_HOME="$ROOT"
export COMPOSE_FILE="$ROOT/docker-compose.local.yml"
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-sentinel-demo}"
export LOCAL_PORT="$PORT" LOCAL_DATA_DIR="$WORK/data" LOCAL_LOG_DIR="$WORK/logs"
LOCAL_UID="$(id -u)"; LOCAL_GID="$(id -g)"
export LOCAL_UID LOCAL_GID APP_VERSION="docker-demo"
# health_check.sh settings: same logic as production, faster recovery wait, no AWS.
export STATE_DIR="$WORK/state" LOG_DIR="$WORK/logs" INCIDENT_LOG="$WORK/logs/incidents.jsonl"
export APP_URL="http://127.0.0.1:$PORT/health" PUSH_METRICS=false INSTANCE_ID=docker-demo
export CHECK_DISK=false CHECK_MEMORY=false RECOVERY_WAIT=30 VERBOSE=true
export MAX_RESTARTS=3 RESTART_WINDOW=1800 SLOW_RESPONSE_MS=2000
mkdir -p "$WORK/data" "$WORK/logs" "$WORK/state"

BASE="http://127.0.0.1:$PORT"
dc() { docker compose -f "$COMPOSE_FILE" "$@"; }

cleanup() {
  if [[ "$KEEP" == "true" ]]; then
    printf '\nContainer left running on %s (stop with: COMPOSE_PROJECT_NAME=%s docker compose -f %s down)\nDemo files: %s\n' \
      "$BASE" "$COMPOSE_PROJECT_NAME" "$COMPOSE_FILE" "$WORK"
    return
  fi
  dc down --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
note() { printf '\033[2m    %s\033[0m\n' "$*"; }
hc() { "$ROOT/scripts/health_check.sh"; }
incidents() { python3 "$ROOT/scripts/incident.py" "$@"; }
cid() { dc ps -q app; }
restart_count() { docker inspect -f '{{.RestartCount}}' "$(cid)"; }
started_at() { docker inspect -f '{{.State.StartedAt}}' "$(cid)"; }
wait_healthy() {
  for _ in $(seq 1 60); do curl -fs -m 2 "$BASE/health" >/dev/null && return 0; sleep 1; done
  echo "app did not become healthy"; dc logs --tail 50 app; exit 1
}
chaos() { curl -fsS -m 5 -X POST "$BASE/chaos/$1"; echo; }

step "Building the image and starting the app container on :$PORT"
dc up -d --build app
wait_healthy
dc ps
hc

# ---------------------------------------------------------------- 1. crash
step "Scenario 1 - crash: the process exits (os._exit)"
before=$(restart_count)
chaos crash
sleep 2
wait_healthy
after=$(restart_count)
note "Docker RestartCount $before -> $after (restart: unless-stopped). No health-check action needed."
hc
CRASH_RECOVERED=$(( after > before ? 1 : 0 ))

# ---------------------------------------------------------------- 2. hang
step "Scenario 2 - hang: readiness returns 503 while the process stays up"
chaos unhealthy
note "Docker sees a live process and does nothing - only the deep /health check catches this."
hc   # failure 1/2 - no action yet (avoids flapping on a single blip)
hc   # failure 2/2 - open incident, docker compose restart app, wait, resolve
incidents list

# ---------------------------------------------------------------- 3. stop
step "Scenario 3 - stop: container stopped (restart policy does not apply)"
dc stop app
hc; hc   # "container 'app' is not running" -> docker compose up -d app
dc ps
incidents list

# ---------------------------------------------------------------- 4. latency
step "Scenario 4 - latency: healthy but slow (2.5 s > ${SLOW_RESPONSE_MS} ms threshold)"
chaos "latency?ms=2500"
hc
incidents list --status open
chaos reset
hc

# ---------------------------------------------------------------- 5. restart loop
step "Scenario 5 - restart loop: the app breaks again after every restart"
note "Budget: $MAX_RESTARTS restarts per ${RESTART_WINDOW}s. Scenarios 2 and 3 used 2 of them."
chaos unhealthy
hc; hc   # restart 3/3 -> recovers
chaos unhealthy
hc; hc   # budget exhausted -> escalate to critical, do NOT restart
SUPPRESSED_AT=$(started_at)
hc       # still failing: no further restart, no second escalation
NOT_RESTARTED=$([[ "$(started_at)" == "$SUPPRESSED_AT" ]] && echo 1 || echo 0)
note "Container StartedAt unchanged after escalation: $([[ $NOT_RESTARTED == 1 ]] && echo yes || echo NO)"
incidents list --status open

# ---------------------------------------------------------------- 6. operator fix + report
step "On-call engineer fixes the root cause; the checker resolves the incident"
chaos reset
hc
incidents list

step "Incident report (MTTR)"
incidents report --days 1

step "App API view of incidents"
curl -fsS "$BASE/api/incidents/summary"; echo

step "Health-check log (last 15 lines)"
tail -15 "$LOG_DIR/health-check.log"

step "Verifying outcomes"
python3 - "$INCIDENT_LOG" "$CRASH_RECOVERED" "$NOT_RESTARTED" <<'PY'
import json, sys
events = [json.loads(l) for l in open(sys.argv[1])]
by = lambda kind: [e for e in events if e["event"] == kind]
opened, resolved, escalated = by("opened"), by("resolved"), by("escalated")
restarts = [e for e in by("action") if "restarted" in e["text"]]
cat = lambda c: [e for e in opened if e.get("category") == c]
checks = {
    "crash recovered by Docker restart policy": sys.argv[2] == "1",
    "hang + stop + 2 loop rounds -> 4 app_down incidents": len(cat("app_down")) == 4,
    "1 latency incident opened and resolved": len(cat("performance")) == 1,
    "3 automatic restarts (the full budget)": len(restarts) == 3,
    "1 escalation to critical": len(escalated) == 1 and escalated[0]["severity"] == "critical",
    "no restart after the budget ran out": sys.argv[3] == "1",
    "every incident resolved (MTTR recorded)": len(resolved) == len(opened),
}
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
sys.exit(0 if all(checks.values()) else 1)
PY
