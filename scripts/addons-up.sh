#!/usr/bin/env bash
# Installs the platform add-ons with Helm, each pinned in scripts/versions.env
# and configured from infrastructure/<component>/values.yaml.
#
#   addons-up.sh [traefik] [metrics_server] [monitoring] [kyverno] [argocd]
#   (default: all, in that order)
#
# Each component is independent, so e.g. `make monitoring` installs only the
# observability stack. AIRGAP=1 preloads images first (see preload-images.sh).
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
require helm kubectl

INFRA="${ROOT_DIR}/infrastructure"

add_repos() {
  helm repo add traefik https://traefik.github.io/charts >/dev/null
  helm repo add kyverno https://kyverno.github.io/kyverno >/dev/null
  helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
  helm repo add grafana https://grafana.github.io/helm-charts >/dev/null
  helm repo update >/dev/null
}

# release <name> <chart> <version> <namespace> <values-file>... [-- extra helm args]
release() {
  local name="$1" chart="$2" version="$3" ns="$4"; shift 4
  local values=() extra=()
  while (($#)); do
    if [[ "$1" == "--" ]]; then shift; extra=("$@"); break; fi
    values+=(-f "$1"); shift
  done
  if [[ "${AIRGAP:-0}" == "1" ]]; then
    local rendered="${STATE_DIR}/rendered-${name}.yaml"
    helm template "${name}" "${chart}" --version "${version}" -n "${ns}" "${values[@]}" "${extra[@]}" >"${rendered}"
    "${ROOT_DIR}/scripts/preload-images.sh" "${rendered}"
  fi
  log "helm: ${name} (${chart} ${version}) -> ${ns}"
  helm upgrade --install "${name}" "${chart}" --version "${version}" \
    --kube-context "${KUBE_CONTEXT}" -n "${ns}" --create-namespace \
    "${values[@]}" "${extra[@]}" --wait --timeout 10m
}

has_monitoring_crds() { kc get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; }

install_traefik() {
  release traefik traefik/traefik "${TRAEFIK_CHART_VERSION}" traefik "${INFRA}/traefik/values.yaml"
}

install_metrics_server() {
  # Chart published as a GitHub release asset (same artifact as the Helm repo).
  local v="${METRICS_SERVER_CHART_VERSION}"
  release metrics-server \
    "https://github.com/kubernetes-sigs/metrics-server/releases/download/metrics-server-helm-chart-${v}/metrics-server-${v}.tgz" \
    "${v}" kube-system "${INFRA}/metrics-server/values.yaml"
}

install_monitoring() {
  kc create namespace monitoring --dry-run=client -o yaml | kc apply -f - >/dev/null
  kc -n monitoring get secret grafana-admin >/dev/null 2>&1 || "${ROOT_DIR}/scripts/create-secrets.sh"
  release kps prometheus-community/kube-prometheus-stack "${KUBE_PROMETHEUS_STACK_CHART_VERSION}" monitoring \
    "${INFRA}/monitoring/kube-prometheus-stack.values.yaml"
  release loki grafana/loki "${LOKI_CHART_VERSION}" monitoring "${INFRA}/monitoring/loki.values.yaml"
  release alloy grafana/alloy "${ALLOY_CHART_VERSION}" monitoring "${INFRA}/monitoring/alloy.values.yaml"
  kc apply -k "${INFRA}/monitoring/dashboards" >/dev/null
  if [[ "${AIRGAP:-0}" == "1" ]]; then
    # Operator-managed pods (Prometheus, Alertmanager config reloaders) are
    # created after install; load whatever they are still missing.
    sleep 20; "${ROOT_DIR}/scripts/preload-images.sh" --from-cluster
  fi
  log "monitoring ready"
}

install_kyverno() {
  release kyverno kyverno/kyverno "${KYVERNO_CHART_VERSION}" kyverno "${INFRA}/kyverno/values.yaml"
}

install_argocd() {
  local extra=()
  # Scrape Argo CD (application health/sync metrics) when Prometheus exists.
  has_monitoring_crds && extra=("${INFRA}/argocd/values.monitoring.yaml")
  release argocd argo/argo-cd "${ARGOCD_CHART_VERSION}" argocd "${INFRA}/argocd/values.yaml" "${extra[@]}"
}

add_repos
components=("$@")
((${#components[@]})) || components=(traefik metrics_server monitoring kyverno argocd)
for c in "${components[@]}"; do
  declare -F "install_${c}" >/dev/null || die "unknown component: ${c}"
  "install_${c}"
done
