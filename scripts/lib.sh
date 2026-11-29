# Shared helpers for platform scripts. Source, don't execute.
# shellcheck shell=bash
# Variables defined here are consumed by the scripts that source this file.
# shellcheck disable=SC2034
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT_DIR
# shellcheck source=versions.env
source "${ROOT_DIR}/scripts/versions.env"
export PATH="${ROOT_DIR}/.tools/bin:${PATH}"

CLUSTER_NAME="${CLUSTER_NAME:-securegitops}"
KUBE_CONTEXT="kind-${CLUSTER_NAME}"
REGISTRY_NAME="kind-registry"
REGISTRY_PORT="${REGISTRY_PORT:-5001}"
GIT_SERVER_NAME="gitops-git"
GIT_SERVER_PORT="${GIT_SERVER_PORT:-3000}"
# Image reference as seen *inside* the cluster (kind network DNS name).
LOCAL_IMAGE_REPO="${REGISTRY_NAME}:5000/securegitops-api"
STATE_DIR="${ROOT_DIR}/.local"
mkdir -p "${STATE_DIR}"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

require() {
  local missing=()
  for bin in "$@"; do command -v "${bin}" >/dev/null || missing+=("${bin}"); done
  ((${#missing[@]} == 0)) || die "missing tools: ${missing[*]} (run: make setup)"
}

kc() { kubectl --context "${KUBE_CONTEXT}" "$@"; }

# wait_for <description> <timeout-seconds> <command...>
wait_for() {
  local what="$1" timeout="$2"; shift 2
  local deadline=$((SECONDS + timeout))
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < deadline)) || die "timed out after ${timeout}s waiting for ${what}"
    sleep 3
  done
}
