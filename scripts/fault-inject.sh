#!/usr/bin/env bash
# Ships a deliberately broken release through Git, exactly like a bad change
# would arrive, to exercise failure detection and the rollback runbook.
#
#   fault-inject.sh <dev|production> <readiness|startup>
#
#   readiness: new pods start but never become Ready (bad config / broken
#              dependency). The rolling update stalls; old pods keep serving.
#   startup:   new pods crash on start (CrashLoopBackOff).
# Either way the Deployment exceeds progressDeadlineSeconds and Argo CD marks
# the Application Degraded. Recover with: make rollback ENV=<env>
# shellcheck source=gitops-lib.sh
source "$(dirname "$0")/gitops-lib.sh"
require git

ENV="${1:?usage: fault-inject.sh <dev|production> <readiness|startup>}"
MODE="${2:?usage: fault-inject.sh <dev|production> <readiness|startup>}"
[[ "${MODE}" == readiness || "${MODE}" == startup ]] || die "mode must be readiness or startup"

repo="$(gitops_clone)"; trap 'rm -rf "${repo}"' EXIT
values="${repo}/gitops/${ENV}/values.yaml"
grep -qE '^\s*faultInjection: ' "${values}" || die "faultInjection key missing in ${values}"
sed -i -E "s/^(\s*faultInjection:).*/\1 ${MODE}/" "${values}"
git -C "${repo}" commit --quiet -am "release(${ENV}): enable experimental config (fault injection: ${MODE})"
git -C "${repo}" push --quiet origin main
log "pushed broken release $(git -C "${repo}" rev-parse --short HEAD) to ${ENV}; watch: make status"
