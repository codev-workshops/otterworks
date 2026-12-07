.PHONY: help infra-up infra-down up down build test test-coverage test-api-flows test-api-flows-collect lint deploy-dev teardown-dev seed wait-for-db security-scan test-report build-report testdata-validate testdata-clean testdata-setup-schema batch-usage-rollup batch-usage-rollup-seed dev-backend dev-web dev-admin dev-android dev-electron workbench-up workbench-down dast-list dast-scan dast-verify dast-baseline dast-zap procs-validate procs-up procs-down procs-record procs-list procs-parity procs-rules-gate insurance-up insurance-down insurance-test deps-inventory deps-gate deps-command deps-transcript deps-transcript-baseline deps-tests deps-record dast-coverage dast-routes dast-test eq-list eq-gate eq-baseline eq-verify eq-exploit eq-exploit-refactored eq-tests eq-record demo-up demo-migrate demo-destroy demo-verify-clean demo-reaper incident-up incident-down incident-arm incident-disarm incident-status incident-verify incident-load incident-seed incident-simulate incident-fingerprint incident-record incident-reset-fixture incident-chart-sync incident-chart-check arm disarm lp-up lp-replay lp-status lp-reset lp-down lp-verify-clean lp-ec2-up lp-ec2-status lp-ec2-replay lp-ec2-down lp-ec2-verify-clean lp-deploy lp-break lp-heal lp-page-status lp-local-up lp-local-identity lp-local-replay lp-local-reset lp-local-down lp-local-verify-clean

