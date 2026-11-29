# Troubleshooting

Start with `make status` (endpoints + Argo CD application state). Every
section lists the symptom, how to confirm it, and the fix.

## Argo CD

### Application shows `ComparisonError` / "image: set an immutable digest"

The environment has no image yet (a fresh repository before the first CI
run, or production before the first promotion). This is the chart's
guardrail: it refuses to render without a digest or with `:latest`.
**Fix:** run the pipeline (`make ci-local` locally, or push to `main`), or
`make promote` for production.

### Application `Degraded`

```bash
kubectl -n argocd get application securegitops-dev \
  -o jsonpath='{range .status.resources[?(@.health.status=="Degraded")]}{.kind}/{.name}: {.health.message}{"\n"}{end}'
kubectl -n securegitops-dev describe deploy securegitops | sed -n '/Conditions/,/Events/p'
```

| Cause | Signal | Fix |
|---|---|---|
| Rollout stuck (pods never Ready) | `ProgressDeadlineExceeded` | `make rollback ENV=dev` ([rollback.md](rollback.md)) |
| Crash loop | pod `CrashLoopBackOff`; `kubectl logs --previous` | rollback, then fix forward |
| HPA cannot read metrics | HPA event `FailedGetResourceMetric` | install metrics-server (`./scripts/addons-up.sh metrics_server`) |

### Application stuck `Progressing` with an Ingress

Argo CD waits for `Ingress.status.loadBalancer`. Traefik publishes
`127.0.0.1` locally (`providers.kubernetesIngress.ingressEndpoint.ip` in
`infrastructure/traefik/values.yaml`). On cloud clusters use a
`LoadBalancer` Service and `publishedService.enabled: true`.

### "repo ... is not permitted in project"

The AppProject `sourceRepos` must match the Application `repoURL`. Both come
from the same values; re-run `make gitops` and hard-refresh the
Application: `kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=hard --overwrite`.

### Sync rejected by an admission webhook

The message names the policy, e.g.
`admission webhook "vpol.validate.kyverno.svc-fail..." denied the request: Policy require-image-digest failed`.
Fix the manifest; do not add an exception without a review. To see the full
policy reports: `kubectl get policyreports -A`.

## Kyverno

- Webhook unavailable means requests to **enforced** namespaces fail closed.
  Check `kubectl -n kyverno get pods`; scale `admissionController.replicas`
  in production.
- Test a manifest without applying it:
  `kubectl apply --dry-run=server -n securegitops-prod -f my.yaml`.
- Offline: add a case to `infrastructure/kyverno/tests/` and run `make kyverno-test`.

## Application

### Readiness `503`, liveness `200`

The API is up but cannot reach PostgreSQL or create its schema.
`curl .../health/ready` returns which check failed.

```bash
kubectl -n securegitops-dev logs deploy/securegitops | jq -r 'select(.level!="INFO")'
kubectl -n securegitops-dev get pods -l app.kubernetes.io/component=database
```

This is by design: the pod stays out of the Service without restart loops,
and becomes Ready by itself once the database is reachable.

### Database unreachable

Alert `SecureGitOpsDatabaseDown`. Check the StatefulSet, the PVC, and that
the `securegitops-db` Secret exists (`make secrets`). If the Secret was
recreated with a different password after the database was initialised,
PostgreSQL keeps the old one: restore the Secret or (dev only) delete the PVC.

### High error rate

Alert `SecureGitOpsHighErrorRate` (more than 5 % 5xx, probe endpoints
excluded). In Grafana *SecureGitOps / API*, check *Requests by route and
status*, then the logs panel filtered to `ERROR`. Each log line carries a
`request_id` that is also returned in the `x-request-id` response header.

## Local platform

| Symptom | Cause | Fix |
|---|---|---|
| `kind create cluster` fails, kubelet: "configured to not run on a host using cgroup v1" | Kubernetes >= 1.35 on a cgroup v1 host | `make cluster` detects this and opts in; make sure you use it rather than raw `kind` |
| pods fail with `failed to update /proc/self/oom_score_adj: Permission denied` | nested Docker without `CAP_SYS_RESOURCE` | handled automatically by `make cluster` (`restrict_oom_score_adj`) |
| `ErrImagePull` / `ImagePullBackOff` | nodes cannot reach a registry | `AIRGAP=1 make addons`, or `./scripts/preload-images.sh --from-cluster` |
| Docker Hub `429 Too Many Requests` | anonymous pull limit on a shared IP | preload uses `mirror.gcr.io` by default; or `docker login` |
| `*.localtest.me` does not resolve | DNS rebinding protection | add the `/etc/hosts` line from [deployment.md](deployment.md) |
| Trivy gate fails on a base-image CVE | fix not yet in the image | rebuild (security updates are applied at build); if the fix is unpublished upstream, add a scoped, expiring entry to `.trivyignore.yaml` with a justification |

## CI

| Symptom | Fix |
|---|---|
| `gitops-update` push rejected | the job retries 3 times on top of the latest `main`; if branch protection blocks it, allow `github-actions[bot]` to bypass or use a GitHub App token |
| `promote.yaml` cannot create the PR | enable *Allow GitHub Actions to create and approve pull requests* |
| Cosign verification fails in `gitops-update`/`promote` | the image was not built by `container-build.yaml` on `main` of this repository; rebuild through CI |
| SARIF upload fails | enable code scanning (public repos: free) |
