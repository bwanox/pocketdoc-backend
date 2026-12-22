# Target-identity cross-check for the workflow-only kind CD driver.
# Sourced by scripts/k8s-kind-cd-live.sh and tests/cd-ownership-lib.test.sh.
#
# The artifact is written by the workflow after it created a uniquely named kind
# cluster and froze a runner-private kubeconfig. It is CALLER-SUPPLIED IDENTITY
# DATA: the checks below only show that it is consistent with the frozen
# kubeconfig and the local kind node. They do not establish target provenance or
# authenticate the target. The trusted boundary is the isolated GitHub-hosted
# runner executing the workflow; environment flags are guards, not
# authentication.
#
# All checks are read-only. fail() exits the current shell or subshell.

fail() { echo "REFUSING: $*" >&2; exit 1; }

file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
file_owner_uid() { stat -c '%u' "$1" 2>/dev/null || stat -f '%u' "$1"; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

require_private_file() {
  local file="$1" what="$2" mode
  [ -f "$file" ] || fail "$what is missing: $file"
  [ ! -L "$file" ] || fail "$what must not be a symlink: $file"
  mode="$(file_mode "$file")"
  [ "$mode" = "400" ] || fail "$what must have mode 400, got $mode"
  [ "$(file_owner_uid "$file")" = "$(id -u)" ] || fail "$what must be owned by the runner user"
  case "$file" in
    "$RUNNER_TEMP"/*) ;;
    *) fail "$what must live under RUNNER_TEMP" ;;
  esac
}

require_hex() {
  local value="$1" length="$2" what="$3"
  [ "${#value}" -eq "$length" ] || fail "$what must be $length hex characters"
  case "$value" in
    *[!0-9a-f]*) fail "$what must be lowercase hex" ;;
  esac
}

# Parses the artifact fail-closed: mode/owner/keys/duplicates/formats.
load_ownership() {
  local file="$1" line key value seen="|"
  [ -n "${RUNNER_TEMP:-}" ] || fail "RUNNER_TEMP is required"
  require_private_file "$file" "ownership artifact"

  OWN_CLUSTER=""
  OWN_KUBECONFIG=""
  OWN_KUBECONFIG_SHA256=""
  OWN_SERVER=""
  OWN_CERT_SHA256=""
  OWN_NODE_CONTAINER_ID=""
  OWN_NODE_NAME=""
  OWN_NODE_UID=""

  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      *=*) ;;
      *) fail "malformed ownership line" ;;
    esac
    key="${line%%=*}"
    value="${line#*=}"
    case "$value" in
      ''|*[[:space:]]*) fail "invalid ownership value for $key" ;;
    esac
    case "$seen" in
      *"|$key|"*) fail "duplicate ownership key: $key" ;;
    esac
    seen="$seen$key|"
    case "$key" in
      kind_cluster) OWN_CLUSTER="$value" ;;
      kubeconfig) OWN_KUBECONFIG="$value" ;;
      kubeconfig_sha256) OWN_KUBECONFIG_SHA256="$value" ;;
      api_server) OWN_SERVER="$value" ;;
      api_server_cert_sha256) OWN_CERT_SHA256="$value" ;;
      node_container_id) OWN_NODE_CONTAINER_ID="$value" ;;
      node_name) OWN_NODE_NAME="$value" ;;
      node_uid) OWN_NODE_UID="$value" ;;
      *) fail "unexpected ownership key: $key" ;;
    esac
  done < "$file"

  [ -n "$OWN_CLUSTER" ] || fail "ownership artifact is missing kind_cluster"
  [ -n "$OWN_KUBECONFIG" ] || fail "ownership artifact is missing kubeconfig"
  [ -n "$OWN_KUBECONFIG_SHA256" ] || fail "ownership artifact is missing kubeconfig_sha256"
  [ -n "$OWN_SERVER" ] || fail "ownership artifact is missing api_server"
  [ -n "$OWN_CERT_SHA256" ] || fail "ownership artifact is missing api_server_cert_sha256"
  [ -n "$OWN_NODE_CONTAINER_ID" ] || fail "ownership artifact is missing node_container_id"
  [ -n "$OWN_NODE_NAME" ] || fail "ownership artifact is missing node_name"
  [ -n "$OWN_NODE_UID" ] || fail "ownership artifact is missing node_uid"

  case "$OWN_CLUSTER" in
    ''|*[!a-z0-9-]*|-*|*-) fail "kind_cluster is not a DNS label: $OWN_CLUSTER" ;;
  esac
  [ "${#OWN_CLUSTER}" -le 63 ] || fail "kind_cluster is too long"
  case "$OWN_KUBECONFIG" in
    /*) ;;
    *) fail "kubeconfig must be an absolute path" ;;
  esac
  require_hex "$OWN_KUBECONFIG_SHA256" 64 "kubeconfig_sha256"
  require_hex "$OWN_CERT_SHA256" 64 "api_server_cert_sha256"
  require_hex "$OWN_NODE_CONTAINER_ID" 64 "node_container_id"
  case "$OWN_SERVER" in
    https://127.0.0.1:*|https://localhost:*) ;;
    *) fail "api_server is not a loopback HTTPS endpoint: $OWN_SERVER" ;;
  esac
  OWN_HOSTPORT="${OWN_SERVER#https://}"
  OWN_HOST="${OWN_HOSTPORT%%:*}"
  [ "$OWN_NODE_NAME" = "${OWN_CLUSTER}-control-plane" ] \
    || fail "node_name is not the sole control-plane of $OWN_CLUSTER"
  case "$OWN_NODE_UID" in
    ????????-????-????-????-????????????) ;;
    *) fail "node_uid is not a UUID" ;;
  esac
}

# Local-file checks only: no cluster calls, no mutations.
verify_ownership_files() {
  local ctx kube_dir
  require_private_file "$OWN_KUBECONFIG" "frozen kubeconfig"
  kube_dir="$(dirname "$OWN_KUBECONFIG")"
  [ "$(file_mode "$kube_dir")" = "700" ] || fail "kubeconfig directory must have mode 700"
  [ "$(file_owner_uid "$kube_dir")" = "$(id -u)" ] || fail "kubeconfig directory must be owned by the runner user"
  [ "$(sha256_file "$OWN_KUBECONFIG")" = "$OWN_KUBECONFIG_SHA256" ] \
    || fail "frozen kubeconfig digest does not match the ownership artifact"

  ctx="$(kubectl --kubeconfig "$OWN_KUBECONFIG" config current-context 2>/dev/null)" \
    || fail "cannot read the frozen kubeconfig"
  [ "$ctx" = "kind-$OWN_CLUSTER" ] || fail "kubeconfig context $ctx is not kind-$OWN_CLUSTER"
  [ "$(kubectl --kubeconfig "$OWN_KUBECONFIG" config view --minify -o jsonpath='{.contexts[*].name}')" = "kind-$OWN_CLUSTER" ] \
    || fail "kubeconfig must contain exactly the owned context"
  [ "$(kubectl --kubeconfig "$OWN_KUBECONFIG" config view --minify -o jsonpath='{.clusters[*].name}')" = "kind-$OWN_CLUSTER" ] \
    || fail "kubeconfig must contain exactly the owned cluster"
  [ "$(kubectl --kubeconfig "$OWN_KUBECONFIG" config view --minify -o jsonpath='{.users[*].name}')" = "kind-$OWN_CLUSTER" ] \
    || fail "kubeconfig must contain exactly the owned user"
  [ "$(kubectl --kubeconfig "$OWN_KUBECONFIG" config view --minify -o jsonpath='{.clusters[0].cluster.server}')" = "$OWN_SERVER" ] \
    || fail "kubeconfig server does not match the ownership artifact"
}

# Read-only identity proof against the local Docker/kind state and the API cert.
# K, KIND_BIN, DOCKER_BIN and OPENSSL_BIN are provided by the caller.
cross_check_target_identity() {
  local container="${OWN_CLUSTER}-control-plane" kind_nodes kube_nodes cert
  [ "$("$DOCKER_BIN" inspect -f '{{.Id}}' "$container" 2>/dev/null)" = "$OWN_NODE_CONTAINER_ID" ] \
    || fail "kind node container ID does not match the ownership artifact"
  [ "$("$DOCKER_BIN" inspect -f '{{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$container" 2>/dev/null)" = "$OWN_CLUSTER" ] \
    || fail "kind node container is not labelled for $OWN_CLUSTER"

  kind_nodes="$("$KIND_BIN" get nodes --name "$OWN_CLUSTER" | sort)"
  [ "$kind_nodes" = "$OWN_NODE_NAME" ] \
    || fail "kind cluster $OWN_CLUSTER nodes [$kind_nodes] are not exactly [$OWN_NODE_NAME]"

  kube_nodes="$(K get nodes -o name | sed 's|node/||' | sort)"
  [ "$kube_nodes" = "$OWN_NODE_NAME" ] \
    || fail "kubeconfig nodes [$kube_nodes] are not exactly [$OWN_NODE_NAME]"

  [ "$(K get node "$OWN_NODE_NAME" -o jsonpath='{.metadata.uid}')" = "$OWN_NODE_UID" ] \
    || fail "node UID does not match the ownership artifact"

  if "$DOCKER_BIN" port "$container" >/dev/null 2>&1; then
    if "$DOCKER_BIN" port "$container" | grep -Eq -- '-> (0\.0\.0\.0|\[::\]):'; then
      fail "kind node publishes a non-loopback port"
    fi
  fi

  cert="$(echo | "$OPENSSL_BIN" s_client -connect "$OWN_HOSTPORT" -servername "$OWN_HOST" 2>/dev/null \
    | "$OPENSSL_BIN" x509 -noout -fingerprint -sha256 2>/dev/null \
    | sed 's/^.*=//' | tr -d ':' | tr 'A-F' 'a-f')"
  [ "$cert" = "$OWN_CERT_SHA256" ] \
    || fail "API server certificate fingerprint does not match the ownership artifact"

  echo "TARGET IDENTITY CROSS-CHECKED (not provenance): cluster=$OWN_CLUSTER node=$OWN_NODE_NAME"
}
