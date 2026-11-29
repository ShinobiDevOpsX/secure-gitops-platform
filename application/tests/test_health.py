from __future__ import annotations

import pytest
from fastapi.testclient import TestClient
from pydantic import SecretStr

from app.main import create_app
from tests.conftest import make_settings


def test_liveness(client: TestClient) -> None:
    r = client.get("/health/live")
    assert r.status_code == 200
    assert r.json()["status"] == "ok"


def test_readiness_ok_with_database(client: TestClient) -> None:
    r = client.get("/health/ready")
    assert r.status_code == 200
    assert r.json()["checks"]["database"] == "ok"


def test_readiness_fails_when_database_unreachable() -> None:
    # Port 1 on localhost is never a PostgreSQL server: connect is refused.
    settings = make_settings(
        database_url=SecretStr("postgresql+psycopg://u:p@127.0.0.1:1/db"),
        db_connect_timeout_seconds=1,
    )
    with TestClient(create_app(settings)) as c:
        ready = c.get("/health/ready")
        assert ready.status_code == 503
        assert ready.json()["checks"]["database"] == "unreachable"
        # Liveness must stay green: a DB outage must not trigger pod restarts.
        assert c.get("/health/live").status_code == 200
        assert c.get("/health").json()["status"] == "degraded"
        # API calls degrade to a clean 503 instead of a stack trace.
        assert c.get("/api/v1/tasks").status_code == 503


def test_readiness_fault_injection() -> None:
    with TestClient(create_app(make_settings(fault_injection="readiness"))) as c:
        r = c.get("/health/ready")
        assert r.status_code == 503
        assert r.json()["checks"]["fault_injection"] == "readiness"
        assert c.get("/health/live").status_code == 200


def test_startup_fault_injection_exits() -> None:
    app = create_app(make_settings(fault_injection="startup"))
    with pytest.raises(RuntimeError, match="fault injection"), TestClient(app):
        pass


def test_version(client: TestClient) -> None:
    assert client.get("/version").json() == {
        "name": "securegitops-api",
        "version": "1.2.3",
        "git_sha": "abc1234",
        "environment": "test",
    }


def test_metrics_exposed(client: TestClient) -> None:
    client.get("/api/v1/tasks")
    body = client.get("/metrics").text
    assert "http_requests_total" in body
    assert 'route="/api/v1/tasks"' in body
    assert "app_build_info" in body


def test_openapi_docs_available(client: TestClient) -> None:
    spec = client.get("/openapi.json").json()
    assert "/api/v1/tasks" in spec["paths"]
    assert client.get("/docs").status_code == 200


def test_readiness_retries_schema_creation_after_late_database(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Regression: DB not ready at startup must not leave a Ready pod without tables."""
    from sqlalchemy.exc import OperationalError

    from app.db import Base

    real_create_all = Base.metadata.create_all
    calls = {"n": 0}

    def flaky_create_all(*args: object, **kwargs: object) -> None:
        calls["n"] += 1
        if calls["n"] == 1:  # first attempt (startup): database still booting
            raise OperationalError("create_all", {}, Exception("connection refused"))
        real_create_all(*args, **kwargs)  # type: ignore[arg-type]

    monkeypatch.setattr(Base.metadata, "create_all", flaky_create_all)
    with TestClient(create_app(make_settings())) as c:
        assert c.app.state.db.schema_ready is False  # type: ignore[attr-defined]
        assert c.get("/health/ready").status_code == 200  # retried and succeeded
        assert c.post("/api/v1/tasks", json={"title": "works"}).status_code == 201
