#!/bin/bash
# Local-only CI/CD prototype for ONE Outbib service (users-service).
#
# This is NOT a full-stack deployment and NOT GitHub CI. It never touches the
# existing Outbib test namespace or its databases: every live run creates a
# brand-new namespace, its own Postgres and its own generated credentials.
#
# Usage:
#   scripts/k8s-prototype-ci.sh --dry-run
#   scripts/k8s-prototype-ci.sh --live --confirm-synthetic [--inject-failure]
#
# Tests (mocks, no cluster):
#   bash k8s/prototype/tests/prototype-lib.test.sh
set -euo pipefail

CONTEXT="docker-desktop"
EXPECTED_CONTEXT="docker-desktop"
EXPECTED_CLUSTER="docker-desktop"
KIND_CLUSTER="${KIND_CLUSTER:-desktop}"
BASE_IMAGE="${BASE_IMAGE:-outbib-users-k8s:verify1}"
PG_IMAGE="${PG_IMAGE:-outbib-postgres:verify}"
LOCAL_REGISTRY="${LOCAL_REGISTRY:-}"
ALLOWED_REGISTRIES="${ALLOWED_REGISTRIES:-127.0.0.1:5002 localhost:5002}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST_DIR="$REPO_ROOT/k8s/prototype"

# shellcheck source=../k8s/prototype/prototype-lib.sh
source "$MANIFEST_DIR/prototype-lib.sh"

DRY_RUN=0
LIVE=0
CONFIRMED=0
INJECT_FAILURE=0
NO_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --live) LIVE=1 ;;
    --confirm-synthetic) CONFIRMED=1 ;;
    --inject-failure) INJECT_FAILURE=1 ;;
    --no-build) NO_BUILD=1 ;;
    --help|-h) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg"; exit 2 ;;
  esac
done

K() { kubectl --context "$CONTEXT" "$@"; }
die() { echo "ABORT: $*" >&2; exit 1; }

RUN_ID="$(date +%Y%m%d%H%M%S)-$$"
COMPACT_ID="$(echo "$RUN_ID" | tr -d '-')"
NAMESPACE="outbib-cicd-$COMPACT_ID"
OWNED_NAME="outbib-users-ci-$RUN_ID"
SECRET_NAME="outbib-users-ci-creds-$RUN_ID"
PG_SECRET="outbib-cicd-pg-$RUN_ID"
DB_NAME="outbib_users_ci_$COMPACT_ID"
DB_ROLE="ci_user_$COMPACT_ID"
OWNER_SELECTOR="app.kubernetes.io/managed-by=outbib-k8s-prototype,outbib.dev/run-id=$RUN_ID"
IMAGE="outbib-users-ci:$RUN_ID"

# Trap immediately; all temporary work stays outside the repository.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/outbib-cicd.XXXXXX")" || { echo "ABORT: cannot create temp dir"; exit 1; }
PORT_FORWARD_PIDS=()
CLEANUP_OWNED=0

cleanup() {
  local status=$? restore_status=0
  trap - EXIT
  if [ "$CLEANUP_OWNED" = 1 ]; then
    cleanup_owned "$OWNER_SELECTOR" || restore_status=$?
    echo "RETAINED: namespace $NAMESPACE, PVC outbib-cicd-postgres-data, Secrets $PG_SECRET $SECRET_NAME, database $DB_NAME, role $DB_ROLE"
    echo "UNCHANGED: pre-existing Outbib test namespaces and shared databases were never targeted"
  fi
  if rm -rf "$TMP"; then :; else
    echo "RESTORE FAILED: could not remove $TMP"
    [ "$status" -eq 0 ] && status=1
  fi
  if [ "$status" -eq 0 ] && [ "$restore_status" -ne 0 ]; then
    status="$restore_status"
  fi
  exit "$status"
}
trap cleanup EXIT

