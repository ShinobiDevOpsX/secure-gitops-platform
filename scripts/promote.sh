#!/usr/bin/env bash
# Promotes the image currently running in dev to production.
#
# Guard rails (all must pass, otherwise nothing is changed):
#   1. dev is Synced AND Healthy in Argo CD;
#   2. the digest dev runs is exactly the one in gitops/dev/values.yaml;
#   3. the image signature verifies against the trusted key.
# Production then changes through a normal Git commit, which is the audit
# record and the unit of rollback. (On GitHub the same checks run in
# .github/workflows/promote.yaml, which opens a pull request instead.)
# shellcheck source=gitops-lib.sh
source "$(dirname "$0")/gitops-lib.sh"
require git cosign

[[ "$(app_field securegitops-dev '{.status.health.status}')" == Healthy ]] || die "dev is not Healthy; refusing to promote"
[[ "$(app_field securegitops-dev '{.status.sync.status}')" == Synced ]] || die "dev is not Synced; refusing to promote"

repo="$(gitops_clone)"; trap 'rm -rf "${repo}"' EXIT
dev_values="${repo}/gitops/dev/values.yaml"
img_repo="$(sed -nE 's/^\s*repository: (\S+) # x-gitops:image-repository$/\1/p' "${dev_values}")"
digest="$(sed -nE 's/^\s*digest: "(sha256:[a-f0-9]{64})" # x-gitops:image-digest$/\1/p' "${dev_values}")"
[[ -n "${digest}" ]] || die "dev has no image digest yet"

running="$(kc -n securegitops-dev get deploy securegitops -o jsonpath='{.spec.template.spec.containers[0].image}')"
[[ "${running}" == *"@${digest}" ]] || die "dev is running ${running}, not ${digest}"

verify_ref="${img_repo/${REGISTRY_NAME}:5000/localhost:${REGISTRY_PORT}}@${digest}"
log "verifying signature of ${verify_ref}"
cosign verify --key "${STATE_DIR}/cosign.pub" --insecure-ignore-tlog --allow-http-registry \
  "${verify_ref}" >/dev/null 2>&1 || die "signature verification failed; refusing to promote"

"${ROOT_DIR}/scripts/update-image.sh" "${repo}/gitops/production/values.yaml" "${img_repo}" "${digest}"
if git -C "${repo}" diff --quiet; then log "production already runs ${digest:0:19}"; exit 0; fi
git -C "${repo}" commit --quiet -am "promote(production): ${digest:0:19} from dev" \
  -m "Promoted from dev revision $(app_field securegitops-dev '{.status.sync.revisions[0]}')"
git -C "${repo}" push --quiet origin main
wait_app_healthy securegitops-production "$(git -C "${repo}" rev-parse HEAD)" 300
