#!/usr/bin/env bash
# Creates the local platform substrate:
#   * kind cluster "securegitops"
#   * OCI registry  (kind-registry:5000 in-cluster, localhost:5001 from host)
#     -> local stand-in for GHCR
#   * Git server    (gitops-git:3000 in-cluster, localhost:3000 from host)
#     -> local stand-in for GitHub, so the full GitOps loop works offline
# Idempotent: existing components are reused.
#
# Corporate proxies: kind forwards HTTP(S)_PROXY/NO_PROXY to its nodes. If the
# proxy re-signs TLS, set KIND_NODE_CA_BUNDLE=/path/ca.pem to trust it on nodes.
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
require docker kind kubectl

REGISTRY_IMAGE="docker.io/library/registry:3@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c"

if ! docker inspect "${REGISTRY_NAME}" >/dev/null 2>&1; then
  log "starting local registry on 127.0.0.1:${REGISTRY_PORT}"
  docker run -d --restart=always --name "${REGISTRY_NAME}" \
    -p "127.0.0.1:${REGISTRY_PORT}:5000" "${REGISTRY_IMAGE}" >/dev/null
fi

if ! docker inspect "${GIT_SERVER_NAME}" >/dev/null 2>&1; then
  log "starting local Git server (Gitea) on 127.0.0.1:${GIT_SERVER_PORT}"
  docker run -d --restart=always --name "${GIT_SERVER_NAME}" \
    -p "127.0.0.1:${GIT_SERVER_PORT}:3000" \
    -e GITEA__security__INSTALL_LOCK=true \
    -e GITEA__database__DB_TYPE=sqlite3 \
    -e GITEA__server__ROOT_URL="http://${GIT_SERVER_NAME}:3000/" \
    -e GITEA__service__DISABLE_REGISTRATION=true \
    -e GITEA__repository__DEFAULT_PRIVATE=public \
    docker.io/gitea/gitea:1.27.3-rootless@sha256:1c17ecaead42eb3b5391553d8708103a4beb0e86edf5b9ebc1eb269c318845f2 >/dev/null
fi

if ! kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
  log "creating kind cluster ${CLUSTER_NAME}"
  config="${STATE_DIR}/kind-cluster.yaml"
  cp "${ROOT_DIR}/infrastructure/kind/cluster.yaml" "${config}"
  # Host-compatibility patches. Standard hosts (cgroup v2, full root
  # capabilities) get the committed config unchanged.
  if [[ "$(docker info --format '{{.CgroupVersion}}')" == "1" ]]; then
    # Kubernetes >= 1.35 refuses cgroup v1 by default. Legacy hosts (older
    # WSL2 kernels, some CI runners) opt back in.
    warn "docker host uses cgroup v1: allowing it for the kubelet (unsupported upstream)"
    printf '%s\n' 'kubeadmConfigPatches:' '  - |' '    kind: KubeletConfiguration' \
      '    failCgroupV1: false' >>"${config}"
  fi
  if ! docker run --rm --privileged --entrypoint sh "${REGISTRY_IMAGE}" \
      -c 'echo -999 > /proc/self/oom_score_adj' >/dev/null 2>&1; then
    # Nested/sandboxed Docker without CAP_SYS_RESOURCE cannot lower OOM
    # scores; containerd then clamps them instead of failing every pod.
    warn "host cannot lower oom_score_adj: enabling containerd restrict_oom_score_adj"
    printf '%s\n' 'containerdConfigPatches:' '  - |-' \
      '    [plugins."io.containerd.grpc.v1.cri"]' '      restrict_oom_score_adj = true' >>"${config}"
  fi
  kind create cluster --config "${config}" --wait 120s
fi

for c in "${REGISTRY_NAME}" "${GIT_SERVER_NAME}"; do
  docker network connect kind "${c}" 2>/dev/null || true
done

for node in $(kind get nodes --name "${CLUSTER_NAME}"); do
  # The local registry is reachable under its in-cluster name and its host
  # name. It also acts as a pull-through mirror for public registries, which
  # scripts/preload-images.sh populates in AIRGAP mode (nodes fall back to the
  # upstream registry for anything not mirrored).
  for host in "${REGISTRY_NAME}:5000" "localhost:${REGISTRY_PORT}"; do
    docker exec "${node}" mkdir -p "/etc/containerd/certs.d/${host}"
    printf '[host."http://%s:5000"]\n' "${REGISTRY_NAME}" |
      docker exec -i "${node}" cp /dev/stdin "/etc/containerd/certs.d/${host}/hosts.toml"
  done
  for upstream in docker.io:registry-1.docker.io quay.io:quay.io ghcr.io:ghcr.io registry.k8s.io:registry.k8s.io; do
    name="${upstream%%:*}" server="${upstream#*:}"
    docker exec "${node}" mkdir -p "/etc/containerd/certs.d/${name}"
    printf 'server = "https://%s"\n\n[host."http://%s:5000"]\n  capabilities = ["pull", "resolve"]\n' \
      "${server}" "${REGISTRY_NAME}" |
      docker exec -i "${node}" cp /dev/stdin "/etc/containerd/certs.d/${name}/hosts.toml"
  done
  if [[ -n "${KIND_NODE_CA_BUNDLE:-}" ]]; then
    docker cp "${KIND_NODE_CA_BUNDLE}" "${node}:/usr/local/share/ca-certificates/extra-ca.crt"
    docker exec "${node}" sh -c 'update-ca-certificates >/dev/null && systemctl restart containerd'
  fi
done

# Advertise the local registry (KEP-1755) so tooling can discover it.
kc apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:${REGISTRY_PORT}"
    help: "https://kind.sigs.k8s.io/docs/user/local-registry/"
YAML

log "cluster ready (context ${KUBE_CONTEXT})"
