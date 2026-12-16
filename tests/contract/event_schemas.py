"""Shared helpers for validating domain events against shared/events/schemas/.

Each schema file holds a ``definitions`` map; every definition pins its
``eventType`` with ``const``.  ``validate_event`` looks the definition up by the
event's ``eventType`` and validates the event with Draft 7 semantics, asserting
the ``uuid`` and ``date-time`` formats the schemas rely on.
"""

from __future__ import annotations

import json
import re
import uuid
from datetime import datetime
from pathlib import Path
from typing import Any

from jsonschema import Draft7Validator, FormatChecker

REPO_ROOT = Path(__file__).resolve().parents[2]
SCHEMA_DIR = REPO_ROOT / "shared" / "events" / "schemas"
SCHEMA_FILES = (
    "file-events.json",
    "document-events.json",
    "notification-events.json",
    "audit-events.json",
    "collaboration-events.json",
)

FORMAT_CHECKER = FormatChecker()

_RFC3339 = re.compile(
    r"^\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(\.\d+)?([Zz]|[+-]\d{2}:\d{2})$"
)


@FORMAT_CHECKER.checks("uuid", raises=ValueError)
def _is_uuid(value: object) -> bool:
    if not isinstance(value, str):
        return True
    uuid.UUID(value)
    return True


@FORMAT_CHECKER.checks("date-time", raises=ValueError)
def _is_date_time(value: object) -> bool:
    if not isinstance(value, str):
        return True
    if not _RFC3339.match(value):
        raise ValueError(f"not an RFC 3339 date-time: {value!r}")
    datetime.fromisoformat(value.replace("Z", "+00:00").replace("z", "+00:00"))
    return True


def load_schema(name: str) -> dict[str, Any]:
    with open(SCHEMA_DIR / name) as f:
        return json.load(f)


def event_definitions(schema_name: str | None = None) -> dict[str, dict[str, Any]]:
    """Map ``eventType`` -> definition, for one schema file or all of them."""
    names = (schema_name,) if schema_name else SCHEMA_FILES
    result: dict[str, dict[str, Any]] = {}
    for name in names:
        for definition in load_schema(name)["definitions"].values():
            result[definition["properties"]["eventType"]["const"]] = definition
    return result


def schema_event_types(schema_name: str | None = None) -> set[str]:
    return set(event_definitions(schema_name))


def validation_errors(event: dict[str, Any]) -> list[str]:
    """Return human-readable schema violations for ``event`` (empty when valid)."""
    event_type = event.get("eventType")
    definition = event_definitions().get(event_type) if isinstance(event_type, str) else None
    if definition is None:
        return [f"eventType {event_type!r} is not defined in any schema under {SCHEMA_DIR}"]
    validator = Draft7Validator(definition, format_checker=FORMAT_CHECKER)
    return sorted(
        f"{'/'.join(str(p) for p in err.absolute_path) or '<root>'}: {err.message}"
        for err in validator.iter_errors(event)
    )


def assert_valid_event(event: dict[str, Any]) -> None:
    errors = validation_errors(event)
    assert not errors, f"{event.get('eventType')!r} violates its schema: {errors}\n{event}"
