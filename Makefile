.PHONY: data-dev dbt-build data-check bq-verify setup lint typecheck arch ops-check agent-bench agent-llm-protocol agent-llm-bench test test-fast pytest-cov \
	coverage-gate schemas sim-smoke secrets audit tf-check frontend-check workflow-lint check run \
	pg-up pg-down pubsub-up pubsub-down pubsub-verify events-local events-bench events-check \
	forecast-data forecast-signals forecast-backtest forecast-train \
	elasticity-data elasticity-analyze elasticity-evaluate elasticity-contamination \
	pricing-data pricing-shadow pricing-dev nightly-science nightly-perf nightly-security perf-baseline \
	stripe-verify recovery-data recovery-train recovery-evaluate \
	churn-response customer-train customer-monitor pricing-compare pricing-world churn-archive churn-archive-dev \
	mlops-data mlops-drill console-api console-web console-demo e2e e2e-browsers \
	scale-archive scale-run scale-m1 scale-m1-pg scale-http scale-payments tf-test resilience cloud-destroy \
	_cloud-project cloud-init cloud-images cloud-plan cloud-apply cloud-smoke

# Every quality gate lives here; CI (.github/workflows/*.yml) only calls these targets, so
# `make check` locally means exactly what CI means. See CLAUDE.md "CI/CD and code health".

# --- Local dependencies (throwaway containers, loopback only, no cloud) -------------------
# Postgres uses trust auth on 127.0.0.1 only: no password exists to leak.
# CI_SERVICES=1 (set in CI): Postgres is a runner service container, so pg-up only waits.
CI_SERVICES ?= 0
PG_CONTAINER ?= praxis-pg
PG_PORT ?= 55432
PG_IMAGE ?= postgres:17-alpine
PRAXIS_TEST_DATABASE_URL ?= postgresql+psycopg://praxis@127.0.0.1:$(PG_PORT)/postgres
export PRAXIS_TEST_DATABASE_URL
PUBSUB_CONTAINER ?= praxis-pubsub
PUBSUB_PORT ?= 8085
PUBSUB_IMAGE ?= gcr.io/google.com/cloudsdktool/google-cloud-cli:emulators
PUBSUB_EMULATOR = 127.0.0.1:$(PUBSUB_PORT)

# Pinned tool versions (bump deliberately; Dependabot does not see these).
ACTIONLINT_IMAGE ?= mirror.gcr.io/rhysd/actionlint:1.7.12
ZIZMOR_VERSION ?= 1.30.1
GITLEAKS_IMAGE ?= ghcr.io/gitleaks/gitleaks:v8.30.1
TRIVY_IMAGE ?= mirror.gcr.io/aquasec/trivy:0.75.0
STRIPE_CLI_IMAGE ?= stripe/stripe-cli:v1.53.0

pg-up:
ifneq ($(CI_SERVICES),1)
	@docker start $(PG_CONTAINER) >/dev/null 2>&1 || docker run -d --name $(PG_CONTAINER) \
		-p 127.0.0.1:$(PG_PORT):5432 -e POSTGRES_USER=praxis -e POSTGRES_HOST_AUTH_METHOD=trust \
		$(PG_IMAGE) >/dev/null
endif
	@.venv/bin/python scripts/wait_for.py --postgres $(PRAXIS_TEST_DATABASE_URL)

pg-down:
	-docker rm -f $(PG_CONTAINER)

pubsub-up:
	@docker start $(PUBSUB_CONTAINER) >/dev/null 2>&1 || docker run -d --name $(PUBSUB_CONTAINER) \
		-p 127.0.0.1:$(PUBSUB_PORT):8085 $(PUBSUB_IMAGE) \
		gcloud beta emulators pubsub start --host-port=0.0.0.0:8085 --project=praxis-local >/dev/null
	@.venv/bin/python scripts/wait_for.py --http http://$(PUBSUB_EMULATOR) --timeout 180

pubsub-down:
	-docker rm -f $(PUBSUB_CONTAINER)

setup:
	uv sync
	cd frontend && npm ci

# --- Fast static gates --------------------------------------------------------------------
lint:
	.venv/bin/ruff check .
	.venv/bin/ruff format --check .

typecheck:
	.venv/bin/mypy

# Architecture contracts (layers, no ground truth in models, pure domain): pyproject.toml.
arch:
	.venv/bin/lint-imports

# Phase 11: SLO / alert / dashboard config loads, and every alert has a complete runbook.
ops-check:
	.venv/bin/python -m praxis.ops validate

# Phase 12: fixed incident benchmark for the AI operator (pre-registered in configs/agent/
# benchmark.toml; also part of `make test`). No LLM call. Writes the evidence report.
agent-bench: pg-up
	PRAXIS_AGENT_BENCH_OUT=docs/evidence/phase-12-benchmark.json \
		.venv/bin/pytest -q tests/agent/test_benchmark.py -p no:cacheprovider

# ADR 0029: the same seven scenarios through the LLM JSON protocol. Offline (deterministic echo
# client, no network): runs in `make test` too; this target writes the report.
agent-llm-protocol: pg-up
	PRAXIS_AGENT_LLM_BENCH_OUT=docs/evidence/final-agent-llm-protocol.json \
		.venv/bin/pytest -q tests/agent/test_llm_bench.py -p no:cacheprovider

# LIVE LLM run (owner action: needs the provider's key, spends money). Never in CI.
# LLM_PROVIDER picks configs/agent/llm.toml (gemini) or llm-anthropic.toml (anthropic).
# Each attempt writes its own report and never overwrites one (ADR 0029 amendments 1-3):
# attempt 1 final-agent-llm-live.json, 2 ...-attempt2.json, 3 ...-attempt3.json (all 0/7).
LLM_PROVIDER ?= anthropic
# LLM_SET: heldout (attempt 5, the gate) or benchmark (the fixed seven, development since am. 4).
LLM_SET ?= heldout
LLM_LIVE_OUT ?= docs/evidence/final-agent-llm-live-attempt5-heldout.json
agent-llm-bench: pg-up
	@case "$(LLM_PROVIDER)" in gemini) k=PRAXIS_GEMINI_API_KEY;; anthropic) k=PRAXIS_ANTHROPIC_API_KEY;; \
		*) echo "LLM_PROVIDER must be gemini or anthropic"; exit 2;; esac; \
		test -n "$$(printenv $$k)" || { echo "$$k is required"; exit 2; }
	@test ! -e "$(LLM_LIVE_OUT)" || { echo "$(LLM_LIVE_OUT) exists: a live run is never overwritten"; exit 2; }
	PRAXIS_AGENT_LLM_LIVE=1 PRAXIS_AGENT_LLM_PROVIDER=$(LLM_PROVIDER) PRAXIS_AGENT_LLM_BENCH_SET=$(LLM_SET) \
		PRAXIS_AGENT_LLM_BENCH_OUT=$(LLM_LIVE_OUT) \
		.venv/bin/pytest -q tests/agent/test_llm_bench.py -p no:cacheprovider

