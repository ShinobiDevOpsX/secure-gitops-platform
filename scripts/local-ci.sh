#!/usr/bin/env bash
# Local equivalent of the GitHub Actions pipeline for the kind cluster:
#   build -> scan (Trivy, blocking on fixable HIGH/CRITICAL) -> SBOM (Syft)
#   -> push to local registry -> sign (Cosign, local key) -> commit digest to
#   gitops/dev in the GitOps repo -> wait for Argo CD to report Healthy.
# The CI-only parts (GHCR, keyless OIDC signing) are documented in
# docs/deployment.md.
# shellcheck source=gitops-lib.sh
source "$(dirname "$0")/gitops-lib.sh"
require docker git trivy syft cosign

SHA="$(git -C "${ROOT_DIR}" rev-parse --short=12 HEAD)"
HOST_REF="localhost:${REGISTRY_PORT}/securegitops-api:sha-${SHA}"
ART="${STATE_DIR}/artifacts"; mkdir -p "${ART}"

log "build ${HOST_REF}"
# DOCKER_BUILD_FLAGS lets restricted networks pass proxy/CA settings.
# shellcheck disable=SC2086
docker buildx build --load ${DOCKER_BUILD_FLAGS:-} \
  --build-arg VERSION="sha-${SHA}" --build-arg GIT_SHA="${SHA}" \
  --build-arg BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  -t "${HOST_REF}" "${ROOT_DIR}/application"

log "scan image (Trivy)"
trivy image --quiet --ignorefile "${ROOT_DIR}/.trivyignore.yaml" --scanners vuln --ignore-unfixed --severity HIGH,CRITICAL \
  --exit-code 1 --format table "${HOST_REF}"

log "generate SBOM (Syft, SPDX JSON)"
syft scan "docker:${HOST_REF}" -o "spdx-json=${ART}/sbom-${SHA}.spdx.json" -q

log "push"
docker push -q "${HOST_REF}" >/dev/null
DIGEST="$(docker buildx imagetools inspect "${HOST_REF}" --format '{{json .Manifest}}' | jq -r .digest)"
[[ "${DIGEST}" =~ ^sha256: ]] || die "could not resolve pushed digest"

log "sign ${DIGEST} (Cosign, local key pair)"
# Locally there is no OIDC identity, so a key pair generated on first run
# (git-ignored) stands in for CI's keyless signing. The offline signing config
# has no transparency-log or timestamp services: nothing leaves the machine.
if [[ ! -f "${STATE_DIR}/cosign.key" ]]; then
  COSIGN_PASSWORD="" cosign generate-key-pair --output-key-prefix "${STATE_DIR}/cosign" >/dev/null
fi
[[ -f "${STATE_DIR}/signing-config.offline.json" ]] ||
  cosign signing-config create --out "${STATE_DIR}/signing-config.offline.json" >/dev/null
SIGNED_REF="localhost:${REGISTRY_PORT}/securegitops-api@${DIGEST}"
COSIGN=(--key "${STATE_DIR}/cosign.key" --signing-config "${STATE_DIR}/signing-config.offline.json" --allow-http-registry)
COSIGN_PASSWORD="" cosign sign --yes "${COSIGN[@]}" "${SIGNED_REF}" >/dev/null 2>"${ART}/cosign-sign.log" ||
  { cat "${ART}/cosign-sign.log" >&2; die "signing failed"; }
COSIGN_PASSWORD="" cosign attest --yes "${COSIGN[@]}" --type spdxjson \
  --predicate "${ART}/sbom-${SHA}.spdx.json" "${SIGNED_REF}" >/dev/null 2>"${ART}/cosign-attest.log" ||
  { cat "${ART}/cosign-attest.log" >&2; die "SBOM attestation failed"; }
cosign verify --key "${STATE_DIR}/cosign.pub" --insecure-ignore-tlog --allow-http-registry \
  "${SIGNED_REF}" >/dev/null 2>&1 || die "signature verification failed"
cosign verify-attestation --key "${STATE_DIR}/cosign.pub" --insecure-ignore-tlog --allow-http-registry \
  --type spdxjson "${SIGNED_REF}" >/dev/null 2>&1 || die "SBOM attestation verification failed"

log "GitOps update: gitops/dev/values.yaml"
repo="$(gitops_clone)"; trap 'rm -rf "${repo}"' EXIT
"${ROOT_DIR}/scripts/update-image.sh" "${repo}/gitops/dev/values.yaml" "${LOCAL_IMAGE_REPO}" "${DIGEST}"
if git -C "${repo}" diff --quiet; then
  log "dev already runs ${DIGEST:0:19}"
else
  git -C "${repo}" commit --quiet -am "deploy(dev): securegitops-api sha-${SHA}" \
    -m "image: ${LOCAL_IMAGE_REPO}@${DIGEST}"
  git -C "${repo}" push --quiet origin main
fi
wait_app_healthy securegitops-dev "$(git -C "${repo}" rev-parse HEAD)" 300
