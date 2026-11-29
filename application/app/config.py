"""Environment-based configuration.

All settings are read from environment variables prefixed with ``APP_`` (for
example ``APP_DATABASE_URL``). Nothing secret has a default: the database URL
must be injected at runtime from a Kubernetes Secret or a local ``.env`` file
that is never committed.
"""

from __future__ import annotations

from functools import lru_cache
from typing import Literal

from pydantic import Field, SecretStr
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="APP_", env_file=".env", extra="ignore")

    name: str = "securegitops-api"
    environment: Literal["local", "dev", "production", "test"] = "local"
    version: str = Field(default="0.0.0-dev", description="Injected by CI at build time.")
    git_sha: str = "unknown"

    log_level: Literal["DEBUG", "INFO", "WARNING", "ERROR"] = "INFO"

    # SecretStr keeps the DSN (which carries the password) out of repr/logs.
    database_url: SecretStr = Field(
        default=SecretStr("sqlite+pysqlite:///:memory:"),
        description="SQLAlchemy URL, e.g. postgresql+psycopg://user:pass@host:5432/db",
    )
    # Path to a file holding the database password (a mounted Kubernetes
    # Secret). Preferred over putting the password in an environment variable,
    # which leaks through /proc/<pid>/environ, crash dumps and child processes.
    database_password_file: str | None = None
    db_pool_size: int = Field(default=5, ge=1, le=50)
    db_connect_timeout_seconds: int = Field(default=3, ge=1, le=30)

    # Fault injection exists only to exercise the platform's failure detection
    # and rollback runbook (docs/rollback.md). It is off unless set explicitly.
    #   readiness -> /health/ready always returns 503 (pods never become Ready)
    #   startup   -> the process exits during startup (CrashLoopBackOff)
    fault_injection: Literal["none", "readiness", "startup"] = "none"

    def resolved_database_url(self) -> str:
        """Database URL with the password from database_password_file applied."""
        url = self.database_url.get_secret_value()
        if self.database_password_file is None:
            return url
        from pathlib import Path

        from sqlalchemy.engine import make_url

        password = Path(self.database_password_file).read_text(encoding="utf-8").strip()
        if not password:
            raise ValueError(f"database password file {self.database_password_file} is empty")
        return make_url(url).set(password=password).render_as_string(hide_password=False)


@lru_cache
def get_settings() -> Settings:
    return Settings()