schemas:
	.venv/bin/python scripts/export_payload_schemas.py --check

secrets:
	.venv/bin/python scripts/secret_scan.py

# Known-vulnerability audit of the locked Python and production npm dependencies (network).
audit:
	@tmp=$$(mktemp) && uv export --locked --no-hashes --no-emit-project -o $$tmp >/dev/null && \
		.venv/bin/pip-audit -r $$tmp; rc=$$?; rm -f $$tmp; exit $$rc
	cd frontend && npm audit --omit=dev --audit-level=high

# GitHub workflow lint (actionlint) and security audit (zizmor).
workflow-lint:
	docker run --rm -v $(CURDIR):/repo -w /repo $(ACTIONLINT_IMAGE) -color
	uvx zizmor@$(ZIZMOR_VERSION) --offline .github/workflows

# --- Tests ----------------------------------------------------------------------------------
# Suite + coverage report (coverage.json feeds the per-module floors). Needs Postgres up.
pytest-cov:
	.venv/bin/pytest --cov --cov-report=term-missing:skip-covered --cov-report=json

# Per-module floors on top of the global fail_under (scripts/coverage_gate.py).
coverage-gate:
	.venv/bin/python scripts/coverage_gate.py coverage.json

# Full suite incl. emulator integration tests (local Docker; CI runs those in their own job).
test: pg-up pubsub-up
	PUBSUB_EMULATOR_HOST=$(PUBSUB_EMULATOR) $(MAKE) pytest-cov

test-fast: pg-up
	.venv/bin/pytest -m 'not slow' -q

sim-smoke:
	.venv/bin/python -m praxis.simulator --customers 10000 --days 28 --seed 42 --validate --schema-every 50

# Terraform via Docker when no local binary is installed. The offline gates (tf-check, tf-test)
# use their own data dir: envs/dev/.terraform belongs to the owner's cloud-* deploys and records
# the GCS backend, which `terraform test` would otherwise try to reach (needing credentials).
TF_IMAGE ?= hashicorp/terraform:1.16.5
TF_OFFLINE_DATA = .terraform-offline
TF = $(shell command -v terraform >/dev/null 2>&1 && echo env TF_DATA_DIR=$(TF_OFFLINE_DATA) terraform || echo docker run --rm -u $$(id -u):$$(id -g) -e HOME=/tmp -e TF_DATA_DIR=$(TF_OFFLINE_DATA) -v $(CURDIR)/infra/terraform:/work -w /work $(TF_IMAGE))
tf-check: tf-test
	cd infra/terraform && $(TF) fmt -recursive -check
	cd infra/terraform && $(TF) -chdir=envs/dev init -backend=false -input=false >/dev/null
	cd infra/terraform && $(TF) -chdir=envs/dev validate

# Phase 15 destroy / recreate gate (ADR 0024): plan, apply and destroy the whole dev
# environment twice against MOCKED providers. No credentials, no API call, GBP 0.
tf-test:
	cd infra/terraform && $(TF) -chdir=envs/dev init -backend=false -input=false >/dev/null
	cd infra/terraform && $(TF) -chdir=envs/dev test

# Phase 15 failure suite (configs/resilience/failures.toml, ADR 0023): the same tests run in
# `make test`; this target also writes the machine-readable s21 report.
resilience: pg-up pubsub-up
	PUBSUB_EMULATOR_HOST=$(PUBSUB_EMULATOR) \
		PRAXIS_RESILIENCE_OUT=docs/evidence/phase-15-remediation-failures.json \
		.venv/bin/pytest -q tests/resilience --no-cov -p no:cacheprovider

# --- Cloud deployment (ADR 0026, docs/deployment.md). Owner actions; never run by CI. --------
# Terraform runs in the pinned image with the caller's application-default credentials
# (read-only mount); state lives in the versioned gs://$(CLOUD_PROJECT)-tfstate bucket.
# Variables (project, billing account, invokers, image digests) are in the GITIGNORED
# infra/terraform/envs/dev/deploy.auto.tfvars. Images are built locally (no Cloud Build) and
# deployed by digest; the postgres image is the official one, mirrored by digest.
CLOUD_PROJECT ?= $(TF_VAR_project_id)
CLOUD_REGION ?= us-central1
CLOUD_REPO = $(CLOUD_REGION)-docker.pkg.dev/$(CLOUD_PROJECT)/praxis
POSTGRES_SOURCE ?= postgres:17-alpine@sha256:266d3c257594e195b309ae9d1805e54c788f1d7b375f56bf6c367aac6c917e7b # 17.11
TF_CLOUD = docker run --rm -u $$(id -u):$$(id -g) -e HOME=/tmp \
	-e GOOGLE_APPLICATION_CREDENTIALS=/tmp/gcloud/application_default_credentials.json \
	-e GOOGLE_CLOUD_QUOTA_PROJECT=$(CLOUD_PROJECT) -v $(HOME)/.config/gcloud:/tmp/gcloud:ro \
	-v $(CURDIR)/infra/terraform:/work -w /work/envs/dev $(TF_IMAGE)
REVISION = $(shell git rev-parse --short HEAD)$(shell git diff --quiet HEAD || echo -dirty)

_cloud-project:
	@test -n "$(CLOUD_PROJECT)" || { echo "set CLOUD_PROJECT (or TF_VAR_project_id)"; exit 2; }

cloud-init: _cloud-project
	$(TF_CLOUD) init -input=false -reconfigure -backend-config=bucket=$(CLOUD_PROJECT)-tfstate

# Build, push and print the three digests for deploy.auto.tfvars.
cloud-images: _cloud-project
	gcloud auth print-access-token | docker login -u oauth2accesstoken --password-stdin https://$(CLOUD_REGION)-docker.pkg.dev
	docker build -f infra/docker/app.Dockerfile --build-arg REVISION=$(REVISION) -t $(CLOUD_REPO)/app:$(REVISION) .
	docker build -f infra/docker/web.Dockerfile --build-arg REVISION=$(REVISION) -t $(CLOUD_REPO)/console-web:$(REVISION) .
	docker pull $(POSTGRES_SOURCE) && docker tag $(POSTGRES_SOURCE) $(CLOUD_REPO)/postgres:17.11
	docker push -q $(CLOUD_REPO)/app:$(REVISION)
	docker push -q $(CLOUD_REPO)/console-web:$(REVISION)
	docker push -q $(CLOUD_REPO)/postgres:17.11
	@for i in app:$(REVISION) console-web:$(REVISION) postgres:17.11; do gcloud artifacts docker images \
		describe $(CLOUD_REPO)/$$i --format='value(image_summary.fully_qualified_digest)'; done

