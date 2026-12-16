"""Contract tests: events published by document-service must validate against
shared/events/schemas/document-events.json."""

import json
import re
import uuid
from datetime import datetime
from pathlib import Path
from typing import Any

import pytest
from jsonschema import Draft7Validator, FormatChecker
from sqlalchemy.ext.asyncio import AsyncSession

from app.config import settings
from app.schemas.document import CommentCreate, DocumentCreate, DocumentPatch, DocumentUpdate
from app.services.document_service import DocumentService
from app.services.event_publisher import event_publisher

SCHEMA_PATH = (
    Path(__file__).resolve().parents[3] / "shared" / "events" / "schemas" / "document-events.json"
)
_RFC3339 = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$")
FORMATS = FormatChecker()


@FORMATS.checks("uuid", raises=ValueError)
def _uuid(value: object) -> bool:
    return not isinstance(value, str) or bool(uuid.UUID(value))


@FORMATS.checks("date-time", raises=ValueError)
def _date_time(value: object) -> bool:
    if isinstance(value, str):
        if not _RFC3339.match(value):
            raise ValueError(value)
        datetime.fromisoformat(value.replace("Z", "+00:00"))
    return True


def _definitions() -> dict[str, dict[str, Any]]:
    schema = json.loads(SCHEMA_PATH.read_text())
    return {d["properties"]["eventType"]["const"]: d for d in schema["definitions"].values()}


def assert_conforms(event: dict[str, Any]) -> None:
    definition = _definitions().get(event.get("eventType"))
    assert definition is not None, f"eventType not defined in document-events.json: {event}"
    validator = Draft7Validator(definition, format_checker=FORMATS)
    errors = [e.message for e in validator.iter_errors(event)]
    assert not errors, f"{event['eventType']} violates schema: {errors}\n{event}"


class _CapturingSns:
    def __init__(self) -> None:
        self.messages: list[dict[str, Any]] = []

    def publish(self, **kwargs: Any) -> None:
        self.messages.append(json.loads(kwargs["Message"]))


@pytest.fixture
def published(monkeypatch: pytest.MonkeyPatch) -> list[dict[str, Any]]:
    sns = _CapturingSns()
    monkeypatch.setattr(settings, "sns_enabled", True)
    monkeypatch.setattr(event_publisher, "_client", sns)
    return sns.messages


def _of_type(messages: list[dict[str, Any]], event_type: str) -> list[dict[str, Any]]:
    return [m for m in messages if m.get("eventType") == event_type]


@pytest.mark.asyncio
async def test_envelope_is_flat_camel_case(db_session: AsyncSession, published, owner_id):
    await DocumentService(db_session).create(
        DocumentCreate(title="Doc", content="hello", owner_id=owner_id)
    )
    message = published[-1]
    assert "event_type" not in message and "payload" not in message
    assert message["eventType"] == "document_created"
    assert message["timestamp"]


@pytest.mark.asyncio
async def test_document_created_conforms(db_session: AsyncSession, published, owner_id):
    document = await DocumentService(db_session).create(
        DocumentCreate(title="Doc", content="hello world", owner_id=owner_id)
    )
    (event,) = _of_type(published, "document_created")
    assert_conforms(event)
    assert event["documentId"] == str(document.id)
    assert event["ownerId"] == str(owner_id)


@pytest.mark.asyncio
async def test_document_edit_events_conform(db_session: AsyncSession, published, owner_id):
    service = DocumentService(db_session)
    editor = uuid.uuid4()
    document = await service.create(DocumentCreate(title="Doc", content="one", owner_id=owner_id))
    await service.update(
        document.id, DocumentUpdate(title="Doc", content="one two three"), updated_by=editor
    )
    await service.patch(document.id, DocumentPatch(content="one two"), edited_by=editor)
    versions = await service.list_versions(document.id)
    await service.restore_version(document.id, versions[0].id, edited_by=editor)

    edits = _of_type(published, "document_edited")
    assert len(edits) == 3
    for event in edits:
        assert_conforms(event)
        assert event["documentId"] == str(document.id)
        assert event["editedBy"] == str(editor)
    assert [e["versionNumber"] for e in edits] == [2, 3, 4]
    assert [e["wordCount"] for e in edits] == [3, 2, 1]


@pytest.mark.asyncio
async def test_document_deleted_conforms(db_session: AsyncSession, published, owner_id):
    service = DocumentService(db_session)
    document = await service.create(DocumentCreate(title="Doc", content="x", owner_id=owner_id))
    await service.delete(document.id, deleted_by=owner_id)
    (event,) = _of_type(published, "document_deleted")
    assert_conforms(event)
    assert event["documentId"] == str(document.id)


@pytest.mark.asyncio
async def test_comment_added_conforms_and_carries_mentions(
    db_session: AsyncSession, published, owner_id
):
    service = DocumentService(db_session)
    author, mentioned, listed = uuid.uuid4(), uuid.uuid4(), uuid.uuid4()
    document = await service.create(DocumentCreate(title="Doc", content="x", owner_id=owner_id))
    comment = await service.add_comment(
        document.id,
        CommentCreate(
            author_id=author,
            content=f"hey @{mentioned} take a look",
            mentioned_user_ids=[listed],
        ),
    )
    (event,) = _of_type(published, "comment_added")
    assert_conforms(event)
    assert event["commentId"] == str(comment.id)
    assert event["documentId"] == str(document.id)
    assert event["authorId"] == str(author)
    assert event["ownerId"] == str(owner_id)
    assert event["content"] == f"hey @{mentioned} take a look"
    assert set(event["mentionedUserIds"]) == {str(mentioned), str(listed)}


@pytest.mark.asyncio
async def test_every_published_event_conforms(db_session: AsyncSession, published, owner_id):
    service = DocumentService(db_session)
    document = await service.create(DocumentCreate(title="Doc", content="x", owner_id=owner_id))
    await service.update(document.id, DocumentUpdate(title="Doc 2", content="x y"), owner_id)
    await service.add_comment(document.id, CommentCreate(author_id=owner_id, content="ok"))
    await service.delete(document.id, deleted_by=owner_id)
    assert published
    for event in published:
        assert_conforms(event)
