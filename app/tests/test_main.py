import json

import main


def test_index(client):
    body = client.get("/").json()
    assert body["service"] == "cloudops-sentinel"
    assert "/health" in body["endpoints"]


def test_liveness(client):
    assert client.get("/health/live").json() == {"status": "alive"}


def test_readiness_healthy(client, monkeypatch):
    monkeypatch.setattr(main, "DISK_THRESHOLD", 101.0)
    monkeypatch.setattr(main, "MEMORY_THRESHOLD", 101.0)
    resp = client.get("/health")
    assert resp.status_code == 200
    body = resp.json()
    assert body["status"] == "healthy"
    assert set(body["checks"]) == {"database", "disk", "memory", "application"}


def test_readiness_fails_on_disk_threshold(client, monkeypatch):
    monkeypatch.setattr(main, "DISK_THRESHOLD", 0.0)
    resp = client.get("/health")
    assert resp.status_code == 503
    assert resp.json()["checks"]["disk"]["status"] == "fail"


def test_simulated_hang_and_reset(client, monkeypatch):
    monkeypatch.setattr(main, "DISK_THRESHOLD", 101.0)
    monkeypatch.setattr(main, "MEMORY_THRESHOLD", 101.0)
    client.post("/chaos/unhealthy")
    assert client.get("/health").status_code == 503
    assert client.get("/health/live").status_code == 200  # liveness unaffected
    client.post("/chaos/reset")
    assert client.get("/health").status_code == 200


def test_items_crud(client):
    created = client.post("/api/items", json={"name": "router", "description": "edge"})
    assert created.status_code == 201
    item = created.json()
    assert client.get(f"/api/items/{item['id']}").json()["name"] == "router"
    assert any(i["id"] == item["id"] for i in client.get("/api/items").json())
    assert client.delete(f"/api/items/{item['id']}").status_code == 204
    assert client.get(f"/api/items/{item['id']}").status_code == 404


def test_item_validation(client):
    assert client.post("/api/items", json={"name": ""}).status_code == 422


def test_error_injection_is_counted(client):
    before = client.get("/metrics").json()["errors_total"]
    assert client.post("/chaos/error").status_code == 500
    assert client.get("/metrics").json()["errors_total"] == before + 1


def test_latency_injection(client):
    client.post("/chaos/latency", params={"ms": 50})
    resp = client.get("/")
    assert float(resp.headers["X-Response-Time-Ms"]) >= 50


def test_memory_injection(client):
    client.post("/chaos/memory", params={"mb": 2})
    assert client.get("/metrics").json()["chaos"]["memory_ballast_mb"] == 2


def test_chaos_disabled(client, monkeypatch):
    monkeypatch.setattr(main, "ENABLE_CHAOS", False)
    assert client.post("/chaos/unhealthy").status_code == 404


def test_incident_log_folding(client, monkeypatch, tmp_path):
    log = tmp_path / "incidents.jsonl"
    events = [
        {"incident_id": "INC-1", "event": "opened", "timestamp": "2026-12-01T10:00:00Z",
         "severity": "high", "category": "app_down", "title": "App down", "host": "h"},
        {"incident_id": "INC-1", "event": "action", "timestamp": "2026-12-01T10:01:00Z", "text": "restarted"},
        {"incident_id": "INC-1", "event": "resolved", "timestamp": "2026-12-01T10:02:00Z",
         "duration_seconds": 120, "resolution": "healthy"},
        {"incident_id": "INC-2", "event": "opened", "timestamp": "2026-12-01T11:00:00Z",
         "severity": "medium", "category": "disk_pressure", "title": "Disk", "host": "h"},
        {"incident_id": "INC-2", "event": "escalated", "timestamp": "2026-12-01T11:05:00Z",
         "severity": "critical", "reason": "cleanup insufficient"},
    ]
    log.write_text("\n".join(json.dumps(e) for e in events) + "\nnot-json\n")
    monkeypatch.setattr(main, "INCIDENT_LOG", log)

    items = client.get("/api/incidents").json()
    assert [i["incident_id"] for i in items] == ["INC-2", "INC-1"]
    assert items[0]["severity"] == "critical" and items[0]["status"] == "open"
    assert items[1]["status"] == "resolved" and len(items[1]["actions"]) == 1

    summary = client.get("/api/incidents/summary").json()
    assert summary == {
        "total": 2, "open": 1, "resolved": 1,
        "by_category": {"disk_pressure": 1, "app_down": 1},
        "by_severity": {"critical": 1, "high": 1},
        "mttr_seconds": 120.0,
    }
    assert len(client.get("/api/incidents", params={"status": "open"}).json()) == 1
