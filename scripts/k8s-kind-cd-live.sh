#!/usr/bin/env bash
# INTERNAL, WORKFLOW-ONLY live driver for the one-service kind CD demonstration.
#
# UNSAFE TO RUN AGAINST USER, SHARED OR PRODUCTION CLUSTERS. Do not run this
# manually and do not point it at any cluster you did not create for this run.
# There are no standalone usage instructions by design.
#
# The trusted boundary is the isolated GitHub-hosted runner executing
# .github/workflows/outbib-prototype-ci.yml. The ownership artifact is only a
# cross-check of caller-supplied identity: it does not establish target
# provenance. GITHUB_ACTIONS and RUNNER_OS are environment guards, not
# authentication. A missing or mismatched artifact is refused before any
# namespace is created.
#
# This driver never deletes a namespace or a database. The workflow's disposal
# of its own disposable kind cluster is the only cleanup; the run namespace and
# its synthetic data are retained until the runner is discarded.
#
# It never reads or writes a default kubeconfig: KUBECONFIG is unset and every
# kubectl call uses --kubeconfig on the frozen file.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OWNERSHIP=""
IMAGE=""

# shellcheck source=../k8s/prototype/cd-ownership-lib.sh
source "$ROOT/k8s/prototype/cd-ownership-lib.sh"
# shellcheck source=../k8s/prototype/cd-manifests.sh
source "$ROOT/k8s/prototype/cd-manifests.sh"

while [ $# -gt 0 ]; do
  case "$1" in
    --ownership)
      [ $# -ge 2 ] || fail "--ownership needs a value"
      OWNERSHIP="$2"
      shift
      ;;
    --image)
      [ $# -ge 2 ] || fail "--image needs a value"
      IMAGE="$2"
      shift
      ;;
    --help|-h) echo "Internal workflow-only driver. Unsafe against user clusters; do not run manually."; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
  shift
done

# Safeguards only: they narrow where this runs, they do not authenticate it.
[ "${GITHUB_ACTIONS:-}" = "true" ] || fail "live driver is restricted to GitHub Actions"
[ "${RUNNER_OS:-}" = "Linux" ] || fail "live driver requires the GitHub-hosted Linux runner"
[ -n "$OWNERSHIP" ] || fail "--ownership is required"
[ -n "$IMAGE" ] || fail "--image is required"
[ -n "${RUNNER_TEMP:-}" ] || fail "RUNNER_TEMP is required"

unset KUBECONFIG

load_ownership "$OWNERSHIP"
verify_ownership_files

K() { kubectl --kubeconfig "$OWN_KUBECONFIG" --context "kind-$OWN_CLUSTER" "$@"; }
KIND_BIN="${KIND_BIN:-kind}"
DOCKER_BIN="${DOCKER_BIN:-docker}"
OPENSSL_BIN="${OPENSSL_BIN:-openssl}"
for bin in kubectl "$KIND_BIN" "$DOCKER_BIN" "$OPENSSL_BIN"; do
  command -v "$bin" >/dev/null 2>&1 || fail "required command not found: $bin"
done

cross_check_target_identity
"$DOCKER_BIN" image inspect "$IMAGE" >/dev/null 2>&1 || fail "image not present locally: $IMAGE"

RUN_ID="${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}-$$"
COMPACT_ID="$(printf '%s' "$RUN_ID" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')"
NAMESPACE="outbib-cd-${COMPACT_ID:0:40}"
PG_NAME="outbib-cd-postgres"
PG_SECRET="outbib-cd-postgres-creds"
APP_SECRET="outbib-cd-users-creds"
APP_NAME="outbib-cd-users"
MIGRATE_JOB="outbib-cd-migrate"
CLIENT_NAME="outbib-cd-client"
DB_NAME="outbib_users_${COMPACT_ID:0:20}"
DB_ROLE="ci_user_${COMPACT_ID:0:20}"
NS_CREATED=0

# Armed before creation. It never deletes anything: ownership of a namespace
# cannot be re-proven here, so the namespace is retained and the workflow's
# disposal of the whole kind cluster is the only cleanup.
cleanup() {
  local status=$?
  trap - EXIT
  if [ "$NS_CREATED" = 1 ]; then
    echo "RETAINED: namespace $NAMESPACE and its synthetic PostgreSQL data"
    echo "DISPOSAL: the workflow deletes its own disposable kind cluster; no namespace or database was deleted"
  fi
  exit "$status"
}
trap cleanup EXIT

