#!/usr/bin/env bash
# Writes an immutable image reference into a GitOps values file.
# Shared by CI (.github/workflows/gitops-update.yaml) and local tooling so
# both paths make byte-identical edits.
#
#   update-image.sh <values-file> <repository> <sha256:digest>
#
# Only the two lines tagged "# x-gitops:image-..." are rewritten; comments and
# every other setting are preserved.
set -euo pipefail

file="${1:?values file}" repo="${2:?image repository}" digest="${3:?image digest}"

[[ -f "${file}" ]] || { echo "no such file: ${file}" >&2; exit 1; }
[[ "${digest}" =~ ^sha256:[a-f0-9]{64}$ ]] || { echo "invalid digest: ${digest}" >&2; exit 1; }
[[ "${repo}" =~ ^[a-z0-9.:/_-]+$ ]] || { echo "invalid repository: ${repo}" >&2; exit 1; }
for marker in image-repository image-digest; do
  grep -q "# x-gitops:${marker}\$" "${file}" || { echo "marker x-gitops:${marker} missing in ${file}" >&2; exit 1; }
done

tmp="$(mktemp)"
sed -E \
  -e "s|^(\s*repository:).*(# x-gitops:image-repository)\$|\1 ${repo} \2|" \
  -e "s|^(\s*digest:).*(# x-gitops:image-digest)\$|\1 \"${digest}\" \2|" \
  "${file}" >"${tmp}"
mv "${tmp}" "${file}"
echo "updated ${file}: ${repo}@${digest}"
