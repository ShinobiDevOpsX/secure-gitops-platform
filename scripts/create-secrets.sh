#!/usr/bin/env bash
# Creates runtime secrets that must never live in Git. Each secret gets a
# random value generated on this machine and is created only if absent
# (re-running never rotates a password out from under a running database).
#
# In a real cluster these come from a secret manager through External Secrets
# Operator; see docs/security.md.
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
require kubectl openssl

kc apply -f "${ROOT_DIR}/infrastructure/kubernetes/namespaces.yaml" >/dev/null

ensure_secret() { # <namespace> <name> <key=value>...
  local ns="$1" name="$2"; shift 2
  if kc -n "${ns}" get secret "${name}" >/dev/null 2>&1; then
    log "secret ${ns}/${name} exists (kept)"
    return
  fi
  local args=()
  for kv in "$@"; do args+=("--from-literal=${kv}"); done
  kc -n "${ns}" create secret generic "${name}" "${args[@]}" >/dev/null
  log "secret ${ns}/${name} created"
}

for ns in securegitops-dev securegitops-prod; do
  ensure_secret "${ns}" securegitops-db "password=$(openssl rand -hex 24)"
done

kc create namespace monitoring --dry-run=client -o yaml | kc apply -f - >/dev/null
ensure_secret monitoring grafana-admin "admin-user=admin" "admin-password=$(openssl rand -hex 16)"
