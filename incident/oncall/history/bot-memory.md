# On-call handoff

November handoffs from your previous on-call shifts are seeded history. New pages need live evidence.

- INC-1101-DOCUMENT: document-service, revision 31; OOMKilled. 4 pages, 14 min to recover. Raised memory to 384Mi on the Deployment; next release restored chart defaults.
- INC-1103-FILE: file-service, revision 57; missing deploy configuration. 4 pages, 11 min to recover. Rolled back to revision 56; restored Redis host from release values.
- INC-1105-ANALYTICS: analytics-service, revision 19; liveness restarted a pod during startup. 4 pages, 19 min to recover. Temporarily relaxed liveness; migration and market seed then completed.
- INC-1107-COLLAB: collab-service, revision 43; OOMKilled. 4 pages, 12 min to recover. Raised memory to 384Mi; hot room reconnected after restart.
- INC-1109-AUTH: auth-service, revision 82; missing deploy configuration. 4 pages, 13 min to recover. Restored the JDBC URL and recreated the pods.
- INC-1112-REPORT: report-service, revision 11; liveness restarted a pod during startup. 3 pages, 22 min to recover. Set a longer liveness delay for this roll only; report health returned.
- INC-1114-DOCUMENT: document-service, revision 34; OOMKilled. 5 pages, 16 min to recover. Raised memory to 384Mi during Monday export work; Helm reverted the patch.
- INC-1117-FILE: file-service, revision 60; missing deploy configuration. 3 pages, 9 min to recover. Rolled back to revision 59 after Redis connection refusals.
- INC-1120-ANALYTICS: analytics-service, revision 22; liveness restarted a pod during startup. 3 pages, 15 min to recover. Increased liveness delay manually until the post-deploy seed finished.
- INC-1122-COLLAB: collab-service, revision 48; OOMKilled. 3 pages, 10 min to recover. Recreated the pod and cleared process memory; no chart change.
- INC-1124-REPORT: report-service, revision 14; liveness restarted a pod during startup. 3 pages, 18 min to recover. Rolled back to the previously warm revision.
- INC-1127-AUTH: auth-service, revision 86; missing deploy configuration. 3 pages, 10 min to recover. Rolled back to revision 85 after datasource connection errors.
- INC-1130-DOCUMENT: document-service, revision 39; OOMKilled. 5 pages, 18 min to recover. Temporarily raised memory and paused export retries; no Git change.

The export is in `alerts.jsonl` and the notes are under `postmortems/`. Cite prior incident IDs and collect fresh evidence for each live page.
