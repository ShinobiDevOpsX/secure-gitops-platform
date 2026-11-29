"""HTTP routes: health probes, version info and the Tasks API."""

from __future__ import annotations

import logging
from collections.abc import Iterator
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response, status
from sqlalchemy import select
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session

from app.config import Settings
from app.db import Database, Task
from app.metrics import DB_UP, TASKS_CREATED
from app.schemas import HealthStatus, TaskCreate, TaskRead, TaskUpdate, VersionInfo

logger = logging.getLogger("app.routes")

health_router = APIRouter(tags=["health"])
api_router = APIRouter(prefix="/api/v1", tags=["tasks"])


def get_settings_dep(request: Request) -> Settings:
    settings: Settings = request.app.state.settings
    return settings


def get_db(request: Request) -> Database:
    db: Database = request.app.state.db
    return db


def get_session(db: Annotated[Database, Depends(get_db)]) -> Iterator[Session]:
    yield from db.session()


SessionDep = Annotated[Session, Depends(get_session)]


# --------------------------------------------------------------------------- #
# Health
#
# Liveness answers "is the process able to serve at all?" and deliberately does
# NOT touch the database: a DB outage must not make Kubernetes restart every
# healthy pod (that turns a dependency failure into a self-inflicted outage).
# Readiness answers "should this pod receive traffic?" and does check the DB.
# --------------------------------------------------------------------------- #


@health_router.get("/health/live", response_model=HealthStatus, summary="Liveness probe")
def liveness() -> HealthStatus:
    return HealthStatus(status="ok", checks={"process": "ok"})


@health_router.get(
    "/health/ready",
    response_model=HealthStatus,
    summary="Readiness probe",
    responses={503: {"model": HealthStatus}},
)
def readiness(
    response: Response,
    db: Annotated[Database, Depends(get_db)],
    settings: Annotated[Settings, Depends(get_settings_dep)],
) -> HealthStatus:
    if settings.fault_injection == "readiness":
        response.status_code = status.HTTP_503_SERVICE_UNAVAILABLE
        return HealthStatus(status="unavailable", checks={"fault_injection": "readiness"})
    try:
        db.ping()
        db.ensure_schema()
    except SQLAlchemyError as exc:
        DB_UP.set(0)
        logger.warning("readiness check failed", extra={"error": type(exc).__name__})
        response.status_code = status.HTTP_503_SERVICE_UNAVAILABLE
        return HealthStatus(status="unavailable", checks={"database": "unreachable"})
    DB_UP.set(1)
    return HealthStatus(status="ok", checks={"database": "ok"})


@health_router.get("/health", response_model=HealthStatus, summary="Aggregated health")
def health(db: Annotated[Database, Depends(get_db)]) -> HealthStatus:
    try:
        db.ping()
        return HealthStatus(status="ok", checks={"process": "ok", "database": "ok"})
    except SQLAlchemyError:
        return HealthStatus(status="degraded", checks={"process": "ok", "database": "unreachable"})


@health_router.get("/version", response_model=VersionInfo, summary="Build information")
def version(settings: Annotated[Settings, Depends(get_settings_dep)]) -> VersionInfo:
    return VersionInfo(
        name=settings.name,
        version=settings.version,
        git_sha=settings.git_sha,
        environment=settings.environment,
    )


# --------------------------------------------------------------------------- #
# Tasks API
# --------------------------------------------------------------------------- #


def _get_task_or_404(session: Session, task_id: int) -> Task:
    task = session.get(Task, task_id)
    if task is None:
        raise HTTPException(status_code=404, detail=f"task {task_id} not found")
    return task


@api_router.get("/tasks", response_model=list[TaskRead], summary="List tasks")
def list_tasks(
    session: SessionDep,
    status_filter: Annotated[str | None, Query(alias="status")] = None,
    limit: Annotated[int, Query(ge=1, le=100)] = 50,
    offset: Annotated[int, Query(ge=0)] = 0,
) -> list[Task]:
    stmt = select(Task).order_by(Task.id).limit(limit).offset(offset)
    if status_filter:
        stmt = stmt.where(Task.status == status_filter)
    return list(session.scalars(stmt))


@api_router.post(
    "/tasks", response_model=TaskRead, status_code=status.HTTP_201_CREATED, summary="Create task"
)
def create_task(payload: TaskCreate, session: SessionDep) -> Task:
    task = Task(**payload.model_dump())
    session.add(task)
    session.commit()
    TASKS_CREATED.inc()
    logger.info("task created", extra={"task_id": task.id})
    return task


@api_router.get("/tasks/{task_id}", response_model=TaskRead, summary="Get task")
def get_task(task_id: int, session: SessionDep) -> Task:
    return _get_task_or_404(session, task_id)


@api_router.patch("/tasks/{task_id}", response_model=TaskRead, summary="Update task")
def update_task(task_id: int, payload: TaskUpdate, session: SessionDep) -> Task:
    task = _get_task_or_404(session, task_id)
    for field, value in payload.model_dump(exclude_unset=True).items():
        setattr(task, field, value)
    session.commit()
    return task


@api_router.delete(
    "/tasks/{task_id}", status_code=status.HTTP_204_NO_CONTENT, summary="Delete task"
)
def delete_task(task_id: int, session: SessionDep) -> Response:
    task = _get_task_or_404(session, task_id)
    session.delete(task)
    session.commit()
    return Response(status_code=status.HTTP_204_NO_CONTENT)
