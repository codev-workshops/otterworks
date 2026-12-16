"""Static event-contract checks against shared/events/schemas/.

Runs without a stack:

    pytest tests/contract/test_event_contract.py -v

* every schema is a valid Draft 7 document whose definitions pin ``eventType``;
* every ``eventType`` a producer emits is defined in that producer's schema;
* every event type in a producer's schema is actually emitted by that producer.

Per-producer payload validation lives next to each producer's own unit tests
(document-service: pytest + jsonschema, file-service: ``jsonschema`` crate,
notification-service: networknt validator, collab-service: ajv); the live bus
check is ``test_event_bus_contract.py``.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest
from jsonschema import Draft7Validator

from tests.contract.event_schemas import (
    REPO_ROOT,
    SCHEMA_FILES,
    load_schema,
    schema_event_types,
)

SERVICES = REPO_ROOT / "services"

# producer -> (owned schema, source globs, regex capturing the emitted eventType)
PRODUCERS: dict[str, tuple[str, tuple[str, ...], re.Pattern[str]]] = {
    "file-service": (
        "file-events.json",
        ("file-service/src/**/*.rs",),
        re.compile(r'event_type:\s*"([a-z_]+)"'),
    ),
    "document-service": (
        "document-events.json",
        ("document-service/app/**/*.py",),
        re.compile(r'event_publisher\.publish\(\s*"([a-z_]+)"'),
    ),
    "notification-service": (
        "notification-events.json",
        ("notification-service/src/main/**/*.kt",),
        re.compile(r'eventType\s*=\s*"(notification_[a-z_]+)"'),
    ),
    "collab-service": (
        "collaboration-events.json",
        ("collab-service/src/**/*.ts",),
        re.compile(r"eventType:\s*'([a-z_]+)'"),
    ),
}


def _emitted_event_types(producer: str) -> set[str]:
    _, globs, pattern = PRODUCERS[producer]
    found: set[str] = set()
    for glob in globs:
        for path in SERVICES.glob(glob):
            if "__tests__" in path.parts or "test" in path.parts:
                continue
            found.update(pattern.findall(Path(path).read_text()))
    return found


@pytest.mark.parametrize("schema_name", SCHEMA_FILES)
def test_schema_is_valid_draft7_with_pinned_event_types(schema_name: str) -> None:
    schema = load_schema(schema_name)
    Draft7Validator.check_schema(schema)
    for name, definition in schema["definitions"].items():
        Draft7Validator.check_schema(definition)
        assert "eventType" in definition["required"], name
        assert "const" in definition["properties"]["eventType"], name
        assert "timestamp" in definition["required"], name


def test_event_types_are_unique_across_schemas() -> None:
    seen: dict[str, str] = {}
    for schema_name in SCHEMA_FILES:
        for event_type in schema_event_types(schema_name):
            assert event_type not in seen, f"{event_type} in {schema_name} and {seen[event_type]}"
            seen[event_type] = schema_name


@pytest.mark.parametrize("producer", sorted(PRODUCERS))
def test_every_emitted_event_type_is_defined_in_schema(producer: str) -> None:
    schema_name = PRODUCERS[producer][0]
    undefined = _emitted_event_types(producer) - schema_event_types(schema_name)
    assert not undefined, f"{producer} emits event types missing from {schema_name}: {undefined}"


@pytest.mark.parametrize("producer", sorted(PRODUCERS))
def test_every_schema_event_type_has_a_producer(producer: str) -> None:
    schema_name = PRODUCERS[producer][0]
    never_emitted = schema_event_types(schema_name) - _emitted_event_types(producer)
    assert not never_emitted, f"{schema_name} defines types {producer} never emits: {never_emitted}"
