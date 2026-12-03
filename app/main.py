"""CloudOps Sentinel - demo workload with deep health checks and failure injection.

The application is intentionally small: the project is about *operating* it on AWS.
It exposes:

* liveness / readiness health endpoints (used by Docker and the host health checker)
* runtime metrics as JSON for quick troubleshooting
* a tiny SQLite-backed "items" API, so there is real state to back up and restore
* read-only access to the incident log written by the host automation
* opt-in chaos endpoints to simulate CPU, memory, latency, error, crash and hang failures
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import threading
import time
from collections import Counter
from contextlib import asynccontextmanager, closing
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import psutil
from fastapi import APIRouter, Depends, FastAPI, HTTPException, Query, Request, Response
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

APP_NAME = "cloudops-sentinel"
APP_VERSION = os.getenv("APP_VERSION", "1.0.0")
DATA_DIR = Path(os.getenv("DATA_DIR", "./data"))
INCIDENT_LOG = Path(os.getenv("INCIDENT_LOG", "/var/log/cloudops-sentinel/incidents.jsonl"))
ENABLE_CHAOS = os.getenv("ENABLE_CHAOS", "false").lower() in {"1", "true", "yes"}
DISK_THRESHOLD = float(os.getenv("HEALTH_DISK_THRESHOLD", "90"))
MEMORY_THRESHOLD = float(os.getenv("HEALTH_MEMORY_THRESHOLD", "95"))
LOG_LEVEL = os.getenv("LOG_LEVEL", "INFO").upper()
HOSTNAME = socket.gethostname()


# --------------------------------------------------------------------------- logging
class JsonFormatter(logging.Formatter):
    """One JSON object per line, so CloudWatch Logs metric filters can match fields."""

    def format(self, record: logging.LogRecord) -> str:
        payload: dict[str, Any] = {
            "timestamp": datetime.fromtimestamp(record.created, tz=timezone.utc).isoformat(),
            "level": record.levelname,
            "logger": record.name,
            "message": record.getMessage(),
            "service": APP_NAME,
            "host": HOSTNAME,
        }
        payload.update(getattr(record, "extra_fields", {}) or {})
        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)
        return json.dumps(payload, default=str)


def configure_logging() -> None:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    root = logging.getLogger()
    root.handlers = [handler]
    root.setLevel(LOG_LEVEL)
    # Route uvicorn's own loggers through the JSON handler; we log requests ourselves.
    for name in ("uvicorn", "uvicorn.error"):
        logging.getLogger(name).handlers = []
        logging.getLogger(name).propagate = True
    logging.getLogger("uvicorn.access").disabled = True


configure_logging()
log = logging.getLogger(APP_NAME)


def log_event(level: int, message: str, **fields: Any) -> None:
    log.log(level, message, extra={"extra_fields": fields})


# --------------------------------------------------------------------------- state
class RuntimeState:
    def __init__(self) -> None:
        self.started_at = time.time()
        self.lock = threading.Lock()
        self.requests_total = 0
        self.errors_total = 0
        self.latency_ms_total = 0.0
        self.status_codes: Counter[int] = Counter()
        # chaos
        self.forced_unhealthy = False
        self.injected_latency_ms = 0
        self.memory_ballast: list[bytes] = []
        self.cpu_burners: list[subprocess.Popen] = []

    def uptime(self) -> float:
        return round(time.time() - self.started_at, 1)

    def reap_burners(self) -> None:
        self.cpu_burners = [p for p in self.cpu_burners if p.poll() is None]


state = RuntimeState()


# --------------------------------------------------------------------------- database
def db_connect() -> sqlite3.Connection:
    conn = sqlite3.connect(DATA_DIR / "app.db", timeout=5)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    with closing(db_connect()) as conn:
        conn.execute(
            """CREATE TABLE IF NOT EXISTS items (
                   id INTEGER PRIMARY KEY AUTOINCREMENT,
                   name TEXT NOT NULL,
                   description TEXT,
                   created_at TEXT NOT NULL
               )"""
        )
        conn.commit()


@asynccontextmanager
async def lifespan(_: FastAPI):
    init_db()
    log_event(logging.INFO, "application started", version=APP_VERSION, chaos_enabled=ENABLE_CHAOS)
    yield
    for proc in state.cpu_burners:
        proc.terminate()
    log_event(logging.INFO, "application stopping", uptime_seconds=state.uptime())


app = FastAPI(
    title="CloudOps Sentinel",
    version=APP_VERSION,
    description="Demo workload for the CloudOps Sentinel monitoring & incident platform.",
    lifespan=lifespan,
)


# --------------------------------------------------------------------------- middleware
@app.middleware("http")
async def observe_requests(request: Request, call_next):
    path = request.url.path
    start = time.perf_counter()
    if state.injected_latency_ms and path not in ("/health/live", "/chaos/reset"):
        await asyncio.sleep(state.injected_latency_ms / 1000)
    try:
        response = await call_next(request)
        status_code = response.status_code
    except Exception:  # noqa: BLE001 - we want every unhandled error logged as JSON
        status_code = 500
        log.exception("unhandled exception", extra={"extra_fields": {"path": path}})
        response = JSONResponse({"detail": "Internal Server Error"}, status_code=500)
    duration_ms = round((time.perf_counter() - start) * 1000, 2)

    with state.lock:
        state.requests_total += 1
        state.latency_ms_total += duration_ms
        state.status_codes[status_code] += 1
        if status_code >= 500:
            state.errors_total += 1

    level = logging.ERROR if status_code >= 500 else logging.INFO
    if path == "/health/live" and status_code < 500:
        level = logging.DEBUG  # Docker probes this every 15s; keep logs readable
    log_event(
        level,
        "request",
        method=request.method,
        path=path,
        status_code=status_code,
        duration_ms=duration_ms,
        client=request.client.host if request.client else None,
    )
    response.headers["X-Response-Time-Ms"] = str(duration_ms)
    return response


# --------------------------------------------------------------------------- health
def disk_used_percent() -> float:
    usage = shutil.disk_usage(DATA_DIR)
    return round(usage.used / usage.total * 100, 1)


def run_checks() -> dict[str, dict[str, Any]]:
    checks: dict[str, dict[str, Any]] = {}

    try:
        with closing(db_connect()) as conn:
            conn.execute("SELECT 1").fetchone()
        checks["database"] = {"status": "ok"}
    except Exception as exc:  # noqa: BLE001
        checks["database"] = {"status": "fail", "error": str(exc)}

    disk = disk_used_percent()
    checks["disk"] = {
        "status": "ok" if disk < DISK_THRESHOLD else "fail",
        "used_percent": disk,
        "threshold": DISK_THRESHOLD,
    }

    mem = psutil.virtual_memory().percent
    checks["memory"] = {
        "status": "ok" if mem < MEMORY_THRESHOLD else "fail",
        "used_percent": mem,
        "threshold": MEMORY_THRESHOLD,
    }

    checks["application"] = (
        {"status": "fail", "error": "application marked unhealthy (simulated hang)"}
        if state.forced_unhealthy
        else {"status": "ok"}
    )
    return checks


@app.get("/", tags=["info"])
def index() -> dict[str, Any]:
    return {
        "service": APP_NAME,
        "version": APP_VERSION,
        "host": HOSTNAME,
        "uptime_seconds": state.uptime(),
        "chaos_enabled": ENABLE_CHAOS,
        "endpoints": ["/health", "/health/live", "/metrics", "/api/items", "/api/incidents", "/docs"],
    }


@app.get("/health/live", tags=["health"])
def liveness() -> dict[str, str]:
    """Process is up and serving requests. Used by the Docker HEALTHCHECK."""
    return {"status": "alive"}


@app.get("/health", tags=["health"])
def readiness() -> JSONResponse:
    """Deep check of dependencies and resources. Used by the host health checker."""
    checks = run_checks()
    healthy = all(c["status"] == "ok" for c in checks.values())
    body = {
        "status": "healthy" if healthy else "unhealthy",
        "service": APP_NAME,
        "version": APP_VERSION,
        "host": HOSTNAME,
        "uptime_seconds": state.uptime(),
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "checks": checks,
    }
    if not healthy:
        failed = [name for name, c in checks.items() if c["status"] != "ok"]
        log_event(logging.WARNING, "readiness check failed", failed_checks=failed)
    return JSONResponse(body, status_code=200 if healthy else 503)


@app.get("/metrics", tags=["health"])
def metrics() -> dict[str, Any]:
    proc = psutil.Process()
    with state.lock:
        requests_total = state.requests_total
        errors_total = state.errors_total
        avg_latency = state.latency_ms_total / requests_total if requests_total else 0.0
        status_codes = {str(k): v for k, v in sorted(state.status_codes.items())}
    state.reap_burners()
    return {
        "uptime_seconds": state.uptime(),
        "requests_total": requests_total,
        "errors_total": errors_total,
        "avg_latency_ms": round(avg_latency, 2),
        "status_codes": status_codes,
        "process": {
            "rss_mb": round(proc.memory_info().rss / 1024 / 1024, 1),
            "threads": proc.num_threads(),
        },
        "system": {
            "cpu_percent": psutil.cpu_percent(interval=None),
            "memory_percent": psutil.virtual_memory().percent,
            "disk_used_percent": disk_used_percent(),
            "load_avg": os.getloadavg(),
        },
        "chaos": {
            "forced_unhealthy": state.forced_unhealthy,
            "injected_latency_ms": state.injected_latency_ms,
            "memory_ballast_mb": sum(len(b) for b in state.memory_ballast) // (1024 * 1024),
            "cpu_burners": len(state.cpu_burners),
        },
    }


# --------------------------------------------------------------------------- items API
class ItemIn(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    description: str | None = Field(default=None, max_length=500)


def row_to_dict(row: sqlite3.Row) -> dict[str, Any]:
    return dict(row)


@app.get("/api/items", tags=["items"])
def list_items() -> list[dict[str, Any]]:
    with closing(db_connect()) as conn:
        return [row_to_dict(r) for r in conn.execute("SELECT * FROM items ORDER BY id")]


@app.post("/api/items", status_code=201, tags=["items"])
def create_item(item: ItemIn) -> dict[str, Any]:
    created_at = datetime.now(timezone.utc).isoformat()
    with closing(db_connect()) as conn:
        cur = conn.execute(
            "INSERT INTO items (name, description, created_at) VALUES (?, ?, ?)",
            (item.name, item.description, created_at),
        )
        conn.commit()
        row = conn.execute("SELECT * FROM items WHERE id = ?", (cur.lastrowid,)).fetchone()
    return row_to_dict(row)


@app.get("/api/items/{item_id}", tags=["items"])
def get_item(item_id: int) -> dict[str, Any]:
    with closing(db_connect()) as conn:
        row = conn.execute("SELECT * FROM items WHERE id = ?", (item_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="Item not found")
    return row_to_dict(row)


@app.delete("/api/items/{item_id}", status_code=204, tags=["items"])
def delete_item(item_id: int) -> Response:
    with closing(db_connect()) as conn:
        cur = conn.execute("DELETE FROM items WHERE id = ?", (item_id,))
        conn.commit()
    if cur.rowcount == 0:
        raise HTTPException(status_code=404, detail="Item not found")
    return Response(status_code=204)


# --------------------------------------------------------------------------- incidents (read-only)
def load_incidents() -> list[dict[str, Any]]:
    """Fold the append-only incident event log (written by scripts/incident.py)."""
    incidents: dict[str, dict[str, Any]] = {}
    if not INCIDENT_LOG.exists():
        return []
    with INCIDENT_LOG.open(encoding="utf-8") as fh:
        for line in fh:
            try:
                ev = json.loads(line)
            except json.JSONDecodeError:
                continue
            iid = ev.get("incident_id")
            if not iid:
                continue
            kind = ev.get("event")
            if kind == "opened":
                incidents[iid] = {
                    "incident_id": iid,
                    "title": ev.get("title"),
                    "severity": ev.get("severity"),
                    "category": ev.get("category"),
                    "host": ev.get("host"),
                    "status": "open",
                    "opened_at": ev.get("timestamp"),
                    "resolved_at": None,
                    "duration_seconds": None,
                    "details": ev.get("details"),
                    "actions": [],
                }
            elif iid in incidents:
                inc = incidents[iid]
                if kind == "action":
                    inc["actions"].append({"timestamp": ev.get("timestamp"), "text": ev.get("text")})
                elif kind == "escalated":
                    inc["severity"] = ev.get("severity", inc["severity"])
                    inc["actions"].append({"timestamp": ev.get("timestamp"), "text": f"ESCALATED: {ev.get('reason')}"})
                elif kind == "resolved":
                    inc.update(
                        status="resolved",
                        resolved_at=ev.get("timestamp"),
                        duration_seconds=ev.get("duration_seconds"),
                        resolution=ev.get("resolution"),
                    )
    return sorted(incidents.values(), key=lambda i: i["opened_at"] or "", reverse=True)


@app.get("/api/incidents", tags=["incidents"])
def list_incidents(
    status: str | None = Query(None, pattern="^(open|resolved)$"),
    limit: int = Query(50, ge=1, le=500),
) -> list[dict[str, Any]]:
    items = load_incidents()
    if status:
        items = [i for i in items if i["status"] == status]
    return items[:limit]


@app.get("/api/incidents/summary", tags=["incidents"])
def incidents_summary() -> dict[str, Any]:
    items = load_incidents()
    durations = [i["duration_seconds"] for i in items if i["duration_seconds"] is not None]
    return {
        "total": len(items),
        "open": sum(1 for i in items if i["status"] == "open"),
        "resolved": sum(1 for i in items if i["status"] == "resolved"),
        "by_category": dict(Counter(i["category"] for i in items)),
        "by_severity": dict(Counter(i["severity"] for i in items)),
        "mttr_seconds": round(sum(durations) / len(durations), 1) if durations else None,
    }


# --------------------------------------------------------------------------- chaos (opt-in)
def require_chaos() -> None:
    if not ENABLE_CHAOS:
        raise HTTPException(status_code=404, detail="Chaos endpoints are disabled (set ENABLE_CHAOS=true)")


chaos = APIRouter(prefix="/chaos", tags=["chaos"], dependencies=[Depends(require_chaos)])

_BURN_SNIPPET = "import time,sys\nd=time.time()+float(sys.argv[1])\nwhile time.time()<d: pass\n"


@chaos.post("/cpu")
def chaos_cpu(seconds: int = Query(120, ge=1, le=900), workers: int | None = Query(None, ge=1, le=16)):
    """Pin every vCPU at 100% for `seconds` (separate processes, so the GIL is not a limit)."""
    count = workers or os.cpu_count() or 1
    state.reap_burners()
    for _ in range(count):
        state.cpu_burners.append(subprocess.Popen([sys.executable, "-c", _BURN_SNIPPET, str(seconds)]))
    log_event(logging.WARNING, "chaos: cpu burn started", workers=count, seconds=seconds)
    return {"status": "burning", "workers": count, "seconds": seconds}


@chaos.post("/memory")
def chaos_memory(mb: int = Query(256, ge=1, le=4096)):
    """Allocate and hold `mb` of touched memory (simulated leak)."""
    state.memory_ballast.append(b"\x01" * (mb * 1024 * 1024))
    held = sum(len(b) for b in state.memory_ballast) // (1024 * 1024)
    log_event(logging.WARNING, "chaos: memory allocated", added_mb=mb, held_mb=held)
    return {"status": "allocated", "added_mb": mb, "held_mb": held}


@chaos.post("/latency")
def chaos_latency(ms: int = Query(3000, ge=0, le=30000)):
    state.injected_latency_ms = ms
    log_event(logging.WARNING, "chaos: latency injected", latency_ms=ms)
    return {"status": "latency set", "latency_ms": ms}


@chaos.post("/unhealthy")
def chaos_unhealthy():
    """Readiness fails while liveness passes - a 'hung' app that only a restart fixes."""
    state.forced_unhealthy = True
    log_event(logging.WARNING, "chaos: application marked unhealthy")
    return {"status": "unhealthy"}


@chaos.post("/error")
def chaos_error():
    raise RuntimeError("Injected failure from /chaos/error")


@chaos.post("/crash", status_code=202)
def chaos_crash():
    """Hard-exit the process shortly after responding (Docker restart policy should recover it)."""
    log_event(logging.CRITICAL, "chaos: process crash requested")
    threading.Timer(0.5, lambda: os._exit(1)).start()
    return {"status": "crashing in 0.5s"}


@chaos.post("/reset")
def chaos_reset():
    for proc in state.cpu_burners:
        proc.terminate()
    state.cpu_burners.clear()
    state.memory_ballast.clear()
    state.injected_latency_ms = 0
    state.forced_unhealthy = False
    log_event(logging.INFO, "chaos: all failure injections reset")
    return {"status": "reset"}


app.include_router(chaos)
