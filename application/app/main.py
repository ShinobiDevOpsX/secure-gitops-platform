"""FastAPI application factory."""

from __future__ import annotations

import logging
import time
import uuid
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager

from fastapi import FastAPI, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest
from sqlalchemy.exc import SQLAlchemyError

from app.config import Settings, get_settings
from app.db import Database
from app.logging_config import configure_logging, request_id_ctx
from app.metrics import BUILD_INFO, HTTP_IN_FLIGHT, HTTP_LATENCY, HTTP_REQUESTS
from app.routes import api_router, health_router

logger = logging.getLogger("app")

# Probe and scrape endpoints are excluded from request logs to keep Loki
# focused on real traffic (they are still counted in metrics).
_QUIET_PATHS = {"/health/live", "/health/ready", "/metrics"}


def create_app(settings: Settings | None = None) -> FastAPI:
    settings = settings or get_settings()
    configure_logging(settings.log_level, settings.name, settings.environment)

    @asynccontextmanager
    async def lifespan(app: FastAPI) -> AsyncIterator[None]:
        if settings.fault_injection == "startup":
            # Uvicorn treats a failed lifespan startup as fatal and exits
            # non-zero, which Kubernetes surfaces as CrashLoopBackOff.
            logger.critical("fault injection: failing startup on purpose")
            raise RuntimeError("fault injection: startup")
        db = Database(settings)
        try:
            db.ensure_schema()
        except SQLAlchemyError as exc:
            # Start anyway: the readiness probe retries schema creation and
            # stays false until it succeeds, so Kubernetes withholds traffic
            # instead of crash-looping.
            logger.error("schema initialisation failed", extra={"error": type(exc).__name__})
        app.state.db = db
        app.state.settings = settings
        BUILD_INFO.info(
            {"version": settings.version, "git_sha": settings.git_sha, "env": settings.environment}
        )
        logger.info("application started", extra={"version": settings.version})
        yield
        db.dispose()
        logger.info("application stopped")

    app = FastAPI(
        title="SecureGitOps API",
        description="Reference workload for the SecureGitOps Platform.",
        version=settings.version,
        lifespan=lifespan,
        docs_url="/docs",
        redoc_url="/redoc",
    )

    @app.middleware("http")
    async def observe(
        request: Request, call_next: Callable[[Request], Awaitable[Response]]
    ) -> Response:
        rid = request.headers.get("x-request-id") or uuid.uuid4().hex
        token = request_id_ctx.set(rid)
        HTTP_IN_FLIGHT.inc()
        start = time.perf_counter()
        status_code = 500
        try:
            response = await call_next(request)
            status_code = response.status_code
            response.headers["x-request-id"] = rid
            return response
        finally:
            elapsed = time.perf_counter() - start
            # Use the route template (/tasks/{task_id}) not the raw path to
            # keep metric label cardinality bounded.
            route = getattr(request.scope.get("route"), "path", "unmatched")
            HTTP_REQUESTS.labels(request.method, route, str(status_code)).inc()
            HTTP_LATENCY.labels(request.method, route).observe(elapsed)
            HTTP_IN_FLIGHT.dec()
            if request.url.path not in _QUIET_PATHS:
                logger.info(
                    "request completed",
                    extra={
                        "method": request.method,
                        "path": request.url.path,
                        "status": status_code,
                        "duration_ms": round(elapsed * 1000, 2),
                    },
                )
            request_id_ctx.reset(token)

    @app.exception_handler(SQLAlchemyError)
    async def db_error_handler(request: Request, exc: SQLAlchemyError) -> JSONResponse:
        logger.error("database error", extra={"error": type(exc).__name__})
        return JSONResponse(status_code=503, content={"detail": "database unavailable"})

    @app.get("/metrics", include_in_schema=False)
    def metrics() -> Response:
        return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)

    app.include_router(health_router)
    app.include_router(api_router)
    return app