cloud-plan: _cloud-project
	$(TF_CLOUD) plan -input=false -out=deploy.tfplan
	$(TF_CLOUD) show -no-color deploy.tfplan > $(CURDIR)/infra/terraform/envs/dev/deploy.tfplan.txt

# Applies exactly the reviewed plan file, nothing else.
cloud-apply: _cloud-project
	@test -f infra/terraform/envs/dev/deploy.tfplan || { echo "run make cloud-plan first"; exit 2; }
	$(TF_CLOUD) apply -input=false deploy.tfplan
	rm -f infra/terraform/envs/dev/deploy.tfplan

# Bounded post-deploy verification (synthetic only; never Stripe, never a load test).
cloud-smoke: _cloud-project
	CLOUD_PROJECT=$(CLOUD_PROJECT) CLOUD_REGION=$(CLOUD_REGION) .venv/bin/python scripts/cloud_smoke.py

# Real teardown of the APPLIED environment. Never run by CI or any other target; refuses
# without CONFIRM=destroy-<project id>. Applying is likewise an owner action (cost-guard.md).
cloud-destroy: _cloud-project
	@test "$(CONFIRM)" = "destroy-$(CLOUD_PROJECT)" || { echo "refusing: pass CONFIRM=destroy-$(CLOUD_PROJECT)"; exit 2; }
	$(TF_CLOUD) destroy -input=false

frontend-check:
	cd frontend && npm run typecheck && npm run lint && npm run test

# Everything CI runs on a push / PR, in one command.
check: lint typecheck arch ops-check test coverage-gate events-check schemas secrets audit \
	frontend-check tf-check workflow-lint

# --- Phase 2 data platform (local DuckDB; no cloud resources) -----------------------------
SIM_DIR ?= data/sim
SIM_CUSTOMERS ?= 1000
SIM_DAYS ?= 56
SIM_START ?= 2026-01-05
SIM_END ?= 2026-03-01
DBT = DBT_TARGET_PATH=$(CURDIR)/data/dbt/target DBT_LOG_PATH=$(CURDIR)/data/dbt/logs \
	PRAXIS_DUCKDB_PATH=$${PRAXIS_DUCKDB_PATH:-data/warehouse/praxis.duckdb} \
	.venv/bin/dbt

dbt-build:
	$(DBT) build --project-dir dbt --profiles-dir dbt

# One command: simulate -> load raw -> ingest external signals -> dbt build -> freshness report.
# Sources that are down or lack an API key are reported and skipped; the build still completes.
data-dev:
	.venv/bin/python -m praxis.simulator --customers $(SIM_CUSTOMERS) --days $(SIM_DAYS) --seed 42 --validate --out $(SIM_DIR)
	.venv/bin/python -m praxis.data load-sim --dir $(SIM_DIR)
	.venv/bin/python -m praxis.data ingest --start $(SIM_START) --end $(SIM_END)
	$(MAKE) dbt-build
	-.venv/bin/python -m praxis.data freshness

# --- BigQuery verification (sandbox project, no billing; needs `gcloud auth application-default login`)
# A recent 42-day window: the sandbox expires partitions older than 60 days.
BQ_PROJECT ?=
BQ_END ?= $(shell date -u -d '-7 days' +%F)
BQ_START ?= $(shell date -u -d '-48 days' +%F)
BQ_DB = $(CURDIR)/data/warehouse/bq_source.duckdb
BQ_VARS = {start_date: '$(BQ_START)', end_date: '$(BQ_END)'}
BQ_DBT = DBT_LOG_PATH=$(CURDIR)/data/dbt/bq_logs .venv/bin/dbt

bq-verify:
	@test -n "$(BQ_PROJECT)" || (echo "usage: make bq-verify BQ_PROJECT=<sandbox project id>" && exit 1)
	rm -f $(BQ_DB)
	.venv/bin/python -m praxis.simulator --customers 1000 --days 42 --seed 42 --start-date $(BQ_START) --validate --out data/sim_bq >/dev/null
	.venv/bin/python -m praxis.data --db $(BQ_DB) --raw data/raw_bq load-sim --dir data/sim_bq
	.venv/bin/python -m praxis.data --db $(BQ_DB) --raw data/raw_bq ingest --start $(BQ_START) --end $(BQ_END)
	PRAXIS_DUCKDB_PATH=$(BQ_DB) DBT_TARGET_PATH=$(CURDIR)/data/dbt/bq_local $(BQ_DBT) build --project-dir dbt --profiles-dir dbt --vars "$(BQ_VARS)"
	.venv/bin/python -m praxis.data --db $(BQ_DB) bq-load --project $(BQ_PROJECT)
	PRAXIS_GCP_PROJECT_ID=$(BQ_PROJECT) PRAXIS_BQ_SCHEMA_PREFIX=praxis_dev_ DBT_TARGET_PATH=$(CURDIR)/data/dbt/bq_target \
		$(BQ_DBT) build --target bigquery --project-dir dbt --profiles-dir dbt --vars "$(BQ_VARS)"
	PRAXIS_BQ_LIVE_PROJECT=$(BQ_PROJECT) PRAXIS_BQ_PARITY_DB=$(BQ_DB) PRAXIS_BQ_DBT_RESULTS=$(CURDIR)/data/dbt/bq_target/run_results.json \
		.venv/bin/pytest tests/data/test_bigquery_live.py -m bigquery_live -v -s -p no:cacheprovider --no-cov

data-check:
	.venv/bin/pytest tests/data -q

run:
	.venv/bin/uvicorn --factory praxis.api.app:create_app --reload

# --- Phase 3 event backbone --------------------------------------------------------------
EVENTS_DB = postgresql+psycopg://praxis@127.0.0.1:$(PG_PORT)/praxis_events
EVENTS_CUSTOMERS ?= 1000
EVENTS_DAYS ?= 28

# Producer + consumers over the real Pub/Sub API (emulator) + Postgres. Free, local.
pubsub-verify: pg-up pubsub-up
	PUBSUB_EMULATOR_HOST=$(PUBSUB_EMULATOR) .venv/bin/pytest tests/integration -m pubsub_emulator \
		-v -p no:cacheprovider --no-cov

_events-db: pg-up
	@.venv/bin/python -c "from sqlalchemy import create_engine, text; \
	e = create_engine('$(PRAXIS_TEST_DATABASE_URL)', isolation_level='AUTOCOMMIT'); c = e.connect(); \
	c.execute(text('DROP DATABASE IF EXISTS praxis_events WITH (FORCE)')); \
	c.execute(text('CREATE DATABASE praxis_events'))"
	.venv/bin/python -m praxis.streaming --database-url $(EVENTS_DB) migrate

