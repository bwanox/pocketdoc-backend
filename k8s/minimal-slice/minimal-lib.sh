# Reviewed primitives for a future minimal Outbib live integration.
# Sourced by offline tests only: no executable live path wires these up.
# Nothing here deletes a namespace, a database or a Secret, and nothing here
# changes a namespace it did not create in this run.

# Fail closed unless context, API server and certificate fingerprint all match
# independently supplied expected values. Names alone are never accepted.
validate_target_identity() {
  local context="${1:-}" server="${2:-}" fingerprint="${3:-}"
  local expected_context="${4:-}" expected_server="${5:-}" expected_fingerprint="${6:-}"
  if [ -z "$context" ] || [ -z "$server" ] || [ -z "$fingerprint" ] \
    || [ -z "$expected_context" ] || [ -z "$expected_server" ] || [ -z "$expected_fingerprint" ]; then
    echo "REFUSING: target identity is not fully specified" >&2
    return 1
  fi
  [ "$context" = "$expected_context" ] || { echo "REFUSING: context mismatch" >&2; return 1; }
  [ "$server" = "$expected_server" ] || { echo "REFUSING: API server mismatch" >&2; return 1; }
  [ "$fingerprint" = "$expected_fingerprint" ] || { echo "REFUSING: certificate fingerprint mismatch" >&2; return 1; }
  return 0
}

# Parses the dynamic local port from kubectl port-forward output. Fails closed.
parse_forward_port() {
  local line="${1:-}" port
  port="$(printf '%s\n' "$line" | sed -n 's/.*127\.0\.0\.1:\([0-9][0-9]*\) -> [0-9][0-9]*.*/\1/p' | head -1)"
  case "$port" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
  printf '%s' "$port"
}

# Copies one context into a new read-only kubeconfig so the context cannot
# change during a run. The caller must export KUBECONFIG to the frozen file.
freeze_kubeconfig() {
  local src="${1:-}" dest="${2:-}" context="${3:-}" current contexts
  [ -f "$src" ] && [ -n "$context" ] && [ -n "$dest" ] || return 1
  [ ! -e "$dest" ] || { echo "REFUSING: $dest already exists" >&2; return 1; }
  ( umask 077; "${KUBECTL:-kubectl}" --kubeconfig "$src" config view --context "$context" --minify --flatten -o yaml > "$dest" ) \
    || { rm -f "$dest"; return 1; }
  [ -s "$dest" ] || { rm -f "$dest"; return 1; }
  current="$("${KUBECTL:-kubectl}" --kubeconfig "$dest" config current-context)" || { rm -f "$dest"; return 1; }
  [ "$current" = "$context" ] || { rm -f "$dest"; return 1; }
  contexts="$("${KUBECTL:-kubectl}" --kubeconfig "$dest" config get-contexts -o name | wc -l | tr -d ' ')" || { rm -f "$dest"; return 1; }
  [ "$contexts" -eq 1 ] || { rm -f "$dest"; return 1; }
  chmod 400 "$dest"
}

# Creates a namespace atomically (kubectl create, not apply), refuses to touch an
# existing one, and records the server-assigned UID for later ownership checks.
create_owned_namespace() {
  local ns="${1:-}" state="${2:-}" uid manifest
  [ -n "$ns" ] && [ -n "$state" ] || return 1
  if K get namespace "$ns" --ignore-not-found -o name | grep -q .; then
    echo "REFUSING: namespace $ns already exists; it will not be changed" >&2
    return 1
  fi
  manifest="$(printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n    outbib.dev/managed-by: outbib-minimal-slice\n' "$ns")"
  printf '%s\n' "$manifest" | K create -f - >/dev/null || {
    echo "REFUSING: atomic namespace create failed for $ns" >&2
    return 1
  }
  uid="$(K get namespace "$ns" -o jsonpath='{.metadata.uid}')" || return 1
  case "$uid" in
    ????????-????-????-????-????????????) ;;
    *) echo "REFUSING: unexpected namespace UID" >&2; return 1 ;;
  esac
  ( umask 077; printf '%s\n' "$uid" > "$state" )
  echo "CREATED namespace $ns uid=$uid"
}

# Ownership is the server-returned UID recorded at creation, not a name or label.
namespace_uid_matches() {
  local ns="${1:-}" state="${2:-}" expected actual
  [ -n "$ns" ] && [ -s "$state" ] || return 1
  expected="$(cat "$state")"
  actual="$(K get namespace "$ns" -o jsonpath='{.metadata.uid}')" || return 1
  [ -n "$expected" ] && [ "$actual" = "$expected" ]
}

