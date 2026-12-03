#!/usr/bin/env bash
#
# Local end-to-end demo of detection -> auto-remediation -> incident lifecycle.
# Runs the real health_check.sh and incident.py against a local uvicorn process; no Docker or AWS.
# "Restart" is emulated by killing and relaunching uvicorn (RESTART_CMD override).
# Exits non-zero if the expected incident outcomes are not observed (used in CI).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="${PYTHON:-$ROOT/.venv/bin/python}"
[[ -x "$PY" ]] || PY=python3
PORT="${PORT:-8765}"
WORK="$(mktemp -d)"

export SENTINEL_HOME="$ROOT"
export STATE_DIR="$WORK/state" LOG_DIR="$WORK/logs" INCIDENT_LOG="$WORK/logs/incidents.jsonl"
export APP_URL="http://127.0.0.1:$PORT/health" PUSH_METRICS=false INSTANCE_ID=local-demo
export CHECK_DISK=false CHECK_MEMORY=false RECOVERY_WAIT=15 VERBOSE=true
mkdir -p "$LOG_DIR" "$WORK/data"

cat > "$WORK/start_app.sh" <<SH
#!/usr/bin/env bash
cd "$ROOT/app"
DATA_DIR="$WORK/data" INCIDENT_LOG="$INCIDENT_LOG" ENABLE_CHAOS=true \
  nohup "$PY" -m uvicorn main:app --host 127.0.0.1 --port $PORT --no-access-log >> "$WORK/app.log" 2>&1 &
echo \$! > "$WORK/app.pid"
SH
cat > "$WORK/restart_app.sh" <<SH
#!/usr/bin/env bash
kill "\$(cat "$WORK/app.pid")" 2>/dev/null || true
sleep 1
bash "$WORK/start_app.sh"
SH
export RESTART_CMD="bash $WORK/restart_app.sh"

cleanup() { kill "$(cat "$WORK/app.pid" 2>/dev/null)" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
wait_healthy() { for _ in $(seq 1 30); do curl -fs -m 1 "$APP_URL" >/dev/null && return 0; sleep 0.5; done; echo "app did not start"; cat "$WORK/app.log"; exit 1; }
hc() { "$ROOT/scripts/health_check.sh"; }
incidents() { python3 "$ROOT/scripts/incident.py" "$@"; }

step "Starting app on :$PORT"
bash "$WORK/start_app.sh"; wait_healthy
hc

step "Scenario 1: app hangs (readiness 503, liveness OK)"
curl -fsS -X POST "http://127.0.0.1:$PORT/chaos/unhealthy" >/dev/null
hc   # failure 1/2 -> no action yet (avoid flapping)
hc   # failure 2/2 -> incident, restart, verify, resolve
incidents list

step "Scenario 2: restart loop -> restart budget exhausted -> escalation"
export MAX_RESTARTS=1   # the restart above already used the budget
curl -fsS -X POST "http://127.0.0.1:$PORT/chaos/unhealthy" >/dev/null
hc; hc
incidents list --status open

step "Operator fixes the root cause; checker resolves the incident"
curl -fsS -X POST "http://127.0.0.1:$PORT/chaos/reset" >/dev/null
hc
incidents list

step "Incident report"
incidents report --days 1

step "App API view of incidents"
curl -fsS "http://127.0.0.1:$PORT/api/incidents/summary"; echo

step "Verifying outcomes"
python3 - "$INCIDENT_LOG" <<'PY'
import json, sys
events = [json.loads(l) for l in open(sys.argv[1])]
opened = [e for e in events if e["event"] == "opened"]
resolved = [e for e in events if e["event"] == "resolved"]
escalated = [e for e in events if e["event"] == "escalated"]
actions = [e for e in events if e["event"] == "action" and "restarted" in e["text"]]
checks = {
    "2 incidents opened": len(opened) == 2,
    "2 incidents resolved": len(resolved) == 2,
    "1 automatic restart": len(actions) == 1,
    "1 escalation to critical": len(escalated) == 1 and escalated[0]["severity"] == "critical",
}
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
sys.exit(0 if all(checks.values()) else 1)
PY