# Chaos run on the in-memory broker: duplicates, delay, reorder, crashes; verified vs oracle.
events-local: _events-db
	PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.streaming --database-url $(EVENTS_DB) run-local \
		--customers $(EVENTS_CUSTOMERS) --days $(EVENTS_DAYS) --archive data/events/archive \
		--report data/events/run_local.json

# Small chaos smoke used by `make check` / CI (exit code 1 if the oracle does not match).
events-check: _events-db
	@mkdir -p data/events
	PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.streaming --database-url $(EVENTS_DB) run-local \
		--customers 500 --days 28 --crash-rate 0.01 --duplicate-rate 0.2 \
		--report data/events/events-check.json >/dev/null

# Live latency over the emulator: paced producer, concurrent consumers.
events-bench: _events-db pubsub-up
	PUBSUB_EMULATOR_HOST=$(PUBSUB_EMULATOR) PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.streaming \
		--database-url $(EVENTS_DB) --environment bench-$$(date +%s) emulator-bench \
		--customers 50 --days 14 --rate 200 --publish-batch 20 --report data/events/emulator_bench.json

# --- Phase 4 demand forecasting (local DuckDB; no cloud) ----------------------------------
# Pre-registered evaluation world: scenario overlay + seed 42 (ADR 0010). Use FC_SEED=1
# FC_CUSTOMERS=300 for a development world while changing code; evaluate on seed 42.
FC_SCENARIO ?= configs/simulator/scenarios/forecast_eval.toml
FC_SEED ?= 42
FC_CUSTOMERS ?= 1000
FC_DIR ?= data/forecast/seed$(FC_SEED)-c$(FC_CUSTOMERS)
FC_DB = $(FC_DIR)/warehouse.duckdb
FC_DBT = DBT_TARGET_PATH=$(CURDIR)/$(FC_DIR)/dbt/target DBT_LOG_PATH=$(CURDIR)/$(FC_DIR)/dbt/logs \
	PRAXIS_DUCKDB_PATH=$(FC_DB) .venv/bin/dbt
FC_START = 2026-01-05
FC_END = 2026-07-19

# simulate -> raw load -> dbt marts for the forecast world (offline: no external fetch)
forecast-data:
	rm -f $(FC_DB)
	.venv/bin/python -m praxis.simulator --scenario $(FC_SCENARIO) --customers $(FC_CUSTOMERS) \
		--seed $(FC_SEED) --validate --out $(FC_DIR)/sim >/dev/null
	.venv/bin/python -m praxis.data --db $(FC_DB) --raw $(FC_DIR)/raw load-sim --dir $(FC_DIR)/sim
	$(FC_DBT) run --project-dir dbt --profiles-dir dbt --quiet

# Ablation input: real weather / carbon (and FRED / EIA with keys) for the world's dates.
# ~20 small live requests to free APIs; run once, then the raw archive replays offline.
forecast-signals:
	-.venv/bin/python -m praxis.data --db $(FC_DB) --raw $(FC_DIR)/raw ingest --start $(FC_START) --end $(FC_END)
	$(FC_DBT) run --project-dir dbt --profiles-dir dbt --quiet

forecast-backtest:
	.venv/bin/python -m praxis.forecasting --db $(FC_DB) backtest --scenario $(FC_SCENARIO) \
		--report $(FC_DIR)/backtest.json

forecast-train:
	.venv/bin/python -m praxis.forecasting --db $(FC_DB) train --backtest-report $(FC_DIR)/backtest.json \
		--out data/models/demand

# --- Phase 5 price elasticity (local DuckDB + PyMC; no cloud) ------------------------------
# Pre-registered evaluation world (ADR 0012): 8,000 customers, 28 pre-period days, five
# concurrent randomised price tests. Seed 42 = held-out evaluation (run once); EL_SEED=1 = dev.
EL_SCENARIO ?= configs/simulator/scenarios/elasticity_eval.toml
EL_SEED ?= 42
EL_CUSTOMERS ?= 8000
EL_NAME ?= eval
EL_DIR ?= data/elasticity/$(EL_NAME)-seed$(EL_SEED)-c$(EL_CUSTOMERS)
EL_DB = $(EL_DIR)/warehouse.duckdb
EL_DBT = DBT_TARGET_PATH=$(CURDIR)/$(EL_DIR)/dbt/target DBT_LOG_PATH=$(CURDIR)/$(EL_DIR)/dbt/logs \
	PRAXIS_DUCKDB_PATH=$(EL_DB) .venv/bin/dbt

# simulate -> raw load -> dbt marts (offline)
elasticity-data:
	rm -f $(EL_DB)
	.venv/bin/python -m praxis.simulator --scenario $(EL_SCENARIO) --customers $(EL_CUSTOMERS) \
		--seed $(EL_SEED) --validate --out $(EL_DIR)/sim >/dev/null
	.venv/bin/python -m praxis.data --db $(EL_DB) --raw $(EL_DIR)/raw load-sim --dir $(EL_DIR)/sim
	$(EL_DBT) run --project-dir dbt --profiles-dir dbt --quiet

# truth-free analysis: validity gates + estimators + hierarchical model (+ artifact if gates pass)
elasticity-analyze:
	PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.elasticity --db $(EL_DB) analyze \
		--out $(EL_DIR)/analysis --models data/models/elasticity

# pre-registered ground-truth acceptance (configs/elasticity/acceptance.toml)
elasticity-evaluate:
	.venv/bin/python -m praxis.science elasticity --analysis $(EL_DIR)/analysis \
		--sim $(EL_DIR)/sim --scenario $(EL_SCENARIO)

# Phase 9: causal churn response to the bill from the same concurrent tests (needs analyze).
churn-response:
	PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.elasticity --db $(EL_DB) churn-response \
		--report $(EL_DIR)/analysis/report.json --out $(EL_DIR)/analysis/churn_response.json

# Contamination robustness world: detection, ITT dilution, IV recovery. Validity is expected to
# flag the contaminated tests, so the analysis exits 1; the evaluation decides the outcome.
elasticity-contamination:
	$(MAKE) elasticity-data EL_SCENARIO=configs/simulator/scenarios/elasticity_contamination.toml EL_NAME=contamination
	-PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.elasticity \
		--db data/elasticity/contamination-seed$(EL_SEED)-c$(EL_CUSTOMERS)/warehouse.duckdb analyze \
		--out data/elasticity/contamination-seed$(EL_SEED)-c$(EL_CUSTOMERS)/analysis
	.venv/bin/python -m praxis.science elasticity \
		--analysis data/elasticity/contamination-seed$(EL_SEED)-c$(EL_CUSTOMERS)/analysis \
		--sim data/elasticity/contamination-seed$(EL_SEED)-c$(EL_CUSTOMERS)/sim \
		--scenario configs/simulator/scenarios/elasticity_contamination.toml

