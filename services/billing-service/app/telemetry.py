from __future__ import annotations

import os

from fastapi import FastAPI
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.instrumentation.psycopg import PsycopgInstrumentor
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from prometheus_client import Counter, Gauge, Histogram
from prometheus_fastapi_instrumentator import Instrumentator

from app.config import settings

PLAN_CHANGES = Counter(
    "billing_plan_changes_total", "Plan change attempts", ("result", "direction")
)
PLAN_CHANGE_DURATION = Histogram(
    "billing_plan_change_duration_seconds", "Plan change domain call duration"
)
ENTITLEMENT_LOOKUPS = Counter(
    "billing_entitlement_lookups_total",
    "Entitlement lookups",
    ("result", "subscription_status"),
)
ENTITLEMENT_LOOKUP_DURATION = Histogram(
    "billing_entitlement_lookup_duration_seconds", "Entitlement lookup duration"
)
DB_CONNECTIONS_OPENED = Counter(
    "billing_db_connections_opened_total", "Database connections opened"
)
DB_CONNECTION_ERRORS = Counter(
    "billing_db_connection_errors_total", "Failed database connection attempts"
)
DB_CONNECTION_ACQUIRE_DURATION = Histogram(
    "billing_db_connection_acquire_duration_seconds", "Time to open a database connection"
)
DB_QUERY_DURATION = Histogram(
    "billing_db_query_duration_seconds", "Database repository operation duration", ("query",)
)
HEALTH_CHECKS = Counter("billing_health_check_total", "Health check results", ("result",))
INTERNAL_RESETS = Counter("billing_internal_reset_total", "Enabled internal reset attempts")
MIGRATION_DURATION = Histogram("billing_migration_duration_seconds", "Startup migration duration")
MIGRATION_FAILURES = Counter("billing_migration_failures_total", "Failed startup migrations")
ACTIVE_SUBSCRIPTIONS = Gauge(
    "billing_active_subscriptions", "Active subscriptions effective on the current date"
)
ACTIVE_PLANS = Gauge("billing_active_plans", "Active plans")

for result in ("success", "invalid_plan", "duplicate", "error"):
    for direction in ("upgrade", "downgrade", "lateral"):
        PLAN_CHANGES.labels(result, direction)
for status in ("active", "suspended", "cancelled"):
    ENTITLEMENT_LOOKUPS.labels("found", status)
for result in ("not_found", "error"):
    ENTITLEMENT_LOOKUPS.labels(result, "none")
for result in ("ok", "db_unavailable"):
    HEALTH_CHECKS.labels(result)


def setup_metrics(app: FastAPI) -> None:
    Instrumentator(
        excluded_handlers=["^/health$", "^/metrics$", "^/internal/reset$"],
        should_ignore_untemplated=True,
        should_instrument_requests_inprogress=True,
    ).instrument(app).expose(app, include_in_schema=False)


def setup_tracing(app: FastAPI) -> None:
    if not settings.otel_enabled:
        return
    endpoint = os.environ.get(
        "OTEL_EXPORTER_OTLP_ENDPOINT", settings.otel_exporter_otlp_endpoint
    ).rstrip("/")
    if not endpoint.endswith("/v1/traces"):
        endpoint = f"{endpoint}/v1/traces"
    provider = TracerProvider(
        resource=Resource.create(
            {"service.name": os.environ.get("OTEL_SERVICE_NAME", settings.app_name)}
        )
    )
    provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(endpoint=endpoint)))
    FastAPIInstrumentor.instrument_app(
        app, excluded_urls="/health$,/metrics$", tracer_provider=provider
    )
    PsycopgInstrumentor().instrument(tracer_provider=provider)
