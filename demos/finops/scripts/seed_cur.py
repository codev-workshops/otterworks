"""Seed a CUR-format billing dataset in S3 and register it in Athena.

The rows follow the standard AWS Cost and Usage Report column names at daily
granularity, so cost queries written against a real CUR run unchanged. The data
is synthetic: it models one account with the FinOps demo node groups, idle EBS,
RDS and NAT resources and a 25 TB S3 archive.

  python3 seed_cur.py setup     --bucket B --database D [--tag k=v ...]
  python3 seed_cur.py baseline  --bucket B --database D --month 2026-11 [--days N]
  python3 seed_cur.py post      --bucket B --database D --date 2026-11-30 --changes changes.json

`baseline` writes one file per usage date (--days defaults to the whole month) and
skips dates that already have a file, so extending it keeps posted days.
`post` overwrites that date's file so every node group listed in changes.json
runs at its new instance type and capacity, e.g.
  {"finops-web-ng": {"instance_type": "m6i.large", "term": "OnDemand"}}
Resources listed under "deleted" are left out of that day.
"""
import argparse, calendar, csv, hashlib, io, json, time
from datetime import date, datetime, timedelta, timezone
import boto3

TABLE = "cur_daily_line_items"
ACCOUNT = "599083837640"
REGION = "us-east-1"
# USD per hour, us-east-1 Linux, as published on the AWS price list.
RATES = {
    ("m6i.2xlarge", "OnDemand"): 0.384, ("c6i.2xlarge", "OnDemand"): 0.34, ("r6i.2xlarge", "OnDemand"): 0.504,
    ("m6i.xlarge", "OnDemand"): 0.192, ("m6i.large", "OnDemand"): 0.096, ("c6i.large", "OnDemand"): 0.085,
    ("r6i.large", "OnDemand"): 0.126, ("m7g.large", "OnDemand"): 0.0816, ("m6i.large", "Spot"): 0.0259,
    ("t3.xlarge", "Spot"): 0.0501, ("t3a.xlarge", "Spot"): 0.0451,
}
NODE_GROUPS = {
    "finops-web-ng": ("m6i.2xlarge", "OnDemand", 2), "finops-worker-ng": ("c6i.2xlarge", "OnDemand", 2),
    "finops-analytics-ng": ("r6i.2xlarge", "OnDemand", 2), "finops-batch-ng": ("m6i.xlarge", "OnDemand", 2),
    "finops-api-x86-ng": ("m6i.xlarge", "OnDemand", 2), "default": ("t3.xlarge", "Spot", 3),
}
COLS = ["identity_line_item_id", "identity_time_interval", "bill_payer_account_id", "line_item_usage_account_id",
        "line_item_line_item_type", "line_item_usage_start_date", "line_item_usage_end_date", "line_item_product_code",
        "line_item_usage_type", "line_item_operation", "line_item_availability_zone", "line_item_resource_id",
        "line_item_usage_amount", "line_item_unblended_rate", "line_item_unblended_cost", "line_item_line_item_description",
        "product_product_name", "product_instance_type", "product_region", "pricing_term", "pricing_unit",
        "resource_tags_user_name", "resource_tags_user_eks_nodegroup"]
NUMERIC = {"line_item_usage_amount", "line_item_unblended_rate", "line_item_unblended_cost"}


