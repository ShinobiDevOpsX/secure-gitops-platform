"""Prometheus metrics (RED method: Rate, Errors, Duration)."""

from __future__ import annotations

from prometheus_client import Counter, Gauge, Histogram, Info

HTTP_REQUESTS = Counter(
    "http_requests_total",
    "HTTP requests processed",
    ["method", "route", "status"],
)
HTTP_LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency",
    ["method", "route"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0),
)
HTTP_IN_FLIGHT = Gauge("http_requests_in_flight", "HTTP requests currently being served")
DB_UP = Gauge("app_database_up", "1 if the last database check succeeded, else 0")
TASKS_CREATED = Counter("app_tasks_created_total", "Tasks created through the API")
BUILD_INFO = Info("app_build", "Build and runtime metadata")
