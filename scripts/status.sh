#!/usr/bin/env bash
# Prints endpoints, credentials locations and the state of every Application.
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
require kubectl

secret() { kc -n "$1" get secret "$2" -o "jsonpath={.data.$3}" 2>/dev/null | base64 -d 2>/dev/null; }

cat <<TXT

  SecureGitOps Platform (kind-${CLUSTER_NAME})
  ------------------------------------------------------------------
  API (dev)         http://api.dev.localtest.me:8080/docs
  API (production)  http://api.localtest.me:8080/docs
  Argo CD           http://argocd.localtest.me:8080   user: admin / $(secret argocd argocd-initial-admin-secret password || echo '<not installed>')
  Grafana           http://grafana.localtest.me:8080  user: admin / $(secret monitoring grafana-admin admin-password || echo '<not installed>')
  Prometheus        http://prometheus.localtest.me:8080
  Alertmanager      http://alertmanager.localtest.me:8080
  Local Git server  http://localhost:${GIT_SERVER_PORT}  user: gitops / see .local/git-credentials
  Local registry    localhost:${REGISTRY_PORT}

TXT
kc -n argocd get applications -o custom-columns='APPLICATION:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision' 2>/dev/null || true
