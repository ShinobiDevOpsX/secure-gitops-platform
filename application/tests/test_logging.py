from __future__ import annotations

import json
import logging

from app.logging_config import JsonFormatter, request_id_ctx


def test_json_formatter_emits_structured_fields() -> None:
    fmt = JsonFormatter(service="svc", environment="test")
    record = logging.makeLogRecord(
        {"msg": "hello %s", "args": ("world",), "levelname": "INFO", "name": "t", "task_id": 7}
    )
    token = request_id_ctx.set("rid-1")
    try:
        out = json.loads(fmt.format(record))
    finally:
        request_id_ctx.reset(token)
    assert out["message"] == "hello world"
    assert out["service"] == "svc"
    assert out["request_id"] == "rid-1"
    assert out["task_id"] == 7


def test_settings_do_not_leak_database_password() -> None:
    from pydantic import SecretStr

    from app.config import Settings

    s = Settings(database_url=SecretStr("postgresql+psycopg://u:hunter2@db/x"))
    assert "hunter2" not in repr(s)
    assert "hunter2" not in str(s.model_dump())


def test_password_file_is_injected_into_url(tmp_path: object) -> None:
    from pathlib import Path

    from pydantic import SecretStr

    from app.config import Settings

    secret = Path(str(tmp_path)) / "password"
    secret.write_text("s3cr3t/with@chars\n", encoding="utf-8")
    s = Settings(
        database_url=SecretStr("postgresql+psycopg://app@db:5432/x"),
        database_password_file=str(secret),
    )
    url = s.resolved_database_url()
    # Special characters are URL-encoded, never break the DSN.
    assert url == "postgresql+psycopg://app:s3cr3t%2Fwith%40chars@db:5432/x"
    assert "s3cr3t" not in repr(s)


def test_empty_password_file_is_rejected(tmp_path: object) -> None:
    from pathlib import Path

    import pytest
    from pydantic import SecretStr

    from app.config import Settings

    secret = Path(str(tmp_path)) / "password"
    secret.write_text("", encoding="utf-8")
    s = Settings(
        database_url=SecretStr("postgresql+psycopg://app@db/x"),
        database_password_file=str(secret),
    )
    with pytest.raises(ValueError, match="empty"):
        s.resolved_database_url()
