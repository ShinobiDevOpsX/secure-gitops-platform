#!/usr/bin/env bash
# Connects Argo CD to Git and hands control to the app-of-apps.
#
# GITOPS_MODE=local (default): uses the in-cluster Git server, so the full
#   GitOps loop works before anything is pushed to GitHub. The current HEAD
#   commit is pushed to it as `main`.
# GITOPS_MODE=github: Argo CD tracks the public GitHub repository directly.
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
require git kubectl curl

MODE="${GITOPS_MODE:-local}"
GITHUB_URL="https://github.com/ShinobiDevOpsX/secure-gitops-platform.git"
CREDS_FILE="${STATE_DIR}/git-credentials"
GIT_USER="gitops"

local_git_setup() {
  wait_for "local Git server" 120 curl -fsS "http://127.0.0.1:${GIT_SERVER_PORT}/api/healthz"
  if [[ ! -s "${CREDS_FILE}" ]]; then
    local pw; pw="$(openssl rand -hex 16)"
    docker exec "${GIT_SERVER_NAME}" gitea admin user create --username "${GIT_USER}" \
      --password "${pw}" --email gitops@localhost --admin --must-change-password=false >/dev/null
    umask 077; echo "${pw}" >"${CREDS_FILE}"
    log "local Git user '${GIT_USER}' created (password in .local/git-credentials)"
  fi
  local pw; pw="$(<"${CREDS_FILE}")"
  local api="http://127.0.0.1:${GIT_SERVER_PORT}/api/v1"
  if ! curl -fsS -u "${GIT_USER}:${pw}" "${api}/repos/${GIT_USER}/secure-gitops-platform" >/dev/null 2>&1; then
    curl -fsS -u "${GIT_USER}:${pw}" -H 'Content-Type: application/json' \
      -d '{"name":"secure-gitops-platform","private":false,"default_branch":"main"}' \
      "${api}/user/repos" >/dev/null
  fi
  git -C "${ROOT_DIR}" diff --quiet HEAD 2>/dev/null || warn "uncommitted changes are NOT deployed; commit them first"
  # Equivalent of `git push` to GitHub: a new source revision for CI to build.
  git -C "${ROOT_DIR}" push --force --quiet \
    "http://${GIT_USER}:${pw}@127.0.0.1:${GIT_SERVER_PORT}/${GIT_USER}/secure-gitops-platform.git" HEAD:main
  log "pushed $(git -C "${ROOT_DIR}" rev-parse --short HEAD) to local Git server"
}

case "${MODE}" in
  local)
    local_git_setup
    REPO_URL="http://${GIT_SERVER_NAME}:3000/${GIT_USER}/secure-gitops-platform.git"
    POLICY_PATH="infrastructure/kyverno/overlays/local" ;;
  github)
    REPO_URL="${GITHUB_URL}"
    POLICY_PATH="infrastructure/kyverno/policies" ;;
  *) die "GITOPS_MODE must be local or github" ;;
esac

# The root Application is the only object applied imperatively; it comes from
# the committed manifest with the repository URL and policy path substituted.
sed -e "s|repoURL: ${GITHUB_URL}|repoURL: ${REPO_URL}|" "${ROOT_DIR}/infrastructure/argocd/root-app.yaml" |
  kc apply -f - >/dev/null
kc -n argocd patch application platform --type merge -p "$(cat <<JSON
{"spec":{"source":{"helm":{"valuesObject":{"repoURL":"${REPO_URL}","policyPath":"${POLICY_PATH}"}}}}}
JSON
)" >/dev/null
log "Argo CD now reconciles from ${REPO_URL}"