def rows_for(day, changes=None):
    changes = changes or {}
    deleted = set(changes.get("deleted", []))
    start = datetime(day.year, day.month, day.day, tzinfo=timezone.utc)
    end = start + timedelta(days=1)
    out = []

    def add(product, name, utype, op, rid, amount, rate, unit, desc, itype="", term="OnDemand", tag_name="", ng="", az="us-east-1a"):
        if rid in deleted or tag_name in deleted:
            return
        out.append([f"{rid}-{utype}-{day:%Y%m%d}", f"{start:%Y-%m-%dT%H:%M:%SZ}/{end:%Y-%m-%dT%H:%M:%SZ}", ACCOUNT, ACCOUNT,
                    "Usage", f"{start:%Y-%m-%dT%H:%M:%SZ}", f"{end:%Y-%m-%dT%H:%M:%SZ}", product, utype, op, az, rid,
                    round(amount, 6), rate, round(amount * rate, 6), desc, name, itype, REGION, term, unit, tag_name, ng])

    for ng, (itype, term, count) in NODE_GROUPS.items():
        if ng in changes:
            itype, term = changes[ng]["instance_type"], changes[ng].get("term", "OnDemand")
            ng_name = changes[ng].get("node_group", ng)
        else:
            ng_name = ng
        if ng_name in deleted:
            continue
        rate = RATES[(itype, term)]
        for i in range(count):
            rid = "i-" + hashlib.sha256(f"{ng_name}{itype}{i}".encode()).hexdigest()[:17]
            utype = f"{'SpotUsage' if term == 'Spot' else 'BoxUsage'}:{itype}"
            add("AmazonEC2", "Amazon Elastic Compute Cloud", utype, "RunInstances", rid, 24, rate, "Hrs",
                f"${rate} per {'Spot' if term == 'Spot' else 'On Demand'} Linux {itype} Instance Hour", itype, term,
                f"{ng_name}-node", ng_name, "us-east-1a" if i % 2 == 0 else "us-east-1b")
            add("AmazonEC2", "Amazon Elastic Compute Cloud", "EBS:VolumeUsage.gp3", "CreateVolume-Gp3", f"vol-{rid[2:]}",
                20 / 30, 0.08, "GB-Mo", "$0.08 per GB-month of General Purpose (gp3) provisioned storage", "", "OnDemand",
                f"{ng_name}-root", ng_name)
    add("AmazonEKS", "Amazon Elastic Container Service for Kubernetes", "AmazonEKS-Hours:perCluster", "CreateOperation",
        f"arn:aws:eks:{REGION}:{ACCOUNT}:cluster/otterworks-dev", 24, 0.10, "Hrs", "$0.10 per hour per EKS cluster",
        tag_name="otterworks-dev")
    for i in range(1, 5):
        add("AmazonEC2", "Amazon Elastic Compute Cloud", "EBS:VolumeUsage.gp3", "CreateVolume-Gp3",
            f"vol-0finopsidle{i:05d}", 500 / 30, 0.08, "GB-Mo", "$0.08 per GB-month of General Purpose (gp3) provisioned storage",
            tag_name=f"finops-idle-data-{i}")
    add("AmazonRDS", "Amazon Relational Database Service", "InstanceUsage:db.m6i.large", "CreateDBInstance:0014",
        f"arn:aws:rds:{REGION}:{ACCOUNT}:db:finops-idle-pg", 24, 0.178, "Hrs",
        "$0.178 per RDS db.m6i.large Single-AZ instance hour running PostgreSQL", "db.m6i.large", tag_name="finops-idle-pg")
    add("AmazonRDS", "Amazon Relational Database Service", "RDS:GP3-Storage", "CreateDBInstance:0014",
        f"arn:aws:rds:{REGION}:{ACCOUNT}:db:finops-idle-pg", 20 / 30, 0.115, "GB-Mo", "$0.115 per GB-month of gp3 storage",
        tag_name="finops-idle-pg")
    add("AmazonEC2", "Amazon Elastic Compute Cloud", "NatGateway-Hours", "NatGateway", "nat-0finopsidle0001", 24, 0.045, "Hrs",
        "$0.045 per NAT Gateway Hour", tag_name="finops-idle-nat")
    add("AmazonVPC", "Amazon Virtual Private Cloud", "PublicIPv4:InUseAddress", "AssociateAddressVPC", "eipalloc-0finopsidle01",
        24, 0.005, "Hrs", "$0.005 per In-use public IPv4 address per hour", tag_name="finops-idle-nat-eip")
    add("AmazonS3", "Amazon Simple Storage Service", "TimedStorage-ByteHrs", "StandardStorage", "otterworks-finops-archive-20261130",
        25600 / 30, 0.023, "GB-Mo", "$0.023 per GB - first 50 TB / month of storage used", tag_name="otterworks-finops-archive")
    return out


def athena(sql, db, bucket):
    a = boto3.client("athena", region_name=REGION)
    qid = a.start_query_execution(QueryString=sql, QueryExecutionContext={"Database": db},
                                  ResultConfiguration={"OutputLocation": f"s3://{bucket}/athena-results/"})["QueryExecutionId"]
    while True:
        st = a.get_query_execution(QueryExecutionId=qid)["QueryExecution"]["Status"]
        if st["State"] in ("SUCCEEDED", "FAILED", "CANCELLED"):
            if st["State"] != "SUCCEEDED":
                raise SystemExit(st)
            return qid
        time.sleep(1)


def exists(bucket, key):
    s3 = boto3.client("s3", region_name=REGION)
    try:
        s3.head_object(Bucket=bucket, Key=key)
        return True
    except s3.exceptions.ClientError as e:
        if e.response["Error"]["Code"] in ("404", "NoSuchKey", "NotFound"):
            return False
        raise


