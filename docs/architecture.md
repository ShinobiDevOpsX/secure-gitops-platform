# Architecture

SecureGitOps is a pull-based delivery platform: CI produces **verified,
immutable artifacts** and records the desired state in Git; Argo CD
**pulls** that state into Kubernetes; Kyverno refuses anything that breaks
the security baseline at admission time; Prometheus, Grafana and Loki show
whether a change is healthy; and Git history is both the audit log and the
rollback mechanism.

## End-to-end flow

```mermaid
flowchart LR
    dev([Developer]) -->|git push / PR| repo[(GitHub repository<br/>app + chart + gitops/)]

    subgraph ci [GitHub Actions - least-privilege jobs]
        direction TB
        s1[1 Source validation<br/>ruff, mypy, pytest,<br/>helm lint, kubeconform,<br/>kyverno test, actionlint]
        s2[2 Security validation<br/>Gitleaks, Trivy fs,<br/>pip-audit, Checkov]
        s3[3 Build<br/>BuildKit, hash-locked deps,<br/>immutable sha tag]
        s4[4 Supply chain<br/>Trivy image gate, Syft SBOM,<br/>Cosign keyless sign + attest]
        s5[5 GitOps update<br/>verify signature,<br/>commit digest to gitops/dev]
        s1 --> s2 --> s3 --> s4 --> s5
    end

    repo --> ci
    s3 -->|push by digest| ghcr[(GHCR<br/>image + signature<br/>+ SBOM/vuln attestations)]
    s5 -->|commit| repo

    subgraph cluster [Kubernetes cluster]
        direction TB
        argo[Argo CD<br/>app-of-apps] -->|apply| kyv{{Kyverno admission<br/>8 ValidatingPolicies<br/>+ Pod Security restricted}}
        kyv --> devns[securegitops-dev<br/>auto-sync + prune]
        kyv --> prodns[securegitops-prod<br/>self-heal, no auto-prune]
        devns & prodns -->|metrics| prom[Prometheus +<br/>Alertmanager]
        devns & prodns -->|JSON logs| alloy[Grafana Alloy] --> loki[Loki]
        prom & loki --> graf[Grafana dashboards]
    end

    repo -->|pull every 60s| argo
    ghcr -->|pull by digest| devns
    ghcr -->|pull by digest| prodns
    promote[[promote.yaml<br/>verify signature + attestations<br/>open PR]] -->|reviewed PR| repo
    rollback[[rollback.yaml / make rollback<br/>git revert]] --> repo
```

The cluster never receives credentials from CI and CI never holds a
kubeconfig. The only thing CI can do to production is open a pull request.

## Components and responsibilities

| Component | Responsibility | Where |
|---|---|---|
| **FastAPI service** | Reference workload: Tasks API, liveness/readiness/health probes, Prometheus metrics, JSON logs, password-file DB credentials | `application/` |
| **GitHub Actions** | Validation, security scanning, build, signing, GitOps commit. Every job declares its own minimal `permissions`; the workflow default is `{}` | `.github/workflows/` |
| **Setup-tools action** | Installs the same pinned, SHA-256-verified CLIs that developers use (`scripts/versions.env`) instead of third-party scanner actions | `.github/actions/setup-tools/` |
| **GHCR** | Stores the image, its Cosign signature, SBOM and vulnerability attestations, and BuildKit provenance | `ghcr.io/shinobidevopsx/secure-gitops-platform` |
| **GitOps state** | One values file per environment; only the two marked `image` lines are written by automation | `gitops/dev`, `gitops/production` |
| **Helm chart** | Hardened Deployment, Service, Ingress, ConfigMap, ServiceAccount, HPA, PDB, NetworkPolicies, ServiceMonitor, PrometheusRule, optional PostgreSQL, `helm test` hook, values schema | `helm/securegitops/` |
| **Argo CD** | App-of-apps (`platform`) creating two AppProjects and four Applications; reconciles Git to cluster, self-heals drift, reports health | `infrastructure/argocd/` |
| **Kyverno** | Admission control with eight CEL `ValidatingPolicy` objects (`policies.kyverno.io/v1`) plus pod-controller autogen | `infrastructure/kyverno/` |
| **Pod Security Admission** | Built-in `restricted` profile on workload namespaces (defence in depth beneath Kyverno) | `infrastructure/kubernetes/namespaces.yaml` |
| **Traefik** | Ingress controller (ingress-nginx reached end of life in March 2026) | `infrastructure/traefik/` |
| **metrics-server** | Resource metrics API for the HPA | `infrastructure/metrics-server/` |
| **Prometheus / Alertmanager** | Scrapes app, Argo CD, kube-state-metrics, cAdvisor; evaluates 6 alert rules per environment | `infrastructure/monitoring/` |
| **Loki + Grafana Alloy** | Centralised logs; Alloy tails pod logs through the Kubernetes API (no hostPath, no privileged DaemonSet) and promotes the JSON `level` field to a label | `infrastructure/monitoring/` |
| **Grafana** | Two provisioned dashboards (API, GitOps Delivery) loaded from ConfigMaps | `infrastructure/monitoring/dashboards/` |

