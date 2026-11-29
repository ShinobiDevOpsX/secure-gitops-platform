#!/usr/bin/env bash
# Controlled, Git-based rollback of one environment.
#
#   rollback.sh <dev|production> [--force]
#
# Detection is automated (Argo CD health, Prometheus alerts); execution is a
# deliberate action. This script:
#   1. acts only on a Degraded environment unless --force is given. Healthy
#      releases are never rolled back, and Progressing ones are not either:
#      a rollout that has not yet failed its progress deadline is not known to
#      be bad;
#   2. finds the most recent commit that changed gitops/<env>/values.yaml;
#   3. reverts it with `git revert` (history is preserved, nothing is
#      rewritten) and pushes;
#   4. waits for Argo CD to converge and report Healthy again.
# shellcheck source=gitops-lib.sh
source "$(dirname "$0")/gitops-lib.sh"
require git

ENV="${1:?usage: rollback.sh <dev|production> [--force]}"; FORCE="${2:-}"
[[ "${ENV}" == dev || "${ENV}" == production ]] || die "environment must be dev or production"
APP="securegitops-${ENV}"

health="$(app_field "${APP}" '{.status.health.status}')"
log "${APP} health: ${health:-unknown}"
if [[ "${health}" != Degraded && "${FORCE}" != "--force" ]]; then
  case "${health}" in
    Healthy) die "${APP} is Healthy; refusing to roll back a healthy release (use --force to override)" ;;
    Progressing) die "${APP} is still Progressing; wait for it to become Healthy or Degraded (use --force to override)" ;;
    *) die "${APP} health is '${health:-unknown}', not Degraded; refusing (use --force to override)" ;;
  esac
fi

repo="$(gitops_clone)"; trap 'rm -rf "${repo}"' EXIT
bad="$(git -C "${repo}" log -1 --format=%H -- "gitops/${ENV}/values.yaml")"
[[ -n "${bad}" ]] || die "no commits found for gitops/${ENV}/values.yaml"
log "reverting $(git -C "${repo}" log -1 --format='%h %s' "${bad}")"
git -C "${repo}" revert --no-edit "${bad}" >/dev/null
git -C "${repo}" commit --quiet --amend -m "rollback(${ENV}): revert ${bad:0:12}" \
  -m "Reverts \"$(git -C "${repo}" log -1 --format=%s "${bad}")\"." \
  -m "Reason: ${APP} was ${health:-unknown} at $(date -u +%Y-%m-%dT%H:%M:%SZ)."
git -C "${repo}" push --quiet origin main
wait_app_healthy "${APP}" "$(git -C "${repo}" rev-parse HEAD)" 300
