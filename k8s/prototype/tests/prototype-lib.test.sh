#!/bin/bash
# Mock-based tests for the prototype helpers. No cluster, Docker, build or
# deployment is involved.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../prototype-lib.sh
source "$HERE/../prototype-lib.sh"

fail() {
  echo "FAIL: $1"
  exit 1
}

# --- registry allowlist -----------------------------------------------------
validate_registry "" "127.0.0.1:5002" || fail 'empty registry must be allowed'
validate_registry "127.0.0.1:5002" "127.0.0.1:5002" || fail 'allowlisted loopback registry rejected'
validate_registry "localhost:5002" "localhost:5002" || fail 'allowlisted localhost registry rejected'
validate_registry "evil.example.com:5002" "127.0.0.1:5002" >/dev/null 2>&1 && fail 'non-loopback registry accepted'
validate_registry "127.0.0.1:9999" "127.0.0.1:5002" >/dev/null 2>&1 && fail 'non-allowlisted registry accepted'

# --- fail-closed port parsing ----------------------------------------------
[ "$(parse_forward_port 'Forwarding from 127.0.0.1:54321 -> 5432')" = "54321" ] \
  || fail 'valid port not parsed'
parse_forward_port 'Forwarding from 127.0.0.1:notaport -> 5432' >/dev/null && fail 'garbage port accepted'
parse_forward_port 'Forwarding from 127.0.0.1:70000 -> 5432' >/dev/null && fail 'out-of-range port accepted'
parse_forward_port '' >/dev/null && fail 'empty line accepted'

# --- mock kubectl ------------------------------------------------------------
NAMESPACE="test-ns"
CALLS=""
POD_COUNTER_FILE="$(mktemp)"
reset_pod_counter() { : > "$POD_COUNTER_FILE"; }
K() {
  CALLS="$CALLS|$*"
  case "$*" in
    *"get deployments -l"*) printf '%s\n' ${OWNED_DEPLOYMENTS:-}; return 0 ;;
    *"get services -l"*) printf '%s\n' ${OWNED_SERVICES:-}; return 0 ;;
    *"get pods -l"*)
      local n=0
      [ -s "$POD_COUNTER_FILE" ] && n="$(cat "$POD_COUNTER_FILE")"
      n=$((n + 1))
      echo "$n" > "$POD_COUNTER_FILE"
      [ "$n" -le "${POD_PRESENT_CALLS:-0}" ] && echo 'pod/owned'
      return 0
      ;;
    *"scale "*) return "${SCALE_EXIT:-0}" ;;
    *"get deployment/"*) [ "${DEPLOY_EXISTS:-0}" = 1 ] && return 0 || return 1 ;;
    *"get service/"*) [ "${SERVICE_EXISTS:-0}" = 1 ] && return 0 || return 1 ;;
  esac
  return 1
}

# --- name collision: Deployment AND Service ---------------------------------
DEPLOY_EXISTS=0 SERVICE_EXISTS=0
owned_name_free "owned-name" || fail 'free name rejected'
DEPLOY_EXISTS=1
owned_name_free "owned-name" >/dev/null 2>&1 && fail 'existing Deployment not refused'
DEPLOY_EXISTS=0 SERVICE_EXISTS=1
owned_name_free "owned-name" >/dev/null 2>&1 && fail 'existing Service not refused'

# --- termination wait --------------------------------------------------------
reset_pod_counter; POD_PRESENT_CALLS=1
wait_for_owned_pods_gone "owner=test" 5 0 || fail 'termination wait did not succeed after pod disappeared'
reset_pod_counter; POD_PRESENT_CALLS=99
wait_for_owned_pods_gone "owner=test" 0 0 >/dev/null && fail 'termination wait did not time out'

# --- ownership-safe cleanup (partial apply: no flags set beforehand) --------
OWNED_DEPLOYMENTS=$'deployment/owned-a\ndeployment/owned-b'
OWNED_SERVICES=""
reset_pod_counter; POD_PRESENT_CALLS=1
SCALE_EXIT=0 CALLS=""
RESTORE_POLL=0 RESTORE_TIMEOUT=5
cleanup_owned "managed-by=test" || fail 'cleanup failed on success case'
case "$CALLS" in
  *"scale deployment/owned-a --replicas=0"*) ;;
  *) fail "owned-a was not scaled: $CALLS" ;;
esac
case "$CALLS" in
  *"scale deployment/owned-b --replicas=0"*) ;;
  *) fail "owned-b was not scaled: $CALLS" ;;
esac
case "$CALLS" in
  *outbib-auth*|*outbib-gateway*|*outbib-synthetic-postgres*) fail "cleanup touched another resource: $CALLS" ;;
esac

SCALE_EXIT=1 CALLS=""; reset_pod_counter
cleanup_owned "managed-by=test" >/dev/null && fail 'cleanup hid a scale failure'

OWNED_DEPLOYMENTS=""; OWNED_SERVICES=""; CALLS=""; reset_pod_counter; POD_PRESENT_CALLS=0; SCALE_EXIT=0
cleanup_owned "managed-by=test" || fail 'cleanup failed with nothing owned'
[ -z "$CALLS" ] || case "$CALLS" in
  *"scale "*) fail "nothing-owned cleanup scaled something: $CALLS" ;;
esac

# --- API identity must be explicit and equal --------------------------------
validate_api_identity "https://127.0.0.1:6443" "aa:bb" "https://127.0.0.1:6443" "aa:bb" || fail 'matching API identity rejected'
validate_api_identity "https://127.0.0.1:6443" "aa:bb" "https://127.0.0.1:6444" "aa:bb" >/dev/null && fail 'API server mismatch accepted'
validate_api_identity "https://127.0.0.1:6443" "aa:bb" "https://127.0.0.1:6443" "cc:dd" >/dev/null && fail 'API fingerprint mismatch accepted'
validate_api_identity "https://127.0.0.1:6443" "aa:bb" "" "" >/dev/null && fail 'missing trusted identity accepted'

# --- cleanup must be armed before mutation ----------------------------------
CLEANUP_OWNED=0
require_cleanup_armed >/dev/null && fail 'unarmed cleanup accepted'
CLEANUP_OWNED=1
require_cleanup_armed || fail 'armed cleanup rejected'

# --- recorded port-forward processes are really terminated -----------------
OWNED_DEPLOYMENTS=""; OWNED_SERVICES=""; reset_pod_counter; POD_PRESENT_CALLS=0; SCALE_EXIT=0
sleep 30 &
PF_PID=$!
PORT_FORWARD_PIDS="$PF_PID"
cleanup_owned "managed-by=test" >/dev/null || fail 'cleanup with a live port-forward failed'
kill -0 "$PF_PID" 2>/dev/null && fail 'recorded port-forward process survived cleanup'

# --- retained resources are reported, not deleted --------------------------
OWNED_DEPLOYMENTS=""; OWNED_SERVICES="service/owned"; reset_pod_counter; POD_PRESENT_CALLS=0; PORT_FORWARD_PIDS=""
OUT="$(cleanup_owned "managed-by=test")" || fail 'cleanup with retained service failed'
case "$OUT" in *"RETAINED owned services"*) ;; *) fail 'retained service not reported' ;; esac

echo "PASS prototype-lib tests (registry allowlist, fail-closed parsing, name collisions, API identity, cleanup-armed ordering, real port-forward termination, ownership-safe cleanup)"
