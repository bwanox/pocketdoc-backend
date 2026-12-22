#!/usr/bin/env bash
# Offline tests for cd-ownership-lib.sh.
# No live cluster is used: K, kind, docker and openssl are shell mocks, and the
# kubeconfig files are synthetic local files. The tests assert that a missing or
# mismatched ownership artifact is refused before any cluster call, and that a
# failed identity proof performs no mutating call.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../cd-ownership-lib.sh
source "$HERE/../cd-ownership-lib.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/outbib-cd-owner-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export RUNNER_TEMP="$TMP"

CLUSTER="cd-test-cluster"
NODE="${CLUSTER}-control-plane"
SERVER="https://127.0.0.1:1"
NODE_UID="11111111-2222-3333-4444-555555555555"
CID="$(printf 'c%.0s' {1..64})"
CERT_HEX="$(printf 'ab%.0s' {1..32})"
CERT_COLONS="$(printf '%s' "$CERT_HEX" | tr 'a-f' 'A-F' | sed 's/../&:/g; s/:$//')"
KC="$TMP/frozen-kubeconfig"
ART="$TMP/ownership"
CALL_LOG="$TMP/calls"

PASS=0
FAILED=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
not_ok() { FAILED=$((FAILED + 1)); echo "not ok - $1"; }

# --- synthetic kubeconfig (local file only; no cluster contact) --------------
make_kubeconfig() {
  local file="$1" context="$2" server="$3"
  rm -f "$file"
  kubectl config --kubeconfig "$file" set-cluster "$context" --server="$server" >/dev/null
  kubectl config --kubeconfig "$file" set-credentials "$context" --token=fake >/dev/null
  kubectl config --kubeconfig "$file" set-context "$context" --cluster="$context" --user="$context" >/dev/null
  kubectl config --kubeconfig "$file" use-context "$context" >/dev/null
  chmod 400 "$file"
}

write_artifact() {
  local file="$1" kc="$2" hash="$3" server="$4" cert="$5" cid="$6" node="$7" uid="$8"
  rm -f "$file"
  cat > "$file" <<EOF
kind_cluster=$CLUSTER
kubeconfig=$kc
kubeconfig_sha256=$hash
api_server=$server
api_server_cert_sha256=$cert
node_container_id=$cid
node_name=$node
node_uid=$uid
EOF
  chmod 400 "$file"
}

# --- mocks -------------------------------------------------------------------
K() {
  printf 'kubectl %s\n' "$*" >> "$CALL_LOG"
  case "$*" in
    "get nodes -o name") printf 'node/%s\n' "$NODE" ;;
    "get node $NODE -o jsonpath={.metadata.uid}") printf '%s\n' "$NODE_UID" ;;
    *) return 1 ;;
  esac
}
mock_kind() {
  printf 'kind %s\n' "$*" >> "$CALL_LOG"
  case "$*" in
    "get nodes --name $CLUSTER") printf '%s\n' "${KIND_NODES_OVERRIDE:-$NODE}" ;;
    *) return 1 ;;
  esac
}
mock_docker() {
  printf 'docker %s\n' "$*" >> "$CALL_LOG"
  case "$1" in
    inspect)
      case "$3" in
        *'.Id'*) printf '%s\n' "$CID" ;;
        *'io.x-k8s.kind.cluster'*) printf '%s\n' "$CLUSTER" ;;
        *) return 1 ;;
      esac
      ;;
    port) printf '6443/tcp -> 127.0.0.1:12345\n' ;;
    *) return 1 ;;
  esac
}
mock_openssl() {
  printf 'openssl %s\n' "$*" >> "$CALL_LOG"
  case "$1" in
    s_client) cat >/dev/null; printf 'PEM\n' ;;
    x509) cat >/dev/null; printf 'sha256 Fingerprint=%s\n' "$CERT_COLONS" ;;
    *) return 1 ;;
  esac
}
KIND_BIN=mock_kind
DOCKER_BIN=mock_docker
OPENSSL_BIN=mock_openssl

make_kubeconfig "$KC" "kind-$CLUSTER" "$SERVER"
write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$CERT_HEX" "$CID" "$NODE" "$NODE_UID"

# --- harness -----------------------------------------------------------------
expect_refusal_no_calls() {
  local desc="$1"
  shift
  : > "$CALL_LOG"
  if ( "$@" ) >/dev/null 2>&1; then
    not_ok "$desc (accepted)"
    return
  fi
  if [ -s "$CALL_LOG" ]; then
    not_ok "$desc (made calls: $(tr '\n' ' ' < "$CALL_LOG"))"
    return
  fi
  ok "$desc"
}

expect_refusal_message() {
  local desc="$1" needle="$2" err="$TMP/rejection"
  shift 2
  : > "$CALL_LOG"
  if ( "$@" ) >/dev/null 2>"$err"; then
    not_ok "$desc (accepted)"
    return
  fi
  if [ -s "$CALL_LOG" ]; then
    not_ok "$desc (made calls: $(tr '\n' ' ' < "$CALL_LOG"))"
    return
  fi
  if ! grep -Fq -- "$needle" "$err"; then
    not_ok "$desc (wrong rejection path: $(tr '\n' ' ' < "$err"))"
    return
  fi
  ok "$desc"
}

