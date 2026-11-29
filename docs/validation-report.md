# Validation report

Status legend: **✅ Completed** (executed, passed) · **🟡 Partial**
(executed with a documented limitation) · **⬜ Untested** (not executed;
reason given). Nothing is marked completed unless it was run.

Environment: Linux x86_64 container, Docker 29.9, kind v0.33.0 node image
Kubernetes **v1.37.0**, tool versions as pinned in `scripts/versions.env`.
Test date: 2026-11-29.

## Summary

| # | Area | Status | Evidence |
|---|---|---|---|
| 1 | Application unit tests | ✅ | 17 tests, **98.98 % coverage** (gate: 85 %) |
| 2 | Lint / types | ✅ | ruff check + format, mypy `--strict`: 0 issues |
| 3 | Docker build + hardening | ✅ | builds; runs as UID 10001; no pip in runtime; read-only FS (Compose) |
| 4 | Docker Compose stack | ✅ | API + PostgreSQL healthy; CRUD verified; password via file secret |
| 5 | GitHub Actions YAML | ✅ | actionlint (with ShellCheck on `run:` blocks): 0 findings |
| 6 | GitHub Actions execution | ✅ | first CI run on GitHub: **7/7 jobs passed** incl. GHCR push, keyless signing, GitOps commit ([details](#github-actions)) |
| 7 | Helm lint | ✅ | `helm lint --strict`: app chart (all features + dev + production values), app-of-apps chart |
| 8 | Kubernetes manifest validation | ✅ | kubeconform `-strict`, K8s 1.37 + CRD schemas: **71/71 valid** |
| 9 | Kyverno policies (offline) | ✅ | `kyverno test`: **336/336** assertions; negative control produced exactly 2/2 expected failures |
| 10 | Kyverno policies (live cluster) | ✅ | `make policy-demo`: 28/28 admission verdicts match (2 admitted, 26 denied) |
| 11 | Secret scanning | ✅ | Gitleaks over full history + working changes: no leaks |
| 12 | Dependency scanning | ✅ | Trivy fs: 0 HIGH/CRITICAL; pip-audit `--strict`: no known vulnerabilities |
| 13 | IaC scanning | ✅ | Checkov: **1,121 passed, 0 failed**, 9 skips (each justified in code) |
| 14 | Image scanning | ✅ | Trivy gate blocked a real fixable HIGH (libzstd1); resolved via scoped, expiring exception (fix unpublished upstream) |
| 15 | SBOM | ✅ | Syft SPDX JSON (109 packages); attested to the image with Cosign |
| 16 | Signing | ✅ | GitHub: keyless OIDC signature + identity-bound verify (CI run #1); local: key-pair sign/attest/verify, wrong key rejected |
| 17 | GitOps synchronization | ✅ | local CI commits digest, then Argo CD Synced + Healthy; production via guarded promotion |
| 18 | Application health checks | ✅ | live, ready (DB + schema), aggregated health; probes drive rollout gating |
| 19 | Rollback | ✅ | fault-injection drills (not-Ready ×4, CrashLoop ×1) on two clusters; guard refused healthy and not-yet-failed envs; recovery in 7 s; 495/495 and 583/583 requests OK |
| 20 | Observability | ✅ | Prometheus scraping app (dev+prod) and Argo CD; 12 rules loaded; alert fired in drill; Loki holds JSON logs with `level`; 2 dashboards provisioned |
| 21 | `make` targets | ✅ | every target in `make help` executed; `make destroy && make deploy` from scratch run 5 times until clean (bugs found are listed below) |
| 22 | In-cluster signature verification | ⬜ | not implemented (roadmap); see [security.md](security.md#limitations-and-trade-offs-honest-list) |

## Details

### Application

```
$ make lint      # ruff check . / ruff format --check . / mypy app
All checks passed!  ·  Success: no issues found in 8 source files
$ make test
17 passed · Total coverage: 98.98%
```

Covered behaviours include: CRUD lifecycle, validation errors, request-id
propagation, readiness failing (and liveness staying green) when the DB is
unreachable, readiness/startup fault injection, password-file injection with
special characters, empty password file rejected, secrets absent from
`repr`, and a regression test for the schema bug below.

### Container and Compose

- `make build` / `make up`: API healthy, `/health/ready` reports
  `database: ok`, POST/GET verified; container `id` reports `uid=10001`;
  `python -m pip` absent in the runtime image; `read_only: true`,
  `cap_drop: ALL`, `no-new-privileges`.
- `make scan-image`: exit 0 (with the scoped `.trivyignore.yaml` entry);
  exit 1 without it, which confirms the gate is live.

### Static validation (`make validate`)

```
helm lint: 4 × "1 chart(s) linted, 0 chart(s) failed"
kubeconform: 71 resources found in 9 files - Valid: 71, Invalid: 0
kyverno test: 336 tests passed and 0 tests failed
actionlint, shellcheck, yamllint -s: no findings
```

### Security (`make security-scan`)

```
gitleaks: no leaks found (history + pre-commit)
trivy fs: 0 vulnerabilities, 0 secrets
pip-audit: No known vulnerabilities found
checkov: kubernetes 821 passed / dockerfile 85 passed / github_actions 215 passed, 0 failed
```

Findings fixed during the project rather than suppressed:

| Finding | Fix |
|---|---|
| Checkov CKV_K8S_35: DB password in an environment variable | app reads the password from a mounted file; URL carries no password |
| Checkov CKV_K8S_21: rendered objects in `default` | explicit `namespace` on every template |
| Checkov CKV_DOCKER_7: `FROM ${ARG}` not resolvable | literal `FROM tag@digest` (also lets Dependabot bump it) |
| Trivy: libzstd1 HIGH in base image | apt security upgrade at build time; fixed package not yet published, so a scoped exception expiring 2027-01-15 |
| Gitleaks/Trivy flagged git-ignored local secrets (`.env`, `.local/cosign.key`) | scans target repository content; git-ignored local state is not allow-listed |

### Local platform: full fresh deployment

`make destroy && make deploy` (with `AIRGAP=1`, required in the test
environment) was executed from nothing:

| Run | Result | Issue found → fix |
|---|---|---|
| 1 | failed at `make gitops` | first bootstrap against an *empty* Git server read a non-existent file → handled |
| 2 | dev Degraded | workload image (pinned PostgreSQL) not preloaded in air-gapped mode → bootstrap now preloads rendered workload images |
| 3 | **exit 0** (488 s); dev Healthy | `kyverno-policies` and `platform-namespaces` stuck `Unknown` |
| 4 | **exit 0** (467 s); same two apps `Unknown` | root cause: `InvalidSpecError`, Applications in sync waves -2/-1 were created before their AppProject (wave 0) → AppProjects moved to wave -10 |

| 5 | **exit 0** (476 s); **all 5 Applications Synced + Healthy** (production pending its first promotion, by design) | none: clean end-to-end run |

After run 5, on that fresh cluster: `make promote` (production Synced +
Healthy), `make policy-demo` (28/28), and a repeat rollback drill
([evidence/rollback-test-fresh-cluster.log](evidence/rollback-test-fresh-cluster.log)):
Degraded after 124 s, `SecureGitOpsRolloutStuck` firing, rollback to Healthy,
**583/583** user requests OK. That drill also exposed and fixed two more
issues:

- the rollback guard accepted a *Progressing* environment; it now acts only
  on **Degraded** (or `FORCE=1`). Re-tested: refused while the bad release
  had not yet failed, executed once it was Degraded;
- right after a rollout the HPA has no metrics for new pods, so Argo CD
  briefly reports Degraded; the health wait now requires Degraded to persist
  for 90 s.

### GitOps, promotion and policy (live)

- Dev: local CI built `sha-…`, Trivy gate passed, SBOM generated and
  attested, image signed and verified, digest committed, Argo CD
  **Synced + Healthy**.
- `make promote`: refused unless dev is Synced + Healthy, runs the committed
  digest, and the signature verifies; production became **Synced + Healthy**
  with an HPA reading real metrics (after adding metrics-server, see below).
- `make policy-demo`: 28/28 verdicts as expected. Deployments are denied by
  the named Kyverno policy (e.g. `Policy require-image-digest`); bare Pods
  are additionally denied by Pod Security Admission `restricted`.

### Rollback drill

See [rollback.md](rollback.md#tested-scenario-local-kind-cluster) and the raw
log [evidence/rollback-test.log](evidence/rollback-test.log).

### Observability

- Prometheus active targets: `securegitops` ×2 in each environment and the Argo CD
  controller, repo-server and server, all `up`.
- Rules: `securegitops.securegitops-dev.rules` and `…-prod.rules`, 6 each.
- Alert `SecureGitOpsRolloutStuck` fired 60 s after the progress deadline in
  the drill.
- Loki: `{container="api"}` streams per namespace with `level` label; sample
  line is the API's JSON with `request_id`.
- Grafana: datasources Prometheus, Loki, Alertmanager; dashboards
  *SecureGitOps / API* and *SecureGitOps / GitOps Delivery*.

## Bugs found by testing (and fixed)

| Bug | How it was found | Fix |
|---|---|---|
| Pods reported Ready but every write returned 503 | API call after first deploy | schema creation is retried by the readiness probe; regression test fails without the fix |
| Ingress kept Argo CD apps `Progressing` forever | first GitOps sync | Traefik publishes `127.0.0.1` as ingress endpoint |
| HPA made production `Degraded` | first promotion | metrics-server add-on |
| Error-rate alert counted readiness-probe 503s as user errors (and lost its namespace label) | rollback drill | SLI excludes probe/scrape routes; `sum by (namespace)` |
| `make setup` not idempotent | re-run | `uv venv --allow-existing` |
| Local force-push dropped deployed digests | redeploy | bootstrap carries deployed image refs forward |
| Empty Git server, air-gapped workload images, root-app race | fresh `make deploy` runs | see table above |
| Cosign v3 rejects `--tlog-upload=false` | local CI | offline signing config |
| Rollback guard allowed a Progressing (not yet failed) release | fresh-cluster drill | guard requires Degraded |
| Health wait failed on transient HPA warm-up Degraded | fresh-cluster promotion | 90 s Degraded grace period |
| Screenshot script ran with empty credentials (login pages) | review of captured images | script now refuses to run without credentials; images re-captured and checked |

## GitHub Actions

First run on GitHub after publishing:
[CI run #1](https://github.com/ShinobiDevOpsX/secure-gitops-platform/actions/runs/46298688591)
(push to `main`, commit `4f3231c`). **All 7 jobs succeeded on the first run:**

| Job | Result |
|---|---|
| Lint & unit tests | ✅ |
| Validate platform config | ✅ |
| Security scans / Secret detection (Gitleaks) | ✅ |
| Security scans / Dependency vulnerabilities (Trivy fs + pip-audit) | ✅ |
| Security scans / IaC security (Checkov) | ✅ |
| Build, scan, sign / Build, scan, SBOM, sign | ✅ image pushed to GHCR, keyless Cosign signature pushed and verified (identity `container-build.yaml@refs/heads/main`) |
| GitOps update (dev) / Commit digest to gitops/dev | ✅ signature re-verified, then `github-actions[bot]` committed `deploy(dev): secure-gitops-platform@a5a9fb4b0da7` |

- Published image: `ghcr.io/shinobidevopsx/secure-gitops-platform@sha256:a5a9fb4b0da70377dd66d53b0507ba81cd6598561134ad708867b21e35992976`;
  anonymous pull of the manifest returns 200 (package is public).
- Independent re-verification from the test sandbox was not possible
  (its network blocks the Sigstore TUF CDN); verification evidence is the
  two CI verification steps above.
- Not yet executed on GitHub: `promote.yaml` (needs the *Allow GitHub
  Actions to create pull requests* setting) and `rollback.yaml` (manual
  dispatch). Their local equivalents were tested. No cluster tracks the
  GitHub repository in this test; Argo CD tracked the local Git server.

## Not tested / limitations

- **Promotion PR and Rollback workflow on GitHub** have not been run yet
  (manual dispatch; promotion needs a repository setting). Their local
  equivalents were tested (`make promote`, `make rollback`).
- **In-cluster signature verification** (Kyverno `ImageValidatingPolicy`) is
  not implemented.
- **Multi-node behaviour** (topology spread, PDB during node drain) was not
  exercised: the local cluster has one node.
- **Load / performance testing** was not performed; no performance claims
  are made.
- The test environment needed `AIRGAP=1` (no direct egress from cluster
  nodes) and the automatic cgroup v1 / OOM-score compatibility settings;
  a standard Docker host needs neither.
