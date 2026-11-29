#!/usr/bin/env bash
# Connects Argo CD to Git and hands control to the app-of-apps.
#
# GITOPS_MODE=local (default): uses the in-cluster Git server, so the full
#   GitOps loop works before anything is pushed to GitHub. The current HEAD
#   commit is pushed to it as `main`.
# GITOPS_MODE=github: Argo CD tracks the public GitHub repository directly.
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
require git kubectl curl helm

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
  local remote="http://${GIT_USER}:${pw}@127.0.0.1:${GIT_SERVER_PORT}/${GIT_USER}/secure-gitops-platform.git"
  local work; work="$(mktemp -d)"
  # Remember what automation has deployed (digests committed by local CI or
  # promotion) so a new source push does not silently un-deploy it. On GitHub
  # those commits live on main and are simply pulled; locally the developer's
  # clone never sees them.
  declare -A deployed=()
  if git clone --quiet --depth 1 "${remote}" "${work}/prev" 2>/dev/null; then
    for env in dev production; do
      # An empty repository (first bootstrap) has no values files yet.
      [[ -f "${work}/prev/gitops/${env}/values.yaml" ]] || continue
      deployed[${env}]="$(sed -nE 's/^\s*repository: (\S+) # x-gitops:image-repository$/\1/p' "${work}/prev/gitops/${env}/values.yaml") $(
        sed -nE 's/^\s*digest: "(sha256:[a-f0-9]{64})" # x-gitops:image-digest$/\1/p' "${work}/prev/gitops/${env}/values.yaml")"
    done
  fi
  # Equivalent of `git push` to GitHub: a new source revision for CI to build.
  git -C "${ROOT_DIR}" push --force --quiet "${remote}" HEAD:main
  log "pushed $(git -C "${ROOT_DIR}" rev-parse --short HEAD) to local Git server"
  git clone --quiet "${remote}" "${work}/next"
  git -C "${work}/next" config user.name "securegitops-automation"
  git -C "${work}/next" config user.email "automation@securegitops.local"
  for env in "${!deployed[@]}"; do
    read -r repo digest <<<"${deployed[${env}]}"
    [[ -n "${digest:-}" ]] || continue
    "${ROOT_DIR}/scripts/update-image.sh" "${work}/next/gitops/${env}/values.yaml" "${repo}" "${digest}" >/dev/null
  done
  if ! git -C "${work}/next" diff --quiet; then
    git -C "${work}/next" commit --quiet -am "chore(gitops): keep currently deployed images"
    git -C "${work}/next" push --quiet origin main
    log "kept deployed image digests on top of the new source revision"
  fi
  rm -rf "${work}"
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

if [[ "${AIRGAP:-0}" == "1" ]]; then
  # Preload third-party images the workloads use (e.g. the pinned PostgreSQL).
  # The application image itself is rendered as a local-registry reference,
  # which the preloader skips: CI pushes it there.
  for env in dev production; do
    helm template securegitops "${ROOT_DIR}/helm/securegitops" -f "${ROOT_DIR}/gitops/${env}/values.yaml" \
      --set image.repository="${LOCAL_IMAGE_REPO}" \
      --set image.digest="sha256:$(printf '0%.0s' {1..64})" >"${STATE_DIR}/rendered-workload-${env}.yaml"
  done
  "${ROOT_DIR}/scripts/preload-images.sh" "${STATE_DIR}"/rendered-workload-*.yaml
fi

# The root Application is the only object applied imperatively. The repo URL
# and policy path are merged in client-side (--local) so the object is
# created once with its final spec; patching it after creation would let the
# child AppProjects briefly reject the repository and cache that error.
patch="$(printf '{"spec":{"source":{"repoURL":"%s","helm":{"valuesObject":{"repoURL":"%s","policyPath":"%s"}}}}}' \
  "${REPO_URL}" "${REPO_URL}" "${POLICY_PATH}")"
kc patch --local -f "${ROOT_DIR}/infrastructure/argocd/root-app.yaml" --type merge -p "${patch}" -o yaml |
  kc apply -f - >/dev/null
log "Argo CD now reconciles from ${REPO_URL}"
