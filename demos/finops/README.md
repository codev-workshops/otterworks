# FinOps demo baseline

These modules and scripts stay off until you set their switch. With the switches at their
defaults, `terraform plan` of `platform/terraform` shows no new resources and no tenant,
t-main included, deploys any of it.

## Contents

| Piece | Where | Switch |
| --- | --- | --- |
| Five dedicated EKS node groups, oversized for their load | `platform/terraform/modules/eks/finops_demo_node_groups.tf` | `enable_finops_demo_node_groups` |
| Four detached 500 GB volumes, an unused database and a NAT gateway with no traffic | `infrastructure/terraform/finops-demo/idle_resources.tf` | `enable_finops_demo_idle_resources` |
| A 25 TB archive bucket with no lifecycle rules | `infrastructure/terraform/finops-demo/s3_archive.tf` | `enable_finops_demo_s3_archive` |
| A month of daily billing line items in CUR format, queryable in Athena | `demos/finops/scripts/seed_cur.py` | run it |
| Node-group CPU and memory history in CloudWatch | `demos/finops/scripts/seed_metrics.py` | run it |

The node groups are:

| Node group | Instances | Taint and label |
| --- | --- | --- |
| `finops-web-ng` | 2 x m6i.2xlarge On-Demand | `finops-group=web` |
| `finops-worker-ng` | 2 x c6i.2xlarge On-Demand | `finops-group=worker` |
| `finops-analytics-ng` | 2 x r6i.2xlarge On-Demand | `finops-group=analytics` |
| `finops-batch-ng` | 2 x m6i.xlarge On-Demand | `finops-group=batch` |
| `finops-api-x86-ng` | 2 x m6i.xlarge On-Demand | `finops-group=api` |

Each group is tainted `finops-group=<key>:NoSchedule`, so only pods that tolerate the
taint and select the label land on it. Shared workloads never move there.

## Turning it on

1. Node groups: set `enable_finops_demo_node_groups = true` on the `eks` module and pass
   `finops_demo_tags = { run_token = "...", Expires = "..." }` so cleanup can find them.
2. Idle resources and archive: in `infrastructure/terraform/finops-demo`, run
   `terraform apply -var enable_finops_demo_idle_resources=true -var enable_finops_demo_s3_archive=true -var run_token=... -var expires=...`.
3. Billing data:
   `python3 demos/finops/scripts/seed_cur.py setup --bucket <bucket> --database aws_billing_cur --tag run_token=...`,
   then `... baseline --bucket <bucket> --database aws_billing_cur --month 2026-11` (one file per day, the whole month
   unless `--days` is smaller; days that already have a file are skipped). After a change, `... post --date <day> --changes changes.json` replaces that day's
   file with the new sizes. Use a separate `--database` for each bucket; the script stops if the table already reads
   from another bucket.
4. Metrics Server: `seed_metrics.py` reads `kubectl top`, which needs the `metrics.k8s.io` API. If
   `kubectl get apiservice v1beta1.metrics.k8s.io` finds nothing, install the EKS add-on:
   `aws eks create-addon --cluster-name otterworks-dev --addon-name metrics-server`.
5. Utilization history: with kubectl pointed at the cluster, `python3 demos/finops/scripts/seed_metrics.py backfill`,
   then run `seed_metrics.py live` every minute while the demo runs.

The billing rows and backfilled metrics are synthetic, so a saving read from them is a
modelled figure. CloudWatch keeps the datapoints until its normal retention expires them.

## Turning it off

Destroy what you applied (or set the switches back to `false` and apply), delete the
billing bucket and the Glue database, remove the `metrics-server` add-on if you installed it
(`aws eks delete-addon --cluster-name otterworks-dev --addon-name metrics-server`), and check
that nothing tagged with your `run_token` is left: `aws resourcegroupstaggingapi get-resources --tag-filters Key=run_token,Values=<token>`.
