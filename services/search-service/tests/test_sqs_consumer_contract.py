"""Consumer contract tests for the search-indexing SQS consumer.

Canonical events (shared/events/schemas/) must normalise into indexer actions;
every file/document event type in the schemas must be covered.
"""

from __future__ import annotations

import json
import uuid
from pathlib import Path

import pytest

from app.services.sqs_consumer import SQSConsumer

SCHEMA_DIR = Path(__file__).resolve().parents[3] / "shared" / "events" / "schemas"
KNOWN_ACTIONS = {"index_document", "index_file", "delete", "skip"}


def _schema_event_types(name: str) -> set[str]:
    schema = json.loads((SCHEMA_DIR / name).read_text())
    return {d["properties"]["eventType"]["const"] for d in schema["definitions"].values()}


OWNER = str(uuid.uuid4())
DOC = str(uuid.uuid4())
FILE = str(uuid.uuid4())
TS = "2026-01-01T00:00:00+00:00"


def _sample(event_type: str) -> dict:
    base = {"eventType": event_type, "timestamp": TS, "ownerId": OWNER}
    if event_type.startswith("file_"):
        base.update(
            fileId=FILE,
            fileName="report.pdf",
            mimeType="application/pdf",
            sizeBytes=10,
            sharedWithUserId=OWNER,
            permission="viewer",
            deletedBy=OWNER,
        )
    else:
        base.update(
            documentId=DOC,
            title="Quarterly plan",
            content="body",
            editedBy=OWNER,
            authorId=OWNER,
            commentId=str(uuid.uuid4()),
            deletedBy=OWNER,
        )
    return base


@pytest.mark.parametrize(
    "event_type",
    sorted(_schema_event_types("file-events.json") | _schema_event_types("document-events.json")),
)
def test_every_schema_event_type_maps_to_an_indexer_action(event_type: str) -> None:
    normalized = SQSConsumer._normalize_event(_sample(event_type))
    assert normalized.get("action") in KNOWN_ACTIONS, (event_type, normalized)


def test_flat_document_created_indexes_document() -> None:
    normalized = SQSConsumer._normalize_event(_sample("document_created"))
    assert normalized["action"] == "index_document"
    assert normalized["data"]["id"] == DOC
    assert normalized["data"]["title"] == "Quarterly plan"
    assert normalized["data"]["owner_id"] == OWNER


def test_flat_document_edited_reindexes_document() -> None:
    normalized = SQSConsumer._normalize_event(_sample("document_edited"))
    assert normalized["action"] == "index_document"
    assert normalized["data"]["id"] == DOC


def test_flat_document_deleted_removes_document() -> None:
    normalized = SQSConsumer._normalize_event(_sample("document_deleted"))
    assert normalized == {"action": "delete", "data": {"type": "document", "id": DOC}}


def test_file_uploaded_reads_canonical_file_name() -> None:
    normalized = SQSConsumer._normalize_event(_sample("file_uploaded"))
    assert normalized["action"] == "index_file"
    assert normalized["data"]["name"] == "report.pdf"


def test_non_indexable_events_are_skipped() -> None:
    for event_type in ("file_shared", "comment_added", "notification_sent"):
        assert SQSConsumer._normalize_event(_sample(event_type))["action"] == "skip"
