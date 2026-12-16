# Billing observability verification

Local disposable Compose stack; records below use the synthetic billing seed.

## 1. Build and start

The requested full start hit Docker Hub rate limiting for unrelated infra images. The devcontainer also already owned host ports 5432 and 6379, so verification used the five requested services without stopping it. Required images were available via the Google Container Registry Docker Hub mirror.

```text
$ docker compose -f docker-compose.infra.yml -f docker-compose.procs.yml up -d --build
time="2026-12-16T06:57:15Z" level=warning msg="/home/ubuntu/repos/otterworks/docker-compose.infra.yml: the attribute `version` is obsolete, it will be ignored, please remove it to avoid potential confusion"
 Image redis:7-alpine Pulling
 Image localstack/localstack:3.8 Pulling
 Image grafana/grafana:10.4.0 Pulling
 Image getmeili/meilisearch:v1.6 Pulling
 Image fluent/fluent-bit:3.0 Pulling
 Image redis:7-alpine Error unknown: failed to resolve reference "docker.io/library/redis:7-alpine": unexpected status from HEAD request to https://registry-1.docker.io/v2/library/redis/manifests/7-alpine: 429 Too Many Requests
 Image fluent/fluent-bit:3.0 Interrupted
 Image grafana/grafana:10.4.0 Interrupted
 Image getmeili/meilisearch:v1.6 Interrupted
 Image localstack/localstack:3.8 Interrupted
Error response from daemon: unknown: failed to resolve reference "docker.io/library/redis:7-alpine": unexpected status from HEAD request to https://registry-1.docker.io/v2/library/redis/manifests/7-alpine: 429 Too Many Requests

$ docker compose -f docker-compose.infra.yml -f docker-compose.procs.yml up -d --build --wait billing-service billing-service-db otel-collector jaeger prometheus
#14 DONE 5.5s
 Image otterworks-billing-service Built
 Network otterworks-network Created
 Container otterworks-billing-service-db-1 Healthy
 Container otterworks-prometheus Healthy
 Container otterworks-billing-service-1 Healthy
 Container otterworks-jaeger Healthy
 Container otterworks-otel-collector Healthy
$ docker compose -f docker-compose.infra.yml -f docker-compose.procs.yml ps
NAME                              IMAGE                                         COMMAND                  SERVICE              CREATED          STATUS                    PORTS
otterworks-billing-service-1      otterworks-billing-service                    "uvicorn app.main:ap…"   billing-service      49 seconds ago   Up 45 seconds (healthy)   127.0.0.1:8097->8097/tcp
otterworks-billing-service-db-1   postgres:16                                   "docker-entrypoint.s…"   billing-service-db   49 seconds ago   Up 48 seconds (healthy)   127.0.0.1:56432->5432/tcp
otterworks-jaeger                 jaegertracing/all-in-one:1.55                 "/go/bin/all-in-one-…"   jaeger               49 seconds ago   Up 48 seconds (healthy)   5775/udp, 5778/tcp, 9411/tcp, 14250/tcp, 0.0.0.0:4317-4318->4317-4318/tcp, [::]:4317-4318->4317-4318/tcp, 0.0.0.0:14269->14269/tcp, [::]:14269->14269/tcp, 0.0.0.0:16686->16686/tcp, [::]:16686->16686/tcp, 6831-6832/udp, 14268/tcp
otterworks-otel-collector         otel/opentelemetry-collector-contrib:0.96.0   "/otelcol-contrib --…"   otel-collector       49 seconds ago   Up 37 seconds             0.0.0.0:8888-8889->8888-8889/tcp, [::]:8888-8889->8888-8889/tcp, 0.0.0.0:13133->13133/tcp, [::]:13133->13133/tcp, 0.0.0.0:55679->55679/tcp, [::]:55679->55679/tcp, 55678/tcp, 0.0.0.0:4327->4317/tcp, [::]:4327->4317/tcp, 0.0.0.0:4328->4318/tcp, [::]:4328->4318/tcp
otterworks-prometheus             prom/prometheus:v2.51.0                       "/bin/prometheus --c…"   prometheus           49 seconds ago   Up 48 seconds (healthy)   0.0.0.0:9090->9090/tcp, [::]:9090->9090/tcp

$ docker network inspect otterworks-network --format \{\{range\ .Containers\}\}\{\{println\ .Name\}\}\{\{end\}\}
otterworks-otel-collector
otterworks-jaeger
otterworks-billing-service-db-1
otterworks-billing-service-1
otterworks-prometheus


```

