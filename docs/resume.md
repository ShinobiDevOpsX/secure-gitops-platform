# Resume entry

Every claim below maps to code in this repository and to a result in
[validation-report.md](validation-report.md). No performance or business
metrics are claimed; the numbers are test counts and measured outcomes of
the local failure drill.

---

**SecureGitOps Platform** | Personal project | github.com/ShinobiDevOpsX/secure-gitops-platform
*GitHub Actions · Argo CD · Kubernetes · Helm · Kyverno · Trivy · Checkov · Gitleaks · Syft · Cosign · Prometheus · Grafana · Loki · Docker · Python/FastAPI*

- Designed and built a pull-based GitOps delivery platform: GitHub Actions
  builds, scans and signs images, then commits the immutable image digest to
  Git; Argo CD (app-of-apps, AppProjects, multi-source Helm apps) reconciles
  separate dev and production environments, so CI never holds cluster
  credentials.
- Implemented a five-stage CI/CD pipeline with reusable workflows and
  least-privilege per-job permissions, using only `GITHUB_TOKEN` and OIDC.
  It gates on lint, strict typing, unit tests (85 % coverage gate), Helm and
  Kubernetes schema validation, Gitleaks history scanning, Trivy, pip-audit
  and Checkov.
- Secured the container supply chain: hash-locked dependencies,
  digest-pinned non-root images, Syft SBOMs, keyless Cosign signatures and
  SBOM and vulnerability attestations bound to the build workflow identity,
  re-verified before every deployment and promotion.
- Enforced policy as code with eight Kyverno CEL ValidatingPolicies
  (privileged containers, non-root, capabilities, resource limits, registry
  allow-list, latest tag, production digests, security context) plus Pod
  Security Admission. Verified with 336 CLI test assertions and a live
  admission test against the cluster.
- Built a controlled promotion and rollback model: production changes only
  through a reviewed PR after signature verification; health detection is
  automated (probes, progress deadline, Argo CD health, Prometheus alerts) and
  rollback is a guarded `git revert` that refuses to touch healthy releases.
  In a fault-injection drill, a broken release was detected and rolled back
  with zero failed user requests.
- Delivered observability with Prometheus, Alertmanager, Grafana and Loki:
  RED and workload metrics, structured JSON logs shipped by Grafana Alloy,
  provisioned dashboards and per-environment alert rules with runbooks.
- Made the whole platform reproducible locally with one `make deploy` (kind,
  local OCI registry and Git server, pinned and checksum-verified
  toolchain), including an air-gapped image-delivery mode for restricted
  networks.

---

### Short version (3 bullets)

- Built a GitOps platform (GitHub Actions, Argo CD, Helm, Kubernetes) with
  signed, digest-pinned images and separate dev/production environments
  promoted by reviewed pull requests.
- Integrated DevSecOps gates (Gitleaks, Trivy, pip-audit, Checkov, Syft
  SBOM, keyless Cosign) and Kyverno policy-as-code admission control,
  verified by 336 policy test assertions.
- Added Prometheus/Grafana/Loki observability and a tested, guarded
  `git revert` rollback that recovered a fault-injected release with no
  failed user requests.

### Interview talking points

- Why pull-based GitOps: credentials, drift, auditability, rollback.
- Why detection is automated but rollback execution is not (flapping,
  reverting healthy releases), and how `maxUnavailable: 0` limits the impact
  in the meantime.
- Why liveness must not check the database, and the readiness/schema bug
  found and fixed during testing.
- Supply chain: tag vs digest, keyless signing identity, attestation
  verification at promotion, the 2026 scanner-action compromise, and why
  the toolchain is self-installed and checksum-verified.
- Honest gaps: in-cluster signature verification (Kyverno
  ImageValidatingPolicy) is the next step; single-replica platform components
  locally.
