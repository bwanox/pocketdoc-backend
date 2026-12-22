#!/usr/bin/env bash
# Offline validator for the one-service kind CD demonstration.
#
# This script has NO live mode. The live driver is
# scripts/k8s-kind-cd-live.sh and it runs only from the GitHub Actions workflow
# with a runner-generated ownership artifact. There is intentionally no
# standalone "deploy anywhere" entry point.
#
# It needs no cluster, Docker or network. It renders every manifest with
# synthetic values, checks the no-public-exposure rules, checks that generated
# secrets only reach pods through Secret references, and checks the workflow's
# runner/secret/target constraints.
#
# Usage:
#   scripts/k8s-kind-cd-demo.sh --dry-run
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="$ROOT/.github/workflows/outbib-prototype-ci.yml"
IMAGE="${IMAGE:-outbib-users-cd:local}"
PG_IMAGE="${PG_IMAGE:-postgres:16-alpine}"

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) ;;
    --help|-h) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (there is no live mode in this script)" >&2; exit 2 ;;
  esac
  shift
done

RUN_ID="dry-run-$$"
COMPACT_ID="$(printf '%s' "$RUN_ID" | tr -cd 'a-z0-9')"
NAMESPACE="outbib-cd-${COMPACT_ID:0:40}"
PG_NAME="outbib-cd-postgres"
PG_SECRET="outbib-cd-postgres-creds"
APP_SECRET="outbib-cd-users-creds"
APP_NAME="outbib-cd-users"
MIGRATE_JOB="outbib-cd-migrate"
CLIENT_NAME="outbib-cd-client"
DB_NAME="outbib_users_${COMPACT_ID:0:20}"
DB_ROLE="ci_user_${COMPACT_ID:0:20}"

# shellcheck source=../k8s/prototype/cd-manifests.sh
source "$ROOT/k8s/prototype/cd-manifests.sh"

die() { echo "ABORT: $*" >&2; exit 1; }

render_all() {
  namespace_manifest
  printf -- '---\n'
  postgres_secret_manifest "__SYNTHETIC_PG_PASSWORD__"
  printf -- '---\n'
  postgres_manifest
  printf -- '---\n'
  app_secret_manifest "__SYNTHETIC_APP_PASSWORD__" "__SYNTHETIC_JWT_SECRET__"
  printf -- '---\n'
  migration_job_manifest
  printf -- '---\n'
  app_manifest
  printf -- '---\n'
  client_pod_manifest
}

rendered="$(render_all)"

if printf '%s\n' "$rendered" | grep -Eq 'type: (NodePort|LoadBalancer)'; then
  die "rendered manifests publish a Service (NodePort/LoadBalancer)"
fi
if printf '%s\n' "$rendered" | grep -Eq 'hostPort:|hostNetwork: true'; then
  die "rendered manifests use a host port or host network"
fi
if printf '%s\n' "$rendered" | grep -q 'kind: Ingress'; then
  die "rendered manifests contain an Ingress"
fi

for token in __IMAGE__ __SECRET__ __NAME__ __RUN_ID__ __NAMESPACE__ __PG_SECRET__; do
  if printf '%s\n' "$rendered" | grep -q "$token"; then
    die "unsubstituted manifest placeholder: $token"
  fi
done
printf '%s\n' "$rendered" | grep -q "image: $IMAGE" || die "app image was not rendered from --image"
count="$(printf '%s\n' "$rendered" | grep -c 'imagePullPolicy: Never' || true)"
[ "$count" -ge 3 ] || die "app, migration and client images must never be pulled from a registry"

if printf '%s\n' "$rendered" | grep -A2 -E '^ +-? *name: (DATABASE_URL|JWT_SECRET|POSTGRES_PASSWORD)$' | grep -q 'value:'; then
  die "a generated secret is passed as a plain env value"
fi
printf '%s\n' "$rendered" | grep -q 'secretKeyRef:' || die "no secretKeyRef in rendered manifests"

[ -f "$WORKFLOW" ] || die "workflow not found: $WORKFLOW"
if grep -Eq 'runs-on: *self-hosted|secrets\.' "$WORKFLOW"; then
  die "workflow uses a self-hosted runner or a repository secret"
fi
grep -q 'runs-on: ubuntu-latest' "$WORKFLOW" || die "workflow must use ubuntu-latest"
grep -q 'refs/heads/outbib-k8s-ci-prototype' "$WORKFLOW" || die "CD step must be gated to the prototype branch"
grep -q 'scripts/k8s-kind-cd-live.sh' "$WORKFLOW" || die "workflow must call the ownership-checked live driver"
grep -q 'outbib-cd-ownership' "$WORKFLOW" || die "workflow must generate the ownership artifact"
grep -q -- '--kubeconfig' "$WORKFLOW" || die "workflow must bind kubectl to an explicit kubeconfig"
grep -q 'mktemp' "$WORKFLOW" || die "workflow must create a fresh temporary kubeconfig"
if grep -q 'kind-cluster.yaml' "$WORKFLOW"; then
  die "workflow must not reuse the port-mapped kind config"
fi
if grep -Eq 'kubectl .*delete' "$WORKFLOW"; then
  die "workflow must not delete namespaces or data; it only deletes its own kind cluster"
fi
wf_trap="$(grep -n 'trap cleanup EXIT' "$WORKFLOW" | head -1 | cut -d: -f1)"
wf_create="$(grep -n 'kind create cluster' "$WORKFLOW" | head -1 | cut -d: -f1)"
[ -n "$wf_trap" ] && [ -n "$wf_create" ] && [ "$wf_trap" -lt "$wf_create" ] \
  || die "workflow cleanup must be armed before cluster creation"

LIVE="$ROOT/scripts/k8s-kind-cd-live.sh"
[ -f "$LIVE" ] || die "live driver not found: $LIVE"
if grep -Eq '^[[:space:]]*(K|kubectl)[[:space:]].*delete|DROP (DATABASE|ROLE)|dropdb' "$LIVE"; then
  die "live driver must never delete a namespace or database"
fi
live_trap="$(grep -n 'trap cleanup EXIT' "$LIVE" | head -1 | cut -d: -f1)"
live_create="$(grep -n 'K create namespace' "$LIVE" | head -1 | cut -d: -f1)"
[ -n "$live_trap" ] && [ -n "$live_create" ] && [ "$live_trap" -lt "$live_create" ] \
  || die "live driver cleanup must be armed before namespace creation"

if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
  printf '%s\n' "$rendered" | python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    assert d.get("apiVersion") and d.get("kind"), d
print(f"YAML OK: {len(docs)} documents")
'
  python3 - "$WORKFLOW" <<'PY'
import subprocess, sys, yaml
workflow = yaml.safe_load(open(sys.argv[1]))
runs = [step["run"] for job in workflow.get("jobs", {}).values()
        for step in job.get("steps", []) if "run" in step]
for run in runs:
    result = subprocess.run(["bash", "-n"], input=run, text=True)
    assert result.returncode == 0, run
print(f"WORKFLOW SHELL OK: {len(runs)} run blocks")
PY
else
  echo "NOTE: PyYAML unavailable; YAML parse check skipped (grep invariants still ran)"
fi

echo "DRY RUN OK: manifests checked offline; no cluster, Docker or network access"
echo "  checked: ClusterIP only, no hostPort/hostNetwork/Ingress, secrets via secretKeyRef,"
echo "           imagePullPolicy Never, ubuntu-latest runner, no repository secrets, branch gate,"
echo "           explicit --kubeconfig, runner-generated identity artifact, no port-mapped kind config,"
echo "           no namespace/database deletion, cleanup armed before create"
