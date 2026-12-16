"""Live event-bus contract test: every event on ``otterworks-events`` must
validate against shared/events/schemas/.

Subscribes a throwaway SQS queue to the SNS topic on LocalStack, drives the
golden-path flows through the API gateway, and validates every captured event.

Usage (needs the docker-compose stack):

    OTTERWORKS_API_BASE_URL=http://localhost:8080 \\
    LOCALSTACK_URL=http://localhost:4566 \\
    pytest tests/contract/test_event_bus_contract.py -v
"""

from __future__ import annotations

import json
import os
import time
import uuid
from collections.abc import Iterator
from typing import Any

import httpx
import pytest

from tests.contract.event_schemas import validation_errors

GATEWAY_URL = os.environ.get("OTTERWORKS_API_BASE_URL", "http://localhost:8080").rstrip("/")
LOCALSTACK_URL = os.environ.get("LOCALSTACK_URL", "http://localhost:4566")
TOPIC_NAME = os.environ.get("OTTERWORKS_EVENTS_TOPIC", "otterworks-events")
CAPTURE_TIMEOUT = float(os.environ.get("OTTERWORKS_EVENT_CAPTURE_TIMEOUT", "60"))


def _aws_client(service: str) -> Any:
    boto3 = pytest.importorskip("boto3")
    return boto3.client(
        service,
        endpoint_url=LOCALSTACK_URL,
        region_name=os.environ.get("AWS_REGION", "us-east-1"),
        aws_access_key_id=os.environ.get("AWS_ACCESS_KEY_ID", "test"),
        aws_secret_access_key=os.environ.get("AWS_SECRET_ACCESS_KEY", "test"),
    )


@pytest.fixture(scope="module")
def gateway() -> Iterator[httpx.Client]:
    with httpx.Client(base_url=GATEWAY_URL, timeout=15.0) as client:
        try:
            client.get("/health")
        except httpx.HTTPError as exc:
            pytest.skip(f"API gateway not reachable at {GATEWAY_URL}: {exc}")
        yield client


@pytest.fixture(scope="module")
def capture_queue() -> Iterator[tuple[Any, str]]:
    sns = _aws_client("sns")
    sqs = _aws_client("sqs")
    try:
        topics = sns.list_topics()["Topics"]
    except Exception as exc:  # noqa: BLE001
        pytest.skip(f"LocalStack SNS not reachable at {LOCALSTACK_URL}: {exc}")
    topic_arn = next((t["TopicArn"] for t in topics if t["TopicArn"].endswith(f":{TOPIC_NAME}")), None)
    if topic_arn is None:
        pytest.skip(f"SNS topic {TOPIC_NAME} not provisioned")

    queue_url = sqs.create_queue(QueueName=f"event-contract-{uuid.uuid4().hex[:12]}")["QueueUrl"]
    queue_arn = sqs.get_queue_attributes(QueueUrl=queue_url, AttributeNames=["QueueArn"])[
        "Attributes"
    ]["QueueArn"]
    subscription = sns.subscribe(
        TopicArn=topic_arn,
        Protocol="sqs",
        Endpoint=queue_arn,
        Attributes={"RawMessageDelivery": "true"},
    )["SubscriptionArn"]
    try:
        yield sqs, queue_url
    finally:
        sns.unsubscribe(SubscriptionArn=subscription)
        sqs.delete_queue(QueueUrl=queue_url)


def _register(gateway: httpx.Client, prefix: str) -> dict[str, str]:
    email = f"{prefix}-{uuid.uuid4().hex[:10]}@example.test"
    response = gateway.post(
        "/api/v1/auth/register",
        json={"email": email, "password": "OtterworksTest123!", "displayName": prefix},
    )
    assert response.status_code == 201, response.text
    data = response.json()
    return {"id": data["user"]["id"], "Authorization": f"Bearer {data['accessToken']}"}


def _headers(user: dict[str, str]) -> dict[str, str]:
    return {"Authorization": user["Authorization"]}


def _drain(sqs: Any, queue_url: str, events: list[dict[str, Any]]) -> None:
    response = sqs.receive_message(QueueUrl=queue_url, MaxNumberOfMessages=10, WaitTimeSeconds=1)
    for message in response.get("Messages", []):
        body = json.loads(message["Body"])
        if "Message" in body and "TopicArn" in body:
            body = json.loads(body["Message"])
        events.append(body)
        sqs.delete_message(QueueUrl=queue_url, ReceiptHandle=message["ReceiptHandle"])


def _event_type(event: dict[str, Any]) -> str | None:
    return event.get("eventType") or event.get("event_type")