SHELL := /bin/bash

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-20s\033[0m %s\n", $$1, $$2}'

PROCS_COMPOSE = docker compose -f docker-compose.procs.yml -p otterworks-procs-$(NS)
PROCS_UV = uv run --with psycopg[binary]==3.2.9 --with pyyaml==6.0.2
PROCS_PORT_OFFSET = $(shell if command -v python3 >/dev/null 2>&1 && test -n "$(NS)"; then python3 -c "import zlib; print(zlib.crc32('$(NS)'.encode()) % 1000)"; fi)
PROCS_DB_PORT = $(shell test -n "$(PROCS_PORT_OFFSET)" && python3 -c "print(55432 + $(PROCS_PORT_OFFSET))")
PROCS_APP_PORT = $(shell test -n "$(PROCS_PORT_OFFSET)" && python3 -c "print(8096 + $(PROCS_PORT_OFFSET))")
PROCS_TARGET_DB_PORT = $(shell test -n "$(PROCS_PORT_OFFSET)" && python3 -c "print(56432 + $(PROCS_PORT_OFFSET))")
PROCS_TARGET_PORT = $(shell test -n "$(PROCS_PORT_OFFSET)" && python3 -c "print(12096 + $(PROCS_PORT_OFFSET))")
PROCS_ENV = NS=$(NS) PROCS_DB_PORT=$(PROCS_DB_PORT) PROCS_APP_PORT=$(PROCS_APP_PORT) PROCS_TARGET_DB_PORT=$(PROCS_TARGET_DB_PORT) PROCS_TARGET_PORT=$(PROCS_TARGET_PORT)

procs-validate:
	@test -n "$(NS)" || (echo "NS is required, e.g. make procs-up NS=dev" >&2; exit 2)
	@command -v python3 >/dev/null 2>&1 || (echo "python3 is required for namespace port derivation" >&2; exit 2)
	@test -n "$(PROCS_PORT_OFFSET)" || (echo "could not derive namespace port offset" >&2; exit 2)

procs-up: procs-validate ## Start the legacy billing stored-procedure stack (NS=<namespace>)
	$(PROCS_ENV) $(PROCS_COMPOSE) up -d --build --wait

procs-down: procs-validate ## Stop the legacy billing stored-procedure stack (NS=<namespace>)
	$(PROCS_ENV) $(PROCS_COMPOSE) down -v

procs-record: procs-validate ## Record legacy billing transcripts (NS=<namespace>, MODULE and OUTPUT_DIR optional)
	$(PROCS_ENV) DB_NAME=billing_$(NS) DB_PORT=$(PROCS_DB_PORT) $(PROCS_UV) procs/harness/record.py $(if $(MODULE),--module $(MODULE),) $(if $(OUTPUT_DIR),--output-dir $(OUTPUT_DIR),) $(if $(ALLOW_RERECORD),--allow-rerecord,) $(if $(RERECORD_REASON),--rerecord-reason $(RERECORD_REASON),)

procs-list: ## List stored-procedure modules and scenarios
	$(PROCS_UV) procs/harness/list.py $(if $(MODULE),--module $(MODULE),)

procs-parity: procs-validate ## Replay extracted billing scenarios (NS=<namespace>, MODULE and SCENARIO optional)
	$(PROCS_ENV) BILLING_SVC_URL=$${BILLING_SVC_URL:-http://localhost:$(PROCS_TARGET_PORT)} $(PROCS_UV) procs/harness/replay.py $(if $(MODULE),--module $(MODULE),) $(if $(SCENARIO),--scenario $(SCENARIO),)

procs-rules-gate: ## Validate the approved HITL rule ledger (MODULE=<module> or ALL=1)
	@test -n "$(MODULE)$(ALL)" || (echo "MODULE or ALL=1 is required" >&2; exit 2)
	uv run --with pyyaml==6.0.2 procs/harness/rules_gate.py $(if $(ALL),--all,--module $(MODULE))

# --- Industry Solutions: insurance Commission Pay (Oracle) ---

INSURANCE_COMPOSE = docker compose -f docker-compose.insurance.yml -p otterworks-insurance-$(NS)
INSURANCE_DB_PORT = $(shell test -n "$(PROCS_PORT_OFFSET)" && python3 -c "print(51521 + $(PROCS_PORT_OFFSET))")
INSURANCE_ENV = NS=$(NS) INSURANCE_DB_PORT=$(INSURANCE_DB_PORT)
INSURANCE_SQLPLUS = docker exec -i otterworks-insurance-$(NS)-insurance-oracle-1 sqlplus -s

insurance-up: procs-validate ## Start the Oracle insurance Commission Pay fixture (NS=<namespace>)
	$(INSURANCE_ENV) $(INSURANCE_COMPOSE) up -d --wait --wait-timeout 900

insurance-down: procs-validate ## Stop the Oracle insurance fixture and drop its data (NS=<namespace>)
	$(INSURANCE_ENV) $(INSURANCE_COMPOSE) down -v

insurance-test: procs-validate ## Run the Commission Pay OLTP + OLAP test suites (NS=<namespace>)
	$(INSURANCE_SQLPLUS) commission_pay/commission_pay@localhost:1521/FREEPDB1 @/opt/oracle/scripts/insurance/tests/run_tests.sql
	$(INSURANCE_SQLPLUS) commission_dw/commission_dw@localhost:1521/FREEPDB1 @/opt/oracle/scripts/insurance/tests/run_olap_tests.sql

# --- Local Development ---

infra-up: ## Start local infrastructure (Postgres, Redis, LocalStack, MeiliSearch)
	docker compose -f docker-compose.infra.yml up -d

infra-down: ## Stop local infrastructure
	docker compose -f docker-compose.infra.yml down

up: ## Start all services (add seed=1 to seed after start)
	docker compose -f docker-compose.infra.yml -f docker-compose.yml up -d --build
 ifdef seed
	@$(MAKE) --no-print-directory wait-for-db seed
 endif

down: ## Stop all application services
	docker compose -f docker-compose.infra.yml -f docker-compose.yml down

build: ## Build all service images
	docker compose -f docker-compose.infra.yml -f docker-compose.yml build

seed: ## Seed development data (services must be running)
	uv run scripts/seed.py

wait-for-db: ## Wait for Postgres to accept connections
	@echo "Waiting for Postgres to be healthy..."
	@for i in $$(seq 1 30); do \
		docker exec otterworks-postgres pg_isready -q 2>/dev/null && exit 0; \
		sleep 1; \
	done; echo "Timed out waiting for Postgres" && exit 1

logs: ## Tail logs for all services
	docker compose -f docker-compose.infra.yml -f docker-compose.yml logs -f

# --- App Dev Targets ---
# One-command startup for each frontend app, running from source against the
# Dockerized backend. The compose web-app/admin-dashboard containers are stopped
# where they would clash with the dev servers on ports 3000/4200.

COMPOSE := docker compose -f docker-compose.infra.yml -f docker-compose.yml
# Collab websocket as exposed by docker-compose (host port 8084); source builds
# otherwise default to :8085, which only matches the k8s dev environment.
COLLAB_WS_URL := ws://localhost:8084

dev-backend: ## Start the Dockerized backend (all services except the frontend containers)
	$(COMPOSE) up -d $$($(COMPOSE) config --services | grep -vE '^(web-app|admin-dashboard)$$')
	@echo "Backend up - API gateway on http://localhost:8080 (fresh DB? run: make seed)"

dev-web: dev-backend ## Start the client-app web dev server (HMR) on :3000
	@$(COMPOSE) stop web-app 2>/dev/null || true
	cd frontend/client-app && { [ -d node_modules ] || npm ci; } && \
		VITE_COLLAB_WS_URL=$(COLLAB_WS_URL) npm run dev

dev-admin: dev-backend ## Start the admin dashboard dev server (HMR) on :4200
	@$(COMPOSE) stop admin-dashboard 2>/dev/null || true
	cd frontend/admin-dashboard && { [ -d node_modules ] || npm ci; } && npm start

workbench-up: ## Build and start the Workbench container on :3002
	$(COMPOSE) up -d --build --no-deps workbench
	@echo "Workbench running at http://localhost:3002/"

workbench-down: ## Stop and remove the Workbench container
	$(COMPOSE) stop workbench && $(COMPOSE) rm -f workbench

dev-android: dev-backend ## Build the web bundle and run the Android app on an emulator/device
	cd frontend/client-app && { [ -d node_modules ] || npm ci; } && \
		VITE_COLLAB_WS_URL=ws://10.0.2.2:8084 npm run build && \
		npx cap sync android && npx cap run android

dev-electron: dev-backend ## Build the web bundle and launch the Electron desktop app
	cd frontend/client-app && { [ -d node_modules ] || npm ci; } && \
		VITE_COLLAB_WS_URL=$(COLLAB_WS_URL) npm run build
	cd frontend/client-app/desktop && { [ -d node_modules ] || npm ci; } && npm start

# --- Per-Service Builds ---

build-gateway: ## Build API Gateway
	cd services/api-gateway && go build -o bin/server ./cmd/server

build-auth: ## Build Auth Service
	cd services/auth-service && ./gradlew bootJar

build-file: ## Build File Service
	cd services/file-service && cargo build --release

build-document: ## Build Document Service
	cd services/document-service && pip install -e .

build-collab: ## Build Collaboration Service
	cd services/collab-service && npm run build

build-notification: ## Build Notification Service
	cd services/notification-service && ./gradlew build

build-search: ## Build Search Service
	cd services/search-service && pip install -e .

build-analytics: ## Build Analytics Service
	cd services/analytics-service && sbt compile

build-admin: ## Build Admin Service
	cd services/admin-service && bundle install

build-audit: ## Build Audit Service
	cd services/audit-service && dotnet build

build-web: ## Build Web Frontend
	cd frontend/web-app && npm run build

build-admin-dash: ## Build Admin Dashboard
	cd frontend/admin-dashboard && npm run build

# --- Testing ---

test: ## Run tests for all services
	@echo "=== API Gateway (Go) ===" && cd services/api-gateway && go test ./...
	@echo "=== Auth Service (Java) ===" && cd services/auth-service && ./gradlew test
	@echo "=== File Service (Rust) ===" && cd services/file-service && cargo test
	@echo "=== Document Service (Python) ===" && cd services/document-service && pytest
	@echo "=== Collab Service (Node.js) ===" && cd services/collab-service && npm test
	@echo "=== Notification Service (Kotlin) ===" && cd services/notification-service && ./gradlew test
	@echo "=== Search Service (Python) ===" && cd services/search-service && pytest
	@echo "=== Analytics Service (Scala) ===" && cd services/analytics-service && sbt test
	@echo "=== Admin Service (Ruby) ===" && cd services/admin-service && bundle exec rspec
	@echo "=== Audit Service (C#) ===" && cd services/audit-service && dotnet test
	@echo "=== Web Frontend ===" && cd frontend/web-app && npm test
	@echo "=== Admin Dashboard ===" && cd frontend/admin-dashboard && npm test

test-coverage: ## Run tests with coverage for all services
	@echo "=== Document Service ===" && cd services/document-service && pytest --cov=app --cov-report=term-missing || true
	@echo "=== Search Service ===" && cd services/search-service && pytest --cov=app --cov-report=term-missing || true
	@echo "=== Collab Service ===" && cd services/collab-service && npm test -- --coverage || true
	@echo "=== API Gateway ===" && cd services/api-gateway && go test -cover ./... || true
	@echo "=== Admin Service ===" && cd services/admin-service && bundle exec rspec --format documentation || true
	@echo "=== Auth Service ===" && cd services/auth-service && ./gradlew test jacocoTestReport || true
	@echo "=== File Service ===" && cd services/file-service && cargo test 2>&1 | tail -5 || true

test-api-flows: ## Run black-box API flow tests against the local API gateway
	UV_PROJECT_ENVIRONMENT=.venv uv run python -m pytest tests/api

test-api-flows-collect: ## Collect black-box API flow tests without running them
	UV_PROJECT_ENVIRONMENT=.venv uv run python -m pytest tests/api --collect-only -q

lint: ## Lint all services
	@echo "=== API Gateway ===" && cd services/api-gateway && golangci-lint run
	@echo "=== Auth Service ===" && cd services/auth-service && ./gradlew spotlessCheck
	@echo "=== File Service ===" && cd services/file-service && cargo clippy -- -D warnings
	@echo "=== Document Service ===" && cd services/document-service && ruff check .
	@echo "=== Collab Service ===" && cd services/collab-service && npm run lint
	@echo "=== Search Service ===" && cd services/search-service && ruff check .
	@echo "=== Web Frontend ===" && cd frontend/web-app && npm run lint
	@echo "=== Admin Dashboard ===" && cd frontend/admin-dashboard && npm run lint

# --- Synthetic Test Data ---

# Guard: NS must be alphanumeric/underscore only (prevents SQL injection)
define validate_ns
$(if $(filter ok,$(shell echo '$(NS)' | grep -qE '^[A-Za-z0-9_]+$$' && echo ok)),,$(error NS must contain only letters, digits, and underscores))
endef

testdata-validate: ## Validate generated test data (NS=<namespace>, CRITERIA=<file>)
ifndef NS
	$(error NS is required, e.g. make testdata-validate NS=dev)
endif
	$(call validate_ns)
	uv run testdata/harness/validate.py --ns $(NS) $(if $(CRITERIA),--criteria $(CRITERIA),)

testdata-clean: ## Drop a test-data namespace schema (NS=<namespace>)
ifndef NS
	$(error NS is required, e.g. make testdata-clean NS=dev)
endif
	$(call validate_ns)
	@echo "Dropping schema otterworks_$(NS)..."
	PGPASSWORD=$${DB_PASSWORD:-otterworks_dev} psql \
		-h $${DB_HOST:-localhost} -p $${DB_PORT:-5432} \
		-U $${DB_USER:-otterworks} -d $${DB_NAME:-otterworks} \
		-c "DROP SCHEMA IF EXISTS otterworks_$(NS) CASCADE;"
	@echo "Done."

testdata-setup-schema: ## Create a namespaced schema (NS=<namespace>)
ifndef NS
	$(error NS is required, e.g. make testdata-setup-schema NS=dev)
endif
	$(call validate_ns)
	@echo "Creating schema otterworks_$(NS)..."
	PGPASSWORD=$${DB_PASSWORD:-otterworks_dev} psql \
		-h $${DB_HOST:-localhost} -p $${DB_PORT:-5432} \
		-U $${DB_USER:-otterworks} -d $${DB_NAME:-otterworks} \
		-f testdata/harness/create_schema.sql \
		-v ns=$(NS)
	@echo "Done."

# --- Infrastructure ---

tf-init: ## Initialize Terraform
	cd infrastructure/terraform && terraform init

tf-plan: ## Plan Terraform changes
	cd infrastructure/terraform && terraform plan -var-file=environments/dev.tfvars

tf-apply: ## Apply Terraform changes
	cd infrastructure/terraform && terraform apply -var-file=environments/dev.tfvars -auto-approve

tf-destroy: ## Destroy Terraform resources
	cd infrastructure/terraform && terraform destroy -var-file=environments/dev.tfvars -auto-approve

deploy-dev: ## Deploy all services to dev EKS
	./scripts/deploy-dev.sh

teardown-dev: ## Tear down dev environment
	./scripts/teardown-dev.sh

# --- Security ---

security-scan: ## Run security scans across all services
	@echo "=== Trivy Filesystem Scan ==="
	trivy fs --config security/scanning/trivy-config.yaml . || true
	@echo ""
	@echo "=== Node.js Audit (collab-service) ==="
	cd services/collab-service && npm audit 2>/dev/null || true
	@echo ""
	@echo "=== Python Audit (search-service) ==="
	cd services/search-service && pip-audit -r requirements.txt 2>/dev/null || true
	@echo ""
	@echo "=== Ruby Audit (admin-service) ==="
	cd services/admin-service && bundle-audit check 2>/dev/null || true
	@echo ""
	@echo "=== Report Service (skipped - legacy) ==="

# --- Dynamic Application Security Testing (DAST) ---
#
# DAST attacks the *running* application through the API gateway. TARGET can be
# the local stack (default), a tenant URL, or a preview environment.

DAST_TARGET ?= http://localhost:8080
# Each script declares its own dependencies (PEP 723), so `uv run` needs no --with.
# Note that make reports 2 for any failed recipe: to act on the harness's own exit
# codes (1 findings, 2 nothing tested, 3 no verdict), call security/dast/run.sh.
DAST := uv run security/dast/harness/dast_scan.py
DAST_COVERAGE := uv run security/dast/harness/dast_coverage.py

dast-list: ## List the registered DAST attack probes
	$(DAST) --list

dast-scan: ## Run the DAST suite against a running app (DAST_TARGET=<url>), gated by the baseline
	$(DAST) --target $(DAST_TARGET) $(if $(FAIL_ON),--fail-on $(FAIL_ON),)

dast-verify: ## Prove one finding is remediated (FINDING=<id> DAST_TARGET=<url>); baseline is ignored
ifndef FINDING
	$(error FINDING is required, e.g. make dast-verify FINDING=DAST-MISSING-SECURITY-HEADERS)
endif
	$(DAST) --target $(DAST_TARGET) --only $(FINDING) --no-baseline --fail-on info

dast-routes: ## List the edge-reachable routes read from the services' source
	uv run security/dast/harness/route_inventory.py

dast-coverage: ## Fail if a route the gateway proxies was never attacked by the last scan
	$(DAST_COVERAGE)

dast-test: ## Unit-test the harness itself (route extraction, coverage gate, perimeter verdicts)
	uv run --python '>=3.11' --with pytest --with httpx --with pyyaml --with tabulate \
		python -m pytest security/dast/harness/tests -q

dast-baseline: ## Record current findings as accepted (REASON="...")
	$(DAST) --target $(DAST_TARGET) --reason "$${REASON:-recorded by make dast-baseline}" --update-baseline

dast-zap: ## Run the OWASP ZAP baseline sweep and merge it into the DAST report
	@mkdir -p security/dast/reports
# ZAP writes its report *and* its generated automation plan into its working
# directory, and the image runs as uid 1000 while a CI runner is 1001 (running the
# container as the host uid instead is not an option: ZAP needs /home/zap, which
# only exists for uid 1000). Rather than open up a host directory, the working
# directory is a throwaway docker volume chowned to the image's uid from inside a
# container, so nothing on the host is ever writable by another local user. The
# rule file goes in read-only, and the report is read back out through the volume.
# The stale report is removed first, so "a report exists" can only mean this run
# produced one.
	@rm -f security/dast/reports/zap-report.json
	@set -e; \
	vol="dast-zap-$$$$"; \
	trap 'docker volume rm -f "$$vol" >/dev/null 2>&1' EXIT INT TERM; \
	docker volume create "$$vol" >/dev/null; \
	docker run --rm --user 0 -v "$$vol:/zap/wrk" \
		ghcr.io/zaproxy/zaproxy:stable chown 1000:1000 /zap/wrk; \
	docker run --rm --network host \
		-v "$$vol:/zap/wrk" \
		-v "$(CURDIR)/security/dast/zap/zap-baseline.conf:/zap/wrk/zap-baseline.conf:ro" \
		ghcr.io/zaproxy/zaproxy:stable zap-baseline.py \
		-t $(DAST_TARGET) -c zap-baseline.conf -J zap-report.json -I || true; \
	docker run --rm --user 0 -v "$$vol:/zap/wrk" ghcr.io/zaproxy/zaproxy:stable \
		sh -c 'cat /zap/wrk/zap-report.json 2>/dev/null' \
		> security/dast/reports/zap-report.json || true; \
	[ -s security/dast/reports/zap-report.json ] || rm -f security/dast/reports/zap-report.json
# A ZAP failure must not cost the probe suite: the sweep still reports, without it.
	@if [ -f security/dast/reports/zap-report.json ]; then \
		$(DAST) --target $(DAST_TARGET) --zap-report security/dast/reports/zap-report.json; \
	else \
		echo "::warning::ZAP produced no report (see the log above); the passive sweep is"\
		     "missing from this run. Running the probe suite on its own."; \
		$(DAST) --target $(DAST_TARGET); \
	fi

# --- Dependency CVE remediation ---
#
# The advisory (security/deps/advisory.yaml) names the artifact and its vulnerable
# range; modules.yaml registers every JVM module so the blast radius cannot be
# partial. Reports land in security/deps/reports/ (git-ignored: collect them as CI
# artifacts and paste the summary into the PR).

DEPS := uv run --with pyyaml==6.0.2 --with tabulate==0.10.0 security/deps/harness/deps_check.py

deps-inventory: ## Report the blast radius of the advisory across every JVM module
	$(DEPS) inventory

deps-gate: ## Fail if the vulnerable version is still reachable from any dependency tree
	$(DEPS) gate

deps-command: ## Print the harness invocation, for callers that need its exact exit code
	@echo '$(DEPS)'

deps-tests: ## Build and run every affected module's own suite (MODULE=<id> optional)
	$(DEPS) tests $(if $(MODULE),--module $(MODULE),)

deps-transcript: ## Grade interpolation behavior after remediation (MODULE=<id> optional)
	$(DEPS) transcript --stage remediated $(if $(MODULE),--module $(MODULE),)

deps-transcript-baseline: ## Prove the recorded before-state still reproduces (MODULE=<id> optional)
	$(DEPS) transcript --stage baseline $(if $(MODULE),--module $(MODULE),)

deps-record: ## Record the transcripts as the reference evidence (REASON="..." required)
	@test -n "$(REASON)" || (echo 'REASON is required, e.g. make deps-record REASON="baseline on commons-text 1.9"' >&2; exit 2)
	$(DEPS) transcript --record --reason "$(REASON)" $(if $(MODULE),--module $(MODULE),) $(if $(ALLOW_RERECORD),--allow-rerecord,)

test-report: ## Run report-service tests only
	cd services/report-service && mvn test

build-report: ## Build report-service
	cd services/report-service && mvn package -DskipTests

# --- Batch jobs (legacy scheduled processing) ---

batch-usage-rollup: ## Run the nightly usage-rollup batch job locally (OUT=<path> optional)
	ROLLUP_OUTPUT=$${OUT:-rollup-output.json} scripts/run-usage-rollup.sh

batch-usage-rollup-seed: ## Regenerate the deterministic usage-rollup seed events
	cd services/analytics-service && python3 scripts/generate_seed_events.py

# --- Functional-equivalence gate for source-level security refactors ---
#
# security/equivalence/findings.yaml registers each finding (subject class,
# methods, secure pattern) and each module's emit/test commands. The recorded
# before-state lives in security/equivalence/expected/ and is fingerprinted
# against the cases, the seed, the emitter and the subject sources. Reports land
# in security/equivalence/reports/ (git-ignored: collect them as CI artifacts and
# paste the summary into the PR).

EQ := uv run --with pyyaml==6.0.2 --with tabulate==0.10.0 --with defusedxml==0.7.1 security/equivalence/harness/equivalence_check.py

eq-list: ## List the registered findings and the state of their recorded evidence
	$(EQ) list

eq-gate: ## Grade every finding against its recorded evidence, before-state or refactored
	$(EQ) grade --stage auto $(if $(FINDING),--finding $(FINDING),)

eq-baseline: ## Prove the recorded before-state still reproduces (FINDING=<id> optional)
	$(EQ) grade --stage baseline $(if $(FINDING),--finding $(FINDING),)

eq-verify: ## Grade a refactor: contract cases unchanged, attacks neutralised (FINDING=<id> optional)
	$(EQ) grade --stage remediated $(if $(FINDING),--finding $(FINDING),)

eq-exploit: ## Report whether the attack cases still fire, ignoring the recording
	$(EQ) exploit $(if $(FINDING),--finding $(FINDING),)

eq-exploit-refactored: ## Require a closed exploit verdict from every finding whose subject changed
	$(EQ) exploit --refactored-only $(if $(FINDING),--finding $(FINDING),)

eq-tests: ## Run the affected module's own suite against the recorded pass list
	$(EQ) tests $(if $(FINDING),--finding $(FINDING),)

eq-record: ## Record the before-state as the reference evidence (REASON="..." required)
	@test -n "$(REASON)" || (echo 'REASON is required, e.g. make eq-record REASON="baseline before OW-SEC-401 refactor"' >&2; exit 2)
	$(EQ) record --reason "$(REASON)" $(if $(FINDING),--finding $(FINDING),) $(if $(ALLOW_RERECORD),--allow-rerecord,)

# ---------------------------------------------------------------------------
# Legacy data migration demo (Db2 on EKS -> Azure SQL), ops unit.
# Token NS=<run>-<before|after> (e.g. d24-before); see migration/CONTRACTS.md §12
# and docs/demos/legacy-data-migration.md. DRY_RUN=1 prints commands only.
# ---------------------------------------------------------------------------
DEMO_NS_RE = ^[a-z][a-z0-9]{1,11}-(before|after)$$
define demo_require_ns
	@test -n "$(NS)" || (echo 'NS is required, e.g. make $(1) NS=d24-after' >&2; exit 2)
	@echo "$(NS)" | grep -Eq '$(DEMO_NS_RE)' || (echo "NS='$(NS)' must match $(DEMO_NS_RE) and never main" >&2; exit 2)
endef

demo-up: ## Deploy one demo namespace: tenant + Db2 seed (+ Azure when overlay azure: true). NS=<token> [TTL=72h IMAGE_TAG=..]
	$(call demo_require_ns,demo-up)
	./scripts/deploy-demo.sh up $(NS) $(if $(TTL),--ttl $(TTL),) $(if $(IMAGE_TAG),--image-tag $(IMAGE_TAG),) $(if $(HOST_SUFFIX),--host-suffix $(HOST_SUFFIX),) $(if $(filter 1,$(DRY_RUN)),--dry-run,)

demo-migrate: ## Run the staged migration Jobs for NS=<token> RUN_ID=<id>; streams logs, copies report to .demo/<token>/<run_id>/
	$(call demo_require_ns,demo-migrate)
	@test -n "$(RUN_ID)" || (echo 'RUN_ID is required, e.g. make demo-migrate NS=d24-after RUN_ID=$(shell date -u +r%Y%m%d%H%M%S)' >&2; exit 2)
	@bash -c 'set -euo pipefail; source scripts/lib/demo-common.sh; start_transcript "$(NS)" "migrate-$(RUN_ID)"; demo_migrate "$(NS)" "$(RUN_ID)"'

demo-destroy: ## Destroy everything for NS=<token> (Azure + Helm + tenant + S3 + demo-aws) and verify nothing tagged remains
	$(call demo_require_ns,demo-destroy)
	./scripts/demo-destroy.sh $(NS) $(if $(filter 1,$(DRY_RUN)),--dry-run,)

demo-verify-clean: ## Exit 0 iff no AWS/Azure resource tagged namespace=NS and no otterworks-NS namespace remain
	$(call demo_require_ns,demo-verify-clean)
	./scripts/demo-destroy.sh verify $(NS)

demo-reaper: ## Report (default) or destroy (APPLY=1) expired demo namespaces across AWS, Azure and the cluster
	./scripts/demo-reaper.sh $(if $(filter 1,$(APPLY)),--apply,--dry-run)

# --- Incident responder (see incident/README.md and .agents/skills/incident-responder) ---
INCIDENT = uv run incident/incident.py
INCIDENT_COMPOSE = docker compose -f docker-compose.yml -f docker-compose.infra.yml -f docker-compose.incident.yml

INCIDENT_SERVICES = postgres redis localstack otel-collector jaeger prometheus grafana alertmanager alert-sink document-service
# UI=1 also builds the gateway + web front end so the slowness can be shown in the browser.
ifdef UI
INCIDENT_SERVICES += auth-service api-gateway web-app
endif

# GRAFANA_CLOUD=1 also ships document-service logs to Grafana Cloud Loki and enables Sentry
# (needs GRAFANA_LOKI_HOST, GRAFANA_LOKI_USER, GRAFANA_LOKI_WRITE_TOKEN; SENTRY_DSN optional).
ifdef GRAFANA_CLOUD
INCIDENT_COMPOSE += -f docker-compose.grafana-cloud.yml
INCIDENT_SERVICES += fluent-bit-loki
# incident.py recreates document-service itself; give it the same file list.
export INCIDENT_COMPOSE
endif

incident-up: ## Start document-service + observability + Alertmanager for the incident demo (UI=1 adds gateway/web-app)
	$(INCIDENT_COMPOSE) up -d --build $(INCIDENT_SERVICES)

incident-down: ## Stop the incident demo stack (keeps volumes)
	$(INCIDENT_COMPOSE) --profile double-run down

incident-arm: ## Plant one scenario and start deterministic load (SCENARIO=n-plus-one|log-flood|cache-leak|double-run)
ifndef SCENARIO
	$(error SCENARIO is required, e.g. make incident-arm SCENARIO=n-plus-one)
endif
	$(INCIDENT) arm $(SCENARIO)

incident-disarm: ## Reverse whatever is armed: stop load, clear flags, restore replicas/logs
	$(INCIDENT) disarm

arm: incident-arm ## Alias: make arm SCENARIO=<name>
disarm: incident-disarm ## Alias: make disarm

incident-status: ## Firing alerts and the current numbers behind them
	$(INCIDENT) status

incident-verify: ## Fail-closed gate (SCENARIO=<name> EXPECT=before|after)
ifndef SCENARIO
	$(error SCENARIO is required, e.g. make incident-verify SCENARIO=n-plus-one EXPECT=before)
endif
	$(INCIDENT) verify $(SCENARIO) --expect $(or $(EXPECT),before) $(if $(SOAK),--soak $(SOAK),)

incident-load: ## Run a scenario's load profile in the foreground (SCENARIO=<name> [DURATION=s])
ifndef SCENARIO
	$(error SCENARIO is required, e.g. make incident-load SCENARIO=n-plus-one DURATION=120)
endif
	$(INCIDENT) load $(SCENARIO) $(if $(DURATION),--duration $(DURATION),)

incident-seed: ## Create the deterministic fixture dataset (idempotent)
	$(INCIDENT) seed

incident-reset-fixture: ## Delete the fixture owner's documents so the next seed starts clean
	$(INCIDENT) reset-fixture

incident-simulate: ## Print the exact alert payload the Devin Automation webhook received (RECEIVER=devin|slack)
	$(INCIDENT) simulate-alert --receiver $(or $(RECEIVER),devin)

incident-chart-sync: ## Copy incident alert rules + dashboard into the document-service chart
	scripts/sync-incident-chart-files.sh

incident-chart-check: ## Fail if the chart's incident rules/dashboard differ from observability/
	scripts/sync-incident-chart-files.sh --check

incident-fingerprint: ## Compare fixture/source fingerprints with incident/expected.yaml (exit 2 on drift)
	$(INCIDENT) fingerprint

incident-record: ## Re-pin incident/expected.yaml (REASON="..." required, audited)
	@test -n "$(REASON)" || (echo 'REASON is required, e.g. make incident-record REASON="baseline before n-plus-one fix"' >&2; exit 2)
	$(INCIDENT) record --reason "$(REASON)"

# --- AWS cloud worker (see cloudworker/README.md) ---
CW = $(if $(PAGE),CW_PAGE=$(PAGE) ,)cloudworker/cw.sh
CW_FAULT_ARG = $(if $(FAULT),--fault $(FAULT),)
.PHONY: cw-up cw-apply cw-credentials cw-arm cw-status cw-verify cw-simulate cw-quiet cw-disarm cw-reset cw-teardown cw-trail

cw-up: ## Provision the cloud-worker infra, map the Devin roles, wire the tenant, smoke test
	$(CW) up

cw-apply: ## Re-render the cloud-worker tenant eventing config from eventing.env
	$(CW) apply

cw-credentials: ## Rotate the devin-cw-reader access key into cloudworker/.state/
	$(CW) credentials

cw-arm: ## Plant a fault and publish six file_shared events (FAULT=table|parser, default table; PAGE=0 keeps the EventBridge rule as is)
	$(CW) arm $(CW_FAULT_ARG)

cw-status: ## Tenant pods, live vs git table, image, queue depths, alarm, rule, helm history (JSON=1 for JSON)
	$(CW) status $(if $(JSON),--json,)

cw-verify: ## Fail-closed gate for the cloud-worker demo (EXPECT=before|after, FAULT=table|parser for before)
ifndef EXPECT
	$(error EXPECT is required, e.g. make cw-verify EXPECT=before)
endif
	$(CW) verify $(EXPECT) $(CW_FAULT_ARG)

cw-simulate: ## Publish file_shared events to the cloud-worker topic (COUNT=n, default 1)
	$(CW) simulate --count $(or $(COUNT),1)

cw-quiet: ## Disable the DLQ alarm actions for a while (MINUTES=n, default 10)
	$(CW) quiet $(or $(MINUTES),10)

cw-disarm: ## Restore the config and image, purge both queues, reset the alarm (PAGE=0 keeps the rule as is)
	$(CW) disarm

cw-reset: ## Disarm, close demo-cw-* PRs and branches, drop cw-* tenants, re-plant the drift (SCOPE=run, PAGE=0)
	$(CW) reset $(if $(SCOPE),--scope $(SCOPE),)

cw-teardown: ## Reset, unmap the roles, delete RBAC and keys, destroy the cloud-worker infra
	$(CW) teardown

cw-trail: ## CloudTrail events from devin-cw-* identities in the last two hours
	$(CW) trail

# legacy-portal-serverless: Terraform root infrastructure/terraform/legacy-portal-serverless, one state per run token.
# Transcripts go to .demo/legacy-portal/<token>/. See docs/aws-legacy-portal/README.md.
# LP_ATTACH_BUILDER_POLICY=false skips the shared builder role lookup and attachment (default true).
export LP_ATTACH_BUILDER_POLICY
LP = RUN=$(RUN) CTX=$(CTX) STAGE=$(STAGE) scripts/lp-serverless.sh

lp-up: ## Apply the legacy-portal serverless stack for a run (RUN=lp-<yyyymmdd>-<xx>)
	@$(LP) up

lp-replay: ## Replay the recorded Java corpus against the run's HTTP API (RUN=, CTX=<context|all>, STAGE=first|full)
	@$(LP) replay

lp-status: ## List legacy-portal serverless runs by tag, or one run's outputs and functions (RUN optional)
	@$(LP) status

lp-reset: ## Truncate the run's context tables back to the seeded (empty) state (RUN=, CTX=<context|all>)
	@$(LP) reset

lp-down: ## Destroy the run's legacy-portal serverless stack (RUN=)
	@$(LP) down

lp-verify-clean: ## Prove nothing tagged or named with the run token remains (RUN=)
	@$(LP) verify-clean

lp-deploy: ## Build the Java handlers and move each live alias through CodeDeploy, then start the probe (RUN=, CTX=<context|all>)
	@$(LP) deploy

lp-break: ## Deploy a FAIL_READS=1 version of one function through the canary and tail the alarm to ALARM (RUN=, CTX=)
	@$(LP) break

lp-heal: ## Roll back the in-flight deployment or deploy the good version, then wait for the alarm to clear (RUN=, CTX=)
	@$(LP) heal

lp-page-status: ## Alarm history, deployment history and the page rule's last API destination invocation (RUN=)
	@$(LP) page-status

# legacy-portal-local: the Java portal and the real Lambda handlers as two live local endpoints, each on
# its own resettable PostgreSQL, compared case by case with services/legacy-portal/parity/live_parity.py.
LP_LOCAL = RUN_TOKEN=$(RUN_TOKEN) CTX=$(CTX) STAGE=$(STAGE) scripts/lp-local.sh

lp-local-up: ## Build and start both local endpoints and their stores (RUN_TOKEN=)
	@$(LP_LOCAL) up

lp-local-identity: ## Show both local endpoints and the containers labelled with the run token (RUN_TOKEN=)
	@$(LP_LOCAL) identity

lp-local-replay: ## Replay the corpus against both live endpoints with state checks (RUN_TOKEN=, CTX=<context|all>, STAGE=first|full)
	@$(LP_LOCAL) replay

lp-local-reset: ## Truncate both stores back to the empty fixture (RUN_TOKEN=, CTX=<context|all>)
	@$(LP_LOCAL) reset $(or $(CTX),all)

lp-local-down: ## Remove the run's containers, networks, volumes and images (RUN_TOKEN=)
	@$(LP_LOCAL) down

lp-local-verify-clean: ## Prove nothing labelled or named with the run token remains (RUN_TOKEN=)
	@$(LP_LOCAL) verify-clean

# legacy-portal-ec2: Terraform root infrastructure/terraform/legacy-portal-ec2, the EC2 "before" state.
# One state per run token; transcripts go to .demo/legacy-portal/<token>/. See docs/aws-legacy-portal/README.md.
LP_EC2 = RUN=$(RUN) CTX=$(CTX) STAGE=$(STAGE) scripts/lp-ec2.sh

lp-ec2-up: ## Build the jar, apply the legacy-portal EC2 stack and wait for a healthy target (RUN=lp-ec2-<yyyymmdd>-<xx>)
	@$(LP_EC2) up

lp-ec2-status: ## List legacy-portal EC2 runs by tag, or one run's outputs, instance and health (RUN optional)
	@$(LP_EC2) status

lp-ec2-replay: ## Replay the recorded Java corpus against the run's ALB (RUN=, CTX=<context|all>, STAGE=first|full)
	@$(LP_EC2) replay

lp-ec2-down: ## Destroy the run's legacy-portal EC2 stack (RUN=)
	@$(LP_EC2) down

lp-ec2-verify-clean: ## Prove nothing tagged or named with the run token remains (RUN=)
	@$(LP_EC2) verify-clean