require_target() {
  [ "$CONTEXT" = "$EXPECTED_CONTEXT" ] || die "context must be $EXPECTED_CONTEXT"
  local seen_context seen_cluster
  seen_context="$(K config view --minify -o jsonpath='{.contexts[0].name}')" || die "cannot read context"
  [ "$seen_context" = "$EXPECTED_CONTEXT" ] || die "resolved context $seen_context != $EXPECTED_CONTEXT"
  seen_cluster="$(K config view --minify -o jsonpath='{.contexts[0].context.cluster}')" || die "cannot read cluster"
  [ "$seen_cluster" = "$EXPECTED_CLUSTER" ] || die "resolved cluster $seen_cluster != $EXPECTED_CLUSTER"
  echo "TARGET: context=$seen_context cluster=$seen_cluster"

  if [ "$LIVE" = 1 ]; then
    local k_nodes kind_nodes server hostport fingerprint
    k_nodes="$(K get nodes -o name | sed 's|node/||' | sort)"
    kind_nodes="$(kind get nodes --name "$KIND_CLUSTER" | sort)"
    [ -n "$k_nodes" ] || die "kubectl returned no nodes"
    [ "$k_nodes" = "$kind_nodes" ] || die "kind cluster '$KIND_CLUSTER' nodes do not match kubectl cluster nodes"
    echo "KIND/KUBECTL CLUSTER EQUIVALENCE VERIFIED: $k_nodes"

    server="$(K config view --minify -o jsonpath='{.clusters[0].cluster.server}')" || die "cannot read API server"
    case "$server" in https://*) ;; *) die "API server must be HTTPS, got $server" ;; esac
    hostport="${server#https://}"
    fingerprint="$(echo | openssl s_client -connect "$hostport" -servername "${hostport%%:*}" 2>/dev/null \
      | openssl x509 -noout -fingerprint -sha256 2>/dev/null \
      | sed 's/^.*=//' | tr -d ':' | tr 'A-F' 'a-f')"
    validate_api_identity "$server" "$fingerprint" "${EXPECTED_API_SERVER:-}" "${EXPECTED_API_FINGERPRINT:-}" \
      || die "trusted API identity not proven (set EXPECTED_API_SERVER and EXPECTED_API_FINGERPRINT)"
    echo "API IDENTITY VERIFIED: $server sha256=$fingerprint"
  fi
}

require_preloaded_image() {
  local image="$1" names i candidate candidates
  case "$image" in
    */*) candidates="$image" ;;
    *) candidates="$image docker.io/library/$image" ;;
  esac
  for i in $(seq 1 30); do
    names="$(K get nodes -o jsonpath='{range .items[*].status.images[*].names[*]}{@}{"\n"}{end}')" || die "cannot read node images"
    for candidate in $candidates; do
      if printf '%s\n' "$names" | grep -qx "$candidate"; then
        echo "PRELOADED IMAGE VERIFIED: $candidate"
        return 0
      fi
    done
    sleep 1
  done
  die "image $image is not preloaded on the verified node"
}

guard_resources() {
  local pct swap
  pct="$(memory_pressure 2>/dev/null | sed -n 's/.*free percentage: \([0-9]*\)%.*/\1/p')"
  case "$pct" in ''|*[!0-9]*) die "cannot parse memory pressure (fail closed)" ;; esac
  swap="$(sysctl -n vm.swapusage | sed -n 's/.*free = \([0-9.]*\)M.*/\1/p' | cut -d. -f1)"
  case "$swap" in ''|*[!0-9]*) die "cannot parse swap usage (fail closed)" ;; esac
  echo "RESOURCE: memory free ${pct}%, swap free ${swap}Mi"
  [ "$pct" -ge 15 ] || die "host memory pressure too high (${pct}% free)"
  [ "$swap" -ge 256 ] || die "host swap nearly exhausted (${swap}Mi free)"
}

render_manifest() {
  local file="$1" image="$2" secret="$3" name="$4" run_id="$5" namespace="$6" pg_secret="$7"
  sed -e "s|__IMAGE__|$image|g" -e "s|__SECRET__|$secret|g" \
      -e "s|__NAME__|$name|g" -e "s|__RUN_ID__|$run_id|g" \
      -e "s|__NAMESPACE__|$namespace|g" -e "s|__PG_SECRET__|$pg_secret|g" \
    "$file"
}

