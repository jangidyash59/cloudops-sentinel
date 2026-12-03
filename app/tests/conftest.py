import os
import sys
import tempfile
from pathlib import Path

import pytest

_TMP = Path(tempfile.mkdtemp(prefix="sentinel-test-"))
os.environ.setdefault("DATA_DIR", str(_TMP / "data"))
os.environ.setdefault("INCIDENT_LOG", str(_TMP / "incidents.jsonl"))
os.environ.setdefault("ENABLE_CHAOS", "true")
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import main  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402


@pytest.fixture()
def client():
    with TestClient(main.app) as c:
        yield c
        c.post("/chaos/reset")
