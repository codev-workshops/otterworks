import argparse
import json
import random
import re
from pathlib import Path

# AWS service, CloudTrail event name. The set contains metadata reads only.
PROFILES = (
    (("ssm", "GetParameter"), ("dynamodb", "DescribeTable"), ("dynamodb", "ListTagsOfResource")),
    (("ssm", "GetParameters"), ("ecr", "DescribeImages"), ("dynamodb", "DescribeTimeToLive")),
    (("ssm", "GetParameter"), ("ssm", "GetParameters"), ("ecr", "DescribeRepositories")),
    (("dynamodb", "DescribeTable"), ("dynamodb", "DescribeTimeToLive"), ("ssm", "GetParameter")),
    (("ecr", "DescribeRepositories"), ("ecr", "ListImages"), ("ecr", "DescribeImages")),
)


def calls_for_slot(slot):
    if not 1 <= slot <= 50:
        raise ValueError("Fixture slot must be between 1 and 50")
    profile = PROFILES[(slot - 1) % len(PROFILES)]
    calls = list(profile) + random.Random(slot).choices(profile, k=6 + slot % 7)
    if slot % 4 == 0:
        calls.append(("ecr", "ListImages"))
    if slot % 7 == 0:
        calls.append(("dynamodb", "DescribeTable"))
    rows = [
        {"slot": slot, "job": "daily", "service": service, "event": event}
        for service, event in calls
    ]
    if slot == 37:
        rows.append({"slot": slot, "job": "month-close", "service": "ssm", "event": "GetParameterHistory"})
    return rows


def fixture_id(value):
    if not re.fullmatch(r"[a-z][a-z0-9-]{2,29}", value):
        raise argparse.ArgumentTypeError("Use a short lowercase fixture ID")
    return value


def account_id(value):
    if not re.fullmatch(r"[0-9]{12}", value) or value == "0" * 12:
        raise argparse.ArgumentTypeError("Provide the authorized sandbox account ID")
    return value


def write_private(path, data):
    import os

    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as stream:
        json.dump(data, stream, indent=2)
        stream.write("\n")


def main():
    parser = argparse.ArgumentParser(description="Describe synthetic workload reads without calling AWS.")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    rows = [row for slot in range(1, 51) for row in calls_for_slot(slot)]
    write_private(args.output, {"kind": "planned-synthetic-traffic", "calls": rows})
    print(f"Planned {len(rows)} reads for 50 roles. No AWS calls were made.")


if __name__ == "__main__":
    main()
