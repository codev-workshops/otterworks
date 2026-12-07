"""Publish node-group CPU and memory utilization to CloudWatch at 1-minute resolution.

  python3 seed_metrics.py backfill   past 3 hours, shaped around the live kubectl top readings
  python3 seed_metrics.py live       one datapoint per node group from kubectl top (run every minute)

Reads nodes labelled finops-group (see platform/terraform/modules/eks/finops_demo_node_groups.tf).
Backfilled history is synthetic. CloudWatch has no delete API for datapoints; they expire on the normal schedule."""
import json, math, random, subprocess, sys, datetime as dt
import boto3
NS, CLUSTER = "OtterWorks/EKSNodeGroups", "otterworks-dev"
cw = boto3.client("cloudwatch", region_name="us-east-1")

def require_metrics_api():
    r = subprocess.run(["kubectl", "get", "apiservice", "v1beta1.metrics.k8s.io", "-o",
                        "jsonpath={.status.conditions[?(@.type=='Available')].status}"], capture_output=True, text=True)
    if r.returncode != 0 or r.stdout.strip() != "True":
        sys.exit("metrics.k8s.io is not available, so kubectl top cannot run. Install Metrics Server "
                 "(aws eks create-addon --cluster-name otterworks-dev --addon-name metrics-server) and retry; "
                 "see demos/finops/README.md.")


def groups():
    require_metrics_api()
    out = subprocess.check_output(["kubectl", "get", "nodes", "-l", "finops-group", "--no-headers", "-o",
        "custom-columns=N:.metadata.name,G:.metadata.labels.eks\\.amazonaws\\.com/nodegroup,T:.metadata.labels.node\\.kubernetes\\.io/instance-type"], text=True)
    nodes = {l.split()[0]: (l.split()[1], l.split()[2]) for l in out.splitlines() if l.strip()}
    top = {}
    for l in subprocess.check_output(["kubectl", "top", "nodes", "--no-headers"], text=True).splitlines():
        f = l.split()
        if f[0] in nodes: top[f[0]] = (float(f[2].rstrip("%")), float(f[4].rstrip("%")))
    g = {}
    for n, (ng, it) in nodes.items():
        if n in top: g.setdefault((ng, it), []).append(top[n])
    return {k: (sum(c for c, _ in v) / len(v), sum(m for _, m in v) / len(v)) for k, v in g.items()}

def dims(ng, it): return [{"Name": "ClusterName", "Value": CLUSTER}, {"Name": "NodeGroup", "Value": ng}]

def put(p):
    for i in range(0, len(p), 500): cw.put_metric_data(Namespace=NS, MetricData=p[i:i + 500])

def main(mode):
    g, now = groups(), dt.datetime.now(dt.timezone.utc).replace(second=0, microsecond=0)
    pts = []
    for (ng, it), (cpu, mem) in g.items():
        if mode == "live":
            ts = [(now, 1.0, 1.0)]
        else:
            random.seed(ng)
            ts = [(now - dt.timedelta(minutes=m), 1 + 0.12 * math.sin(m / 37), 1 + 0.03 * math.sin(m / 53)) for m in range(1, 181)]
        for t, fc, fm in ts:
            j = random.uniform(0.94, 1.06) if mode != "live" else 1.0
            pts.append({"MetricName": "NodeCPUUtilization", "Dimensions": dims(ng, it), "Timestamp": t, "Value": round(cpu * fc * j, 2), "Unit": "Percent"})
            pts.append({"MetricName": "NodeMemoryUtilization", "Dimensions": dims(ng, it), "Timestamp": t, "Value": round(mem * fm, 2), "Unit": "Percent"})
    put(pts)
    print(json.dumps({"mode": mode, "at": now.isoformat(), "points": len(pts), "groups": {k[0]: [round(v[0], 1), round(v[1], 1)] for k, v in g.items()}}))

if __name__ == "__main__": main(sys.argv[1] if len(sys.argv) > 1 else "live")
