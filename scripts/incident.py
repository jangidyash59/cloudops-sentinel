#!/usr/bin/env python3
"""CloudOps Sentinel incident manager (stdlib only, runs on the host).

Incidents are stored as an append-only JSON-lines event log. Every event is one line, which
means the CloudWatch agent can ship the file to CloudWatch Logs as-is and metric filters can
count opened/critical incidents. The current state of an incident is the fold of its events:

    opened -> action* -> escalated* -> resolved

Usage:
    incident.py open --severity high --category app_down --title "..." [--details "..."]
    incident.py action   --id INC-... --text "Restarted container"
    incident.py escalate --id INC-... --severity critical --reason "..."
    incident.py resolve  --id INC-... --resolution "Healthy after restart"
    incident.py list [--status open|resolved] [--json]
    incident.py show INC-...
    incident.py report [--days 7] [--format md|json] [--output FILE] [--upload]

Env: INCIDENT_LOG (default /var/log/cloudops-sentinel/incidents.jsonl), S3_BUCKET for --upload.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import socket
import subprocess
import sys
import tempfile
import uuid
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

SEVERITIES = ("low", "medium", "high", "critical")
CATEGORIES = (
    "app_down", "performance", "disk_pressure", "memory_pressure", "cpu_pressure",
    "backup_failure", "recovery", "infrastructure", "deployment", "other",
)


def incident_log() -> Path:
    return Path(os.environ.get("INCIDENT_LOG", "/var/log/cloudops-sentinel/incidents.jsonl"))


def now() -> datetime:
    return datetime.now(timezone.utc)


def iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def parse_ts(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def fmt_duration(seconds: float | None) -> str:
    if seconds is None:
        return "-"
    seconds = int(seconds)
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    return f"{h}h {m}m {s}s" if h else (f"{m}m {s}s" if m else f"{s}s")


# ----------------------------------------------------------------------------- storage
def append_event(event: dict[str, Any]) -> None:
    path = incident_log()
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding="utf-8") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            fh.write(json.dumps(event) + "\n")
            fh.flush()
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)


def read_events() -> list[dict[str, Any]]:
    path = incident_log()
    if not path.exists():
        return []
    events = []
    with path.open(encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                print(f"warning: skipping malformed line: {line[:80]}", file=sys.stderr)
    return events


def fold(events: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    incidents: dict[str, dict[str, Any]] = {}
    for ev in events:
        iid, kind = ev.get("incident_id"), ev.get("event")
        if not iid:
            continue
        if kind == "opened":
            incidents[iid] = {
                "incident_id": iid,
                "title": ev.get("title"),
                "severity": ev.get("severity"),
                "initial_severity": ev.get("severity"),
                "category": ev.get("category"),
                "host": ev.get("host"),
                "source": ev.get("source"),
                "details": ev.get("details"),
                "status": "open",
                "opened_at": ev.get("timestamp"),
                "resolved_at": None,
                "duration_seconds": None,
                "resolution": None,
                "timeline": [{"timestamp": ev.get("timestamp"), "event": "opened", "text": ev.get("title")}],
            }
            continue
        inc = incidents.get(iid)
        if inc is None:
            continue
        if kind == "action":
            inc["timeline"].append({"timestamp": ev.get("timestamp"), "event": "action", "text": ev.get("text")})
        elif kind == "escalated":
            inc["severity"] = ev.get("severity", inc["severity"])
            inc["timeline"].append({"timestamp": ev.get("timestamp"), "event": "escalated",
                                    "text": f"[{inc['severity']}] {ev.get('reason')}"})
        elif kind == "resolved":
            inc.update(status="resolved", resolved_at=ev.get("timestamp"),
                       duration_seconds=ev.get("duration_seconds"), resolution=ev.get("resolution"))
            inc["timeline"].append({"timestamp": ev.get("timestamp"), "event": "resolved", "text": ev.get("resolution")})
    return incidents


def get_incident(iid: str) -> dict[str, Any]:
    inc = fold(read_events()).get(iid)
    if inc is None:
        sys.exit(f"error: incident {iid} not found in {incident_log()}")
    return inc


def base_event(iid: str, kind: str) -> dict[str, Any]:
    return {"incident_id": iid, "event": kind, "timestamp": iso(now()), "host": socket.gethostname()}


# ----------------------------------------------------------------------------- commands
def cmd_open(args: argparse.Namespace) -> None:
    iid = f"INC-{now():%Y%m%d-%H%M%S}-{uuid.uuid4().hex[:4]}"
    ev = base_event(iid, "opened")
    ev.update(severity=args.severity, category=args.category, title=args.title,
              details=args.details, source=args.source)
    append_event(ev)
    print(iid)


def cmd_action(args: argparse.Namespace) -> None:
    get_incident(args.id)
    ev = base_event(args.id, "action")
    ev["text"] = args.text
    append_event(ev)


def cmd_escalate(args: argparse.Namespace) -> None:
    inc = get_incident(args.id)
    if inc["status"] != "open":
        sys.exit(f"error: {args.id} is already resolved")
    ev = base_event(args.id, "escalated")
    ev.update(severity=args.severity, previous_severity=inc["severity"], reason=args.reason)
    append_event(ev)


def cmd_resolve(args: argparse.Namespace) -> None:
    inc = get_incident(args.id)
    if inc["status"] != "open":
        print(f"{args.id} already resolved", file=sys.stderr)
        return
    resolved_at = now()
    ev = base_event(args.id, "resolved")
    ev.update(resolution=args.resolution,
              duration_seconds=round((resolved_at - parse_ts(inc["opened_at"])).total_seconds()))
    ev["severity"] = inc["severity"]
    ev["category"] = inc["category"]
    append_event(ev)


def cmd_list(args: argparse.Namespace) -> None:
    items = sorted(fold(read_events()).values(), key=lambda i: i["opened_at"], reverse=True)
    if args.status:
        items = [i for i in items if i["status"] == args.status]
    items = items[: args.limit]
    if args.json:
        print(json.dumps(items, indent=2))
        return
    if not items:
        print("No incidents.")
        return
    print(f"{'ID':<27} {'STATUS':<9} {'SEV':<9} {'CATEGORY':<16} {'OPENED':<21} {'DURATION':<10} TITLE")
    for i in items:
        print(f"{i['incident_id']:<27} {i['status']:<9} {i['severity']:<9} {i['category']:<16} "
              f"{i['opened_at']:<21} {fmt_duration(i['duration_seconds']):<10} {i['title']}")


def cmd_show(args: argparse.Namespace) -> None:
    inc = get_incident(args.id)
    print(json.dumps(inc, indent=2))


def build_report(days: int) -> dict[str, Any]:
    end = now()
    start = end - timedelta(days=days)
    items = [i for i in fold(read_events()).values()
             if parse_ts(i["opened_at"]) >= start or i["status"] == "open"]
    items.sort(key=lambda i: i["opened_at"])
    resolved = [i for i in items if i["status"] == "resolved"]
    durations = [i["duration_seconds"] for i in resolved if i["duration_seconds"] is not None]
    auto = [i for i in resolved if any(t["event"] == "action" and "Auto-remediation" in (t["text"] or "")
                                       for t in i["timeline"])]
    return {
        "generated_at": iso(end),
        "period_start": iso(start),
        "period_end": iso(end),
        "host": socket.gethostname(),
        "total": len(items),
        "open": len(items) - len(resolved),
        "resolved": len(resolved),
        "auto_remediated": len(auto),
        "mttr_seconds": round(sum(durations) / len(durations), 1) if durations else None,
        "max_resolution_seconds": max(durations) if durations else None,
        "by_category": dict(Counter(i["category"] for i in items).most_common()),
        "by_severity": {s: c for s in SEVERITIES if (c := sum(1 for i in items if i["severity"] == s))},
        "incidents": items,
    }


def render_markdown(r: dict[str, Any]) -> str:
    out = [
        "# CloudOps Sentinel - Incident Report",
        "",
        f"- **Period:** {r['period_start']} -> {r['period_end']}",
        f"- **Host:** {r['host']}",
        f"- **Generated:** {r['generated_at']}",
        "",
        "## Summary",
        "",
        "| Metric | Value |",
        "|---|---|",
        f"| Incidents | {r['total']} |",
        f"| Open | {r['open']} |",
        f"| Resolved | {r['resolved']} |",
        f"| Auto-remediated | {r['auto_remediated']} |",
        f"| Mean time to resolve (MTTR) | {fmt_duration(r['mttr_seconds'])} |",
        f"| Longest resolution | {fmt_duration(r['max_resolution_seconds'])} |",
        "",
    ]
    if r["by_category"]:
        out += ["## By category", "", "| Category | Count |", "|---|---|"]
        out += [f"| {k} | {v} |" for k, v in r["by_category"].items()]
        out.append("")
    if r["by_severity"]:
        out += ["## By severity", "", "| Severity | Count |", "|---|---|"]
        out += [f"| {k} | {v} |" for k, v in r["by_severity"].items()]
        out.append("")
    open_items = [i for i in r["incidents"] if i["status"] == "open"]
    if open_items:
        out += ["## Open incidents (action required)", ""]
        out += [f"- **{i['incident_id']}** [{i['severity']}] {i['title']} (opened {i['opened_at']})" for i in open_items]
        out.append("")
    out += ["## Incident timelines", ""]
    if not r["incidents"]:
        out.append("_No incidents in this period._")
    for i in reversed(r["incidents"]):
        out += [
            f"### {i['incident_id']} - {i['title']}",
            "",
            f"- Status: **{i['status']}** | Severity: **{i['severity']}** | Category: `{i['category']}`",
            f"- Duration: {fmt_duration(i['duration_seconds'])}",
        ]
        if i.get("details"):
            out.append(f"- Details: {i['details']}")
        out += ["", "| Time (UTC) | Event | Detail |", "|---|---|---|"]
        out += [f"| {t['timestamp']} | {t['event']} | {(t['text'] or '').replace('|', '/')} |" for t in i["timeline"]]
        out.append("")
    return "\n".join(out)


def cmd_report(args: argparse.Namespace) -> None:
    report = build_report(args.days)
    text = json.dumps(report, indent=2) if args.format == "json" else render_markdown(report)
    if args.output:
        Path(args.output).write_text(text + "\n", encoding="utf-8")
        print(f"Report written to {args.output}", file=sys.stderr)
    elif not args.upload:
        print(text)

    if args.upload:
        bucket = os.environ.get("S3_BUCKET")
        if not bucket:
            sys.exit("error: S3_BUCKET is not set")
        ts = now()
        ext = "json" if args.format == "json" else "md"
        key = f"incident-reports/{ts:%Y/%m/%d}/incident-report-{socket.gethostname()}-{ts:%H%M%S}.{ext}"
        with tempfile.NamedTemporaryFile("w", suffix=f".{ext}", delete=False) as tmp:
            tmp.write(text + "\n")
        try:
            subprocess.run(["aws", "s3", "cp", tmp.name, f"s3://{bucket}/{key}",
                            "--sse", "AES256", "--only-show-errors"], check=True)
            print(f"Uploaded s3://{bucket}/{key}", file=sys.stderr)
        finally:
            os.unlink(tmp.name)


def main(argv: list[str] | None = None) -> None:
    p = argparse.ArgumentParser(description="CloudOps Sentinel incident manager")
    sub = p.add_subparsers(dest="cmd", required=True)

    o = sub.add_parser("open", help="open a new incident (prints its id)")
    o.add_argument("--severity", choices=SEVERITIES, required=True)
    o.add_argument("--category", choices=CATEGORIES, required=True)
    o.add_argument("--title", required=True)
    o.add_argument("--details", default="")
    o.add_argument("--source", default="manual")
    o.set_defaults(func=cmd_open)

    a = sub.add_parser("action", help="record an action taken")
    a.add_argument("--id", required=True)
    a.add_argument("--text", required=True)
    a.set_defaults(func=cmd_action)

    e = sub.add_parser("escalate", help="raise severity of an open incident")
    e.add_argument("--id", required=True)
    e.add_argument("--severity", choices=SEVERITIES, default="critical")
    e.add_argument("--reason", required=True)
    e.set_defaults(func=cmd_escalate)

    r = sub.add_parser("resolve", help="resolve an open incident")
    r.add_argument("--id", required=True)
    r.add_argument("--resolution", required=True)
    r.set_defaults(func=cmd_resolve)

    ls = sub.add_parser("list", help="list incidents")
    ls.add_argument("--status", choices=("open", "resolved"))
    ls.add_argument("--limit", type=int, default=50)
    ls.add_argument("--json", action="store_true")
    ls.set_defaults(func=cmd_list)

    sh = sub.add_parser("show", help="show one incident with its timeline")
    sh.add_argument("id")
    sh.set_defaults(func=cmd_show)

    rp = sub.add_parser("report", help="generate an incident report")
    rp.add_argument("--days", type=int, default=7)
    rp.add_argument("--format", choices=("md", "json"), default="md")
    rp.add_argument("--output")
    rp.add_argument("--upload", action="store_true", help="upload to s3://$S3_BUCKET/incident-reports/")
    rp.set_defaults(func=cmd_report)

    args = p.parse_args(argv)
    args.func(args)


if __name__ == "__main__":
    main()
