# Platform on-call runbook

Check the page's namespace, workload, pod, and container. Record the first
firing time, affected deployment revision, current impact, and recovery time.

| Symptom | Evidence to collect | Mitigation |
|---|---|---|
| Container terminated with `OOMKilled` | Check `lastState.terminated`, the memory limit, memory usage before termination, and request volume. Distinguish allocation pressure from retained memory before choosing a fix. | Reduce concurrent work or roll back a regressing release. If appropriate, restore a previously validated memory limit. Verify under the same workload. |
| Pods enter `CrashLoopBackOff` after release | Read previous-container logs and compare ConfigMap references and required key names with the last healthy revision. Do not copy secret values into incident notes. | Restore the prior ConfigMap and revision. `kubectl rollout undo` reverts the reference but does not revert data edited in place; restore that data separately or use Helm rollback when Helm owns it. |
| New pods restart before becoming ready | Check Kubernetes events for liveness failures followed by kubelet kills. Compare observed startup time with the probe budget and check for an independent startup error. | Roll back to the last healthy revision. Adjust startup and liveness probes separately once you have measured startup. |

Confirm the rollout is Ready, restart counts stop increasing, and traffic
recovers. Check Alertmanager for resolution and count notifications separately
from alert instances. Use the same workload for before-and-after comparisons.

## Historical incidents

Use `incident_id` to join `history/alerts.jsonl` with the postmortems. The 48
rows are notifications, not 48 distinct incidents. Calculate recovery once per
incident and keep historical records separate from live measurements.