# --- Phase 6 pricing optimiser (local DuckDB + simulator truth; no cloud) -----------------
# Shadow world = the Phase 4 forecast world continued for 8 weekly cycles (pre-registered).
# PX_SEED=42 = held-out evaluation (run once); PX_SEED=1 = development. Needs the forecast
# artifact trained on that seed's forecast world (make forecast-data forecast-backtest
# forecast-train FC_SEED=<seed>) and the elasticity analysis of that seed (make elasticity-*).
PX_SCENARIO ?= configs/simulator/scenarios/pricing_shadow.toml
PX_SEED ?= 42
PX_CUSTOMERS ?= 1000
PX_DIR ?= data/pricing/seed$(PX_SEED)-c$(PX_CUSTOMERS)
PX_DB = $(PX_DIR)/warehouse.duckdb
PX_DBT = DBT_TARGET_PATH=$(CURDIR)/$(PX_DIR)/dbt/target DBT_LOG_PATH=$(CURDIR)/$(PX_DIR)/dbt/logs \
	PRAXIS_DUCKDB_PATH=$(PX_DB) .venv/bin/dbt
PX_ELASTICITY = data/elasticity/eval-seed$(PX_SEED)-c$(EL_CUSTOMERS)/analysis/report.json
PX_CHURN = data/elasticity/eval-seed$(PX_SEED)-c$(EL_CUSTOMERS)/analysis/churn_response.json
# Phase 9 customer model: trained on the shadow world's prefix (before the first cycle).
CV_START = 2026-01-05
CV_CUTOFF = 2026-07-20
CV_MODELS ?= data/models/customer

# simulate -> raw load -> dbt marts for the pricing shadow world (offline)
pricing-data:
	rm -f $(PX_DB)
	.venv/bin/python -m praxis.simulator --scenario $(PX_SCENARIO) --customers $(PX_CUSTOMERS) \
		--seed $(PX_SEED) --validate --out $(PX_DIR)/sim >/dev/null
	.venv/bin/python -m praxis.data --db $(PX_DB) --raw $(PX_DIR)/raw load-sim --dir $(PX_DIR)/sim
	$(PX_DBT) run --project-dir dbt --profiles-dir dbt --quiet

# 8 shadow cycles + stress cycles, scored against simulator truth (shadow_acceptance.toml)
pricing-shadow:
	PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.science pricing-shadow --db $(PX_DB) \
		--sim $(PX_DIR)/sim --scenario $(PX_SCENARIO) --forecast-models data/models/demand \
		--elasticity-model data/models/elasticity --elasticity-report $(PX_ELASTICITY) \
		--churn-response $(PX_CHURN) --customer-models $(CV_MODELS) --out $(PX_DIR)/shadow \
		$(if $(PX_ARCHIVE),--churn-archive $(PX_ARCHIVE))

# Phase 9: churn hazard + CLV artifact on the pricing world's prefix (truth-free).
customer-train:
	PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.customer --db $(PX_DB) train \
		--start $(CV_START) --cutoff $(CV_CUTOFF) --out $(CV_MODELS) --report $(PX_DIR)/customer_train.json

# Segment monitoring report at the first cycle (exit 1 = an alert fired; a report, not a gate).
customer-monitor:
	PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.customer --db $(PX_DB) monitor \
		--model $$(.venv/bin/python -c "import json;print(json.load(open('$(PX_DIR)/customer_train.json'))['artifact'])") \
		--as-of $(CV_CUTOFF) --out $(PX_DIR)/customer_monitor.json

# One complete pricing world for SEED through every gate (experiment world + Phase 5 analysis +
# churn response, forecast world + backtest acceptance + artifact, pricing world + customer
# model). Used for development sweeps over many seeds and for held-out worlds (build once).
SEED ?= 1
pricing-world:
	$(MAKE) elasticity-data elasticity-analyze churn-response EL_SEED=$(SEED)
	$(MAKE) forecast-data forecast-backtest forecast-train FC_SEED=$(SEED)
	$(MAKE) pricing-data customer-train PX_SEED=$(SEED)

# Meta-analytic archive of earlier churn experiments (ADR 0016 third amendment): DEVELOPMENT
# experiment worlds only, never an evaluation seed. Prints the checksum to pin in policy.toml.
ARCHIVE_SEEDS ?= 1 101 102 103 104 105 106 107 108 109 110 111 112 113 114 115 116 117 118 119 \
	120 121 122 123 124
ARCHIVE_OUT ?= configs/pricing/churn_archive.json
# seed 1 (the nightly / pricing-dev world) is in the archive: decide it without its own test
DEV_ARCHIVE = data/pricing/churn_archive_without_seed1.json
# Derived from the pinned, checksum-verified archive (identical to rebuilding it from the other
# development worlds' documents, which exist only where `make churn-response` ran for them;
# CI has only seed 1).
churn-archive-dev:
	.venv/bin/python -m praxis.pricing churn-archive-without --archive $(ARCHIVE_OUT) \
		--exclude eval-seed1-c$(EL_CUSTOMERS) --out $(DEV_ARCHIVE)
churn-archive:
	PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.pricing churn-archive \
		--out $(ARCHIVE_OUT) \
		$(foreach s,$(ARCHIVE_SEEDS),data/elasticity/eval-seed$(s)-c$(EL_CUSTOMERS)/analysis/churn_response.json)

# Two shadow reports of one world (Phase 9 controlled example: Phase 6 vs Phase 9 on seed 42).
PX_BEFORE ?= docs/evidence/phase-6-eval-seed42-shadow.json
pricing-compare:
	.venv/bin/python -m praxis.science pricing-compare --before $(PX_BEFORE) \
		--after $(PX_DIR)/shadow/shadow.json --out $(PX_DIR)/shadow/compare.json

# Development world end to end (forecast artifact + elasticity evidence for seed 1 first).
pricing-dev:
	$(MAKE) forecast-data forecast-backtest forecast-train FC_SEED=1
	$(MAKE) elasticity-data elasticity-analyze churn-response EL_SEED=1
	$(MAKE) churn-archive-dev
	$(MAKE) pricing-data customer-train pricing-shadow PX_SEED=1 PX_ARCHIVE=$(DEV_ARCHIVE)

