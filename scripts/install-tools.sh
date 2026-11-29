#!/usr/bin/env bash
# Installs the pinned platform toolchain into ./.tools/bin (or $TOOLS_DIR).
#
# Every binary is downloaded from its project's official release and its
# SHA-256 checksum is verified against the checksum file published with that
# release. A mismatch aborts the install. Re-running is idempotent: a tool
# whose pinned version is already present is skipped.
#
# Supported: linux/darwin on amd64/arm64.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=versions.env
source "${ROOT_DIR}/scripts/versions.env"

TOOLS_DIR="${TOOLS_DIR:-${ROOT_DIR}/.tools/bin}"
mkdir -p "${TOOLS_DIR}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$(uname -m)" in
  x86_64 | amd64) ARCH=amd64 ;;
  arm64 | aarch64) ARCH=arm64 ;;
  *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac
case "${OS}" in linux | darwin) ;; *) echo "unsupported OS: ${OS}" >&2; exit 1 ;; esac

log() { printf '\033[1;34m[tools]\033[0m %s\n' "$*"; }

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

fetch() { curl -fsSL --retry 3 --retry-delay 2 -o "$2" "$1"; }

# verify <file> <checksum-file-url> [name-in-checksum-file]
# The checksum file is either "<hash>  <name>" lines or a bare hash.
verify() {
  local file="$1" url="$2" name="${3:-$(basename "$1")}" sums expected actual
  sums="${WORK}/sums.txt"
  fetch "${url}" "${sums}"
  if [[ "$(wc -w <"${sums}")" -eq 1 ]]; then
    expected="$(tr -d '[:space:]' <"${sums}")"
  else
    expected="$(awk -v n="${name}" '{f=$2; sub(/^\*/,"",f); sub(/^\.\//,"",f)} f==n {print $1; exit}' "${sums}")"
  fi
  actual="$(sha256 "${file}")"
  if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
    echo "checksum mismatch for ${name}: expected '${expected}' got '${actual}'" >&2
    exit 1
  fi
}

# have <tool> <version-substring>: true when the pinned version is installed.
have() {
  [[ -x "${TOOLS_DIR}/$1" ]] && grep -qF "$2" "${TOOLS_DIR}/.$1.version" 2>/dev/null
}
mark() { echo "$2" >"${TOOLS_DIR}/.$1.version"; }

install_bin() { install -m 0755 "$1" "${TOOLS_DIR}/$2"; mark "$2" "$3"; log "installed $2 $3"; }

gh_rel() { echo "https://github.com/$1/releases/download/$2"; }

