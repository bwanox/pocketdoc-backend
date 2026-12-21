#!/usr/bin/env bash
# Static validation of the isolated Outbib Kubernetes demo.
# It renders locally and inspects the result only: no cluster is contacted, no
# image is built, nothing is applied or deleted.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEMO="$ROOT/k8s/demo"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/outbib-demo-validate.XXXXXX")"
trap '[ "$PPID" != "$$" ] && rm -rf "$TMP"' EXIT

# Fail closed: any accidental cluster access in this script cannot use the
# developer's kubeconfig. `kubectl kustomize` needs no cluster.
export KUBECONFIG="$TMP/empty-kubeconfig"
: > "$KUBECONFIG"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

command -v kubectl >/dev/null 2>&1 || fail "kubectl is required (provides 'kubectl kustomize')"
command -v node >/dev/null 2>&1 || fail "node is required"
command -v ruby >/dev/null 2>&1 || fail "ruby is required to decode rendered YAML offline (stdlib psych)"

echo "== render k8s/demo with kubectl kustomize (no cluster)"
kubectl kustomize "$DEMO" > "$TMP/rendered.yaml"
[ -s "$TMP/rendered.yaml" ] || fail "render is empty"

echo "== offline YAML decode (no cluster, no extra packages)"
ruby -ryaml -rjson -e 'docs = YAML.load_stream(File.read(ARGV[0])).compact; puts JSON.dump({ apiVersion: "v1", kind: "List", items: docs })' \
  "$TMP/rendered.yaml" > "$TMP/rendered.json"
[ -s "$TMP/rendered.json" ] || fail "decoded render is empty"

echo "== manifest policy validation + validator self-test"
node "$DEMO/tests/validate-demo.cjs" "$TMP/rendered.json" --self-test

echo "== shell and node syntax"
bash -n "$ROOT/scripts/demo-validate.sh" "$ROOT/scripts/demo-images.sh" \
  "$DEMO/smoke/synthetic-workflow.sh" "$DEMO/smoke/loopback-guard.sh" "$DEMO/tests/smoke-guard.test.sh"
node --check "$DEMO/tests/validate-demo.cjs"

echo "== smoke script safety guards (never reaches the network)"
bash "$DEMO/tests/smoke-guard.test.sh"
bash "$DEMO/smoke/synthetic-workflow.sh" >/dev/null 2>&1 && fail "smoke ran without --confirm-synthetic"
bash "$DEMO/smoke/synthetic-workflow.sh" --confirm-synthetic --base-url http://192.0.2.10:18090 >/dev/null 2>&1 \
  && fail "smoke accepted a non-loopback target"
bash "$DEMO/smoke/synthetic-workflow.sh" --confirm-synthetic --base-url 'http://127.0.0.1:111@example.com:18090' >/dev/null 2>&1 \
  && fail "smoke accepted the userinfo bypass URL"
bash "$DEMO/smoke/synthetic-workflow.sh" --help >/dev/null || fail "smoke --help failed"

echo "== image automation: allowlisted context self-test + dry-run (no Docker invoked)"
"$ROOT/scripts/demo-images.sh" --self-test
"$ROOT/scripts/demo-images.sh" --dry-run > "$TMP/images.txt"
[ "$(grep -c '^CONTEXT ' "$TMP/images.txt")" -eq 6 ] || fail "expected exactly 6 allowlisted build contexts"
[ "$(grep -c '^DRY-RUN: docker build' "$TMP/images.txt")" -eq 6 ] || fail "expected exactly 6 demo image builds"
grep -q 'docker push' "$TMP/images.txt" && fail "image automation must never push"
grep -qE 'context-[^ ]*/(apps/[^ ]+/)?\.env' "$TMP/images.txt" && fail "env file referenced by the build context"

echo "== no env files or rendered secrets in the demo tree"
[ -z "$(find "$DEMO" \( -name '.env' -o -name '.env.*' \) -print -quit)" ] || fail ".env file present under k8s/demo"
grep -rqE 'kind: Secret$' "$DEMO" && fail "Secret manifest present under k8s/demo"

echo "== demo docs expose no live cluster commands"
if grep -nE '^[[:space:]]*(kubectl|kind)[[:space:]]+(apply|create|delete|replace|patch|scale|rollout|port-forward|exec|cp|load|annotate|label)\b' "$DEMO/README.md"; then
  fail "live cluster command documented"
fi
if grep -nE '\b(kubectl|kind)[[:space:]]+delete\b' "$DEMO/README.md"; then
  fail "destructive cleanup command documented"
fi

echo "== CI path triggers cover the validated inputs"
WORKFLOW="$ROOT/.github/workflows/outbib-demo-validate.yml"
for required in '"k8s/demo/**"' '"apps/**"' '"packages/contracts/**"' '"package.json"' '"package-lock.json"' '".dockerignore"' '"scripts/demo-validate.sh"' '"scripts/demo-images.sh"'; do
  grep -qF -- "$required" "$WORKFLOW" || fail "workflow trigger is missing $required"
done

echo "PASS demo validation (static only: no cluster contacted, no image built, nothing deployed)"
