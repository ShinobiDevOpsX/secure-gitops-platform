# SecureGitOps Platform

[![CI](https://github.com/ShinobiDevOpsX/secure-gitops-platform/actions/workflows/ci.yaml/badge.svg)](https://github.com/ShinobiDevOpsX/secure-gitops-platform/actions/workflows/ci.yaml)
[![Security scan](https://github.com/ShinobiDevOpsX/secure-gitops-platform/actions/workflows/security-scan.yaml/badge.svg)](https://github.com/ShinobiDevOpsX/secure-gitops-platform/actions/workflows/security-scan.yaml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

A secure, pull-based Kubernetes delivery platform. Code moves from commit to
production through automated testing, security gates, a signed and
SBOM-attested container image, an Argo CD GitOps sync, and Kyverno admission
control, with Prometheus, Grafana and Loki showing whether each release is
healthy, and `git revert` as the rollback.

The whole loop (build, scan, sign, commit digest, sync, promote, break, roll
back) also runs **entirely on a laptop** with `make deploy`, on a kind cluster
with a local registry and a local Git server.

![Argo CD: platform and both environments Synced and Healthy](screenshots/argocd-applications.png)

## Contents

[Architecture](#architecture) · [Tech stack](#tech-stack) · [Features](#features) ·
[CI/CD](#cicd-pipeline) · [GitOps](#gitops-workflow) · [Security](#security) ·
[Quick start](#quick-start) · [Monitoring](#monitoring) · [Rollback](#rollback) ·
[Screenshots](#screenshots) · [Validation](#validation) · [Roadmap](#roadmap)

## Architecture

```mermaid
flowchart LR
    dev([Developer]) -->|push / PR| repo[(GitHub repo<br/>app + chart + gitops/)]
    subgraph ci [GitHub Actions]
        direction TB
        s1[Validate<br/>lint · types · tests · helm · kubeconform · kyverno test] --> s2[Security<br/>Gitleaks · Trivy · pip-audit · Checkov]
        s2 --> s3[Build<br/>immutable tag · GHCR]
        s3 --> s4[Supply chain<br/>Trivy gate · Syft SBOM · Cosign keyless sign + attest]
        s4 --> s5[GitOps update<br/>verify signature · commit digest to gitops/dev]
    end
    repo --> ci
    s3 --> ghcr[(GHCR)]
    s5 --> repo
    subgraph k8s [Kubernetes]
        argo[Argo CD] --> kyv{{Kyverno + Pod Security}}
        kyv --> d[dev] & p[production]
        d & p --> obs[Prometheus · Alertmanager · Loki · Grafana]
    end
    repo -->|pull| argo
    ghcr -->|pull by digest| d & p
    promote[[Promote: verify + PR]] --> repo
    rb[[Rollback: git revert]] --> repo
```

CI never holds cluster credentials; the cluster pulls desired state from
Git. Production changes only through a reviewed promotion PR. Details,
component responsibilities and design decisions:
**[docs/architecture.md](docs/architecture.md)**.

### Why GitOps instead of push-based deployment

A push pipeline (`kubectl apply` from CI) needs powerful cluster credentials
in CI, has no drift correction and rolls back by re-running old pipelines.
With pull-based GitOps the credentials never leave the cluster, Git is the
single auditable source of truth, Argo CD continuously reverts drift
(`selfHeal`), and rollback is a `git revert` of a known-good state. The cost
is one more component and up to one polling interval of latency.

## Tech stack

| Area | Tools (pinned versions in [`scripts/versions.env`](scripts/versions.env)) |
|---|---|
| Application | Python 3.13, FastAPI, SQLAlchemy 2.1, PostgreSQL 17, Uvicorn, pytest |
| Containers | Docker BuildKit, multi-stage, digest-pinned base, non-root, hash-locked deps |
| CI/CD | GitHub Actions (reusable workflows, SHA-pinned actions, OIDC), GHCR |
| Security | Gitleaks, Trivy, pip-audit, Checkov, Syft, Cosign (keyless), Kyverno 1.20, Pod Security Admission |
| GitOps | Argo CD 3.6 (app-of-apps, AppProjects, multi-source apps), Helm 4 |
| Kubernetes | kind (Kubernetes 1.37), Traefik, metrics-server, NetworkPolicies, HPA, PDB |
| Observability | kube-prometheus-stack (Prometheus, Alertmanager, Grafana), Loki, Grafana Alloy |
| Quality | ruff, mypy `--strict`, helm lint, kubeconform, actionlint, ShellCheck, yamllint |

## Features

- **Five-stage pipeline:** validation, security, build, supply chain, GitOps
  update. Each stage gates the next, and every scanner is blocking.
- **Immutable, verifiable artifacts:** images are referenced by `sha256` digest
  everywhere; keyless Cosign signatures and SBOM and vulnerability attestations
  are bound to this repository's workflow identity and re-verified before deploy
  and before promotion.
- **Least privilege:** workflow default `permissions: {}`, per-job grants, no
  stored secrets (only `GITHUB_TOKEN` and OIDC), and a checksum-verified
  toolchain instead of third-party scanner actions.
- **Policy as code:** eight Kyverno CEL `ValidatingPolicy` rules, with 336 CLI
  test assertions plus a live admission test against the running cluster.
- **Separate environments:** dev auto-deploys; production changes only by
  reviewed PR, self-heals, and never auto-prunes.
- **Reliable rollouts:** `maxUnavailable: 0`, startup, liveness and readiness
  probes, a 120 s progress deadline mapped to Argo CD *Degraded*, rollout alerts,
  and a guarded `git revert` rollback.
- **Observability:** RED metrics, Kubernetes workload metrics, JSON logs in
  Loki, two provisioned Grafana dashboards and six alert rules per environment.
- **Reproducible locally:** one command builds the whole platform, including
  air-gapped image delivery for restricted networks.

## CI/CD pipeline

| Stage | Job | What runs |
|---|---|---|
| 1 Source validation | `test`, `validate` | ruff, ruff format, mypy strict, pytest (85 % coverage gate), helm lint, kubeconform, Kyverno tests, actionlint, ShellCheck, yamllint |
| 2 Security validation | `security-scan.yaml` | Gitleaks (full history), Trivy fs, pip-audit, Checkov (Dockerfile, rendered manifests, workflows), all with SARIF to code scanning |
| 3 Container build | `container-build.yaml` | BuildKit, `sha-<commit>` tag, push by digest, SLSA provenance |
| 4 Supply chain | `container-build.yaml` | Trivy image gate, Syft SBOM (SPDX + CycloneDX), Cosign sign + SBOM/vuln attestations, identity-bound verify |
| 5 GitOps update | `gitops-update.yaml` | verify signature, write digest to `gitops/dev/values.yaml`, commit |

Pull requests run stages 1 to 4 without pushing, signing or deploying. A weekly
scheduled scan catches new CVEs in unchanged code. `promote.yaml` and
`rollback.yaml` are manual, audited workflows.

## GitOps workflow

```
main ── CI ──► gitops/dev/values.yaml (digest) ──► Argo CD syncs securegitops-dev
                                                     │ healthy?
Promote workflow ── verify signature + attestations ─┴─► PR: gitops/production/values.yaml
                                     review + merge ──► Argo CD syncs securegitops-prod
```

- `platform` (app-of-apps) manages two **AppProjects** and four
  **Applications**: namespaces, Kyverno policies, dev, production.
- The `securegitops` project can only deploy namespaced resources into the
  two application namespaces.
- Each environment Application is multi-source: the chart and that
  environment's values come from the same commit, so one SHA describes the
  whole deployment.

## Security

Layered and enforcing. Summary of the Kyverno policies:

| Policy | Enforces |
|---|---|
| `disallow-privileged-containers` | no privileged containers, no host namespaces |
| `require-run-as-non-root` | `runAsNonRoot`, never UID 0 |
| `restrict-capabilities` | drop `ALL`; add back only `NET_BIND_SERVICE` |
| `require-requests-limits` | CPU and memory requests and limits |
| `restrict-image-registries` | approved registries only |
| `disallow-latest-tag` | explicit tag or digest; never `:latest` |
| `require-image-digest` | digests in production |
| `require-security-context` | no privilege escalation, read-only root FS, seccomp |

Full controls, secrets handling, accepted risks (each with justification
and expiry) and known limitations: **[docs/security.md](docs/security.md)**.

## Quick start

Requirements: Docker, GNU Make, Git, curl, jq, openssl, Python 3.13 (and
optionally `uv`). Everything else is installed into `.tools/` by `make setup`.

```bash
git clone https://github.com/ShinobiDevOpsX/secure-gitops-platform.git
cd secure-gitops-platform
make setup                 # pinned, checksum-verified toolchain

# Option A: just the API (Docker Compose)
make up                    # http://localhost:8000/docs

# Option B: the full platform on kind (about 6 GB RAM)
make deploy                # cluster, add-ons, secrets, GitOps, local CI, status
make promote               # promote what runs in dev to production
make status                # URLs + credentials
```

| Service | URL |
|---|---|
| API dev / production | http://api.dev.localtest.me:8080/docs · http://api.localtest.me:8080/docs |
| Argo CD | http://argocd.localtest.me:8080 (`admin`, password from `make status`) |
| Grafana | http://grafana.localtest.me:8080 (`admin`, password from `make status`) |
| Prometheus / Alertmanager | http://prometheus.localtest.me:8080 · http://alertmanager.localtest.me:8080 |

Common targets (`make help` lists all):

```
make test lint validate security-scan    # what CI runs
make build scan-image sbom               # image + Trivy gate + SBOM
make policy-demo                         # live Kyverno / PSA admission test
make break ENV=dev MODE=readiness        # ship a deliberately broken release
make rollback ENV=dev                    # guarded git-revert rollback
make destroy                             # tear everything down
```

GitHub setup (repository settings, environments, branch protection, GHCR
visibility) and restricted-network options:
**[docs/deployment.md](docs/deployment.md)**.

## Monitoring

- **Grafana, *SecureGitOps / API*:** request rate, 5xx ratio, p50/p95/p99
  latency, DB status, ready replicas, restarts, per-pod CPU and memory against
  limits, deployment replicas, rollout progress, log volume by level, and
  live logs.
- **Grafana, *SecureGitOps / GitOps Delivery*:** Argo CD application
  health and sync status, sync history, reconciliation time, firing alerts.
- **Alerts** (PrometheusRule shipped with the chart, per environment):
  high error rate, high p95 latency, database down, pods not ready, rollout
  stuck, container restarting. Each critical alert links to its runbook.
- **Logs:** the API writes one JSON object per line (with `request_id`).
  Alloy ships them to Loki and promotes `level` to a label.

The observability stack is installed independently with `make monitoring`.

## Rollback

Detection is automatic; execution is a deliberate, guarded `git revert`.

```bash
make rollback ENV=dev          # acts only if the environment is Degraded
```

Tested locally with a deliberately broken release: Argo CD reported
**Degraded 2 minutes** after the push (progress deadline), the
`SecureGitOpsRolloutStuck` alert fired, the rollback restored **Healthy in 7
seconds**, and **495 of 495** user requests succeeded during the incident,
because the old pods kept serving (`maxUnavailable: 0`). A crash-loop variant
was also tested. See **[docs/rollback.md](docs/rollback.md)**.

## Troubleshooting

See **[docs/troubleshooting.md](docs/troubleshooting.md)**: Argo CD
health and sync errors, admission denials, readiness failures, database
issues, local-cluster quirks (cgroup v1, nested containers, registry rate
limits) and CI permissions.

## Screenshots

All captured from the running local platform.

| | |
|---|---|
| ![API dashboard](screenshots/grafana-api-dashboard.png) **Grafana: API (RED + workload)** | ![GitOps dashboard](screenshots/grafana-gitops-delivery.png) **Grafana: GitOps delivery** |
| ![Logs](screenshots/grafana-loki-logs.png) **Loki: structured API logs** | ![Swagger](screenshots/api-swagger-docs.png) **API documentation (OpenAPI)** |
| ![Degraded](screenshots/argocd-dev-tree-degraded.png) **Argo CD: broken release detected (old pods still serving)** | ![Alert](screenshots/prometheus-alert-firing.png) **Prometheus: rollout-stuck alert firing** |

## Validation

Everything listed as passing was executed; see
**[docs/validation-report.md](docs/validation-report.md)** for commands,
results, and what is partial or untested.

## Roadmap

- In-cluster signature verification with a Kyverno `ImageValidatingPolicy`
  (keyless, GitHub OIDC identity) for production namespaces.
- Argo CD Image Updater or Kargo for promotion orchestration and progressive
  delivery (Argo Rollouts canary with Prometheus analysis for automated,
  metric-driven abort).
- External Secrets Operator and a managed PostgreSQL; Alembic migrations as a
  pre-sync hook.
- Separate GitOps configuration repository and multi-cluster ApplicationSets.
- OpenTelemetry tracing (Tempo) correlated with logs through `request_id`.
- Terraform for a managed cluster (EKS/GKE) with the same bootstrap.

## License

[Apache-2.0](LICENSE)