start_forward() {
  local service="$1" remote="$2" log="$3" line port="" i
  # Launch kubectl directly (not through the K shell function) so $! is the
  # real port-forward process that cleanup can terminate.
  kubectl --context "$CONTEXT" -n "$NAMESPACE" port-forward "svc/$service" ":$remote" --address 127.0.0.1 > "$log" 2>&1 &
  PORT_FORWARD_PIDS+=("$!")
  disown "$!" 2>/dev/null || true
  for i in $(seq 1 100); do
    line="$(tail -1 "$log" 2>/dev/null || true)"
    if port="$(parse_forward_port "$line")"; then break; fi
    port=""
    sleep 0.2
  done
  [ -n "$port" ] || { echo "ABORT: port-forward for $service failed"; cat "$log"; exit 1; }
  FORWARD_PORT="$port"
  echo "PORT-FORWARD: $service -> 127.0.0.1:$FORWARD_PORT"
}

build_image() {
  local ctx="$TMP/build-context" sensitive
  echo "BUILD: source/lockfile-driven image (k8s/prototype/users-service.Dockerfile)"
  rm -rf "$ctx"
  mkdir -p "$ctx/packages" "$ctx/apps"
  cp "$REPO_ROOT/package.json" "$REPO_ROOT/package-lock.json" "$ctx/"
  rsync -a --exclude node_modules --exclude dist --exclude '.env*' "$REPO_ROOT/packages/contracts" "$ctx/packages/"
  rsync -a --exclude node_modules --exclude dist --exclude '.env*' "$REPO_ROOT/apps/users-service" "$ctx/apps/"
  sensitive="$(find "$ctx" \( -name '.env*' -o -name '*.pem' -o -name '*.key' -o -name '*.p12' -o -name '*.jks' -o -name '.npmrc' \) -print | head -5)"
  [ -z "$sensitive" ] || die "sensitive file in build context: $sensitive"
  echo "BUILD CONTEXT AUDIT: source + lockfile only, no node_modules, no .env/key files"

  docker build -q -f "$MANIFEST_DIR/users-service.Dockerfile" -t "$IMAGE" "$ctx" >/dev/null || die "docker build failed"
  echo "BUILD OK: $IMAGE"
}

verify_db_endpoint() {
  local pg_pod pg_uid pg_ip endpoint_ip ns_seen identity expected
  pg_pod="$(K -n "$NAMESPACE" get pods -l app=outbib-cicd-postgres -o jsonpath='{.items[0].metadata.name}')" || die "cannot query postgres pod"
  [ -n "$pg_pod" ] || die "no postgres pod in $NAMESPACE"
  pg_uid="$(K -n "$NAMESPACE" get pod "$pg_pod" -o jsonpath='{.metadata.uid}')"
  pg_ip="$(K -n "$NAMESPACE" get pod "$pg_pod" -o jsonpath='{.status.podIP}')"
  ns_seen="$(K -n "$NAMESPACE" get pod "$pg_pod" -o jsonpath='{.metadata.namespace}')"
  endpoint_ip="$(K -n "$NAMESPACE" get endpoints outbib-cicd-postgres -o jsonpath='{.subsets[0].addresses[0].ip}')"
  [ -n "$pg_uid" ] && [ -n "$pg_ip" ] || die "postgres pod identity incomplete"
  [ "$ns_seen" = "$NAMESPACE" ] || die "postgres pod namespace mismatch"
  [ "$endpoint_ip" = "$pg_ip" ] || die "service endpoint $endpoint_ip != pod IP $pg_ip"

  identity="$(PGPASSWORD="$PG_SUPER_PASSWORD" node -e "
    const {Client}=require('$REPO_ROOT/node_modules/pg');
    const c=new Client({host:'127.0.0.1',port:Number(process.argv[1]),user:'outbib',database:'postgres',password:process.env.PGPASSWORD});
    c.connect().then(()=>c.query('SELECT inet_server_addr()::text || \'|\' || inet_server_port() || \'|\' || current_database() || \'|\' || current_user || \'|\' || extract(epoch from pg_postmaster_start_time())::bigint AS identity'))
      .then(r=>{console.log(r.rows[0].identity);return c.end()})
      .catch(e=>{console.error(e.message);process.exit(1)});
  " "$FORWARD_PORT")" || die "cannot connect to forwarded postgres"
  case "$identity" in
    127.0.0.1/32\|5432\|postgres\|outbib\|*) ;;
    *) die "unexpected forwarded postgres identity: $identity" ;;
  esac
  forwarded_start="${identity##*|}"
  in_pod_start="$(K -n "$NAMESPACE" exec "$pg_pod" -- psql -U outbib -d postgres -tAc 'SELECT extract(epoch from pg_postmaster_start_time())::bigint')" \
    || die "cannot read in-pod postmaster start time"
  [ "$forwarded_start" = "$in_pod_start" ] || die "forwarded connection is not the same Postgres instance (pod $in_pod_start != forward $forwarded_start)"
  echo "POSTGRES ENDPOINT IDENTITY VERIFIED: uid=$pg_uid ip=$pg_ip endpoint=$endpoint_ip instance_start=$forwarded_start"
}