K create namespace "$NAMESPACE" >/dev/null
NS_CREATED=1
K label namespace "$NAMESPACE" outbib.dev/managed-by=outbib-kind-cd outbib.dev/run-id="$RUN_ID" >/dev/null
echo "NAMESPACE: $NAMESPACE (created; retained until the runner-owned cluster is disposed)"

pg_password="$("$OPENSSL_BIN" rand -hex 24)"
app_password="$("$OPENSSL_BIN" rand -hex 24)"
jwt_value="$("$OPENSSL_BIN" rand -hex 32)"

echo "POSTGRES: deploying isolated synthetic instance"
{
  postgres_secret_manifest "$pg_password"
  printf -- '---\n'
  postgres_manifest
} | K -n "$NAMESPACE" apply -f - >/dev/null
K -n "$NAMESPACE" rollout status "deployment/$PG_NAME" --timeout=180s

echo "DATABASE: creating isolated role and database"
K -n "$NAMESPACE" exec -i "deployment/$PG_NAME" -- \
  psql -U outbib -d postgres -v ON_ERROR_STOP=1 >/dev/null <<SQL
CREATE ROLE "$DB_ROLE" LOGIN PASSWORD '$app_password';
CREATE DATABASE "$DB_NAME" OWNER "$DB_ROLE";
SQL

app_secret_manifest "$app_password" "$jwt_value" | K -n "$NAMESPACE" apply -f - >/dev/null

echo "MIGRATE: prisma migrate deploy from the built image"
migration_job_manifest | K -n "$NAMESPACE" apply -f - >/dev/null
if ! K -n "$NAMESPACE" wait --for=condition=complete "job/$MIGRATE_JOB" --timeout=240s; then
  K -n "$NAMESPACE" describe "job/$MIGRATE_JOB" || true
  K -n "$NAMESPACE" describe pods -l "app=$MIGRATE_JOB" || true
  fail "migration Job did not complete (container logs withheld to avoid leaking DATABASE_URL)"
fi

echo "DEPLOY: users-service from the kind-loaded image"
app_manifest | K -n "$NAMESPACE" apply -f - >/dev/null
K -n "$NAMESPACE" rollout status "deployment/$APP_NAME" --timeout=180s || {
  K -n "$NAMESPACE" describe "deployment/$APP_NAME" || true
  K -n "$NAMESPACE" describe pods -l "app=$APP_NAME" || true
  fail "users-service did not become ready"
}

endpoint=""
for _ in $(seq 1 30); do
  endpoint="$(K -n "$NAMESPACE" get endpoints "$APP_NAME" -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null || true)"
  [ -n "$endpoint" ] && break
  sleep 2
done
[ -n "$endpoint" ] || fail "users-service ClusterIP Service has no endpoints"

echo "CLIENT: distinct pod reaches the ClusterIP Service"
client_pod_manifest | K -n "$NAMESPACE" apply -f - >/dev/null
K -n "$NAMESPACE" wait --for=condition=Ready "pod/$CLIENT_NAME" --timeout=120s

app_image_id="$(K -n "$NAMESPACE" get pods -l "app=$APP_NAME" -o jsonpath='{.items[0].status.containerStatuses[0].imageID}')"
client_image_id="$(K -n "$NAMESPACE" get pod "$CLIENT_NAME" -o jsonpath='{.status.containerStatuses[0].imageID}')"
[ -n "$app_image_id" ] && [ "$app_image_id" = "$client_image_id" ] \
  || fail "client pod is not running the same image as the deployed users-service"

echo "TEST: health, anonymous rejection, authenticated profile update + reread via Service"
K -n "$NAMESPACE" exec -i "pod/$CLIENT_NAME" -- \
  env BASE_URL="http://$APP_NAME:3000" \
  node - < "$ROOT/k8s/prototype/smoke-test.cjs"

row="$(K -n "$NAMESPACE" exec "deployment/$PG_NAME" -- \
  psql -U outbib -d "$DB_NAME" -tAc \
  "SELECT \"heightCm\" || '|' || \"weightKg\" FROM \"UserProfile\" WHERE id='synthetic-proto-user'")"
[ "$row" = "181|77" ] || fail "database row mismatch: $row"
echo "DATABASE ROW: $row"

echo "PASS: one-service CD demonstration verified; namespace retained on runner-owned kind cluster $OWN_CLUSTER"
