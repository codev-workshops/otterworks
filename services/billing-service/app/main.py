from __future__ import annotations

import asyncio
import logging
import sys
from contextlib import asynccontextmanager
from datetime import date
from typing import Annotated, Literal
from uuid import UUID

import psycopg
import structlog
from fastapi import FastAPI, HTTPException, Path, Query, Response
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel

from app.config import settings
from app.db import connect, migrate, refresh_active_counts, reset
from app.domain import catalog, change_plan, entitlement
from app.repository import PostgresPlansRepository
from app.telemetry import (
    ENTITLEMENT_LOOKUP_DURATION,
    ENTITLEMENT_LOOKUPS,
    HEALTH_CHECKS,
    INTERNAL_RESETS,
    MIGRATION_DURATION,
    MIGRATION_FAILURES,
    PLAN_CHANGE_DURATION,
    PLAN_CHANGES,
    setup_metrics,
    setup_tracing,
)

logger = structlog.get_logger(service=settings.app_name)


def configure_logging() -> None:
    structlog.configure(
        processors=[
            structlog.contextvars.merge_contextvars,
            structlog.stdlib.filter_by_level,
            structlog.stdlib.add_log_level,
            structlog.processors.TimeStamper(fmt="iso", utc=True),
            structlog.processors.JSONRenderer(),
        ],
        wrapper_class=structlog.stdlib.BoundLogger,
        logger_factory=structlog.stdlib.LoggerFactory(),
        cache_logger_on_first_use=True,
    )
    logging.basicConfig(format="%(message)s", stream=sys.stdout, level=logging.INFO)


async def refresh_active_counts_periodically() -> None:
    while True:
        await asyncio.to_thread(refresh_active_counts)
        await asyncio.sleep(30)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    configure_logging()
    try:
        with MIGRATION_DURATION.time():
            migrate()
    except Exception:
        MIGRATION_FAILURES.inc()
        raise
    async with asyncio.TaskGroup() as tasks:
        refresh = tasks.create_task(refresh_active_counts_periodically())
        try:
            yield
        finally:
            refresh.cancel()


app = FastAPI(title=settings.app_name, lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=settings.cors_origins,
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)
setup_metrics(app)
setup_tracing(app)


class PlanChange(BaseModel):
    plan_id: UUID
    effective_on: date


@app.get("/health")
def health() -> dict[str, str]:
    try:
        with connect() as connection:
            connection.execute("SELECT 1")
    except psycopg.Error as error:
        HEALTH_CHECKS.labels("db_unavailable").inc()
        raise HTTPException(status_code=503, detail="database unavailable") from error
    HEALTH_CHECKS.labels("ok").inc()
    return {"status": "healthy", "service": settings.app_name}


@app.post("/internal/reset", status_code=204)
def internal_reset() -> Response:
    if not settings.allow_internal_reset:
        raise HTTPException(status_code=404, detail="internal reset is disabled")
    INTERNAL_RESETS.inc()
    reset()
    return Response(status_code=204)


@app.get("/api/plans")
def list_plans() -> list[dict]:
    with connect() as connection:
        plans = catalog(PostgresPlansRepository(connection).list_plans())
    return [
        {
            "plan_id": str(plan.plan_id),
            "code": plan.code,
            "tier": plan.tier,
            "monthly_fee": f"{plan.monthly_fee:.2f}",
            "included_units": plan.included_units,
            "overage_rate": f"{plan.overage_rate:.6f}",
        }
        for plan in plans
    ]


@app.get("/api/tenants/{tenant_id}/entitlement")
def get_entitlement(
    tenant_id: Annotated[UUID, Path()],
    on: Annotated[date, Query()],
) -> dict:
    try:
        with (
            ENTITLEMENT_LOOKUP_DURATION.time(),
            structlog.contextvars.bound_contextvars(tenant_id=str(tenant_id)),
            connect() as connection,
        ):
            row = entitlement(
                PostgresPlansRepository(connection).find_entitlements(tenant_id),
                tenant_id,
                on,
            )
    except Exception:
        ENTITLEMENT_LOOKUPS.labels("error", "none").inc()
        raise
    if row is None:
        ENTITLEMENT_LOOKUPS.labels("not_found", "none").inc()
        raise HTTPException(status_code=404, detail="entitlement not found")
    ENTITLEMENT_LOOKUPS.labels("found", row.subscription_status).inc()
    return {
        "tenant_id": str(row.tenant_id),
        "plan_code": row.plan_code,
        "tier": row.tier,
        "monthly_fee": f"{row.monthly_fee:.2f}",
        "included_units": row.included_units,
        "subscription_status": row.subscription_status,
        "effective_on": max(row.starts_on, on).isoformat(),
    }


def plan_change_direction(
    repository: PostgresPlansRepository, tenant_id: UUID, request: PlanChange
) -> Literal["upgrade", "downgrade", "lateral"]:
    current = entitlement(
        repository.find_entitlements(tenant_id), tenant_id, request.effective_on
    )
    if current is not None:
        target = next(
            (plan for plan in repository.list_plans() if plan.plan_id == request.plan_id),
            None,
        )
        if target is not None:
            if target.monthly_fee > current.monthly_fee:
                return "upgrade"
            if target.monthly_fee < current.monthly_fee:
                return "downgrade"
    return "lateral"


@app.post("/api/tenants/{tenant_id}/plan-change")
def change_tenant_plan(tenant_id: Annotated[UUID, Path()], request: PlanChange) -> dict:
    direction = "lateral"
    result = "error"
    try:
        with (
            structlog.contextvars.bound_contextvars(
                tenant_id=str(tenant_id), plan_id=str(request.plan_id)
            ),
            connect() as connection,
        ):
            repository = PostgresPlansRepository(connection)
            direction = plan_change_direction(repository, tenant_id, request)
            with PLAN_CHANGE_DURATION.time():
                subscriptions, created = change_plan(
                    repository, tenant_id, request.plan_id, request.effective_on
                )
        result = "success"
    except psycopg.errors.ForeignKeyViolation as error:
        result = "invalid_plan"
        raise HTTPException(status_code=400, detail="invalid plan change") from error
    except psycopg.errors.UniqueViolation as error:
        result = "duplicate"
        raise HTTPException(
            status_code=409,
            detail="this plan change has already been requested",
        ) from error
    finally:
        PLAN_CHANGES.labels(result, direction).inc()
        logger.info(
            "plan_change",
            tenant_id=str(tenant_id),
            plan_id=str(request.plan_id),
            result=result,
            direction=direction,
        )
    return {
        "latest_plan": str(created.plan_id),
        "latest_start": created.starts_on.isoformat(),
        "subscriptions": [
            {
                "plan_id": str(item.plan_id),
                "starts_on": item.starts_on.isoformat(),
                "ends_on": item.ends_on.isoformat() if item.ends_on else None,
                "status": item.status,
            }
            for item in subscriptions
        ],
    }
