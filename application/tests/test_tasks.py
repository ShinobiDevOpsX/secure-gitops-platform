from __future__ import annotations

from fastapi.testclient import TestClient


def test_task_crud_lifecycle(client: TestClient) -> None:
    created = client.post("/api/v1/tasks", json={"title": "Rotate keys"})
    assert created.status_code == 201
    task = created.json()
    assert task["status"] == "open"

    assert client.get(f"/api/v1/tasks/{task['id']}").json()["title"] == "Rotate keys"

    updated = client.patch(f"/api/v1/tasks/{task['id']}", json={"status": "done"})
    assert updated.status_code == 200
    assert updated.json()["status"] == "done"

    assert client.delete(f"/api/v1/tasks/{task['id']}").status_code == 204
    assert client.get(f"/api/v1/tasks/{task['id']}").status_code == 404


def test_list_filters_by_status(client: TestClient) -> None:
    client.post("/api/v1/tasks", json={"title": "a"})
    client.post("/api/v1/tasks", json={"title": "b", "status": "done"})
    done = client.get("/api/v1/tasks", params={"status": "done"}).json()
    assert [t["title"] for t in done] == ["b"]


def test_validation_rejects_bad_input(client: TestClient) -> None:
    assert client.post("/api/v1/tasks", json={"title": ""}).status_code == 422
    assert client.post("/api/v1/tasks", json={"title": "x", "status": "bogus"}).status_code == 422
    assert client.get("/api/v1/tasks", params={"limit": 1000}).status_code == 422


def test_request_id_is_propagated(client: TestClient) -> None:
    r = client.get("/api/v1/tasks", headers={"x-request-id": "trace-123"})
    assert r.headers["x-request-id"] == "trace-123"