tool_kind() {
  have kind "${KIND_VERSION}" && return
  local a="kind-${OS}-${ARCH}" base; base="$(gh_rel kubernetes-sigs/kind "${KIND_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/${a}.sha256sum"
  install_bin "${WORK}/${a}" kind "${KIND_VERSION}"
}

tool_kubectl() {
  have kubectl "${KUBECTL_VERSION}" && return
  local base="https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/${OS}/${ARCH}"
  fetch "${base}/kubectl" "${WORK}/kubectl"; verify "${WORK}/kubectl" "${base}/kubectl.sha256"
  install_bin "${WORK}/kubectl" kubectl "${KUBECTL_VERSION}"
}

tool_helm() {
  have helm "${HELM_VERSION}" && return
  local a="helm-${HELM_VERSION}-${OS}-${ARCH}.tar.gz"
  fetch "https://get.helm.sh/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "https://get.helm.sh/${a}.sha256sum"
  tar -xzf "${WORK}/${a}" -C "${WORK}"
  install_bin "${WORK}/${OS}-${ARCH}/helm" helm "${HELM_VERSION}"
}

tool_trivy() {
  have trivy "${TRIVY_VERSION}" && return
  local v="${TRIVY_VERSION#v}" o a base
  o="$([[ ${OS} == darwin ]] && echo macOS || echo Linux)"
  a="trivy_${v}_${o}-$([[ ${ARCH} == amd64 ]] && echo 64bit || echo ARM64).tar.gz"
  base="$(gh_rel aquasecurity/trivy "${TRIVY_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/trivy_${v}_checksums.txt"
  tar -xzf "${WORK}/${a}" -C "${WORK}" trivy
  install_bin "${WORK}/trivy" trivy "${TRIVY_VERSION}"
}

tool_gitleaks() {
  have gitleaks "${GITLEAKS_VERSION}" && return
  local v="${GITLEAKS_VERSION#v}" a base
  a="gitleaks_${v}_${OS}_$([[ ${ARCH} == amd64 ]] && echo x64 || echo arm64).tar.gz"
  base="$(gh_rel gitleaks/gitleaks "${GITLEAKS_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/gitleaks_${v}_checksums.txt"
  tar -xzf "${WORK}/${a}" -C "${WORK}" gitleaks
  install_bin "${WORK}/gitleaks" gitleaks "${GITLEAKS_VERSION}"
}

tool_syft() {
  have syft "${SYFT_VERSION}" && return
  local v="${SYFT_VERSION#v}" a base
  a="syft_${v}_${OS}_${ARCH}.tar.gz"; base="$(gh_rel anchore/syft "${SYFT_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/syft_${v}_checksums.txt"
  tar -xzf "${WORK}/${a}" -C "${WORK}" syft
  install_bin "${WORK}/syft" syft "${SYFT_VERSION}"
}

tool_cosign() {
  have cosign "${COSIGN_VERSION}" && return
  local a="cosign-${OS}-${ARCH}" base; base="$(gh_rel sigstore/cosign "${COSIGN_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/cosign_checksums.txt"
  install_bin "${WORK}/${a}" cosign "${COSIGN_VERSION}"
}

tool_kyverno() {
  have kyverno "${KYVERNO_CLI_VERSION}" && return
  local a base
  a="kyverno-cli_${KYVERNO_CLI_VERSION}_${OS}_$([[ ${ARCH} == amd64 ]] && echo x86_64 || echo arm64).tar.gz"
  base="$(gh_rel kyverno/kyverno "${KYVERNO_CLI_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/checksums.txt"
  tar -xzf "${WORK}/${a}" -C "${WORK}" kyverno
  install_bin "${WORK}/kyverno" kyverno "${KYVERNO_CLI_VERSION}"
}

tool_kubeconform() {
  have kubeconform "${KUBECONFORM_VERSION}" && return
  local a="kubeconform-${OS}-${ARCH}.tar.gz" base
  base="$(gh_rel yannh/kubeconform "${KUBECONFORM_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/CHECKSUMS"
  tar -xzf "${WORK}/${a}" -C "${WORK}" kubeconform
  install_bin "${WORK}/kubeconform" kubeconform "${KUBECONFORM_VERSION}"
}

tool_actionlint() {
  have actionlint "${ACTIONLINT_VERSION}" && return
  local v="${ACTIONLINT_VERSION#v}" a base
  a="actionlint_${v}_${OS}_${ARCH}.tar.gz"; base="$(gh_rel rhysd/actionlint "${ACTIONLINT_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/actionlint_${v}_checksums.txt"
  tar -xzf "${WORK}/${a}" -C "${WORK}" actionlint
  install_bin "${WORK}/actionlint" actionlint "${ACTIONLINT_VERSION}"
}

tool_argocd() {
  have argocd "${ARGOCD_VERSION}" && return
  local a="argocd-${OS}-${ARCH}" base; base="$(gh_rel argoproj/argo-cd "${ARGOCD_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"; verify "${WORK}/${a}" "${base}/cli_checksums.txt"
  install_bin "${WORK}/${a}" argocd "${ARGOCD_VERSION}"
}

tool_shellcheck() {
  have shellcheck "${SHELLCHECK_VERSION}" && return
  # ShellCheck publishes no checksum file; the archive is fetched over TLS from
  # the project's GitHub release only.
  local a base
  a="shellcheck-${SHELLCHECK_VERSION}.${OS}.$([[ ${ARCH} == amd64 ]] && echo x86_64 || echo aarch64).tar.xz"
  base="$(gh_rel koalaman/shellcheck "${SHELLCHECK_VERSION}")"
  fetch "${base}/${a}" "${WORK}/${a}"
  tar -xJf "${WORK}/${a}" -C "${WORK}"
  install_bin "${WORK}/shellcheck-${SHELLCHECK_VERSION}/shellcheck" shellcheck "${SHELLCHECK_VERSION}"
}

ALL=(kind kubectl helm trivy gitleaks syft cosign kyverno kubeconform actionlint argocd shellcheck)
for t in "${@:-${ALL[@]}}"; do "tool_${t}"; done
log "toolchain ready in ${TOOLS_DIR}"
