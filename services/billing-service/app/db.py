from __future__ import annotations

from pathlib import Path

import psycopg
import structlog
from psycopg.rows import dict_row

from app.config import settings
from app.telemetry import (
    ACTIVE_PLANS,
    ACTIVE_SUBSCRIPTIONS,
    DB_CONNECTION_ACQUIRE_DURATION,
    DB_CONNECTION_ERRORS,
    DB_CONNECTIONS_OPENED,
)

logger = structlog.get_logger(service=settings.app_name)
ROOT = Path(__file__).resolve().parents[1]
MIGRATION = ROOT / "db" / "migrations" / "001_initial.sql"
SEED = ROOT / "db" / "seed.sql"


def connect() -> psycopg.Connection:
    try:
        with DB_CONNECTION_ACQUIRE_DURATION.time():
            connection = psycopg.connect(settings.database_url, row_factory=dict_row)
    except psycopg.Error as error:
        DB_CONNECTION_ERRORS.inc()
        logger.error("database_connection_failed", error_type=type(error).__name__)
        raise
    DB_CONNECTIONS_OPENED.inc()
    return connection


def refresh_active_counts() -> None:
    try:
        with connect() as connection:
            counts = connection.execute(
                """
                SELECT (SELECT count(*) FROM billing_svc.plans WHERE active) AS plans,
                       (SELECT count(*) FROM billing_svc.subscriptions
                        WHERE status = 'active' AND starts_on <= CURRENT_DATE
                          AND (ends_on IS NULL OR ends_on >= CURRENT_DATE)) AS subscriptions
                """
            ).fetchone()
    except psycopg.Error:
        return
    ACTIVE_PLANS.set(counts["plans"])
    ACTIVE_SUBSCRIPTIONS.set(counts["subscriptions"])


def migrate() -> None:
    with connect() as connection:
        connection.execute(MIGRATION.read_text())


def reset() -> None:
    with connect() as connection:
        connection.execute(MIGRATION.read_text())
        connection.execute(
            """
            TRUNCATE TABLE billing_svc.subscriptions,
                           billing_svc.plans,
                           billing_svc.tenants
            """
        )
        connection.execute(SEED.read_text())