def test_golden_path_events_conform_to_schemas(gateway, capture_queue) -> None:
    sqs, queue_url = capture_queue
    owner = _register(gateway, "event-contract-owner")
    collaborator = _register(gateway, "event-contract-collab")

    upload = gateway.post(
        "/api/v1/files/upload",
        headers=_headers(owner),
        files={"file": ("contract.txt", b"event contract body", "text/plain")},
    )
    assert upload.status_code == 201, upload.text
    file_id = upload.json()["file"]["id"]
    share = gateway.post(
        f"/api/v1/files/{file_id}/share",
        headers=_headers(owner),
        json={"shared_with": collaborator["id"], "permission": "editor", "shared_by": owner["id"]},
    )
    assert share.status_code == 201, share.text
    for method, path, body in (
        ("PATCH", f"/api/v1/files/{file_id}/rename", {"name": "contract-renamed.txt"}),
        ("PUT", f"/api/v1/files/{file_id}/move", {"folder_id": None}),
        ("POST", f"/api/v1/files/{file_id}/trash", None),
        ("POST", f"/api/v1/files/{file_id}/restore", None),
    ):
        response = gateway.request(method, path, headers=_headers(owner), json=body)
        assert response.status_code < 300, f"{method} {path}: {response.text}"

    document = gateway.post(
        "/api/v1/documents/",
        headers=_headers(owner),
        json={"title": "Event contract", "content": "first draft"},
    )
    assert document.status_code == 201, document.text
    document_id = document.json()["id"]
    edit = gateway.put(
        f"/api/v1/documents/{document_id}",
        headers=_headers(owner),
        json={"title": "Event contract", "content": "second draft with more words"},
    )
    assert edit.status_code == 200, edit.text
    comment = gateway.post(
        f"/api/v1/documents/{document_id}/comments",
        headers=_headers(owner),
        json={"author_id": owner["id"], "content": f"@{collaborator['id']} please review"},
    )
    assert comment.status_code == 201, comment.text

    events: list[dict[str, Any]] = []
    expected = {
        "file_uploaded",
        "file_shared",
        "file_updated",
        "file_moved",
        "file_trashed",
        "file_restored",
        "document_created",
        "document_edited",
        "comment_added",
        "notification_sent",
    }
    deadline = time.monotonic() + CAPTURE_TIMEOUT
    while time.monotonic() < deadline and not expected <= {_event_type(e) for e in events}:
        _drain(sqs, queue_url, events)

    notifications = gateway.get(
        "/api/v1/notifications",
        headers=_headers(collaborator),
        params={"user_id": collaborator["id"], "page": 1, "page_size": 20},
    )
    if notifications.status_code == 200 and notifications.json().get("data"):
        notification_id = notifications.json()["data"][0]["id"]
        gateway.put(f"/api/v1/notifications/{notification_id}/read", headers=_headers(collaborator))
        expected.add("notification_read")

    assert gateway.delete(f"/api/v1/files/{file_id}", headers=_headers(owner)).status_code == 204
    assert (
        gateway.delete(f"/api/v1/documents/{document_id}", headers=_headers(owner)).status_code
        == 204
    )
    expected |= {"file_deleted", "document_deleted"}

    deadline = time.monotonic() + CAPTURE_TIMEOUT
    while time.monotonic() < deadline and not expected <= {_event_type(e) for e in events}:
        _drain(sqs, queue_url, events)
    _drain(sqs, queue_url, events)

    seen = {_event_type(e) for e in events}
    violations = {
        f"{_event_type(event)}#{index}": errors
        for index, event in enumerate(events)
        if (errors := validation_errors(event))
    }
    assert not violations, json.dumps(violations, indent=2)
    assert expected <= seen, f"missing events on the bus: {sorted(expected - seen)}"


def _queue_depth(sqs: Any, queue_url: str) -> int:
    attributes = sqs.get_queue_attributes(
        QueueUrl=queue_url,
        AttributeNames=["ApproximateNumberOfMessages", "ApproximateNumberOfMessagesNotVisible"],
    )["Attributes"]
    return sum(int(value) for value in attributes.values())


def test_notification_consumer_processes_canonical_and_drops_legacy_and_malformed(gateway) -> None:
    sns = _aws_client("sns")
    sqs = _aws_client("sqs")
    try:
        topic_arn = next(
            t["TopicArn"] for t in sns.list_topics()["Topics"] if t["TopicArn"].endswith(f":{TOPIC_NAME}")
        )
        queue_url = next(
            url for url in sqs.list_queues().get("QueueUrls", []) if "notification" in url.rsplit("/", 1)[-1]
        )
    except (StopIteration, Exception) as exc:  # noqa: BLE001
        pytest.skip(f"LocalStack notification wiring not available: {exc}")

    owner = _register(gateway, "bus-notify-owner")
    document_id, legacy_comment, canonical_comment = (str(uuid.uuid4()) for _ in range(3))
    timestamp = "2026-01-01T00:00:00+00:00"
    canonical = {
        "eventType": "comment_added",
        "documentId": document_id,
        "commentId": canonical_comment,
        "authorId": str(uuid.uuid4()),
        "ownerId": owner["id"],
        "content": "canonical",
        "mentionedUserIds": [],
        "timestamp": timestamp,
    }
    assert not validation_errors(canonical)
    legacy = {
        "event_type": "comment_added",
        "timestamp": timestamp,
        "payload": {
            "comment_id": legacy_comment,
            "document_id": document_id,
            "author_id": str(uuid.uuid4()),
            "owner_id": owner["id"],
        },
    }
    for message in (json.dumps(canonical), json.dumps(legacy), "{not json"):
        sns.publish(TopicArn=topic_arn, Message=message)

    deadline = time.monotonic() + CAPTURE_TIMEOUT
    resource_ids: set[str] = set()
    while time.monotonic() < deadline and canonical_comment not in resource_ids:
        response = gateway.get(
            "/api/v1/notifications",
            headers=_headers(owner),
            params={"user_id": owner["id"], "page": 1, "page_size": 50},
        )
        if response.status_code == 200:
            resource_ids = {n["resourceId"] for n in response.json().get("data", [])}
        time.sleep(1)
    assert canonical_comment in resource_ids, resource_ids
    assert legacy_comment not in resource_ids, "legacy envelope must no longer be consumed"

    while time.monotonic() < deadline and _queue_depth(sqs, queue_url):
        time.sleep(1)
    assert _queue_depth(sqs, queue_url) == 0, "notification queue still holds undeleted messages"