## Environments and promotion

| | dev | production |
|---|---|---|
| Namespace | `securegitops-dev` | `securegitops-prod` |
| Updated by | CI, automatically, after a signed build of `main` | `promote.yaml` pull request (human review) |
| Argo CD sync | automated, `selfHeal`, `prune` | automated, `selfHeal`, **no auto-prune** |
| Image reference | digest (Kyverno: tag or digest) | digest (Kyverno: **digest required**) |
| Scaling | 2 replicas | HPA 2-4 replicas |

A development build can never reach production on its own:

1. `gitops-update.yaml` refuses any environment other than `dev`.
2. Production values change only through a pull request opened by
   `promote.yaml`, which first re-verifies the Cosign signature (bound to
   this repository's `container-build.yaml@refs/heads/main` identity) and
   the SBOM and vulnerability attestations.
3. `CODEOWNERS` makes `gitops/production/` owner-reviewed; branch protection
   on `main` makes that review mandatory.
4. Locally, `make promote` additionally checks that dev is **Synced and
   Healthy in Argo CD and actually running that digest** before it commits.

## Why GitOps instead of push-based deployment

In a push model the pipeline runs `kubectl apply`/`helm upgrade` against the
cluster. That requires cluster-admin-class credentials in CI and leaves no
reconciliation once the pipeline finishes.

| Concern | Push (`kubectl` from CI) | Pull (Argo CD) |
|---|---|---|
| Cluster credentials | Stored in CI; a compromised workflow can change any cluster object | Never leave the cluster; CI can only commit to Git |
| Source of truth | Whatever last ran | Git; `git log` shows who changed what and when |
| Drift | Undetected until the next deploy | Detected and reverted automatically (`selfHeal`) |
| Rollback | Re-run an old pipeline and hope it is reproducible | `git revert`; the previous state is already in history |
| Disaster recovery | Re-run every pipeline | Point a fresh Argo CD at the repo |
| Review | Pipeline logic | The diff of the desired state itself |

The cost is an extra moving part (Argo CD) and a few seconds to a minute of
reconciliation latency (polling every 60 s locally; a webhook removes it).

## Key design decisions

| Decision | Rationale |
|---|---|
| **Monorepo with a `gitops/` directory** | Chart and environment values change atomically in one commit, so one SHA fully describes a deployment. A separate config repo is the next step for multi-team scale; the Argo CD apps take `repoURL` as a value so the split is a configuration change. |
| **Digest, not tag, in Git** | Tags are mutable. The digest that was scanned, signed and promoted is byte-for-byte what runs. |
| **Kyverno `ValidatingPolicy` (CEL)** | `kyverno.io/v1 ClusterPolicy` is deprecated in Kyverno 1.20. The CEL policies are the supported API and map directly onto Kubernetes ValidatingAdmissionPolicy semantics. |
| **Opt-in policy namespaces** | Platform components (monitoring, kube-system) have different needs (e.g. node-exporter uses host namespaces). Enforcing only labelled workload namespaces avoids blanket exceptions. |
| **No auto-prune in production** | Self-heal still reverts drift, but deleting resources (and possibly data) requires a deliberate sync. |
| **Liveness never checks the database** | A database outage must not make Kubernetes restart every healthy pod. Readiness does check it (and ensures the schema exists). |
| **Password as a mounted file** | Environment variables leak through `/proc/<pid>/environ`, crash reports and child processes. The URL in the ConfigMap/env carries no password. |
| **Self-installed scanners instead of marketplace actions** | Scanner action tags were hijacked in a 2026 supply-chain incident. Binaries come from the projects' releases and are verified against published checksums; all remaining actions are pinned to full commit SHAs. |
| **Local Git server + registry for kind** | The entire loop (push, build, sign, commit digest, sync, promote, rollback) runs offline and before anything is published. |
| **Air-gapped image delivery (`AIRGAP=1`)** | Cluster nodes in restricted networks get images from the host; digest-pinned images keep their exact digest via a local mirror. |

## Repository layout

```
application/          FastAPI service, tests, hardened Dockerfile, hash-locked deps
helm/securegitops/    Application chart (+ values schema, CI lint values, helm test)
gitops/{dev,production}/values.yaml   Desired state per environment
infrastructure/
  argocd/             Argo CD values, root app, app-of-apps chart
  kyverno/            policies/, overlays/local/, tests/ (CLI test suite)
  kubernetes/         Namespaces (PSA + policy labels)
  monitoring/         kube-prometheus-stack, Loki, Alloy values, dashboards
  traefik/ metrics-server/ kind/
scripts/              Toolchain install, cluster bootstrap, local CI, promote, rollback
.github/              Workflows, composite action, Dependabot, CODEOWNERS
docs/                 Architecture, deployment, security, rollback, troubleshooting
screenshots/          Captured from the running local platform
```
