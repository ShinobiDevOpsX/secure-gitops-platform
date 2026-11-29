# Security

Controls are layered so that each one catches what the previous one can
miss. Every control below is enforcing: a finding fails the build or the
admission request. Accepted risks are written down with a justification and,
where possible, an expiry, never silenced with `|| true`.

## Controls by stage

| Stage | Control | Blocks on | Where |
|---|---|---|---|
| Code | Ruff (incl. `flake8-bandit` S rules), mypy `--strict`, 85 % coverage gate | any lint/type error, coverage drop | `ci.yaml` / `make lint test` |
| Secrets | Gitleaks over the **full Git history** (+ uncommitted changes locally) | any secret | `security-scan.yaml` / `make gitleaks` |
| Dependencies | Trivy fs and pip-audit (PyPI advisory DB); every dependency is hash-locked (`--require-hashes`) | fixable HIGH/CRITICAL; any known vuln (pip-audit `--strict`) | `security-scan.yaml` / `make trivy-fs pip-audit` |
| IaC | Checkov on the Dockerfile, the **rendered** Helm/Kubernetes manifests and the workflows (1,121 checks, 0 failures) | any failed check | `security-scan.yaml` / `make checkov` |
| Config | helm lint `--strict`, values JSON schema, kubeconform `-strict` (incl. CRDs), Kyverno CLI tests, actionlint, shellcheck, yamllint | any error | `ci.yaml` / `make validate` |
| Image | Trivy image scan | fixable HIGH/CRITICAL | `container-build.yaml` / `make scan-image` |
| Supply chain | Syft SBOM (SPDX + CycloneDX); Cosign **keyless** signature + SBOM and vulnerability attestations; BuildKit SLSA provenance (`mode=max`) | signing/verification failure | `container-build.yaml` |
| Deploy | Signature re-verified (identity-bound) before the digest is written to Git and again before promotion | invalid signature/attestation | `gitops-update.yaml`, `promote.yaml` |
| Admission | Kyverno (8 policies) + Pod Security Admission `restricted` | any violation | cluster |
| Runtime | NetworkPolicies (default-deny ingress), read-only root FS, no capabilities, seccomp, non-root, no SA token | n/a | Helm chart |

## Kyverno policy set

All are `policies.kyverno.io/v1 ValidatingPolicy` (CEL), enforce mode
(`Deny`), applied to namespaces labelled `securegitops.io/policy=enforced`,
with autogen for Deployments, StatefulSets, DaemonSets, Jobs, CronJobs and
ReplicaSets, so a bad Deployment is rejected at sync time and not later at
Pod creation.