# --- Phase 8 payment recovery (local DuckDB + simulator truth; no cloud) -------------------
# Pre-registered world (ADR 0015): 8,000 customers, 180 days, randomised retry timing.
# RC_SEED=42 = held-out evaluation (build and evaluate ONCE); RC_SEED=1 = development.
# Cutoffs = world start (2026-01-05) + the protocol days of configs/recovery/acceptance.toml.
RC_SCENARIO ?= configs/simulator/scenarios/recovery_eval.toml
RC_SEED ?= 42
RC_CUSTOMERS ?= 8000
RC_DIR ?= data/recovery/seed$(RC_SEED)-c$(RC_CUSTOMERS)
RC_DB = $(RC_DIR)/warehouse.duckdb
RC_MODELS ?= $(RC_DIR)/models
RC_DBT = DBT_TARGET_PATH=$(CURDIR)/$(RC_DIR)/dbt/target DBT_LOG_PATH=$(CURDIR)/$(RC_DIR)/dbt/logs \
	PRAXIS_DUCKDB_PATH=$(RC_DB) .venv/bin/dbt
RC_GAPS = 1,2,3,4,5,7,10
RC_KNOWN ?=  # nightly (seed 1 only): documented dev-world failures, benchmarks/recovery_dev_known_failures.json

# simulate -> raw load -> the payment marts only (offline)
recovery-data:
	rm -f $(RC_DB)
	.venv/bin/python -m praxis.simulator --scenario $(RC_SCENARIO) --customers $(RC_CUSTOMERS) \
		--seed $(RC_SEED) --validate --out $(RC_DIR)/sim >/dev/null
	.venv/bin/python -m praxis.data --db $(RC_DB) --raw $(RC_DIR)/raw load-sim --dir $(RC_DIR)/sim
	$(RC_DBT) run --project-dir dbt --profiles-dir dbt --quiet --select +dim_customer +fct_invoices +fct_payments

# truth-free: selection (day 100) -> artifact (day 120) + training diagnostics
recovery-train:
	PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.recovery --db $(RC_DB) train \
		--selection-cutoff 2026-04-15 --train-cutoff 2026-05-05 --gap-choices $(RC_GAPS) \
		--out $(RC_MODELS) --report $(RC_DIR)/train.json

# pre-registered evaluation vs simulator truth (configs/recovery/acceptance.toml)
recovery-evaluate:
	PRAXIS_LOG_LEVEL=WARNING .venv/bin/python -m praxis.science recovery --db $(RC_DB) \
		--sim $(RC_DIR)/sim --scenario $(RC_SCENARIO) --models $(RC_MODELS) --out $(RC_DIR)/evaluation $(RC_KNOWN)

# --- Nightly gates (`.github/workflows/nightly.yml`; also runnable locally) ---------------
# Too slow for every push. A failure here is a gate failure: investigate, never re-run until green.
PERF_DIR ?= data/perf
PERF_RUN = mkdir -p $(PERF_DIR) && \
	.venv/bin/python -m praxis.simulator --customers 10000 --days 28 --seed 42 > $(PERF_DIR)/sim.json && \
	PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.streaming --database-url $(EVENTS_DB) run-local \
		--customers 1000 --days 28 --report $(PERF_DIR)/events.json >/dev/null

# Science regression: rebuild the DEVELOPMENT world (seed 1; never the held-out seed 42) and
# apply every model's pre-registered acceptance. Each model phase appends its check here.
nightly-science:
	$(MAKE) forecast-data FC_SEED=1
	$(MAKE) forecast-backtest FC_SEED=1
	$(MAKE) elasticity-data EL_SEED=1
	$(MAKE) elasticity-analyze EL_SEED=1
	$(MAKE) churn-response EL_SEED=1
	$(MAKE) elasticity-evaluate EL_SEED=1
	$(MAKE) elasticity-contamination EL_SEED=1
	$(MAKE) forecast-train FC_SEED=1
	$(MAKE) pricing-data PX_SEED=1
	$(MAKE) customer-train PX_SEED=1
	$(MAKE) churn-archive-dev
	$(MAKE) pricing-shadow PX_SEED=1 PX_ARCHIVE=$(DEV_ARCHIVE)
	$(MAKE) recovery-data RC_SEED=1
	$(MAKE) recovery-train RC_SEED=1
	$(MAKE) recovery-evaluate RC_SEED=1 RC_KNOWN=--known-failures=benchmarks/recovery_dev_known_failures.json

# Performance regression vs benchmarks/perf_baseline.json (per environment; scripts/perf_check.py).
nightly-perf: _events-db
	$(PERF_RUN)
	.venv/bin/python scripts/perf_check.py $(PERF_DIR)/sim.json $(PERF_DIR)/events.json

# Record a new baseline for THIS environment. Only with evidence (e.g. a measured speed-up).
perf-baseline: _events-db
	$(PERF_RUN)
	.venv/bin/python scripts/perf_check.py $(PERF_DIR)/sim.json $(PERF_DIR)/events.json --write

# Dependency audit + secrets in the FULL git history + Terraform misconfiguration (MEDIUM+;
# accepted findings live in .trivyignore with a reason and an expiry).
nightly-security: audit
	docker run --rm -v $(CURDIR):/repo $(GITLEAKS_IMAGE) git /repo --redact --no-banner
	docker run --rm -v $(CURDIR):/repo -w /repo $(TRIVY_IMAGE) config infra/terraform \
		--severity MEDIUM,HIGH,CRITICAL --ignorefile .trivyignore --exit-code 1 --quiet

# --- Phase 7 Stripe Sandbox (opt-in, live; never in CI) ------------------------------------
# Needs a SANDBOX key (sk_test_...) as PRAXIS_STRIPE_SECRET_KEY in .env and Docker for the
# Stripe CLI (`stripe listen` forwards real signed webhooks to a local uvicorn server).
# Four customers on Test Clocks (deleted afterwards); never a load test (CLAUDE.md s5).
stripe-verify: pg-up
	PRAXIS_STRIPE_LIVE=1 STRIPE_CLI_IMAGE=$(STRIPE_CLI_IMAGE) .venv/bin/pytest tests/payments/test_stripe_sandbox.py \
		-m stripe_live -v -p no:cacheprovider --no-cov

# --- Phase 10 MLOps lifecycle (local Postgres + DuckDB + MLflow on SQLite; no cloud) --------
# Pre-registered drill (configs/mlops/lifecycle_acceptance.toml): a steady world
# (configs/simulator/scenarios/mlops_steady.toml) and a drift world (mlops_drift.toml = steady +
# injected changes) of one seed. Development / calibration seeds: 1, 611, 612, 613. Held-out:
# 601 (attempt 1, spent) and 621 (attempt 2): build and run ONCE.
ML_SEED ?= 1
ML_CUSTOMERS ?= 1000
ML_DIR ?= data/mlops/seed$(ML_SEED)-c$(ML_CUSTOMERS)

