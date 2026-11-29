# Helpers for scripts that change the GitOps repository (local CI, promotion,
# rollback). They work on a throw-away clone of the GitOps remote, exactly as
# a CI job would, so the developer's working copy is never modified.
# shellcheck shell=bash
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# GITOPS_REMOTE defaults to the local Git server; set it to the GitHub URL
# (with a token-bearing credential helper) to drive a hosted setup.
gitops_remote() {
  if [[ -n "${GITOPS_REMOTE:-}" ]]; then echo "${GITOPS_REMOTE}"; return; fi
  local creds="${STATE_DIR}/git-credentials"
  [[ -s "${creds}" ]] || die "local Git server not initialised (run: make deploy)"
  echo "http://gitops:$(<"${creds}")@127.0.0.1:${GIT_SERVER_PORT}/gitops/secure-gitops-platform.git"
}

# Clones the GitOps repo into a temp dir and prints its path.
gitops_clone() {
  local dir; dir="$(mktemp -d)"
  git clone --quiet --branch main "$(gitops_remote)" "${dir}"
  git -C "${dir}" config user.name "securegitops-automation"
  git -C "${dir}" config user.email "automation@securegitops.local"
  echo "${dir}"
}

# app_field <app> <jsonpath>
app_field() { kc -n argocd get application "$1" -o "jsonpath=$2" 2>/dev/null; }

# Blocks until the Argo CD Application reports Synced+Healthy at <revision>.
# Degraded must persist for DEGRADED_GRACE seconds before it counts as a
# failure: right after a rollout, an HPA has no metrics for new pods for up to
# a minute and Argo CD briefly reports Degraded; a genuinely broken release
# stays Degraded far longer (progressDeadlineSeconds).
wait_app_healthy() { # <app> <revision> [timeout]
  local app="$1" rev="$2" timeout="${3:-300}" deadline=$((SECONDS + ${3:-300}))
  local grace="${DEGRADED_GRACE:-90}" degraded_since=""
  log "waiting for ${app} to be Synced+Healthy at ${rev:0:7} (timeout ${timeout}s)"
  while ((SECONDS < deadline)); do
    kc -n argocd annotate application "${app}" argocd.argoproj.io/refresh=normal --overwrite >/dev/null 2>&1 || true
    local sync health synced_rev
    sync="$(app_field "${app}" '{.status.sync.status}')"
    health="$(app_field "${app}" '{.status.health.status}')"
    synced_rev="$(app_field "${app}" '{.status.sync.revisions[0]}')"
    if [[ "${sync}" == Synced && "${health}" == Healthy && "${synced_rev}" == "${rev}"* ]]; then
      log "${app}: Synced, Healthy @ ${rev:0:7}"; return 0
    fi
    if [[ "${health}" == Degraded && "${synced_rev}" == "${rev}"* ]]; then
      degraded_since="${degraded_since:-${SECONDS}}"
      if ((SECONDS - degraded_since >= grace)); then
        warn "${app}: Degraded @ ${rev:0:7} for ${grace}s"; return 1
      fi
    else
      degraded_since=""
    fi
    sleep 5
  done
  warn "${app}: timed out (sync=${sync:-?} health=${health:-?})"; return 1
}
