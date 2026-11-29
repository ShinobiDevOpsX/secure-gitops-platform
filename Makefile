# SecureGitOps Platform - developer entry point.
# Run `make help` for the list of targets. Every target is also what CI runs,
# so "works locally" and "works in CI" mean the same thing.

SHELL       := bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help
MAKEFLAGS   += --no-print-directory

ROOT      := $(abspath .)
TOOLS     := $(ROOT)/.tools/bin
VENV      := $(ROOT)/.tools/venv
APP_VENV  := $(ROOT)/application/.venv
export PATH := $(TOOLS):$(VENV)/bin:$(PATH)

PYTHON    ?= python3.13
IMAGE     ?= securegitops-api:local
CHART     := helm/securegitops
RENDERED  := .local/rendered
K8S_VERSION ?= 1.37.0
CRD_SCHEMAS := https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json
CHECKOV_ARGS ?= --compact --quiet
# Extra flags for `docker build`, e.g. proxy / CA settings on restricted networks.
DOCKER_BUILD_FLAGS ?=
export DOCKER_BUILD_FLAGS

##@ Setup
.PHONY: help setup lock env
help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"} /^##@/ {printf "\n\033[1m%s\033[0m\n", substr($$0, 5)} /^[a-zA-Z_-]+:.*?##/ {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

setup: ## Install the pinned toolchain (.tools/) and Python environments
	./scripts/install-tools.sh
	@command -v uv >/dev/null && UV=1 || UV=0; \
	if [[ $$UV == 1 ]]; then \
	  uv venv -q --allow-existing --python 3.13 $(VENV) && uv pip install -q --python $(VENV)/bin/python --require-hashes -r .github/tools-requirements.txt; \
	  uv venv -q --allow-existing --python 3.13 $(APP_VENV) && uv pip install -q --python $(APP_VENV)/bin/python --require-hashes -r application/requirements-dev.txt; \
	else \
	  $(PYTHON) -m venv $(VENV) && $(VENV)/bin/pip install -q --require-hashes -r .github/tools-requirements.txt; \
	  $(PYTHON) -m venv $(APP_VENV) && $(APP_VENV)/bin/pip install -q --require-hashes -r application/requirements-dev.txt; \
	fi
	@echo "setup complete"

lock: ## Re-resolve and hash-lock all Python dependencies (requires uv)
	cd application && uv pip compile requirements.in --generate-hashes --python-version 3.13 --python-platform linux --no-header -q -o requirements.txt
	cd application && uv pip compile requirements-dev.in --generate-hashes --python-version 3.13 --python-platform linux --no-header -q -o requirements-dev.txt
	uv pip compile .github/tools-requirements.in --generate-hashes --python-version 3.13 --python-platform linux --no-header -q -o .github/tools-requirements.txt

env: ## Generate a random local database password in .local/secrets/ (git-ignored)
	@mkdir -p .local/secrets && chmod 700 .local/secrets
	@# 0644 inside a 0700 directory: readable by the container's non-root user
	@# through the bind mount, not by other users on the host.
	@f=.local/secrets/db_password; [[ -s $$f ]] && echo "$$f exists (kept)" || \
	  { openssl rand -hex 24 > $$f; chmod 644 $$f; echo "$$f created"; }

##@ Application
.PHONY: lint test build up down
lint: ## Ruff lint + format check + mypy (strict)
	cd application && $(APP_VENV)/bin/ruff check . && $(APP_VENV)/bin/ruff format --check . && $(APP_VENV)/bin/mypy app

test: ## Unit tests with coverage gate (85%)
	cd application && $(APP_VENV)/bin/pytest

build: ## Build the container image (securegitops-api:local)
	docker buildx build --load $(DOCKER_BUILD_FLAGS) \
	  --build-arg VERSION=local --build-arg GIT_SHA=$$(git rev-parse --short HEAD 2>/dev/null || echo local) \
	  -t $(IMAGE) application

up: env build ## Run API + PostgreSQL with Docker Compose -> http://localhost:8000/docs
	docker compose up -d --no-build --wait
	@echo "API: http://localhost:8000/docs"

down: ## Stop the Docker Compose stack (keeps the database volume)
	docker compose down

##@ Validation
.PHONY: validate helm-lint render kubeconform kyverno-test actionlint shellcheck yamllint
validate: helm-lint kubeconform kyverno-test actionlint shellcheck yamllint ## Run every static validation
	@echo "validate: all checks passed"

helm-lint: ## helm lint (strict) for the app chart and the Argo CD app-of-apps
	helm lint $(CHART) --strict -f $(CHART)/ci/lint-values.yaml
	for env in dev production; do \
	  helm lint $(CHART) --strict -f gitops/$$env/values.yaml --set image.digest=sha256:$$(printf '0%.0s' {1..64}); \
	done
	helm lint infrastructure/argocd/apps --strict

render: ## Render every manifest set into $(RENDERED)/ (input for kubeconform/Checkov)
	rm -rf $(RENDERED) && mkdir -p $(RENDERED)
	helm template securegitops $(CHART) -n securegitops-ci -f $(CHART)/ci/lint-values.yaml > $(RENDERED)/chart-all-features.yaml
	for env in dev production; do \
	  helm template securegitops $(CHART) -n securegitops-$$env -f gitops/$$env/values.yaml \
	    --set image.digest=sha256:$$(printf '0%.0s' {1..64}) > $(RENDERED)/chart-$$env.yaml; \
	done
	helm template platform infrastructure/argocd/apps > $(RENDERED)/argocd-apps.yaml
	cp infrastructure/argocd/root-app.yaml infrastructure/kubernetes/namespaces.yaml $(RENDERED)/
	kubectl kustomize infrastructure/kyverno/policies > $(RENDERED)/kyverno-policies.yaml
	kubectl kustomize infrastructure/kyverno/overlays/local > $(RENDERED)/kyverno-policies-local.yaml
	kubectl kustomize infrastructure/monitoring/dashboards > $(RENDERED)/dashboards.yaml

kubeconform: render ## Validate rendered manifests against Kubernetes + CRD schemas
	kubeconform -strict -summary -kubernetes-version $(K8S_VERSION) \
	  -schema-location default -schema-location '$(CRD_SCHEMAS)' $(RENDERED)/*.yaml

kyverno-test: ## Kyverno CLI tests: valid and invalid workloads against every policy
	kyverno test infrastructure/kyverno/tests

actionlint: ## Lint GitHub Actions workflows (with shellcheck on run: blocks)
	actionlint -shellcheck $$(command -v shellcheck)

shellcheck: ## Lint shell scripts
	shellcheck scripts/*.sh

yamllint: ## Lint YAML (style + syntax) outside Helm templates
	yamllint -s .

##@ Security
.PHONY: security-scan gitleaks trivy-fs pip-audit checkov scan-image sbom
security-scan: gitleaks trivy-fs pip-audit checkov ## Run every security scanner (blocking)
	@echo "security-scan: no blocking findings"

gitleaks: ## Secret scan: full git history + uncommitted changes to tracked files
	@# Scans what Git tracks. Git-ignored local secrets (.env, .local/) are real
	@# secrets by design and are deliberately not allow-listed: if one were ever
	@# committed, this target and CI would both flag it.
	gitleaks git --redact --no-banner .
	gitleaks git --pre-commit --redact --no-banner .

trivy-fs: ## Dependency + secret scan (fails on fixable HIGH/CRITICAL)
	@# Skips git-ignored local state (generated keys, toolchain, venvs) that
	@# never exists in CI; committed content is what is scanned, and secrets in
	@# Git history are covered by `make gitleaks`.
	trivy fs --skip-dirs .local --skip-dirs .tools --skip-dirs application/.venv --quiet --ignorefile .trivyignore.yaml --scanners vuln,secret --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 .

pip-audit: ## Python dependency audit against the PyPI advisory database
	$(APP_VENV)/bin/pip-audit --strict --require-hashes --disable-pip -r application/requirements.txt

checkov: render ## IaC scan: Dockerfile, rendered Kubernetes, GitHub Actions
	checkov --config-file .checkov.yaml -d $(RENDERED) --framework kubernetes $(CHECKOV_ARGS)
	checkov --config-file .checkov.yaml -f application/Dockerfile --framework dockerfile $(CHECKOV_ARGS)
	checkov --config-file .checkov.yaml -d . --framework github_actions $(CHECKOV_ARGS)

scan-image: build ## Trivy scan of the locally built image (fails on fixable HIGH/CRITICAL)
	trivy image --quiet --ignorefile .trivyignore.yaml --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 $(IMAGE)

sbom: build ## SBOM of the local image (SPDX JSON in .local/)
	mkdir -p .local && syft scan docker:$(IMAGE) -q -o spdx-json=.local/sbom.spdx.json
	@echo "SBOM written to .local/sbom.spdx.json"

##@ Local platform (kind)
.PHONY: cluster addons monitoring secrets gitops ci-local deploy promote rollback break policy-demo status destroy clean
cluster: ## Create kind cluster + local registry + local Git server
	./scripts/cluster-up.sh

addons: ## Install Traefik, metrics-server, monitoring, Kyverno, Argo CD (Helm, pinned)
	./scripts/addons-up.sh

monitoring: ## Install only the observability stack (Prometheus, Grafana, Loki, Alloy)
	./scripts/addons-up.sh monitoring

secrets: ## Create runtime secrets with random values (never stored in Git)
	./scripts/create-secrets.sh

gitops: ## Push HEAD to the GitOps server and apply the Argo CD root app
	./scripts/gitops-bootstrap.sh

ci-local: ## Local pipeline: build -> scan -> SBOM -> sign -> commit digest -> wait for Argo CD
	./scripts/local-ci.sh

deploy: cluster addons secrets gitops ci-local status ## Full local platform, end to end

promote: ## Promote the image running in dev to production (guarded)
	./scripts/promote.sh

rollback: ## Roll back an environment via git revert: make rollback ENV=dev [FORCE=1]
	./scripts/rollback.sh $(or $(ENV),dev) $(if $(FORCE),--force,)

break: ## Ship a deliberately broken release: make break ENV=dev MODE=readiness|startup
	./scripts/fault-inject.sh $(or $(ENV),dev) $(or $(MODE),readiness)

policy-demo: ## Live admission test: valid and invalid workloads against the running cluster
	./scripts/policy-demo.sh

status: ## Show URLs, credentials and Argo CD application state
	./scripts/status.sh

destroy: ## Delete the kind cluster, local registry and Git server
	-kind delete cluster --name securegitops
	-docker rm -f kind-registry gitops-git
	-docker compose down -v
	rm -rf .local

clean: ## Remove build outputs and caches (keeps .tools)
	rm -rf .local application/.pytest_cache application/.mypy_cache application/.ruff_cache application/.coverage application/coverage.xml application/junit.xml
