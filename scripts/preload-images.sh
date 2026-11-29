#!/usr/bin/env bash
# Air-gapped image delivery for the kind cluster (AIRGAP=1).
#
# Used when cluster nodes cannot reach public registries (offline laptops,
# restricted CI runners, egress-filtered sandboxes). The host pulls each image
# and hands it to the node:
#   * tag references    -> pulled for the node's platform and imported into
#                          the node's containerd image store;
#   * digest references -> the full multi-arch index is copied to the local
#                          registry, which nodes use as a pull-through mirror,
#                          so the pinned digest stays byte-for-byte identical.
#
# Usage:
#   preload-images.sh <manifest.yaml>...   images referenced in rendered YAML
#   preload-images.sh --from-cluster       images pods are failing to pull
#   preload-images.sh --image <ref>...     explicit references
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
require docker kind kubectl

NODE_PLATFORM="linux/$(docker exec "${CLUSTER_NAME}-control-plane" uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')"

# Docker Hub's anonymous pull limit (100/hour per IP) is easily exhausted on
# shared egress IPs. Docker Hub images are therefore fetched through a
# pull-through mirror first (same content, same digests), falling back to
# Docker Hub itself. Set DOCKERHUB_MIRROR="" to disable.
DOCKERHUB_MIRROR="${DOCKERHUB_MIRROR-mirror.gcr.io}"

# Normalise to a fully-qualified reference: "nginx:1" and "docker.io/nginx:1"
# both become "docker.io/library/nginx:1" (the name containerd records).
qualify() {
  local ref="$1" first="${1%%/*}"
  if [[ "${ref}" != */* ]]; then ref="docker.io/library/${ref}"
  elif [[ "${first}" != *.* && "${first}" != *:* && "${first}" != localhost ]]; then ref="docker.io/${ref}"; fi
  local rest="${ref#docker.io/}"
  if [[ "${ref}" == docker.io/* && "${rest%%[:@]*}" != */* ]]; then ref="docker.io/library/${rest}"; fi
  echo "${ref}"
}

# Prints the reference to fetch from (mirror for Docker Hub images).
source_of() {
  if [[ -n "${DOCKERHUB_MIRROR}" && "$1" == docker.io/* ]]; then
    echo "${DOCKERHUB_MIRROR}/${1#docker.io/}"
  else
    echo "$1"
  fi
}

node_has() {
  docker exec "${CLUSTER_NAME}-control-plane" crictl inspecti "$1" >/dev/null 2>&1
}

load_one() {
  local ref; ref="$(qualify "$1")"
  [[ "${ref}" == "${REGISTRY_NAME}:5000/"* ]] && return 0   # already local
  if node_has "${ref}"; then return 0; fi
  if [[ "${ref}" == *@sha256:* ]]; then
    # Copy the whole index into the local mirror under the same path.
    local host="${ref%%/*}" path="${ref#*/}" repo
    repo="${path%@*}"; repo="${repo%:*}"
    log "mirroring ${ref}"
    local target="localhost:${REGISTRY_PORT}/${repo}:mirror-${ref##*:}"
    docker buildx imagetools create --tag "${target}" "$(source_of "${ref}")" >/dev/null 2>&1 ||
      docker buildx imagetools create --tag "${target}" "${ref}" >/dev/null 2>&1 ||
      die "failed to mirror ${ref} (host ${host})"
  else
    log "importing ${ref}"
    local src; src="$(source_of "${ref}")"
    if [[ "${src}" != "${ref}" ]] && docker pull -q --platform "${NODE_PLATFORM}" "${src}" >/dev/null 2>&1; then
      docker tag "${src}" "${ref}"
    else
      docker pull -q --platform "${NODE_PLATFORM}" "${ref}" >/dev/null || die "pull failed: ${ref}"
    fi
    docker save --platform "${NODE_PLATFORM}" "${ref}" |
      docker exec -i "${CLUSTER_NAME}-control-plane" \
        ctr -n k8s.io images import --platform "${NODE_PLATFORM}" --digests - >/dev/null 2>&1 \
      || die "import failed: ${ref}"
  fi
}

images=()
case "${1:-}" in
  --from-cluster)
    mapfile -t images < <(kc get pods -A -o json | jq -r '
      .items[].status | ((.containerStatuses // []) + (.initContainerStatuses // []))[]
      | select(.state.waiting.reason == "ErrImagePull" or .state.waiting.reason == "ImagePullBackOff")
      | .image' | sort -u) ;;
  --image) shift; images=("$@") ;;
  "") die "usage: $0 <manifest.yaml>... | --from-cluster | --image <ref>..." ;;
  *)
    mapfile -t images < <(cat "$@" | grep -oE '^\s*(-\s+)?image:\s*"?[^"[:space:]]+' |
      awk '{print $NF}' | tr -d '"' | grep -v '{{' | sort -u) ;;
esac

for img in "${images[@]}"; do [[ -n "${img}" ]] && load_one "${img}"; done
if [[ "${1:-}" == "--from-cluster" && ${#images[@]} -gt 0 ]]; then
  # Make the kubelet retry immediately instead of waiting for back-off.
  kc get pods -A -o json | jq -r '.items[]
    | select([.status.containerStatuses[]?, .status.initContainerStatuses[]? | .state.waiting.reason]
             | any(. == "ImagePullBackOff" or . == "ErrImagePull"))
    | "\(.metadata.namespace) \(.metadata.name)"' |
    while read -r ns pod; do kc -n "${ns}" delete pod "${pod}" --wait=false >/dev/null; done
fi
log "preloaded ${#images[@]} image reference(s)"