Both Compose files use the implicit default network, merged as `otterworks-network`. The procs file also runs standalone (as used by `make procs-up`); an explicit dependency on a service defined only in the infra file would make that project invalid. The OTLP exporter connects asynchronously. Collector health is verified in step 8 because its distroless image has no container healthcheck.

## 2. Metrics baseline

```text
$ curl -fsS localhost:8097/metrics | rg (billing non-bucket series)
billing_plan_changes_total{direction="upgrade",result="success"} 0.0
billing_plan_changes_total{direction="downgrade",result="success"} 0.0
billing_plan_changes_total{direction="lateral",result="success"} 0.0
billing_plan_changes_total{direction="upgrade",result="invalid_plan"} 0.0
billing_plan_changes_total{direction="downgrade",result="invalid_plan"} 0.0
billing_plan_changes_total{direction="lateral",result="invalid_plan"} 0.0
billing_plan_changes_total{direction="upgrade",result="duplicate"} 0.0
billing_plan_changes_total{direction="downgrade",result="duplicate"} 0.0
billing_plan_changes_total{direction="lateral",result="duplicate"} 0.0
billing_plan_changes_total{direction="upgrade",result="error"} 0.0
billing_plan_changes_total{direction="downgrade",result="error"} 0.0
billing_plan_changes_total{direction="lateral",result="error"} 0.0
billing_plan_change_duration_seconds_count 0.0
billing_entitlement_lookups_total{result="found",subscription_status="active"} 0.0
billing_entitlement_lookups_total{result="found",subscription_status="suspended"} 0.0
billing_entitlement_lookups_total{result="found",subscription_status="cancelled"} 0.0
billing_entitlement_lookups_total{result="not_found",subscription_status="none"} 0.0
billing_entitlement_lookups_total{result="error",subscription_status="none"} 0.0
billing_entitlement_lookup_duration_seconds_count 0.0
billing_db_connections_opened_total 11.0
billing_db_connection_errors_total 0.0
billing_db_connection_acquire_duration_seconds_count 11.0
billing_db_query_duration_seconds_count{query="list_plans"} 0.0
billing_db_query_duration_seconds_count{query="find_entitlements"} 0.0
billing_db_query_duration_seconds_count{query="list_subscriptions"} 0.0
billing_db_query_duration_seconds_count{query="update_subscription"} 0.0
billing_db_query_duration_seconds_count{query="insert_subscription"} 0.0
billing_health_check_total{result="ok"} 8.0
billing_health_check_total{result="db_unavailable"} 0.0
billing_internal_reset_total 0.0
billing_migration_duration_seconds_count 1.0
billing_migration_failures_total 0.0
billing_active_subscriptions 0.0
billing_active_plans 0.0
```

## 3. Traffic and response codes