| Policy | Rule |
|---|---|
| `disallow-privileged-containers` | no `privileged: true`; no `hostNetwork`/`hostPID`/`hostIPC` |
| `require-run-as-non-root` | `runAsNonRoot: true` (pod or every container); never `runAsUser: 0` |
| `restrict-capabilities` | `drop: [ALL]` on every container; only `NET_BIND_SERVICE` may be added |
| `require-requests-limits` | CPU **and** memory requests **and** limits on every container |
| `restrict-image-registries` | images only from `ghcr.io/shinobidevopsx/` and the pinned `postgres` image (local overlay adds the kind registry) |
| `disallow-latest-tag` | explicit tag or digest required; `:latest` never allowed |
| `require-image-digest` | **production** (`securegitops.io/tier=production`) requires `@sha256:` digests |
| `require-security-context` | `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `RuntimeDefault`/`Localhost` seccomp |

Evidence:

- `make kyverno-test`: **336 assertions** (14 cases × Pod and Deployment ×
  8 policies) pass offline. A negative control (two deliberately wrong
  expectations) produces exactly two failures, so the suite cannot pass
  vacuously.
- `make policy-demo`: the same 28 workloads are submitted to the **live**
  cluster with a server-side dry run; the compliant ones are admitted and all
  26 non-compliant ones are denied, by Kyverno and/or Pod Security Admission.

## Secrets handling

- **Nothing secret is in Git.** Database and Grafana passwords are generated
  at deploy time (`scripts/create-secrets.sh`, `openssl rand`) and created
  only if absent, so re-running never rotates a password out from under a
  running database.
- The API receives the DB password as a **mounted file** (`0440`) and builds
  the connection URL itself; `APP_DATABASE_URL` contains no password. The
  value is a pydantic `SecretStr` and never appears in logs or `repr()`
  (unit-tested).
- Docker Compose uses the same pattern with a file-based Compose secret.
- **CI holds no long-lived credentials.** GHCR uses the per-run
  `GITHUB_TOKEN`; signing uses GitHub OIDC (keyless Fulcio certificate bound
  to `container-build.yaml@refs/heads/main`). No `secrets.*` beyond
  `GITHUB_TOKEN` are referenced.
- Local signing uses a key pair generated on first run into `.local/`
  (git-ignored) with an offline signing config: nothing is uploaded to a
  public transparency log from a developer machine.
- In a real cluster, replace `create-secrets.sh` with External Secrets
  Operator (or the CSI Secrets Store driver) syncing from a secret manager;
  the chart only references `database.existingSecret`.

## GitHub Actions hardening

- Workflow-level `permissions: {}`; each job requests only what it needs
  (`contents: write` exists only in the GitOps-update, promote and rollback
  jobs; `id-token: write` only in the build job).
- Every third-party action is pinned to a full commit SHA (Dependabot keeps
  them current).
- Scanner binaries are installed by `scripts/install-tools.sh` and verified
  against the projects' published SHA-256 checksums. Marketplace scanner
  actions are avoided after the 2026 incident in which `trivy-action` tags
  were re-pointed to malicious commits.
- `persist-credentials: false` on checkouts that do not push.
- `workflow_dispatch` inputs are passed through `env:`, never interpolated
  into `run:` scripts (prevents script injection).
- Build workflow has no user inputs. Pull requests build and scan but never
  push, sign or deploy.

## Container hardening

Multi-stage build, digest-pinned base, hash-verified wheels, Debian security
updates applied at build time over HTTPS, no `pip` in the runtime image,
numeric non-root UID 10001, works with `readOnlyRootFilesystem`, `HEALTHCHECK`,
OCI labels with source/revision. Kubernetes adds: drop ALL capabilities,
no privilege escalation, `RuntimeDefault` seccomp, `automountServiceAccountToken: false`,
a 64 Mi `emptyDir` for `/tmp`.

## Accepted risks and exceptions

| Item | Scope | Justification | Expiry |
|---|---|---|---|
| `CVE-2026-124851` (libzstd1, HIGH) | exact package purl in `.trivyignore.yaml` | Fixed build `+deb13u1` is not yet published to trixie / trixie-updates / trixie-security (verified with `apt-cache policy`); the image installs it automatically once published | **2027-01-15**, after which the gate fails again |
| Checkov `CKV_K8S_40` | PostgreSQL StatefulSet only (annotation) | Official image's unprivileged UID is 70; remapping needs nss_wrapper, absent in alpine | n/a |
| Checkov `CKV_K8S_8/9` | `helm test` pod only (annotation) | one-shot test hook; probes do not apply | n/a |
| Checkov `CKV_GHA_7` | repository (`.checkov.yaml`) | dispatch inputs exist only on promote/rollback, which move an existing signed digest and do not build | n/a |

## Limitations and trade-offs (honest list)

- **Admission-time signature verification is not enforced in-cluster.**
  Signatures are verified in CI before the digest reaches Git and before
  promotion, and Git is the only path to the cluster. A Kyverno
  `ImageValidatingPolicy` (keyless, GitHub OIDC identity) would close the gap
  of someone with direct cluster access deploying an unsigned image; it is
  not enabled because the local kind cluster has no route to the public
  Sigstore infrastructure. It is the first item on the roadmap.
- **Local mode trusts a local key.** The kind workflow signs with a
  developer key pair and skips transparency-log upload. This proves the
  sign-then-verify flow, not the keyless identity binding, which only runs on
  GitHub.
- **Single-replica platform components** (Kyverno, Argo CD, Loki) are sized
  for a laptop. Kyverno's webhook fails closed for enforced namespaces, so in
  production run three admission replicas.
- **In-chart PostgreSQL** is for demonstration; production should use a
  managed database (the chart supports `postgresql.enabled=false` +
  `database.host`).
- **Debian upgrades at build time** trade bit-for-bit build reproducibility
  for patch latency; the *artifact* is still immutable (digest).
- **GHCR package visibility:** the first push creates a private package;
  make it public (or add an `imagePullSecret`) so the cluster can pull it.
- **Argo CD admin** uses the generated initial password locally; production
  should use SSO (Dex/OIDC) and disable the local admin.
