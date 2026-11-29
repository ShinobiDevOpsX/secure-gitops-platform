#!/usr/bin/env bash
# Live admission test: submits every example workload in
# infrastructure/kyverno/tests/resources.yaml to the running cluster with a
# server-side dry run (full admission chain, nothing is persisted) and checks
# the verdict against the expectation in kyverno-test.yaml.
#   make policy-demo
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"
require kubectl python3

NS="${NS:-securegitops-prod}"
TESTS="${ROOT_DIR}/infrastructure/kyverno/tests"
failures=0

while IFS=$'\t' read -r kind name expect doc; do
  out="$(printf '%s' "${doc}" | base64 -d | kc apply -n "${NS}" --dry-run=server -f - 2>&1)" && got=allowed || got=denied
  reason=""
  if [[ "${got}" == denied ]]; then
    reason="$(grep -oE 'Policy [a-z-]+|violates PodSecurity "[a-z:]+"' <<<"${out}" | sort -u | paste -sd, - || true)"
  fi
  if [[ "${got}" == "${expect}" ]]; then mark="PASS"; else mark="FAIL"; failures=$((failures + 1)); fi
  printf '%-4s %-10s %-26s expected=%-7s got=%-7s %s\n' "${mark}" "${kind}" "${name}" "${expect}" "${got}" "${reason}"
done < <(python3 - "${TESTS}" <<'PY'
import base64, sys, yaml, pathlib
d = pathlib.Path(sys.argv[1])
docs = list(yaml.safe_load_all((d / "resources.yaml").read_text()))
results = yaml.safe_load((d / "kyverno-test.yaml").read_text())["results"]
fails = {(r["kind"], r["resources"][0]) for r in results if r["result"] == "fail"}
for doc in docs:
    kind, name = doc["kind"], doc["metadata"]["name"]
    doc["metadata"].pop("namespace", None)
    expect = "denied" if (kind, name) in fails else "allowed"
    print(kind, name, expect, base64.b64encode(yaml.safe_dump(doc).encode()).decode(), sep="\t")
PY
)

((failures == 0)) || die "${failures} admission result(s) did not match expectations"
log "all admission results match expectations (namespace ${NS})"