```text
$ curl -sS -w \\nHTTP\ %\{http_code\}\\n -X POST http://localhost:8097/internal/reset

HTTP 204

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n -X POST -H Content-Type:\ application/json -d \{\"plan_id\":\"10000000-0000-0000-0000-000000000002\"\,\"effective_on\":\"2026-03-01\"\} http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000001/plan-change
{"latest_plan":"10000000-0000-0000-0000-000000000002","latest_start":"2026-03-01","subscriptions":[{"plan_id":"10000000-0000-0000-0000-000000000001","starts_on":"2026-01-01","ends_on":"2026-02-28","status":"active"},{"plan_id":"10000000-0000-0000-0000-000000000002","starts_on":"2026-03-01","ends_on":null,"status":"active"}]}
HTTP 200

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n -X POST -H Content-Type:\ application/json -d \{\"plan_id\":\"10000000-0000-0000-0000-000000000099\"\,\"effective_on\":\"2026-04-01\"\} http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000001/plan-change
{"detail":"invalid plan change"}
HTTP 400

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n -X POST -H Content-Type:\ application/json -d \{\"plan_id\":\"10000000-0000-0000-0000-000000000002\"\,\"effective_on\":\"2026-03-01\"\} http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000001/plan-change
{"detail":"this plan change has already been requested"}
HTTP 409

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n -X POST -H Content-Type:\ application/json -d \{\"plan_id\":\"10000000-0000-0000-0000-000000000001\"\,\"effective_on\":\"2026-04-01\"\} http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000001/plan-change
{"latest_plan":"10000000-0000-0000-0000-000000000001","latest_start":"2026-04-01","subscriptions":[{"plan_id":"10000000-0000-0000-0000-000000000001","starts_on":"2026-01-01","ends_on":"2026-02-28","status":"active"},{"plan_id":"10000000-0000-0000-0000-000000000002","starts_on":"2026-03-01","ends_on":"2026-03-31","status":"active"},{"plan_id":"10000000-0000-0000-0000-000000000001","starts_on":"2026-04-01","ends_on":null,"status":"active"}]}
HTTP 200

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000001/entitlement\?on=2026-03-01
{"tenant_id":"00000000-0000-0000-0000-000000000001","plan_code":"GROWTH","tier":"growth","monthly_fee":"149.00","included_units":500,"subscription_status":"active","effective_on":"2026-03-01"}
HTTP 200

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000099/entitlement\?on=2026-03-01
{"detail":"entitlement not found"}
HTTP 404

```

## 4. Prometheus scrape target

```text
$ curl -fsS localhost:9090/api/v1/targets | jq (billing-service target)
{
  "labels": {
    "instance": "billing-service:8097",
    "job": "billing-service",
    "language": "python",
    "service": "billing-service",
    "tier": "backend"
  },
  "scrapeUrl": "http://billing-service:8097/metrics",
  "health": "up",
  "lastError": ""
}
```

## 5. Prometheus query and billing metrics after traffic

```text
$ curl -fsS "localhost:9090/api/v1/query?query=billing_plan_changes_total" | jq (nonzero series)
[
  {
    "labels": {
      "__name__": "billing_plan_changes_total",
      "direction": "upgrade",
      "instance": "billing-service:8097",
      "job": "billing-service",
      "language": "python",
      "result": "success",
      "service": "billing-service",
      "tier": "backend"
    },
    "value": [
      1797404318.505,
      "1"
    ]
  },
  {
    "labels": {
      "__name__": "billing_plan_changes_total",
      "direction": "downgrade",
      "instance": "billing-service:8097",
      "job": "billing-service",
      "language": "python",
      "result": "success",
      "service": "billing-service",
      "tier": "backend"
    },
    "value": [
      1797404318.505,
      "1"
    ]
  },
  {
    "labels": {
      "__name__": "billing_plan_changes_total",
      "direction": "lateral",
      "instance": "billing-service:8097",
      "job": "billing-service",
      "language": "python",
      "result": "invalid_plan",
      "service": "billing-service",
      "tier": "backend"
    },
    "value": [
      1797404318.505,
      "1"
    ]
  },
  {
    "labels": {
      "__name__": "billing_plan_changes_total",
      "direction": "lateral",
      "instance": "billing-service:8097",
      "job": "billing-service",
      "language": "python",
      "result": "duplicate",
      "service": "billing-service",
      "tier": "backend"
    },
    "value": [
      1797404318.505,
      "1"
    ]
  }
]
$ curl -fsS localhost:8097/metrics | rg (billing non-bucket series)
billing_plan_changes_total{direction="upgrade",result="success"} 1.0
billing_plan_changes_total{direction="downgrade",result="success"} 1.0
billing_plan_changes_total{direction="lateral",result="success"} 0.0
billing_plan_changes_total{direction="upgrade",result="invalid_plan"} 0.0
billing_plan_changes_total{direction="downgrade",result="invalid_plan"} 0.0
billing_plan_changes_total{direction="lateral",result="invalid_plan"} 1.0
billing_plan_changes_total{direction="upgrade",result="duplicate"} 0.0
billing_plan_changes_total{direction="downgrade",result="duplicate"} 0.0
billing_plan_changes_total{direction="lateral",result="duplicate"} 1.0
billing_plan_changes_total{direction="upgrade",result="error"} 0.0
billing_plan_changes_total{direction="downgrade",result="error"} 0.0
billing_plan_changes_total{direction="lateral",result="error"} 0.0
billing_plan_change_duration_seconds_count 4.0
billing_entitlement_lookups_total{result="found",subscription_status="active"} 1.0
billing_entitlement_lookups_total{result="found",subscription_status="suspended"} 0.0
billing_entitlement_lookups_total{result="found",subscription_status="cancelled"} 0.0
billing_entitlement_lookups_total{result="not_found",subscription_status="none"} 1.0
billing_entitlement_lookups_total{result="error",subscription_status="none"} 0.0
billing_entitlement_lookup_duration_seconds_count 2.0
billing_db_connections_opened_total 19.0
billing_db_connection_errors_total 0.0
billing_db_connection_acquire_duration_seconds_count 19.0
billing_db_query_duration_seconds_count{query="list_plans"} 4.0
billing_db_query_duration_seconds_count{query="find_entitlements"} 6.0
billing_db_query_duration_seconds_count{query="list_subscriptions"} 6.0
billing_db_query_duration_seconds_count{query="update_subscription"} 3.0
billing_db_query_duration_seconds_count{query="insert_subscription"} 4.0
billing_health_check_total{result="ok"} 9.0
billing_health_check_total{result="db_unavailable"} 0.0
billing_internal_reset_total 1.0
billing_migration_duration_seconds_count 1.0
billing_migration_failures_total 0.0
billing_active_subscriptions 0.0
billing_active_plans 0.0
```