expect_no_mutation() {
  local desc="$1"
  shift
  : > "$CALL_LOG"
  if ( "$@" ) >/dev/null 2>&1; then
    not_ok "$desc (accepted)"
    return
  fi
  if grep -Eq '^kubectl (create|apply|delete|exec|patch)|^kind (create|delete)|^docker (run|create|rm)' "$CALL_LOG"; then
    not_ok "$desc (mutating call: $(tr '\n' ' ' < "$CALL_LOG"))"
    return
  fi
  ok "$desc"
}

load_and_verify() { load_ownership "$ART"; verify_ownership_files; }
cross_check_all() { load_ownership "$ART"; verify_ownership_files; cross_check_target_identity; }

# --- accepted path -----------------------------------------------------------
: > "$CALL_LOG"
if ( cross_check_all ) >/dev/null 2>&1; then
  ok "valid artifact accepted and target identity cross-checked"
else
  not_ok "valid ownership artifact rejected"
fi
if grep -Eq '^kubectl (create|apply|delete|exec|patch)|^kind (create|delete)|^docker (run|create|rm)' "$CALL_LOG"; then
  not_ok "target proof made a mutating call"
else
  ok "identity cross-check is read-only"
fi

# --- file-based refusals: no cluster call at all -----------------------------
expect_refusal_no_calls "missing ownership artifact refused" load_ownership "$TMP/does-not-exist"

chmod 644 "$ART"
expect_refusal_no_calls "ownership artifact with mode 644 refused" load_ownership "$ART"
chmod 400 "$ART"

write_artifact "$ART" "$KC" "0000000000000000000000000000000000000000000000000000000000000000" "$SERVER" "$CERT_HEX" "$CID" "$NODE" "$NODE_UID"
expect_refusal_no_calls "kubeconfig digest mismatch refused" load_and_verify

KC_OTHER="$TMP/frozen-other"
make_kubeconfig "$KC_OTHER" "kind-other" "$SERVER"
write_artifact "$ART" "$KC_OTHER" "$(sha256_file "$KC_OTHER")" "$SERVER" "$CERT_HEX" "$CID" "$NODE" "$NODE_UID"
expect_refusal_no_calls "kubeconfig context mismatch refused" load_and_verify

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "https://127.0.0.1:6444" "$CERT_HEX" "$CID" "$NODE" "$NODE_UID"
expect_refusal_no_calls "API server mismatch refused" load_and_verify

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$CERT_HEX" "$CID" "other-control-plane" "$NODE_UID"
expect_refusal_no_calls "node name mismatch refused" load_ownership "$ART"

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$CERT_HEX" "$CID" "$NODE" "not-a-uuid"
expect_refusal_no_calls "node UID format mismatch refused" load_ownership "$ART"

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "zz" "$CID" "$NODE" "$NODE_UID"
expect_refusal_no_calls "certificate fingerprint format mismatch refused" load_ownership "$ART"

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$CERT_HEX" "$CID" "$NODE" "$NODE_UID"
chmod 600 "$ART"
printf 'kind_cluster=%s\n' "$CLUSTER" >> "$ART"
chmod 400 "$ART"
expect_refusal_message "duplicate ownership key refused" "duplicate ownership key" load_ownership "$ART"

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$CERT_HEX" "$CID" "$NODE" "$NODE_UID"
chmod 600 "$ART"
printf 'extra=value\n' >> "$ART"
chmod 400 "$ART"
expect_refusal_message "unexpected ownership key refused" "unexpected ownership key" load_ownership "$ART"

# --- identity mismatches: refuse without a mutating call ---------------------
write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$CERT_HEX" "$CID" "$NODE" "99999999-2222-3333-4444-555555555555"
expect_no_mutation "node UID mismatch refused" cross_check_all

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$(printf 'cd%.0s' {1..32})" "$CID" "$NODE" "$NODE_UID"
expect_no_mutation "API certificate mismatch refused" cross_check_all

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$CERT_HEX" "$(printf 'd%.0s' {1..64})" "$NODE" "$NODE_UID"
expect_no_mutation "node container ID mismatch refused" cross_check_all

write_artifact "$ART" "$KC" "$(sha256_file "$KC")" "$SERVER" "$CERT_HEX" "$CID" "$NODE" "$NODE_UID"
KIND_NODES_OVERRIDE="$NODE"$'\nextra-node'
expect_no_mutation "kind node set mismatch refused" cross_check_all
unset KIND_NODES_OVERRIDE

echo
if [ "$FAILED" -ne 0 ]; then
  echo "FAIL: $FAILED failed, $PASS passed"
  exit 1
fi
echo "PASS cd-ownership-lib tests ($PASS): missing/mismatched identity refused before cluster calls, read-only cross-check"
