"""Database engine, session handling and ORM models."""

from __future__ import annotations

from collections.abc import Iterator
from datetime import UTC, datetime

from sqlalchemy import DateTime, Engine, String, Text, create_engine, text
from sqlalchemy.orm import DeclarativeBase, Mapped, Session, mapped_column, sessionmaker
from sqlalchemy.pool import StaticPool

from app.config import Settings


class Base(DeclarativeBase):
    pass


class Task(Base):
    __tablename__ = "tasks"

    id: Mapped[int] = mapped_column(primary_key=True)
    title: Mapped[str] = mapped_column(String(200))
    description: Mapped[str | None] = mapped_column(Text, default=None)
    status: Mapped[str] = mapped_column(String(20), default="open", index=True)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=lambda: datetime.now(UTC)
    )


class Database:
    """Owns the engine and session factory for the lifetime of the app."""

    def __init__(self, settings: Settings) -> None:
        url = settings.resolved_database_url()
        if url.startswith("sqlite"):
            # In-memory SQLite (tests / zero-dependency local runs) needs a
            # single shared connection across threads.
            self.engine: Engine = create_engine(
                url, connect_args={"check_same_thread": False}, poolclass=StaticPool
            )
        else:
            self.engine = create_engine(
                url,
                pool_size=settings.db_pool_size,
                pool_pre_ping=True,
                pool_recycle=1800,
                connect_args={"connect_timeout": settings.db_connect_timeout_seconds},
            )
        self.session_factory = sessionmaker(bind=self.engine, expire_on_commit=False)
        self._schema_ready = False

    @property
    def schema_ready(self) -> bool:
        return self._schema_ready

    def ensure_schema(self) -> None:
        """Create tables if needed. Idempotent; raises while the DB is unreachable.

        Called at startup and again by the readiness probe, so a pod that
        started before PostgreSQL was up becomes Ready only once its schema
        exists (instead of passing readiness and failing every request).
        Schema is small and additive; Alembic migrations are a listed future
        improvement (docs/architecture.md).
        """
        if not self._schema_ready:
            Base.metadata.create_all(self.engine)
            self._schema_ready = True

    def ping(self) -> None:
        """Raises if the database is unreachable."""
        with self.engine.connect() as conn:
            conn.execute(text("SELECT 1"))

    def session(self) -> Iterator[Session]:
        with self.session_factory() as session:
            yield session

    def dispose(self) -> None:
        self.engine.dispose()
