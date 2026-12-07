import argparse
import datetime as dt
import re
from pathlib import Path

from history import account_id, calls_for_slot, fixture_id, write_private

READS = {
    "GetParameter": ("get_parameter", "Name", False),
    "GetParameters": ("get_parameters", "Names", True),
    "GetParameterHistory": ("get_parameter_history", "Name", False),
    "DescribeTable": ("describe_table", "TableName", False),
    "DescribeTimeToLive": ("describe_time_to_live", "TableName", False),
    "ListTagsOfResource": ("list_tags_of_resource", "ResourceArn", False),
    "DescribeRepositories": ("describe_repositories", "repositoryNames", True),
    "ListImages": ("list_images", "repositoryName", False),
    "DescribeImages": ("describe_images", "repositoryName", False),
}


def request_args(row, fixture, region, account):
    slot, service, event = row["slot"], row["service"], row["event"]
    method, key, many = READS[event]
    if service == "ecr":
        suffix = "release-images" if slot % 3 else "build-cache"
        name = f"{fixture}/{suffix}"
    elif service == "dynamodb":
        suffix = "reconciliation" if slot % 3 else "work-queue"
        name = f"{fixture}-{suffix}"
        if key == "ResourceArn":
            name = f"arn:aws:dynamodb:{region}:{account}:table/{name}"
    elif service == "ssm":
        suffix = "billing-export-mode" if slot == 37 else ("configuration" if slot % 4 else "rollout")
        name = f"/{fixture}/{suffix}"
    else:
        raise ValueError("Unsupported service")
    return method, {key: [name] if many else name}


def check_fixture(sts, iam, account, fixture, role, slot, token, now):
    if not re.fullmatch(re.escape(fixture) + r"-[a-z0-9-]+", role):
        raise ValueError("The role name must belong to the fixture")
    caller = sts.get_caller_identity()
    expected_engineer = f"arn:aws:sts::{account}:assumed-role/{fixture}-engineer/"
    if caller["Account"] != account or not caller["Arn"].startswith(expected_engineer):
        raise ValueError("Use the designated engineer role in the authorized sandbox")
    metadata = iam.get_role(RoleName=role)["Role"]
    tags = {tag["Key"]: tag["Value"] for tag in metadata.get("Tags", [])}
    expected_role = f"arn:aws:iam::{account}:role/{role}"
    if metadata["Arn"] != expected_role or tags.get("FixtureSlot") != f"{slot:02}":
        raise ValueError("The selected role does not match this fixture slot")
    if tags.get("run_token") != token or "Expires" not in tags:
        raise ValueError("The role is missing matching ownership or expiry tags")
    expiry = dt.datetime.fromisoformat(tags["Expires"].replace("Z", "+00:00"))
    if expiry.tzinfo is None or expiry <= now:
        raise ValueError("The fixture role is expired")
    return expected_role


def main():
    import boto3

    parser = argparse.ArgumentParser(description="Send read-only workload traffic for one sandbox role.")
    parser.add_argument("--account", required=True, type=account_id)
    parser.add_argument("--region", required=True)
    parser.add_argument("--fixture", required=True, type=fixture_id)
    parser.add_argument("--run-token", required=True, type=fixture_id)
    parser.add_argument("--role", required=True)
    parser.add_argument("--slot", required=True, type=int, choices=range(1, 51), metavar="1..50")
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Use a new receipt path")
    now = dt.datetime.now(dt.timezone.utc)
    operator = boto3.Session(region_name=args.region)
    sts = operator.client("sts")
    role = check_fixture(
        sts, operator.client("iam"), args.account, args.fixture, args.role,
        args.slot, args.run_token, now,
    )
    name = f"{args.fixture}-usage-{args.slot:02}-{now:%H%M%S}"
    assumed = sts.assume_role(RoleArn=role, RoleSessionName=name, DurationSeconds=900)
    credentials = assumed["Credentials"]
    worker = boto3.Session(
        credentials["AccessKeyId"], credentials["SecretAccessKey"], credentials["SessionToken"],
        region_name=args.region,
    )
    clients = {service: worker.client(service) for service in ("ssm", "dynamodb", "ecr")}
    receipt = {
        "start": now.isoformat(),
        "region": args.region,
        "account": args.account,
        "principal": assumed["AssumedRoleUser"]["Arn"],
        "requests": [],
    }
    try:
        for row in calls_for_slot(args.slot):
            method, parameters = request_args(row, args.fixture, args.region, args.account)
            response = getattr(clients[row["service"]], method)(**parameters)
            receipt["requests"].append(row | {"request_id": response["ResponseMetadata"]["RequestId"]})
    finally:
        write_private(args.output, receipt)
    print(f"Completed {len(receipt['requests'])} workload reads.")


if __name__ == "__main__":
    main()