# Kills only recorded port-forward PIDs and waits for them.
stop_port_forwards() {
  local IFS=$' \t\n' pids pid failures=0
  pids="${PORT_FORWARD_PIDS[*]:-}"
  for pid in $pids; do
    if kill -0 "$pid" 2>/dev/null; then
      if kill "$pid" 2>/dev/null; then
        wait "$pid" 2>/dev/null || true
      else
        echo "RESTORE FAILED: could not stop port-forward $pid" >&2
        failures=$((failures + 1))
      fi
    fi
  done
  PORT_FORWARD_PIDS=()
  return "$failures"
}

# Stops recorded port-forwards and scales only the known stateless demo
# workloads, and only when the namespace UID matches the recorded UID.
# It never deletes the namespace, the Secret or database data. A retained
# PostgreSQL workload is reported as a blocker because emptyDir is ephemeral and
# repeated runs would otherwise accumulate fixtures.
cleanup_owned() {
  local IFS=$' \t\n' ns="${1:-}" state="${2:-}" failures=0 owned d
  stop_port_forwards || failures=$((failures + 1))

  if ! K get namespace "$ns" >/dev/null 2>&1; then
    echo "NOTHING TO CLEAN: namespace $ns does not exist"
    return "$failures"
  fi
  if ! namespace_uid_matches "$ns" "$state"; then
    echo "RETAINED: namespace $ns does not match the recorded UID; nothing changed" >&2
    return 1
  fi

  owned="$(K -n "$ns" get deployments -l "outbib.dev/managed-by=outbib-minimal-slice" -o name)" || {
    echo "RESTORE FAILED: cannot list owned deployments" >&2
    return 1
  }
  for d in $owned; do
    local workload="${d##*/}"
    case "$workload" in
      api-gateway|auth-service|users-service)
        if K -n "$ns" scale "deployment/$workload" --replicas=0 >/dev/null; then
          echo "SCALED $d to 0"
        else
          echo "RESTORE FAILED: could not scale $d" >&2
          failures=$((failures + 1))
        fi
        ;;
      postgres)
        echo "RETAINED: $d (the synthetic database is not deleted; emptyDir is ephemeral)"
        ;;
      *)
        echo "RETAINED: unexpected owned workload $d (no automatic action)" >&2
        ;;
    esac
  done

  echo "RETAINED: namespace $ns"
  echo "RETAINED: Secret outbib-minimal-secrets"
  return "$failures"
}

run_cleanup_if_armed() {
  [ "${CLEANUP_ARMED:-0}" = "1" ] || return 0
  cleanup_owned "${NAMESPACE:?}" "${NAMESPACE_UID_STATE:?}"
}

# Only immutable digest references are accepted: repo@sha256:<64 lowercase hex>.
# Tags (including :local and :latest), userinfo and malformed digests are refused.
validate_image_reference() {
  local ref="${1:-}" repo digest
  [ -n "$ref" ] || return 1
  case "$ref" in
    *[[:space:]]*|*@*@*) return 1 ;;
  esac
  case "$ref" in
    *@sha256:*) repo="${ref%%@sha256:*}"; digest="${ref##*@sha256:}" ;;
    *) return 1 ;;
  esac
  [ -n "$repo" ] || return 1
  case "${repo##*/}" in
    *:*) return 1 ;;
  esac
  case "$repo" in
    *[A-Z]*) return 1 ;;
  esac
  [ "${#digest}" -eq 64 ] || return 1
  case "$digest" in
    *[!0-9a-f]*) return 1 ;;
  esac
  return 0
}

# Requires an exact provenance record: image<TAB>source_repo<TAB>40-hex commit<TAB>dockerfile.
validate_image_provenance() {
  local ref="${1:-}" file="${2:-}" root="${3:-}" line image source_repo commit dockerfile
  validate_image_reference "$ref" || return 1
  [ -f "$file" ] || return 1
  line="$(awk -F'\t' -v ref="$ref" '$1 == ref { print; exit }' "$file")"
  [ -n "$line" ] || return 1
  IFS=$'\t' read -r image source_repo commit dockerfile <<< "$line"
  [ "$image" = "$ref" ] || return 1
  [ -n "$source_repo" ] || return 1
  [ "${#commit}" -eq 40 ] || return 1
  case "$commit" in
    *[!0-9a-f]*) return 1 ;;
  esac
  case "$dockerfile" in
    ''|/*|*..*) return 1 ;;
  esac
  [ -f "$root/$dockerfile" ]
}