define ml_world  # $(1) = world name, $(2) = scenario
	rm -f $(ML_DIR)/$(1)/warehouse.duckdb
	.venv/bin/python -m praxis.simulator --scenario $(2) --customers $(ML_CUSTOMERS) \
		--seed $(ML_SEED) --validate --out $(ML_DIR)/$(1)/sim >/dev/null
	.venv/bin/python -m praxis.data --db $(ML_DIR)/$(1)/warehouse.duckdb --raw $(ML_DIR)/$(1)/raw \
		load-sim --dir $(ML_DIR)/$(1)/sim
	DBT_TARGET_PATH=$(CURDIR)/$(ML_DIR)/$(1)/dbt/target DBT_LOG_PATH=$(CURDIR)/$(ML_DIR)/$(1)/dbt/logs \
		PRAXIS_DUCKDB_PATH=$(ML_DIR)/$(1)/warehouse.duckdb .venv/bin/dbt run --project-dir dbt \
		--profiles-dir dbt --quiet
endef

# simulate -> raw load -> dbt marts for both drill worlds (offline)
mlops-data:
	$(call ml_world,steady,configs/simulator/scenarios/mlops_steady.toml)
	$(call ml_world,drift,configs/simulator/scenarios/mlops_drift.toml)

# the real lifecycle, day by day, on fresh throwaway registry databases (local Postgres).
# The three worlds run as parallel processes; idle OpenMP threads sleep instead of spinning
# (OMP_WAIT_POLICY changes scheduling only: LightGBM runs with deterministic=True).
mlops-drill: pg-up
	OMP_WAIT_POLICY=PASSIVE MLFLOW_DISABLE_AGENT_HINT=1 PRAXIS_LOG_LEVEL=WARNING \
		.venv/bin/python -m praxis.mlops \
		--database-url $(PRAXIS_TEST_DATABASE_URL) drill --seed $(ML_SEED) \
		--steady $(ML_DIR)/steady/warehouse.duckdb --drift $(ML_DIR)/drift/warehouse.duckdb \
		--out $(ML_DIR)/drill > $(ML_DIR)/drill.log

# --- Phase 13 decision console (local only; ADR 0021) ---------------------------------------
# The console API is its own process (praxis.console) on loopback; the Next app proxies
# /api/console/* to it. Approvers come from PRAXIS_CONSOLE_APPROVERS (name=token,...); without
# it the console is read-only.
CONSOLE_PORT ?= 8001
WEB_PORT ?= 3000
DEMO_DB = postgresql+psycopg://praxis@127.0.0.1:$(PG_PORT)/praxis_console_demo
DEMO_PX = data/pricing/seed1-c1000
DEMO_AS_OF ?= 2026-07-20 2026-07-27 2026-08-03 2026-08-10 2026-08-17 2026-08-24 2026-08-31 2026-09-07

console-api:
	.venv/bin/uvicorn --factory praxis.console.app:create_console_app --host 127.0.0.1 \
		--port $(CONSOLE_PORT)

console-web:
	cd frontend && PRAXIS_CONSOLE_API_URL=http://127.0.0.1:$(CONSOLE_PORT) npm run dev -- \
		--hostname 127.0.0.1 --port $(WEB_PORT)

# A throwaway local demo database built through real paths, DEVELOPMENT seed 1 only:
# 1. the STAGED alert -> incident -> triage journey on a clean control plane (as in the E2E
#    test; later data would change the triage's diagnosis, by its pre-registered priority),
# 2. the event pipeline (run-local chaos run: entities, ledger, dead letters), then 42
#    dunning journeys on the SyntheticPaymentGateway (tests/e2e/seed_dunning.py),
# 3. the 8 seed-1 shadow pricing cycles,
# 4. the seed-1 forecaster registered and validated, then FORCE-promoted (audited override,
#    actor console-demo): the demo has no weeks of shadow days.
# Then: PRAXIS_DATABASE_URL=$(DEMO_DB) make console-api
DEMO_MLOPS = PRAXIS_LOG_LEVEL=WARNING MLFLOW_DISABLE_AGENT_HINT=1 .venv/bin/python -m praxis.mlops \
	--database-url $(DEMO_DB) --warehouse $(DEMO_PX)/warehouse.duckdb --actor console-demo \
	--reason "console demo: seed-1 development artifact, not shadow-validated"
DEMO_FC = demand-hybrid-24c8b0b1de4d
console-demo: pg-up
	@.venv/bin/python -c "from sqlalchemy import create_engine, text; \
	e = create_engine('$(PRAXIS_TEST_DATABASE_URL)', isolation_level='AUTOCOMMIT'); c = e.connect(); \
	c.execute(text('DROP DATABASE IF EXISTS praxis_console_demo WITH (FORCE)')); \
	c.execute(text('CREATE DATABASE praxis_console_demo'))"
	.venv/bin/python -m tests.e2e.seed_journey --database-url $(DEMO_DB)
	PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.streaming --database-url $(DEMO_DB) run-local \
		--customers 300 --days 28 --seed 1 >/dev/null
	.venv/bin/python -m tests.e2e.seed_dunning --database-url $(DEMO_DB)
	for d in $(DEMO_AS_OF); do PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.pricing decide \
		--db $(DEMO_PX)/warehouse.duckdb --forecast-model data/models/demand/$(DEMO_FC) \
		--elasticity-model data/models/elasticity/elasticity-hier-0ff479a54320 \
		--elasticity-report data/elasticity/eval-seed1-c8000/analysis/report.json \
		--churn-response data/elasticity/eval-seed1-c8000/analysis/churn_response.json \
		--customer-model data/models/customer/churn-table-a4bad0accb0a \
		--as-of $$d --mode shadow --database-url $(DEMO_DB) >/dev/null || exit 1; done
	$(DEMO_MLOPS) register --artifact data/models/demand/$(DEMO_FC) \
		--backtest data/forecast/seed1-c1000/backtest.json >/dev/null
	$(DEMO_MLOPS) validate --version $(DEMO_FC) --as-of 2026-07-20 >/dev/null
	$(DEMO_MLOPS) force-promote --version $(DEMO_FC) --as-of 2026-07-20 >/dev/null

# The one end-to-end journey (Playwright): a fresh database, the seeded alert, the console API
# and the Next app on loopback, ending in an authorized approval.
e2e: pg-up
	cd frontend && npx playwright test

# CI only: the pinned Playwright's Chromium plus its system libraries (needs apt).
e2e-browsers:
	cd frontend && npx playwright install --with-deps chromium

