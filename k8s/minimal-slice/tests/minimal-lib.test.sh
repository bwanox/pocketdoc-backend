#!/usr/bin/env bash
# Offline tests for the reviewed minimal-slice primitives.
# No cluster, Docker, build or deployment is involved.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=../minimal-lib.sh
. "$HERE/../minimal-lib.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/outbib-minimal-lib.XXXXXX")"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# --- identity ---------------------------------------------------------------
validate_target_identity "kind-demo" "https://127.0.0.1:6443" "aa:bb" "kind-demo" "https://127.0.0.1:6443" "aa:bb" || fail 'matching identity rejected'
validate_target_identity "kind-demo" "https://127.0.0.1:6443" "aa:bb" "other" "https://127.0.0.1:6443" "aa:bb" >/dev/null 2>&1 && fail 'wrong context accepted'
validate_target_identity "kind-demo" "https://127.0.0.1:6443" "aa:bb" "kind-demo" "https://127.0.0.1:6444" "aa:bb" >/dev/null 2>&1 && fail 'wrong API server accepted'
validate_target_identity "kind-demo" "https://127.0.0.1:6443" "aa:bb" "kind-demo" "https://127.0.0.1:6443" "cc:dd" >/dev/null 2>&1 && fail 'wrong fingerprint accepted'
validate_target_identity "kind-demo" "https://127.0.0.1:6443" "aa:bb" "" "" "" >/dev/null 2>&1 && fail 'missing expected identity accepted'

# --- fail-closed port parsing ----------------------------------------------
[ "$(parse_forward_port 'Forwarding from 127.0.0.1:54321 -> 5432')" = "54321" ] || fail 'valid port not parsed'
parse_forward_port 'Forwarding from 127.0.0.1:notaport -> 5432' >/dev/null && fail 'garbage port accepted'
parse_forward_port 'Forwarding from 127.0.0.1:70000 -> 5432' >/dev/null && fail 'out-of-range port accepted'
parse_forward_port '' >/dev/null && fail 'empty port line accepted'

# --- mock kubectl -----------------------------------------------------------
CALLS=""
NS_EXISTS=0
CREATE_EXIT=0
SERVER_UID="11111111-1111-1111-1111-111111111111"
UID_EXIT=0
OWNED_DEPLOYMENTS=""
SCALE_EXIT=0
K() {
  local args=("$@")
  [ "${args[0]:-}" = "-n" ] && args=("${args[@]:2}")
  CALLS="$CALLS|${args[*]}"
  case "${args[*]}" in
    get\ namespace\ target\ --ignore-not-found\ -o\ name) [ "$NS_EXISTS" = 1 ] && printf 'namespace/target\n'; return 0 ;;
    get\ namespace\ target) [ "${NS_EXISTS:-0}" = 1 ] && return 0 || return 1 ;;
    create\ -f\ -) cat > "$TMP/create-input"; return "$CREATE_EXIT" ;;
    get\ namespace\ target\ -o\ jsonpath=*) [ "$UID_EXIT" = 0 ] || return 1; printf '%s' "$SERVER_UID" ;;
    get\ deployments\ -l\ *) printf '%s' "$OWNED_DEPLOYMENTS" ;;
    scale\ *) return "$SCALE_EXIT" ;;
    *) return 1 ;;
  esac
}

# --- atomic namespace creation, UID ownership ------------------------------
STATE="$TMP/uid"
NS_EXISTS=1 rm -f "$TMP/create-input"
if NS_EXISTS=1 create_owned_namespace target "$STATE" >/dev/null 2>&1; then fail 'existing namespace accepted'; fi
[ ! -e "$TMP/create-input" ] || fail 'create was attempted on an existing namespace'
[ ! -e "$STATE" ] || fail 'state written for an existing namespace'

NS_EXISTS=0
create_owned_namespace target "$STATE" >/dev/null || fail 'namespace creation failed'
[ "$(cat "$STATE")" = "$SERVER_UID" ] || fail 'server UID was not recorded'
grep -q 'outbib.dev/managed-by: outbib-minimal-slice' "$TMP/create-input" || fail 'ownership label missing from create'

rm -f "$STATE" "$TMP/create-input"
CREATE_EXIT=1
create_owned_namespace target "$STATE" >/dev/null 2>&1 && fail 'failed create reported success'
[ ! -e "$STATE" ] || fail 'state written after a failed create'
CREATE_EXIT=0