def put(bucket, key, rows, tags, create_only=False):
    if create_only and exists(bucket, key):
        print(json.dumps({"key": key, "skipped": "already exists"}))
        return
    buf = io.StringIO(); w = csv.writer(buf); w.writerow(COLS); w.writerows(rows)
    extra = {"Tagging": "&".join(f"{k}={v}" for k, v in tags.items())} if tags else {}
    boto3.client("s3", region_name=REGION).put_object(Bucket=bucket, Key=key, Body=buf.getvalue().encode(), **extra)
    print(json.dumps({"key": key, "rows": len(rows), "cost": round(sum(r[14] for r in rows), 2)}))


def day_key(d):
    return f"cur/year={d.year}/month={d.month}/cur-{d:%Y-%m-%d}.csv"


def check_location(db, bucket, y=None, m=None):
    """Stop if the table or the month's partition already reads from another bucket."""
    glue = boto3.client("glue", region_name=REGION)
    want = f"s3://{bucket}/cur/"
    try:
        loc = glue.get_table(DatabaseName=db, Name=TABLE)["Table"]["StorageDescriptor"]["Location"]
    except glue.exceptions.EntityNotFoundException:
        return
    found = [loc] if loc.rstrip("/") + "/" != want else []
    if y is not None:
        want_part = f"{want}year={y}/month={m}/"
        try:
            ploc = glue.get_partition(DatabaseName=db, TableName=TABLE, PartitionValues=[str(y), str(m)])[
                "Partition"]["StorageDescriptor"]["Location"]
            if ploc.rstrip("/") + "/" != want_part:
                found.append(ploc)
        except glue.exceptions.EntityNotFoundException:
            pass
    if found:
        raise SystemExit(f"{db}.{TABLE} already reads from {', '.join(found)}, not s3://{bucket}/. "
                         "Use a separate --database for a different bucket.")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("cmd", choices=["setup", "baseline", "post"])
    p.add_argument("--bucket", required=True); p.add_argument("--database", required=True)
    p.add_argument("--month", default="2026-11"); p.add_argument("--days", type=int)
    p.add_argument("--date"); p.add_argument("--changes"); p.add_argument("--tag", action="append", default=[])
    a = p.parse_args()
    tags = dict(t.split("=", 1) for t in a.tag)
    if a.cmd == "setup":
        check_location(a.database, a.bucket)
        s3 = boto3.client("s3", region_name=REGION)
        try:
            s3.create_bucket(Bucket=a.bucket)
        except s3.exceptions.BucketAlreadyOwnedByYou:
            pass
        s3.put_public_access_block(Bucket=a.bucket, PublicAccessBlockConfiguration={k: True for k in (
            "BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets")})
        if tags:
            s3.put_bucket_tagging(Bucket=a.bucket, Tagging={"TagSet": [{"Key": k, "Value": v} for k, v in tags.items()]})
        glue = boto3.client("glue", region_name=REGION)
        try:
            glue.create_database(DatabaseInput={"Name": a.database, "Description": "Cost and Usage Report (daily line items)"}, Tags=tags)
        except glue.exceptions.AlreadyExistsException:
            pass
        cols = ", ".join(f"{c} {'double' if c in NUMERIC else 'string'}" for c in COLS)
        athena(f"CREATE EXTERNAL TABLE IF NOT EXISTS {TABLE} ({cols}) PARTITIONED BY (year string, month string) "
               "ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.OpenCSVSerde' "
               f"LOCATION 's3://{a.bucket}/cur/' TBLPROPERTIES ('skip.header.line.count'='1')", a.database, a.bucket)
        print(json.dumps({"bucket": a.bucket, "database": a.database, "table": TABLE}))
        return
    if a.cmd == "baseline":
        y, m = map(int, a.month.split("-"))
        month_days = calendar.monthrange(y, m)[1]
        n = month_days if a.days is None else a.days
        if not 1 <= n <= month_days:
            raise SystemExit(f"--days must be between 1 and {month_days} for {a.month}")
        check_location(a.database, a.bucket, y, m)
        for d in (date(y, m, 1) + timedelta(days=i) for i in range(n)):
            put(a.bucket, day_key(d), rows_for(d), tags, create_only=True)
    else:
        d = date.fromisoformat(a.date)
        changes = json.load(open(a.changes)) if a.changes else {}
        y, m = d.year, d.month
        check_location(a.database, a.bucket, y, m)
        put(a.bucket, day_key(d), rows_for(d, changes), tags)
    athena(f"ALTER TABLE {TABLE} ADD IF NOT EXISTS PARTITION (year='{y}', month='{m}') LOCATION 's3://{a.bucket}/cur/year={y}/month={m}/'",
           a.database, a.bucket)


if __name__ == "__main__":
    main()
