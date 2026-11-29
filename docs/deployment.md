# Deployment

There are three ways to run the project, from lightest to complete.

| Mode | What you get | Needs |
|---|---|---|
| **Docker Compose** | API + PostgreSQL on `localhost:8000` | Docker |
| **Local platform (kind)** | Full GitOps loop: Argo CD, Kyverno, Traefik, Prometheus, Grafana, Loki, dev + production, local CI, promotion, rollback | Docker, ~6 GB RAM, 4 CPUs |
| **GitHub** | Real CI/CD with GHCR, keyless Cosign signing, promotion PRs; any cluster running Argo CD can track the repo | GitHub repo + a cluster |

## Prerequisites

- Docker 24+ with Buildx and Compose v2
- GNU Make, Bash 4+, Git, curl, jq, openssl, Python 3.13
- [`uv`](https://docs.astral.sh/uv/) (recommended; `make setup` falls back to `venv` + `pip`)

Everything else (kind, kubectl, Helm, Trivy, Gitleaks, Syft, Cosign,
Kyverno CLI, kubeconform, actionlint, ShellCheck, Argo CD CLI, Checkov,
yamllint) is installed by `make setup` into `.tools/` at the versions pinned
in `scripts/versions.env`, with SHA-256 checksums verified.

```bash
git clone https://github.com/ShinobiDevOpsX/secure-gitops-platform.git
cd secure-gitops-platform
make setup
```

## 1. Docker Compose

```bash
make up        # builds the image, generates a random DB password, starts the stack
open http://localhost:8000/docs
make down
```

## 2. Local platform on kind

```bash
make deploy    # cluster -> add-ons -> secrets -> GitOps bootstrap -> local CI -> status
```

What `make deploy` does:

| Step | Target | Result |
|---|---|---|
| 1 | `make cluster` | kind cluster `securegitops` (Kubernetes 1.37), local registry (`localhost:5001`), local Git server (`localhost:3000`) |
| 2 | `make addons` | Traefik, metrics-server, kube-prometheus-stack, Loki, Alloy, Kyverno, Argo CD via pinned Helm charts |
| 3 | `make secrets` | namespaces + random DB and Grafana passwords (never in Git) |
| 4 | `make gitops` | pushes `HEAD` to the local Git server, applies the Argo CD root app |
| 5 | `make ci-local` | build, Trivy gate, SBOM, push, Cosign sign + SBOM attestation, commit digest to `gitops/dev`, wait for Argo CD Healthy |
| 6 | `make status` | prints URLs and credentials |

Then:

```bash
make promote                     # dev -> production (guarded: Healthy + signature)
make policy-demo                 # live admission test against Kyverno + PSA
make break ENV=dev MODE=readiness && make rollback ENV=dev   # failure drill
make destroy                     # remove everything
```

### Endpoints

`*.localtest.me` is public DNS that resolves to `127.0.0.1`; Traefik
listens on port 8080.

| Service | URL | Credentials |
|---|---|---|
| API (dev) | http://api.dev.localtest.me:8080/docs | n/a |
| API (production) | http://api.localtest.me:8080/docs | n/a |
| Argo CD | http://argocd.localtest.me:8080 | `admin` / printed by `make status` |
| Grafana | http://grafana.localtest.me:8080 | `admin` / printed by `make status` |
| Prometheus | http://prometheus.localtest.me:8080 | n/a |
| Alertmanager | http://alertmanager.localtest.me:8080 | n/a |
| Local Git server | http://localhost:3000 | `gitops` / `.local/git-credentials` |

Grafana dashboards are in the **SecureGitOps** folder: *SecureGitOps / API*
(RED metrics, pod CPU/memory, replicas, rollout progress, logs) and
*SecureGitOps / GitOps Delivery* (Argo CD application health, syncs,
reconciliation time, firing alerts).

If your DNS resolver blocks rebinding to `127.0.0.1`, add the hosts to
`/etc/hosts`:

```
127.0.0.1 api.dev.localtest.me api.localtest.me argocd.localtest.me grafana.localtest.me prometheus.localtest.me alertmanager.localtest.me
```

### Restricted networks

| Situation | Setting |
|---|---|
| Cluster nodes cannot reach public registries | `AIRGAP=1 make deploy`: host pulls every image and loads it into the node; digest-pinned images go through a local mirror so their digest is unchanged |
| Docker Hub rate limit (shared egress IP) | preload uses `mirror.gcr.io` for Docker Hub images by default (`DOCKERHUB_MIRROR=""` disables) |
| TLS-intercepting proxy for image builds | `DOCKER_BUILD_FLAGS="--secret id=ca_bundle,src=/path/ca.pem"`: the Dockerfile trusts it for pip/apt in that build step only; it is never stored in a layer |
| TLS-intercepting proxy for kind nodes | `KIND_NODE_CA_BUNDLE=/path/ca.pem make cluster` |
| cgroup v1 host / no `CAP_SYS_RESOURCE` (nested containers) | detected automatically by `make cluster`, which adds the needed kubelet/containerd compatibility settings (normal hosts are unaffected) |

## 3. GitHub

### One-time repository settings

1. **Actions, then General, then Workflow permissions:** keep *Read repository
   contents* as the default (jobs request what they need) and enable **Allow
   GitHub Actions to create and approve pull requests** (used by
   `promote.yaml`).
2. **Code security:** enable code scanning so the SARIF uploads
   (Gitleaks, Trivy, Checkov) appear under *Security*. This is free for public
   repositories.
3. **Environments:** create `dev` and `production`; add *required reviewers*
   to `production` (used by the Rollback workflow).
4. **Branch protection on `main`:** require pull requests, CODEOWNERS
   review and the `CI` checks. Allow `github-actions[bot]` to bypass so the
   dev digest commit can land (or use a GitHub App token).
5. **After the first successful build**, check the package visibility
   (*Packages, then secure-gitops-platform*). For this public repository the
   package inherited **public** visibility, so clusters pull it anonymously.
   For a private repository, add an `imagePullSecret` to the chart values.

No secrets need to be created: the pipeline uses `GITHUB_TOKEN` and OIDC only.

### Pipeline

```
push to main ──► CI
                 ├─ test         ruff, mypy, pytest (+ JUnit, coverage)
                 ├─ validate     make validate
                 ├─ security     Gitleaks, Trivy fs, pip-audit, Checkov  (SARIF)
                 ├─ build        BuildKit → GHCR (sha tag, digest), Trivy gate,
                 │               Syft SBOM, Cosign sign + attest, verify
                 └─ deploy-dev   verify signature → commit digest to gitops/dev
pull request ──► test + validate + security + build/scan (no push, no sign, no deploy)
schedule     ──► security scan weekly (new CVEs in unchanged code)
manual       ──► Promote to production (PR) · Rollback (git revert)
```

### Pointing a cluster at GitHub

On any cluster with the add-ons installed (`make addons` against your
kube-context, or your own installation):

```bash
GITOPS_MODE=github ./scripts/gitops-bootstrap.sh
```

Argo CD then tracks `https://github.com/ShinobiDevOpsX/secure-gitops-platform.git`
(public, so no repository credentials are needed). The base Kyverno policies
(without the local-registry overlay) are applied in this mode.

### Promotion

Actions, then **Promote to production**, then *Run workflow* with a reason. The
workflow verifies the signature, SBOM and vulnerability attestations of the
digest running in dev and opens a PR changing only
`gitops/production/values.yaml`. Check the dev Application in Argo CD, then
merge; Argo CD syncs production.