## 6. Jaeger trace with a psycopg child span

The existing collector samples healthy traces at 10%, so additional successful entitlement traffic was sent after the counter snapshot.

```text
$ for i in {1..50}; do curl -fsS -o /dev/null -w "%{http_code}\n" http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000001/entitlement\?on=2026-03-01; done | sort | uniq -c
     50 200
$ curl -fsS "localhost:16686/api/traces?service=billing-service" | jq (successful entitlement request and its psycopg child)
{
  "traceID": "c72b14e9110c2ec45070490215dacaba",
  "service": "billing-service",
  "request": {
    "spanID": "73ad13c6333ac73b",
    "operationName": "GET /api/tenants/{tenant_id}/entitlement",
    "status": 200
  },
  "dbSpans": [
    {
      "spanID": "103e25e430969009",
      "operationName": "SELECT",
      "instrumentation": "opentelemetry.instrumentation.psycopg",
      "references": [
        {
          "refType": "CHILD_OF",
          "traceID": "c72b14e9110c2ec45070490215dacaba",
          "spanID": "73ad13c6333ac73b"
        }
      ]
    }
  ]
}
$ curl -fsS localhost:8097/metrics | rg "^billing_active_"
billing_active_subscriptions 8.0
billing_active_plans 3.0
```

## 7. Database outage, structured logs, and recovery

