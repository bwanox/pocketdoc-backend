#!/usr/bin/env bash
# Offline validation of the minimal Outbib slice. No cluster, image build,
# Docker or network access is involved.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SLICE="$ROOT/k8s/minimal-slice"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/outbib-minimal-validate.XXXXXX")"
trap '[ "$PPID" != "$$" ] && rm -rf "$TMP"' EXIT
export KUBECONFIG="$TMP/empty-kubeconfig"
: > "$KUBECONFIG"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

command -v node >/dev/null 2>&1 || fail "node is required"
command -v ruby >/dev/null 2>&1 || fail "ruby is required to decode YAML offline (stdlib psych)"
command -v kubectl >/dev/null 2>&1 || fail "kubectl is required for the offline kubeconfig-freeze test"

echo "== render placeholders (no cluster)"
AUTH_IMAGE="registry.example.invalid/outbib/auth-service@sha256:$(printf 'a%.0s' {1..64})"
USERS_IMAGE="registry.example.invalid/outbib/users-service@sha256:$(printf 'b%.0s' {1..64})"
GATEWAY_IMAGE="registry.example.invalid/outbib/api-gateway@sha256:$(printf 'c%.0s' {1..64})"
POSTGRES_IMAGE="registry.example.invalid/library/postgres@sha256:$(printf 'd%.0s' {1..64})"
: > "$TMP/rendered.yaml"
for file in "$SLICE"/*.yaml; do
  sed -e 's|__NAMESPACE__|outbib-minimal-selftest|g' -e 's|__RUN_ID__|selftest-run|g' \
    -e "s|__AUTH_SERVICE_IMAGE__|$AUTH_IMAGE|g" -e "s|__USERS_SERVICE_IMAGE__|$USERS_IMAGE|g" \
    -e "s|__API_GATEWAY_IMAGE__|$GATEWAY_IMAGE|g" -e "s|__POSTGRES_IMAGE__|$POSTGRES_IMAGE|g" "$file" >> "$TMP/rendered.yaml"
  printf '\n---\n' >> "$TMP/rendered.yaml"
done

echo "== offline YAML decode"
ruby -ryaml -rjson -e 'docs = YAML.load_stream(File.read(ARGV[0])).compact; puts JSON.dump({ apiVersion: "v1", kind: "List", items: docs })' \
  "$TMP/rendered.yaml" > "$TMP/rendered.json"
[ -s "$TMP/rendered.json" ] || fail "decoded render is empty"

echo "== manifest validation + validator self-test"
node "$SLICE/tests/validate-slice.cjs" "$TMP/rendered.json" --self-test

echo "== shell and node syntax"
bash -n "$ROOT/scripts/minimal-slice-ci.sh" "$ROOT/scripts/minimal-slice-validate.sh" \
  "$SLICE/minimal-lib.sh" "$SLICE/tests/minimal-lib.test.sh" "$SLICE/tests/driver.test.sh"
node --check "$SLICE/tests/validate-slice.cjs"

echo "== mock tests: identity, collision, ownership, port-forward, trap, cleanup"
bash "$SLICE/tests/minimal-lib.test.sh"

echo "== whole-driver mock tests: args, partial apply, migration order, retained cleanup"
bash "$SLICE/tests/driver.test.sh"

echo "== driver dry run (no cluster calls)"
"$ROOT/scripts/minimal-slice-ci.sh" --dry-run > "$TMP/plan.txt"
grep -q 'no cluster calls' "$TMP/plan.txt" || fail "dry-run does not state that no cluster is contacted"
grep -q 'HARD-DISABLED' "$TMP/plan.txt" || fail "dry-run does not report the hard-disabled live mode"
if grep -nE '^[[:space:]]*(kubectl|kind)[[:space:]]' "$TMP/plan.txt"; then
  fail "dry-run plan contains a cluster command"
fi

echo "== docs contain no live cluster or deletion commands"
if grep -nE '^[[:space:]]*(kubectl|kind)[[:space:]]+(apply|create|delete|replace|patch|scale|rollout|port-forward|exec|cp|load|annotate|label)\b' "$SLICE/README.md"; then
  fail "live cluster command documented"
fi
if grep -nE '\b(kubectl|kind)[[:space:]]+delete\b' "$SLICE/README.md"; then
  fail "destructive command documented"
fi

echo "== CI path triggers cover the minimal slice"
WORKFLOW="$ROOT/.github/workflows/outbib-demo-validate.yml"
for required in '"k8s/minimal-slice/**"' '"scripts/minimal-slice-ci.sh"' '"scripts/minimal-slice-validate.sh"'; do
  grep -qF -- "$required" "$WORKFLOW" || fail "workflow trigger is missing $required"
done

echo "PASS minimal slice validation (static only: no cluster contacted, no image built, nothing deployed)"