rm -f "$STATE"
SERVER_UID="not-a-uid"
create_owned_namespace target "$STATE" >/dev/null 2>&1 && fail 'malformed server UID accepted'
[ ! -e "$STATE" ] || fail 'state written for a malformed UID'

SERVER_UID="11111111-1111-1111-1111-111111111111"
printf '%s\n' "$SERVER_UID" > "$STATE"
namespace_uid_matches target "$STATE" || fail 'matching UID rejected'
SERVER_UID="22222222-2222-2222-2222-222222222222"
namespace_uid_matches target "$STATE" >/dev/null && fail 'mismatched UID accepted'
SERVER_UID="11111111-1111-1111-1111-111111111111"
UID_EXIT=1
namespace_uid_matches target "$STATE" >/dev/null && fail 'kubectl failure accepted as ownership'
UID_EXIT=0
rm -f "$STATE"
namespace_uid_matches target "$STATE" >/dev/null && fail 'missing recorded UID accepted'

# --- cleanup: UID-anchored, scales only stateless owned workloads -----------
NS_EXISTS=1
printf '%s\n' "$SERVER_UID" > "$STATE"
OWNED_DEPLOYMENTS="deployment.apps/api-gateway deployment.apps/auth-service deployment.apps/users-service deployment.apps/postgres"
SCALE_EXIT=0
CALLS=""
OUT_FILE="$TMP/cleanup.out"
cleanup_owned target "$STATE" > "$OUT_FILE" 2>&1 || fail 'cleanup with a retained database failed'
grep -q 'RETAINED: deployment.apps/postgres' "$OUT_FILE" || { cat "$OUT_FILE"; fail 'retained PostgreSQL not reported'; }
grep -q 'emptyDir is ephemeral' "$OUT_FILE" || fail 'ephemeral emptyDir not flagged'
case "$CALLS" in *"scale deployment/api-gateway"*) ;; *) fail "gateway was not scaled: $CALLS" ;; esac
case "$CALLS" in *"scale deployment/auth-service"*) ;; *) fail "auth was not scaled: $CALLS" ;; esac
case "$CALLS" in *"scale deployment/users-service"*) ;; *) fail "users was not scaled: $CALLS" ;; esac
case "$CALLS" in *"scale deployment/postgres"*) fail "database workload was scaled: $CALLS" ;; esac
case "$CALLS" in *delete*) fail "cleanup deleted something: $CALLS" ;; esac
grep -q 'RETAINED: namespace target' "$OUT_FILE" || fail 'retained namespace not reported'
grep -q 'RETAINED: Secret' "$OUT_FILE" || fail 'retained Secret not reported'

OWNED_DEPLOYMENTS="deployment/auth-service"
CALLS=""
cleanup_owned target "$STATE" >/dev/null || fail 'cleanup without a database failed'

SERVER_UID="22222222-2222-2222-2222-222222222222"
CALLS=""
cleanup_owned target "$STATE" >/dev/null 2>&1 && fail 'UID mismatch was accepted'
case "$CALLS" in *scale*) fail "cleanup scaled resources under a mismatched UID: $CALLS" ;; esac
SERVER_UID="11111111-1111-1111-1111-111111111111"

SCALE_EXIT=1
cleanup_owned target "$STATE" >/dev/null 2>&1 && fail 'cleanup hid a scale failure'
SCALE_EXIT=0

# --- port-forward termination ----------------------------------------------
trap - EXIT
sleep 30 &
PF_PID=$!
trap 'rm -rf "$TMP"' EXIT
PORT_FORWARD_PIDS=("$PF_PID")
stop_port_forwards || fail 'stopping a live port-forward failed'
kill -0 "$PF_PID" 2>/dev/null && fail 'recorded port-forward survived cleanup'

# --- trap guard -------------------------------------------------------------


CALLS=""
CLEANUP_ARMED=0 NAMESPACE=target NAMESPACE_UID_STATE="$STATE" run_cleanup_if_armed || fail 'disarmed cleanup failed'
[ -z "$CALLS" ] || fail "disarmed cleanup touched the cluster: $CALLS"
CLEANUP_ARMED=1 NAMESPACE=target NAMESPACE_UID_STATE="$STATE" run_cleanup_if_armed >/dev/null || fail 'armed cleanup failed'

