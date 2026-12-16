"""Tests for the document list endpoint's metadata filters."""

import uuid

import pytest
from httpx import AsyncClient


async def _create(client: AsyncClient, owner_id: uuid.UUID, title: str, **kwargs):
    payload = {"title": title, "content": "body", "owner_id": str(owner_id)}
    payload.update(kwargs)
    resp = await client.post("/api/v1/documents/", json=payload)
    assert resp.status_code == 201
    return resp.json()


@pytest.mark.asyncio
async def test_filter_by_title_fragment(client: AsyncClient, owner_id: uuid.UUID):
    await _create(client, owner_id, "Quarterly Report")
    await _create(client, owner_id, "Meeting Notes")

    resp = await client.get("/api/v1/documents/", params={"title": "report"})

    assert resp.status_code == 200
    body = resp.json()
    assert body["total"] == 1
    assert [item["title"] for item in body["items"]] == ["Quarterly Report"]


@pytest.mark.asyncio
async def test_filter_by_content_type(client: AsyncClient, owner_id: uuid.UUID):
    await _create(client, owner_id, "Plan", content_type="text/markdown")
    await _create(client, owner_id, "Page", content_type="text/html")

    resp = await client.get("/api/v1/documents/", params={"content_type": "text/html"})

    assert resp.status_code == 200
    assert [item["title"] for item in resp.json()["items"]] == ["Page"]


@pytest.mark.asyncio
async def test_filter_orders_by_title_ascending(client: AsyncClient, owner_id: uuid.UUID):
    await _create(client, owner_id, "Beta plan")
    await _create(client, owner_id, "Alpha plan")

    resp = await client.get(
        "/api/v1/documents/",
        params={"title": "plan", "sort": "title", "direction": "asc"},
    )

    assert resp.status_code == 200
    assert [item["title"] for item in resp.json()["items"]] == ["Alpha plan", "Beta plan"]


@pytest.mark.asyncio
async def test_filter_paginates(client: AsyncClient, owner_id: uuid.UUID):
    for index in range(3):
        await _create(client, owner_id, f"Plan {index}")

    resp = await client.get(
        "/api/v1/documents/", params={"title": "plan", "size": 2, "page": 2}
    )

    assert resp.status_code == 200
    body = resp.json()
    assert body["total"] == 3
    assert body["pages"] == 2
    assert len(body["items"]) == 1


@pytest.mark.asyncio
async def test_filter_no_match_returns_empty(client: AsyncClient, owner_id: uuid.UUID):
    await _create(client, owner_id, "Quarterly Report")

    resp = await client.get("/api/v1/documents/", params={"title": "nothing"})

    assert resp.status_code == 200
    assert resp.json() == {"items": [], "total": 0, "page": 1, "size": 20, "pages": 1}


@pytest.mark.asyncio
async def test_unfiltered_list_is_unchanged(client: AsyncClient, owner_id: uuid.UUID):
    await _create(client, owner_id, "Quarterly Report")

    resp = await client.get("/api/v1/documents/", params={"owner_id": str(owner_id)})

    assert resp.status_code == 200
    assert resp.json()["total"] == 1


@pytest.mark.asyncio
async def test_title_sql_injection_is_treated_as_a_literal(
    client: AsyncClient, owner_id: uuid.UUID
):
    other_owner = uuid.uuid4()
    await _create(client, owner_id, "Quarterly Report")
    other_document = await _create(client, other_owner, "Private Notes")

    resp = await client.get(
        "/api/v1/documents/",
        params={"title": "x' OR '1'='1"},
    )

    assert resp.status_code == 200
    assert resp.json()["items"] == []
    assert all(item["owner_id"] != other_document["owner_id"] for item in resp.json()["items"])


@pytest.mark.asyncio
async def test_content_type_sql_injection_stays_owner_scoped(
    client: AsyncClient, owner_id: uuid.UUID
):
    other_owner = uuid.uuid4()
    await _create(client, owner_id, "Owned document", content_type="text/markdown")
    await _create(client, other_owner, "Other document", content_type="text/markdown")

    resp = await client.get(
        "/api/v1/documents/",
        params={
            "owner_id": str(owner_id),
            "content_type": "text/markdown' OR '1'='1",
        },
    )

    assert resp.status_code == 200
    assert all(item["owner_id"] == str(owner_id) for item in resp.json()["items"])


@pytest.mark.asyncio
async def test_filter_rejects_unsupported_sort_column(client: AsyncClient):
    resp = await client.get("/api/v1/documents/", params={"sort": "(select 1)"})

    assert resp.status_code == 400


@pytest.mark.asyncio
async def test_filter_rejects_unsupported_direction(client: AsyncClient):
    resp = await client.get("/api/v1/documents/", params={"direction": "sideways"})

    assert resp.status_code == 400


@pytest.mark.asyncio
async def test_filter_accepts_uppercase_sort_direction(
    client: AsyncClient, owner_id: uuid.UUID
):
    await _create(client, owner_id, "Beta plan")
    await _create(client, owner_id, "Alpha plan")

    resp = await client.get(
        "/api/v1/documents/",
        params={"sort": "title", "direction": "ASC"},
    )

    assert resp.status_code == 200
    assert [item["title"] for item in resp.json()["items"]] == ["Alpha plan", "Beta plan"]


@pytest.mark.asyncio
async def test_title_filter_escapes_like_wildcards(
    client: AsyncClient, owner_id: uuid.UUID
):
    await _create(client, owner_id, "100% complete")
    await _create(client, owner_id, "1000 items")
    await _create(client, owner_id, "abc")

    percent_resp = await client.get(
        "/api/v1/documents/",
        params={"title": "100%"},
    )
    underscore_resp = await client.get(
        "/api/v1/documents/",
        params={"title": "a_c"},
    )

    assert percent_resp.status_code == 200
    assert [item["title"] for item in percent_resp.json()["items"]] == ["100% complete"]
    assert underscore_resp.status_code == 200
    assert underscore_resp.json()["items"] == []


@pytest.mark.asyncio
async def test_invalid_title_filter_does_not_expose_database_errors(
    client: AsyncClient, owner_id: uuid.UUID
):
    await _create(client, owner_id, "Quarterly Report")

    resp = await client.get(
        "/api/v1/documents/",
        params={"owner_id": str(owner_id), "title": "report'"},
    )

    assert resp.status_code == 200
    response_text = resp.text.upper()
    assert "SYNTAX" not in response_text
    assert "SELECT" not in response_text
    assert "FROM DOCUMENTS" not in response_text
