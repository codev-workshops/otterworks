import argparse
import datetime as dt
import json
from collections import Counter
from pathlib import Path


def validated_window(receipt, now):
    start = dt.datetime.fromisoformat(receipt["start"])
    if start.tzinfo is None or not now - dt.timedelta(hours=2) <= start <= now:
        raise ValueError("Use receipts from the past two hours")
    return start, min(now, start + dt.timedelta(minutes=20))


def match_event(event, requests, principal, account):
    row = requests.get(event.get("requestID"))
    if (
        row
        and event.get("eventName") == row["event"]
        and event.get("eventSource") == row["service"] + ".amazonaws.com"
        and event.get("recipientAccountId") == account
        and event.get("userIdentity", {}).get("arn") == principal
        and not event.get("errorCode")
        and event.get("readOnly") is True
    ):
        return row
    return None


def main():
    import boto3

    parser = argparse.ArgumentParser(description="Match scoped CloudTrail events and print counts.")
    parser.add_argument("receipt", type=Path)
    args = parser.parse_args()
    receipt = json.loads(args.receipt.read_text())
    start, end = validated_window(receipt, dt.datetime.now(dt.timezone.utc))
    session = boto3.Session(region_name=receipt["region"])
    if session.client("sts").get_caller_identity()["Account"] != receipt["account"]:
        raise SystemExit("The receipt belongs to a different sandbox account.")
    requests = {row["request_id"]: row for row in receipt["requests"]}
    paginator = session.client("cloudtrail").get_paginator("lookup_events")
    matched = {}
    for source in sorted({row["service"] + ".amazonaws.com" for row in requests.values()}):
        for page in paginator.paginate(
            StartTime=start,
            EndTime=end,
            LookupAttributes=[{"AttributeKey": "EventSource", "AttributeValue": source}],
            PaginationConfig={"MaxItems": 200},
        ):
            for item in page["Events"]:
                event = json.loads(item["CloudTrailEvent"])
                row = match_event(event, requests, receipt["principal"], receipt["account"])
                if row:
                    matched[row["request_id"]] = row["job"]
    print(json.dumps({"expected": len(requests), "matched": len(matched), "by_job": Counter(matched.values())}))
    if len(matched) != len(requests) or not requests:
        raise SystemExit("CloudTrail coverage is incomplete. Allow for delivery lag before checking again.")


if __name__ == "__main__":
    main()