require_target

if [ "$DRY_RUN" = 1 ] || [ "$LIVE" = 0 ]; then
  echo "DRY RUN: no namespace, Docker build, kind load, database, Secret or Deployment"
  render_manifest "$MANIFEST_DIR/users-service.yaml" "outbib-users-proto:dry-run" "outbib-users-proto-creds-dry-run" "$OWNED_NAME" "$RUN_ID" "$NAMESPACE" "$PG_SECRET" \
    | K apply --dry-run=client -f -
  render_manifest "$MANIFEST_DIR/ci-namespace.yaml" "unused" "unused" "$OWNED_NAME" "$RUN_ID" "$NAMESPACE" "$PG_SECRET" \
    | K apply --dry-run=client -f -
  echo "DRY RUN OK"
  exit 0
fi

[ "$CONFIRMED" = 1 ] || die "live runs require --confirm-synthetic"
[ "${OUTBIB_ENABLE_LIVE:-0}" = "1" ] || die "live mode is disabled until the source/lockfile build and API identity are verified; set OUTBIB_ENABLE_LIVE=1 only after that"
[ "$INJECT_FAILURE" = 0 ] || echo "NOTE: --inject-failure will exit 1 after the test gates"
validate_registry "$LOCAL_REGISTRY" "$ALLOWED_REGISTRIES" || die "registry refused"
guard_resources
require_preloaded_image "$PG_IMAGE"

if K get namespace "$NAMESPACE" >/dev/null 2>&1; then
  die "run namespace $NAMESPACE already exists"
fi

echo "NAMESPACE: creating $NAMESPACE"
K create namespace "$NAMESPACE" >/dev/null
K label namespace "$NAMESPACE" outbib.dev/prototype=true outbib.dev/run-id="$RUN_ID" >/dev/null
CLEANUP_OWNED=1

PG_SUPER_PASSWORD="$(openssl rand -hex 24)"
echo "SECRET: $PG_SECRET (generated, values via stdin only)"
require_cleanup_armed || die "cleanup not armed"
cat <<EOF | K -n "$NAMESPACE" apply -f - >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: $PG_SECRET
  namespace: $NAMESPACE
  labels:
    app.kubernetes.io/managed-by: outbib-k8s-prototype
    outbib.dev/run-id: $RUN_ID
type: Opaque
stringData:
  POSTGRES_PASSWORD: "$PG_SUPER_PASSWORD"
EOF

echo "INFRA: applying isolated namespace infrastructure"
require_cleanup_armed || die "cleanup not armed"
render_manifest "$MANIFEST_DIR/ci-namespace.yaml" "unused" "unused" "$OWNED_NAME" "$RUN_ID" "$NAMESPACE" "$PG_SECRET" \
  | K apply -f -
K -n "$NAMESPACE" rollout status deployment/outbib-cicd-postgres --timeout=180s

start_forward outbib-cicd-postgres 5432 "$TMP/pg-forward.log"
verify_db_endpoint

if [ "$NO_BUILD" = 1 ]; then
  [ -n "${IMAGE_OVERRIDE:-}" ] || die "--no-build requires IMAGE_OVERRIDE"
  docker image inspect "$IMAGE_OVERRIDE" >/dev/null 2>&1 || die "IMAGE_OVERRIDE not found locally"
  IMAGE="$IMAGE_OVERRIDE"
  echo "BUILD: skipped (using $IMAGE)"
