from datetime import date
from decimal import Decimal
from uuid import UUID

import psycopg
import pytest
from fastapi.testclient import TestClient
from prometheus_client.parser import text_string_to_metric_families

import app.main as main
from app.domain import EntitlementRow, PlanRow, SubscriptionRow

TENANT = UUID(int=1)
PLAN = UUID(int=2)
EFFECTIVE_ON = date(2026, 3, 1)


class FakeConnection:
    def __enter__(self):
        return self

    def __exit__(self, *_args):
        return None


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(main, "migrate", lambda: None)
    monkeypatch.setattr(main, "refresh_active_counts", lambda: None)
    monkeypatch.setattr(main, "connect", FakeConnection)
    with TestClient(main.app) as client:
        yield client


def metric(client, name, **labels):
    response = client.get("/metrics")
    return next(
        sample.value
        for family in text_string_to_metric_families(response.text)
        for sample in family.samples
        if sample.name == name and sample.labels == labels
    )


def test_metrics_format_and_http_exclusions(client, monkeypatch):
    monkeypatch.setattr(main.settings, "allow_internal_reset", True)
    monkeypatch.setattr(main, "reset", lambda: None)
    monkeypatch.setattr(FakeConnection, "execute", lambda *_args: None, raising=False)
    monkeypatch.setattr(main.PostgresPlansRepository, "list_plans", lambda *_args: [])
    assert client.get("/health").status_code == 200
    assert client.post("/internal/reset").status_code == 204
    assert client.get("/api/plans").status_code == 200
    response = client.get("/metrics")
    assert response.status_code == 200
    assert response.headers["content-type"].startswith("text/plain; version=")
    assert "# TYPE billing_plan_changes_total counter" in response.text
    assert "# TYPE billing_db_query_duration_seconds histogram" in response.text
    assert "# TYPE http_requests_inprogress gauge" in response.text
    assert 'http_requests_total{handler="/api/plans"' in response.text
    for excluded in ("/health", "/metrics", "/internal/reset"):
        assert f'handler="{excluded}"' not in response.text


@pytest.mark.parametrize(
    ("failure", "status", "result", "direction", "target_fee"),
    [
        (None, 200, "success", "upgrade", Decimal("149")),
        (None, 200, "success", "downgrade", Decimal("29")),
        (psycopg.errors.ForeignKeyViolation, 400, "invalid_plan", "lateral", None),
        (psycopg.errors.UniqueViolation, 409, "duplicate", "lateral", Decimal("49")),
    ],
)
def test_plan_change_counter(client, monkeypatch, failure, status, result, direction, target_fee):
    def change_plan(*_args):
        if failure:
            raise failure()
        created = SubscriptionRow(UUID(int=3), TENANT, PLAN, EFFECTIVE_ON, None, "active", None)
        return [created], created

    current = EntitlementRow(
        TENANT, "STARTER", "starter", Decimal("49"), 100, "active", None, date(2026, 1, 1)
    )
    plans = (
        []
        if target_fee is None
        else [PlanRow(PLAN, "TARGET", "growth", target_fee, 100, Decimal("0"), True)]
    )
    monkeypatch.setattr(main.PostgresPlansRepository, "find_entitlements", lambda *_: [current])
    monkeypatch.setattr(main.PostgresPlansRepository, "list_plans", lambda *_: plans)
    monkeypatch.setattr(main, "change_plan", change_plan)
    labels = {"result": result, "direction": direction}
    before = metric(client, "billing_plan_changes_total", **labels)
    response = client.post(
        f"/api/tenants/{TENANT}/plan-change",
        json={"plan_id": str(PLAN), "effective_on": EFFECTIVE_ON.isoformat()},
    )
    assert response.status_code == status
    assert metric(client, "billing_plan_changes_total", **labels) == before + 1


def test_entitlement_not_found_counter(client, monkeypatch):
    monkeypatch.setattr(main.PostgresPlansRepository, "find_entitlements", lambda *_args: [])
    labels = {"result": "not_found", "subscription_status": "none"}
    before = metric(client, "billing_entitlement_lookups_total", **labels)
    assert client.get(f"/api/tenants/{TENANT}/entitlement?on={EFFECTIVE_ON}").status_code == 404
    assert metric(client, "billing_entitlement_lookups_total", **labels) == before + 1


def test_unavailable_health_counter(client, monkeypatch):
    def fail_connect():
        raise psycopg.Error("database unavailable")

    monkeypatch.setattr(main, "connect", fail_connect)
    before = metric(client, "billing_health_check_total", result="db_unavailable")
    assert client.get("/health").status_code == 503
    assert metric(client, "billing_health_check_total", result="db_unavailable") == before + 1
