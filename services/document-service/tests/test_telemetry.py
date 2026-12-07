"""The service reports how much database work each request cost."""

import uuid

import pytest
from httpx import AsyncClient


@pytest.mark.asyncio
async def test_list_reports_query_count(client: AsyncClient, owner_id: uuid.UUID):
    for i in range(3):
        await client.post(
            "/api/v1/documents/",
            json={"title": f"Doc {i}", "content": "", "owner_id": str(owner_id)},
        )
    resp = await client.get("/api/v1/documents/", params={"owner_id": str(owner_id)})
    assert resp.status_code == 200
    assert int(resp.headers["X-DB-Queries"]) >= 2


@pytest.mark.asyncio
async def test_metrics_expose_query_fanout(client: AsyncClient, owner_id: uuid.UUID):
    await client.get("/api/v1/documents/", params={"owner_id": str(owner_id)})
    resp = await client.get("/metrics")
    assert resp.status_code == 200
    assert "otterworks_db_queries_per_request_bucket" in resp.text
    assert 'handler="/api/v1/documents/"' in resp.text
    assert "http_request_duration_seconds_bucket" in resp.text


def test_sentry_stays_off_without_dsn(monkeypatch: pytest.MonkeyPatch):
    from app import telemetry

    monkeypatch.setattr(telemetry.settings, "sentry_dsn", "")
    assert telemetry.setup_sentry() is False


def test_sentry_initialises_with_dsn(monkeypatch: pytest.MonkeyPatch):
    import sentry_sdk

    from app import telemetry

    monkeypatch.setattr(telemetry.settings, "sentry_dsn", "https://public@example.invalid/1")
    monkeypatch.setattr(telemetry.settings, "sentry_environment", "test")
    try:
        assert telemetry.setup_sentry() is True
        assert sentry_sdk.get_client().options["environment"] == "test"
    finally:
        sentry_sdk.init(dsn="")


@pytest.mark.asyncio
async def test_failed_request_is_logged(
    client: AsyncClient,
    owner_id: uuid.UUID,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
):
    from app.middleware import request_log

    def _full(record: dict) -> None:
        raise OSError(28, "No space left on device")

    monkeypatch.setattr(request_log, "flag_active", lambda key: True)
    monkeypatch.setattr(request_log.request_log, "append", _full)
    with pytest.raises(OSError):
        await client.get("/api/v1/documents/", params={"owner_id": str(owner_id)})
    out = capsys.readouterr().out
    assert '"event": "request_failed"' in out
    assert "No space left on device" in out