else
  build_image
fi

if [ -n "$LOCAL_REGISTRY" ]; then
  docker tag "$IMAGE" "$LOCAL_REGISTRY/outbib-users:$RUN_ID"
  docker push "$LOCAL_REGISTRY/outbib-users:$RUN_ID" >/dev/null
  echo "REGISTRY PUSH: $LOCAL_REGISTRY/outbib-users:$RUN_ID"
else
  echo "REGISTRY: none configured - no registry push and no registry pull"
fi

echo "KIND LOAD: $IMAGE -> kind cluster $KIND_CLUSTER (verified same node set as kubectl)"
kind load docker-image "$IMAGE" --name "$KIND_CLUSTER" >/dev/null

APP_PASSWORD="$(openssl rand -hex 24)"
JWT_SECRET="$(openssl rand -hex 32)"
echo "DATABASE: creating isolated app role/database"
require_cleanup_armed || die "cleanup not armed"
K -n "$NAMESPACE" exec -i deploy/outbib-cicd-postgres -- psql -U outbib -d postgres -v ON_ERROR_STOP=1 <<SQL
CREATE ROLE "$DB_ROLE" LOGIN PASSWORD '$APP_PASSWORD';
CREATE DATABASE "$DB_NAME" OWNER "$DB_ROLE";
SQL

echo "MIGRATE: users-service schema -> isolated database"
require_cleanup_armed || die "cleanup not armed"
( cd "$TMP" && DATABASE_URL="postgresql://$DB_ROLE:$APP_PASSWORD@127.0.0.1:$FORWARD_PORT/$DB_NAME?schema=public" \
  "$REPO_ROOT/node_modules/.bin/prisma" migrate deploy --schema "$REPO_ROOT/apps/users-service/prisma/schema.prisma" >/dev/null )

echo "SECRET: $SECRET_NAME (generated, values via stdin only)"
require_cleanup_armed || die "cleanup not armed"
cat <<EOF | K -n "$NAMESPACE" apply -f - >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: $SECRET_NAME
  namespace: $NAMESPACE
  labels:
    app.kubernetes.io/managed-by: outbib-k8s-prototype
    outbib.dev/run-id: $RUN_ID
type: Opaque
stringData:
  DATABASE_URL: "postgresql://$DB_ROLE:$APP_PASSWORD@outbib-cicd-postgres:5432/$DB_NAME?schema=public"
  JWT_SECRET: "$JWT_SECRET"
EOF

owned_name_free "$OWNED_NAME" || die "owned name collision"

echo "DEPLOY: $OWNED_NAME (cleanup is armed before apply)"
require_cleanup_armed || die "cleanup not armed"
render_manifest "$MANIFEST_DIR/users-service.yaml" "$IMAGE" "$SECRET_NAME" "$OWNED_NAME" "$RUN_ID" "$NAMESPACE" "$PG_SECRET" \
  | K -n "$NAMESPACE" apply -f -
K -n "$NAMESPACE" rollout status "deployment/$OWNED_NAME" --timeout=180s

start_forward "$OWNED_NAME" 3000 "$TMP/app-forward.log"
echo "TEST GATE: synthetic API smoke"
BASE_URL="http://127.0.0.1:$FORWARD_PORT" JWT_SECRET="$JWT_SECRET" BACKEND_ROOT="$REPO_ROOT" \
  node "$MANIFEST_DIR/smoke-test.cjs"

row="$(K -n "$NAMESPACE" exec deploy/outbib-cicd-postgres -- psql -U outbib -d "$DB_NAME" -tAc \
  "SELECT \"heightCm\" || '|' || \"weightKg\" FROM \"UserProfile\" WHERE id='synthetic-proto-user'")"
[ "$row" = "181|77" ] || die "database row mismatch: $row"
echo "DATABASE ROW: $row"

echo "PERSISTENCE: namespace $NAMESPACE, PVC, database, roles and Secrets are retained by design."

if [ "$INJECT_FAILURE" = 1 ]; then
  echo "INJECTED FAILURE: exercising the restore path"
  exit 1
fi

echo "PASS: users-service CI/CD prototype verified in $NAMESPACE"