```text
$ curl -fsS localhost:8097/metrics | rg (DB errors, errors by endpoint)
billing_plan_changes_total{direction="upgrade",result="error"} 0.0
billing_plan_changes_total{direction="downgrade",result="error"} 0.0
billing_plan_changes_total{direction="lateral",result="error"} 0.0
billing_entitlement_lookups_total{result="error",subscription_status="none"} 0.0
billing_db_connection_errors_total 0.0
billing_health_check_total{result="db_unavailable"} 0.0
$ docker stop 96eb68c84f633947f5d6e34b68c570b5f4b2cb8f5b84a59f926e495b3dcfdf72
96eb68c84f633947f5d6e34b68c570b5f4b2cb8f5b84a59f926e495b3dcfdf72

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n http://localhost:8097/health
{"detail":"database unavailable"}
HTTP 503

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n -X POST -H Content-Type:\ application/json -d \{\"plan_id\":\"10000000-0000-0000-0000-000000000002\"\,\"effective_on\":\"2026-06-01\"\} http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000001/plan-change
Internal Server Error
HTTP 500

$ curl -sS -w \\nHTTP\ %\{http_code\}\\n http://localhost:8097/api/tenants/00000000-0000-0000-0000-000000000001/entitlement\?on=2026-03-01
Internal Server Error
HTTP 500

$ curl -fsS localhost:8097/metrics | rg (DB errors, errors by endpoint)
billing_plan_changes_total{direction="upgrade",result="error"} 0.0
billing_plan_changes_total{direction="downgrade",result="error"} 0.0
billing_plan_changes_total{direction="lateral",result="error"} 1.0
billing_entitlement_lookups_total{result="error",subscription_status="none"} 1.0
billing_db_connection_errors_total 3.0
billing_health_check_total{result="db_unavailable"} 1.0
$ docker compose -f docker-compose.infra.yml -f docker-compose.procs.yml logs --no-log-prefix billing-service | rg (structured billing events)
{"service": "billing-service", "tenant_id": "00000000-0000-0000-0000-000000000001", "plan_id": "10000000-0000-0000-0000-000000000002", "result": "success", "direction": "upgrade", "event": "plan_change", "level": "info", "timestamp": "2026-12-16T06:58:34.280110Z"}
{"service": "billing-service", "tenant_id": "00000000-0000-0000-0000-000000000001", "plan_id": "10000000-0000-0000-0000-000000000099", "result": "invalid_plan", "direction": "lateral", "event": "plan_change", "level": "info", "timestamp": "2026-12-16T06:58:34.297634Z"}
{"service": "billing-service", "tenant_id": "00000000-0000-0000-0000-000000000001", "plan_id": "10000000-0000-0000-0000-000000000002", "result": "duplicate", "direction": "lateral", "event": "plan_change", "level": "info", "timestamp": "2026-12-16T06:58:34.312954Z"}
{"service": "billing-service", "tenant_id": "00000000-0000-0000-0000-000000000001", "plan_id": "10000000-0000-0000-0000-000000000001", "result": "success", "direction": "downgrade", "event": "plan_change", "level": "info", "timestamp": "2026-12-16T06:58:34.329638Z"}
{"service": "billing-service", "error_type": "OperationalError", "event": "database_connection_failed", "level": "error", "timestamp": "2026-12-16T06:59:25.890142Z"}
{"service": "billing-service", "error_type": "OperationalError", "event": "database_connection_failed", "plan_id": "10000000-0000-0000-0000-000000000002", "tenant_id": "00000000-0000-0000-0000-000000000001", "level": "error", "timestamp": "2026-12-16T06:59:25.898206Z"}
{"service": "billing-service", "tenant_id": "00000000-0000-0000-0000-000000000001", "plan_id": "10000000-0000-0000-0000-000000000002", "result": "error", "direction": "lateral", "event": "plan_change", "level": "info", "timestamp": "2026-12-16T06:59:25.898343Z"}
{"service": "billing-service", "error_type": "OperationalError", "event": "database_connection_failed", "tenant_id": "00000000-0000-0000-0000-000000000001", "level": "error", "timestamp": "2026-12-16T06:59:25.912031Z"}
$ docker start 96eb68c84f633947f5d6e34b68c570b5f4b2cb8f5b84a59f926e495b3dcfdf72
96eb68c84f633947f5d6e34b68c570b5f4b2cb8f5b84a59f926e495b3dcfdf72

$ curl -fsS -w \\nHTTP\ %\{http_code\}\\n http://localhost:8097/health
{"status":"healthy","service":"billing-service"}
HTTP 200

```

## 8. Collector health

```text
$ curl -si localhost:13133
HTTP/1.1 200 OK
Content-Type: application/json
Date: Wed, 16 Dec 2026 06:59:27 GMT
Content-Length: 99

{"status":"Server available","upSince":"2026-12-16T06:57:56.481698225Z","uptime":"1m30.763720597s"}
```

## Prometheus configuration validation

```text
$ docker run --rm -v /home/ubuntu/repos/otterworks/observability/prometheus:/etc/prometheus:ro --entrypoint promtool prom/prometheus:v2.51.0 check config /etc/prometheus/prometheus.yml
Checking /etc/prometheus/prometheus.yml
  SUCCESS: 3 rule files found
 SUCCESS: /etc/prometheus/prometheus.yml is valid prometheus config file syntax

Checking /etc/prometheus/alerts.yml
  SUCCESS: 19 rules found

Checking /etc/prometheus/recording_rules.yml
  SUCCESS: 18 rules found

Checking /etc/prometheus/incident_alerts.yml
  SUCCESS: 6 rules found


```
