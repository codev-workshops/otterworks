# Runbook: Document Service Slow Queries

**Severity:** High

## Alert

`DocumentListLatencyHigh` pages when the 2-minute p95 for `GET /api/v1/documents/`
exceeds 1 second at more than 1 request/second for 1 minute. In the local
`n-plus-one` scenario, it should fire within 180 seconds of arming.
`DocumentListQueryFanout` is a diagnostic alert, not a page.

## Symptoms

- “My documents” takes seconds to load even if requests still succeed.
- The incident-responder dashboard shows elevated list p95. Check SQL statements
  per request to distinguish query fan-out from a delay injected before SQL runs.

## Investigation Steps

1. Read the page and compare list p95, request rate, and SQL statements per
   request. The local harness uses these annotations:

   | Annotation | Local page value |
   | --- | --- |
   | `runbook_url` | `https://github.com/Cognition-Partner-Workshops/otterworks/blob/main/incident/README.md#n-plus-one` |
   | `dashboard_url` | `http://localhost:3001/d/otterworks-incident-responder` |
   | `traces_url` | `http://localhost:16686/search?service=document-service&minDuration=1s` |

2. Grep document-service logs for `chaos_latency_injected` in the incident
   window. In local Compose:

   ```sh
   docker logs --since 10m otterworks-document-service 2>&1 | grep 'chaos_latency_injected'
   docker exec otterworks-redis redis-cli EXISTS chaos:document-service:slow_queries
   ```

   For a deployed service, run `EXISTS chaos:document-service:slow_queries`
   with `redis-cli` against the affected tenant's Redis.
   [`chaos.py`](../../services/document-service/app/chaos.py) reads
   `FLAG_SLOW_QUERIES` with a 2-second in-process cache and treats it as off on
   a failed Redis lookup. A connection error does not establish that the key is
   absent. In
   [`_maybe_inject_latency()`](../../services/document-service/app/api/documents.py),
   an active flag logs the event with `delay_seconds` and runs a random 3–5-second
   `asyncio.sleep`. Check recent logs as well as the current flag: an old event
   does not show that injection is still active.

3. In Jaeger, open a slow `GET /api/v1/documents/` trace for `document-service`
   and inspect SQL spans and their `db.statement` tags. For a 100-document page,
   expect roughly 100 repeated `SELECT`s on `document_versions` (~104 SQL
   statements total). This fan-out is the loop in
   [`DocumentService.list_documents`](../../services/document-service/app/services/document_service.py),
   independent of the chaos flag. The schema also lacks indexes for the owner
   listing order and for recent versions.

4. To reproduce the query incident locally, run `make incident-up`, then
   `make incident-arm SCENARIO=n-plus-one`. Use `make incident-status` to watch
   the alert and metrics, and `make incident-simulate RECEIVER=devin` to read the
   captured page once it arrives. With the alert firing, run
   `make incident-verify SCENARIO=n-plus-one EXPECT=before`: it requires
   ≥50 statements per request and p95 ≥1.0 second. The catalog's ~2.4-second
   p95 is illustrative; a local validation run measured ~2.94 seconds.
   `make incident-status` reports a 2-minute average statement count, which
   can include seed traffic. Use a list trace or the `X-DB-Queries` response
   header for a per-request count. This scenario seeds and runs list load; it
   does not set the slow-queries flag.

## Resolution Steps

**If chaos is active:** On the affected tenant's Redis, run
`redis-cli DEL chaos:document-service:slow_queries`. On local Compose, run
`docker exec otterworks-redis redis-cli DEL chaos:document-service:slow_queries`.
Alternatively, on an isolated workshop tenant, run
`./scripts/inject-bug.sh <ATTENDEE_ID> reset` (clears **all** chaos flags for
that tenant). The matching injection command is
`./scripts/inject-bug.sh <ATTENDEE_ID> document-slow`; use it only for an
intentional demo on an isolated tenant. New requests stop receiving injected
delays after the 2-second cache expires; requests already sleeping can still
take their full delay. Recheck the logs and query count before closing the
incident: removing the flag cannot fix the N+1.

**If SQL fan-out is present:** Check Jaeger for the repeated version SELECTs
and inspect the affected PostgreSQL database for the two indexes:

```sql
SELECT tablename, indexname, indexdef
FROM pg_indexes
WHERE tablename IN ('documents', 'document_versions')
  AND schemaname = current_schema();
```

Replace the per-document queries with one batched recent-versions query for
the page (window function or `IN` + `ORDER BY`), keeping the newest five
versions per document. Add a new Alembic revision for
`documents(owner_id, is_deleted, is_template, updated_at)` and
`document_versions(document_id, version_number)`; do not edit the initial
migration. Add a regression test that verifies the same statement count (at
most five) for different nonempty page sizes. For the workshop, the fix belongs
on `demo-incident`, not golden `main`.

For local validation, keep the scenario armed and rebuild document-service;
startup applies the migration. Recheck that both indexes exist, then run the
after gate under the same load:

```sh
docker compose -f docker-compose.yml -f docker-compose.infra.yml -f docker-compose.incident.yml up -d --build document-service
make incident-verify SCENARIO=n-plus-one EXPECT=after
```

## Post-Incident

1. Under the same load, verify that `DocumentListLatencyHigh` is inactive,
   statements per request are ≤5, and p95 is ≤0.5 second. For an injected
   delay, also confirm no new `chaos_latency_injected` events for fresh requests
   after the cache expires. The alert can take longer to clear than the
   injection because it uses a rolling metrics window.
2. After the local after gate passes, run `make incident-disarm` and check
   `make incident-status` for an unarmed scenario. For `n-plus-one`, disarm
   stops the load and clears the local alert capture; it does not delete the
   seeded fixture or roll back code or migrations. Keep the after-gate report as
   evidence: an alert going quiet after load stops does not prove recovery.
3. Track the constant-statement-count regression test and the Alembic migration
   for both indexes as follow-ups if they have not already shipped with the fix.