# --- Phase 14 scale ladder (ADR 0022). Workloads and SLOs: configs/scale/slo.toml (pinned).
# Local only, GBP 0, SYNTHETIC. `make scale-archive scale-run SCALE=10k-sharded`; 100k needs
# ~10 GB RAM and ~30 min, 1m only after 100k passes. Each run gets a fresh database.
SCALE ?= smoke
SCALE_DIR = data/scale/$(SCALE)
SCALE_DB_NAME = praxis_scale_$(subst -,_,$(SCALE))
SCALE_DB = postgresql+psycopg://praxis@127.0.0.1:$(PG_PORT)/$(SCALE_DB_NAME)
K6_IMAGE = grafana/k6@sha256:3ddc8b1a33a2c3d8edc6e99b6a762ae36cba08788463458f5e6a7703e14eb77d # v1.3.0
API_PORT ?= 8000
HTTP_RATE ?= 50
HTTP_DURATION ?= 60s

scale-archive:
	rm -rf $(SCALE_DIR)/archive
	PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.streaming scale-archive --scale $(SCALE) \
		--out $(SCALE_DIR)/archive --report $(SCALE_DIR)/w1.json >/dev/null

_scale-db: pg-up
	@.venv/bin/python -c "from sqlalchemy import create_engine, text; \
	e = create_engine('$(PRAXIS_TEST_DATABASE_URL)', isolation_level='AUTOCOMMIT'); c = e.connect(); \
	c.execute(text('DROP DATABASE IF EXISTS $(SCALE_DB_NAME) WITH (FORCE)')); \
	c.execute(text('CREATE DATABASE $(SCALE_DB_NAME)'))"
	.venv/bin/python -m praxis.streaming --database-url $(SCALE_DB) migrate

# Exit 1 if the oracle does not match or a pre-registered SLO fails.
scale-run: _scale-db
	rm -rf $(SCALE_DIR)/wh
	PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.streaming --database-url $(SCALE_DB) \
		scale-run --scale $(SCALE) --archive $(SCALE_DIR)/archive --warehouse-dir $(SCALE_DIR)/wh \
		--report $(SCALE_DIR)/w2.json >/dev/null

# --- M1-budget ladder (ADR 0028): the same archive + replay inside an emulated Apple M1 8 GB
# budget. The harness runs in one cgroup v2 scope (4 GB, no swap: an overrun is an OOM kill)
# on 8 logical CPUs; Postgres in its own container (1 GB, no swap, 2 CPUs) on $(M1_PG_PORT).
# Linux + systemd only. `make scale-m1 SCALE=m1-100k`. Exit 1 on any failed criterion.
M1_PG_CONTAINER ?= praxis-pg-m1
M1_PG_PORT ?= 55433
M1_CPUS ?= 0-7
M1_SCOPE = systemd-run --user --scope --quiet -p MemoryMax=4096M -p MemorySwapMax=0 \
	taskset -c $(M1_CPUS)
M1_ADMIN = postgresql+psycopg://praxis@127.0.0.1:$(M1_PG_PORT)/postgres
M1_DB = postgresql+psycopg://praxis@127.0.0.1:$(M1_PG_PORT)/$(SCALE_DB_NAME)

scale-m1-pg:
	@docker start $(M1_PG_CONTAINER) >/dev/null 2>&1 || docker run -d --name $(M1_PG_CONTAINER) \
		--memory 1g --memory-swap 1g --cpus 2 \
		-p 127.0.0.1:$(M1_PG_PORT):5432 -e POSTGRES_USER=praxis -e POSTGRES_HOST_AUTH_METHOD=trust \
		$(PG_IMAGE) >/dev/null
	@# `docker start` after a host reboot restored memory.max but left memory.swap.max at "max"
	@# (seen 2026-11-08, m1-500k): re-apply both caps and refuse to run without them.
	@docker update --memory 1g --memory-swap 1g $(M1_PG_CONTAINER) >/dev/null
	@.venv/bin/python scripts/container_memory.py $(M1_PG_CONTAINER) | .venv/bin/python -c \
		"import json, sys; d = json.load(sys.stdin); \
		sys.exit(0 if (d['memory.max'], d['memory.swap.max']) == (1024.0, 0.0) else f'not capped: {d}')"
	@.venv/bin/python scripts/wait_for.py --postgres $(M1_ADMIN)
	@.venv/bin/python -c "from sqlalchemy import create_engine, text; \
	e = create_engine('$(M1_ADMIN)', isolation_level='AUTOCOMMIT'); c = e.connect(); \
	c.execute(text('DROP DATABASE IF EXISTS $(SCALE_DB_NAME) WITH (FORCE)')); \
	c.execute(text('CREATE DATABASE $(SCALE_DB_NAME)'))"
	.venv/bin/python -m praxis.streaming --database-url $(M1_DB) migrate

scale-m1: scale-m1-pg
	rm -rf $(SCALE_DIR)/archive $(SCALE_DIR)/wh
	PRAXIS_LOG_LEVEL=ERROR $(M1_SCOPE) .venv/bin/python -m praxis.streaming scale-archive \
		--scale $(SCALE) --out $(SCALE_DIR)/archive --report $(SCALE_DIR)/w1.json >/dev/null
	PRAXIS_LOG_LEVEL=ERROR $(M1_SCOPE) .venv/bin/python -m praxis.streaming \
		--database-url $(M1_DB) scale-run --scale $(SCALE) --archive $(SCALE_DIR)/archive \
		--warehouse-dir $(SCALE_DIR)/wh --report $(SCALE_DIR)/w2.json >/dev/null
	.venv/bin/python scripts/container_memory.py $(M1_PG_CONTAINER) > $(SCALE_DIR)/pg-memory.json

# W3: k6 (pinned image) against the core API (:$(API_PORT)) and console (:$(CONSOLE_PORT)),
# both started on $(SCALE_DB) beforehand (`make run`-style uvicorn, `make console-api`).
scale-http:
	docker run --rm --network host -u $$(id -u):$$(id -g) -v $(CURDIR)/benchmarks/k6:/scripts:ro \
		-v $(CURDIR)/$(SCALE_DIR):/out -e RATE=$(HTTP_RATE) -e DURATION=$(HTTP_DURATION) \
		-e API_URL=http://127.0.0.1:$(API_PORT) -e CONSOLE_URL=http://127.0.0.1:$(CONSOLE_PORT) \
		$(K6_IMAGE) run --quiet --summary-export /out/k6.json /scripts/http.js
	.venv/bin/python -m praxis.streaming scale-http-check --summary $(SCALE_DIR)/k6.json --scale $(SCALE)

# W4: SyntheticPaymentGateway load (never Stripe) on its own fresh database.
PAY_CUSTOMERS ?= 10000
scale-payments: SCALE_DB_NAME = praxis_scale_payments
scale-payments: _scale-db
	PRAXIS_LOG_LEVEL=ERROR .venv/bin/python -m praxis.payments --database-url $(SCALE_DB) load \
		--customers $(PAY_CUSTOMERS) --seed 701 --report data/scale/payments-$(PAY_CUSTOMERS).json >/dev/null
