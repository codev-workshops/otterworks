# Payment workload usage tooling

Use this directory to generate a repeatable set of workload reads, send them against an existing healthy sandbox fixture, and compare the request receipts with CloudTrail. These commands do not provision infrastructure or change access.

1. Run `python3 history.py /path/to/plan.json` to generate the synthetic workload plan without AWS credentials. The plan contains 617 daily reads and one month-close history read. It contains no observed events.
2. For live evidence, install `boto3` in your local Python environment. From the designated fixture engineer role, run `python3 traffic.py --help`. Supply one workload role and its slot, the sandbox account and region, and the fixture ID and run token. The role must already be tagged with the matching `FixtureSlot` and `run_token` and a future `Expires` timestamp. It must have access only to the existing tagged synthetic assets. The history read does not create a previous parameter version.
3. From a read-only role in the same sandbox, run `python3 cloudtrail.py /path/to/receipt.json`. This matches successful reads by request ID, role session, account and event. The command prints counts and reports incomplete coverage separately.

Use a private working directory for receipt files. They contain request IDs, a session ARN and account information. Keep them out of Git, PRs and recordings. Response bodies and credentials are never written to those files.

Run the offline checks with `python3 -m unittest discover -s demos/cloud-security/usage`.
