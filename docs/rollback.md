# Failure detection and rollback

The platform separates two things that are often conflated:

| | Automated? | Mechanism |
|---|---|---|
| **Detecting** a bad release | Yes | Kubernetes probes, `progressDeadlineSeconds`, Argo CD health, Prometheus alerts |
| **Executing** a rollback | No: a deliberate, guarded action | `git revert` via `make rollback` or the `Rollback` workflow |

Rollback execution is intentionally not automatic. An automatic revert
triggered by a transient signal (a slow node, a dependency blip, a noisy
alert) can undo a healthy release or start a revert loop. Instead, the
release cannot take capacity away while it is broken (see below), and the
person on call confirms with a single command or button.

## How a bad release is contained and detected

1. **Rolling update cannot reduce capacity.** `maxUnavailable: 0`,
   `maxSurge: 1`: Kubernetes adds one new pod and removes an old one only
   after the new one is Ready. A pod that never becomes Ready leaves every
   old pod serving.
2. **Probes.** `startupProbe` and `livenessProbe` check the process
   (`/health/live`). `readinessProbe` checks the database and schema
   (`/health/ready`). A crash shows as CrashLoopBackOff; a broken dependency
   or bad config shows as not-Ready.
3. **Progress deadline.** After `progressDeadlineSeconds: 120` without
   progress the Deployment condition becomes
   `Progressing=False, reason=ProgressDeadlineExceeded`.
4. **Argo CD health.** Argo CD's built-in Deployment health check maps that
   condition to **Degraded**, which rolls up to the Application.
   Argo CD does *not* revert anything by itself: auto-sync keeps applying
   what Git says, which is why the fix is a Git change.
5. **Alerts.** `SecureGitOpsRolloutStuck` fires one minute after the
   deadline is exceeded; `SecureGitOpsPodsNotReady`,
   `SecureGitOpsContainerRestarting` and `SecureGitOpsHighErrorRate` cover
   the other symptoms. The error-rate SLI excludes probe endpoints, so a
   not-Ready pod failing its own readiness probe does not page as a
   user-facing error.

## Executing a rollback

### Locally (kind)

```bash
make status                      # see which Application is Degraded
make rollback ENV=dev            # or ENV=production
```

`scripts/rollback.sh`:

1. Reads the Application's health from Argo CD and **acts only if it is
   Degraded** (override: `make rollback ENV=dev FORCE=1`). A Healthy release
   is never rolled back, and neither is one that is still Progressing: it
   has not failed yet.
2. Finds the most recent commit that changed `gitops/<env>/values.yaml`.
3. Creates a `git revert` commit that records the reason and the health
   state, and pushes it. History is preserved; nothing is force-pushed.
4. Waits until Argo CD reports the environment **Synced and Healthy at the
   revert commit**, and fails loudly otherwise.

### On GitHub

Actions, then **Rollback**, then *Run workflow*: choose the environment and
enter a reason. The job runs in the matching GitHub Environment. Give the
`production` environment required reviewers so that a production rollback
needs a second person. The revert commit is applied by Argo CD like any
other change.

### Argo CD UI "History and Rollback"

Argo CD can also roll an Application back to a previous sync. This
**disables auto-sync** for that Application and makes the cluster diverge
from Git. Use it only as an emergency brake, and follow it immediately with
the Git revert above and a re-enabled auto-sync. The Git revert is the
supported path.

## Tested scenario (local kind cluster)

`make break ENV=dev MODE=readiness` ships a release whose pods start but
never become Ready (a stand-in for a bad config or a broken dependency).
`MODE=startup` ships one that crashes on start. Both were run; the raw
timeline is in [`evidence/rollback-test.log`](evidence/rollback-test.log).

| Step | Time (UTC) | Observation |
|---|---|---|
| Broken release pushed to Git | 17:56:37 | `release(dev): enable experimental config (fault injection: readiness)` |
| Argo CD syncs it | 17:56:49 | `Synced/Progressing`; new pod `0/1 Running`, two old pods `1/1` |
| Progress deadline exceeded | 17:58:49 | Deployment `ProgressDeadlineExceeded`; Argo CD **Degraded** |
| Guard check | 17:58:55 | `make rollback ENV=production` refused: *production is Healthy* |
| Alert | 17:59:17 | `SecureGitOpsRolloutStuck{namespace="securegitops-dev"}` **firing** |
| Rollback executed | 18:00:36 | `git revert` of the bad commit pushed |
| Recovered | 18:00:43 | Argo CD **Synced, Healthy** at the revert commit (7 s) |
| User impact | 17:56:37-18:00:54 | **495 / 495** probe requests to the dev API returned 200 |
| Crash-loop variant | 18:01:22-18:03:27 | CrashLoopBackOff, Degraded after 124 s, rolled back to Healthy |

Screenshots: `screenshots/argocd-dev-tree-degraded.png`,
`screenshots/argocd-applications-degraded.png`.

## Recovery checklist

1. `make status`: identify the Degraded Application.
2. `kubectl -n <ns> get pods`, `kubectl -n <ns> describe deploy securegitops`:
   confirm `ProgressDeadlineExceeded` or crash loops (see
   [troubleshooting](troubleshooting.md)).
3. `make rollback ENV=<env>` (or the Rollback workflow).
4. Confirm Healthy in Argo CD and that alerts resolve in Alertmanager.
5. Fix forward in a normal PR; the reverted change can be re-applied with
   `git revert <revert-commit>` once fixed.