# --- frozen kubeconfig ------------------------------------------------------
command -v kubectl >/dev/null 2>&1 || fail 'kubectl is required for the kubeconfig-freeze test'
SRC="$TMP/kubeconfig-src"
DEST="$TMP/kubeconfig-frozen"
cat > "$SRC" <<'EOF'
apiVersion: v1
kind: Config
current-context: demo
clusters:
- name: demo-cluster
  cluster:
    server: "https://127.0.0.1:6443"
    insecure-skip-tls-verify: true
- name: other-cluster
  cluster:
    server: "https://192.0.2.10:6443"
    insecure-skip-tls-verify: true
contexts:
- name: demo
  context:
    cluster: demo-cluster
    user: demo-user
- name: other
  context:
    cluster: other-cluster
    user: other-user
users:
- name: demo-user
  user: {}
- name: other-user
  user: {}
EOF
freeze_kubeconfig "$SRC" "$DEST" demo || fail 'kubeconfig freeze failed'
case "$(uname)" in
  Darwin) MODE="$(stat -f '%Lp' "$DEST")" ;;
  *) MODE="$(stat -c '%a' "$DEST")" ;;
esac
[ "$MODE" = "400" ] || fail "frozen kubeconfig mode is $MODE, expected 400"
grep -q '127.0.0.1:6443' "$DEST" || fail 'frozen kubeconfig lost the selected cluster'
grep -q '192.0.2.10' "$DEST" && fail 'frozen kubeconfig contains another cluster'
[ "$(kubectl --kubeconfig "$DEST" config current-context)" = "demo" ] || fail 'frozen kubeconfig current-context changed'
freeze_kubeconfig "$SRC" "$DEST" demo >/dev/null 2>&1 && fail 'existing destination accepted'
freeze_kubeconfig "$SRC" "$TMP/other-frozen" nope >/dev/null 2>&1 && fail 'unknown context accepted'
[ ! -e "$TMP/other-frozen" ] || fail 'failed freeze left a file behind'

# --- immutable image references and provenance ------------------------------
HEX64="$(printf 'a%.0s' {1..64})"
validate_image_reference "registry.example.invalid/outbib/auth-service@sha256:$HEX64" || fail 'digest reference rejected'
validate_image_reference "registry.example.invalid:5000/outbib/auth@sha256:$HEX64" || fail 'registry with port rejected'
for bad in \
  "outbib-demo-auth-service:local" "x:latest" "x@sha256:abc" "x@sha512:$HEX64" \
  "x:tag@sha256:$HEX64" "user@host/repo@sha256:$HEX64" " x@sha256:$HEX64" \
  "x@sha256:$(printf 'A%.0s' {1..64})" "x@sha256:$(printf 'g%.0s' {1..64})"; do
  validate_image_reference "$bad" && fail "mutable/malformed image accepted: $bad"
done

PROV="$TMP/provenance.tsv"
IMG="registry.example.invalid/outbib/auth@sha256:$HEX64"
COMMIT="$(printf 'b%.0s' {1..40})"
printf '# image\tsource\tcommit\tdockerfile\n' > "$PROV"
printf '%s\t%s\t%s\t%s\n' "$IMG" "https://github.com/bwanox/outbib-backend" "$COMMIT" "apps/auth-service/Dockerfile" >> "$PROV"
validate_image_provenance "$IMG" "$PROV" "$ROOT" || fail 'valid provenance rejected'
validate_image_provenance "registry.example.invalid/outbib/unknown@sha256:$HEX64" "$PROV" "$ROOT" && fail 'unknown image provenance accepted'
printf '%s\t%s\t%s\t%s\n' "$IMG" "https://github.com/bwanox/outbib-backend" "short" "apps/auth-service/Dockerfile" > "$PROV.short"
validate_image_provenance "$IMG" "$PROV.short" "$ROOT" && fail 'short commit accepted'
printf '%s\t%s\t%s\t%s\n' "$IMG" "https://github.com/bwanox/outbib-backend" "$COMMIT" "apps/missing/Dockerfile" > "$PROV.missing"
validate_image_provenance "$IMG" "$PROV.missing" "$ROOT" && fail 'missing Dockerfile accepted'
printf '%s\t%s\t%s\t%s\n' "$IMG" "https://github.com/bwanox/outbib-backend" "$COMMIT" "../outside/Dockerfile" > "$PROV.traversal"
validate_image_provenance "$IMG" "$PROV.traversal" "$ROOT" && fail 'path traversal accepted'

rm -rf "$TMP"
echo "PASS minimal-lib tests (identity, parsing, atomic namespace + UID ownership, no deletion, frozen kubeconfig, digest/provenance policy, port-forward termination, trap guard)"
