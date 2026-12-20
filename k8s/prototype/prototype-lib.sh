# Shared helpers for the single-service Outbib Kubernetes prototype.
# Sourced by scripts/k8s-prototype-ci.sh and exercised by tests/prototype-lib.test.sh.
# No function here deletes data or touches resources it does not own.

# Only an explicitly allowlisted loopback registry may ever be used.
validate_registry() {
  local registry="${1:-}" allowed="${2:-}" host entry
  [ -z "$registry" ] && return 0
  case "$registry" in
    */*) echo "REFUSING: registry must be host[:port], got $registry"; return 1 ;;
  esac
  host="${registry%%:*}"
  case "$host" in
    127.0.0.1|localhost) ;;
    *) echo "REFUSING: non-loopback registry $registry"; return 1 ;;
  esac
  for entry in $allowed; do
    [ "$registry" = "$entry" ] && return 0
  done
  echo "REFUSING: registry $registry is not allowlisted"
  return 1
}

# Parses the dynamic local port from kubectl port-forward output.
# Returns 1 on anything that is not a valid port (fail closed).
parse_forward_port() {
  local line="${1:-}" port
  port="$(printf '%s\n' "$line" | sed -n 's/.*127\.0\.0\.1:\([0-9][0-9]*\) -> [0-9][0-9]*.*/\1/p' | head -1)"
  case "$port" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
  printf '%s' "$port"
}

# No mutating step may run before ownership cleanup is armed.
require_cleanup_armed() {
  if [ "${CLEANUP_OWNED:-0}" != "1" ]; then
    echo "REFUSING: cleanup is not armed"
    return 1
  fi
  return 0
}

# Fail-closed API identity check. Both the observed and expected values must be
# present and equal; there is no default or "trust the name" path.
validate_api_identity() {
  local server="${1:-}" fingerprint="${2:-}" expected_server="${3:-}" expected_fingerprint="${4:-}"
  if [ -z "$server" ] || [ -z "$fingerprint" ] || [ -z "$expected_server" ] || [ -z "$expected_fingerprint" ]; then
    echo "REFUSING: API identity is not fully specified"
    return 1
  fi
  [ "$server" = "$expected_server" ] || { echo "REFUSING: API server mismatch"; return 1; }
  [ "$fingerprint" = "$expected_fingerprint" ] || { echo "REFUSING: API certificate fingerprint mismatch"; return 1; }
  return 0
}

# Refuses to reuse a run name for either a Deployment or a Service.
owned_name_free() {
  local name="$1"
  if K -n "$NAMESPACE" get "deployment/$name" >/dev/null 2>&1; then
    echo "REFUSING: deployment/$name already exists"
    return 1
  fi
  if K -n "$NAMESPACE" get "service/$name" >/dev/null 2>&1; then
    echo "REFUSING: service/$name already exists"
    return 1
  fi
  return 0
}

# Polls until no pod carries the ownership selector. Bounded, fail closed.
wait_for_owned_pods_gone() {
  local selector="$1" timeout="${2:-60}" poll="${3:-2}" waited=0 pods
  while :; do
    pods="$(K -n "$NAMESPACE" get pods -l "$selector" -o name)" || {
      echo "RESTORE FAILED: cannot list owned pods"
      return 1
    }
    [ -z "$pods" ] && return 0
    if [ "$waited" -ge "$timeout" ]; then
      echo "RESTORE FAILED: owned pods still present after ${timeout}s: $pods"
      return 1
    fi
    sleep "$poll"
    [ "$poll" -gt 0 ] || poll=1
    waited=$((waited + poll))
  done
}

# Ownership-safe cleanup: discovers resources by label, never by a flag that a
# partial `kubectl apply` might not have reached. Scales owned Deployments to 0
# and waits for their pods to terminate. Services are reported as retained
# because this prototype performs no destructive deletion.
cleanup_owned() {
  local owner_selector="$1" failures=0 deployments services resource pid pids="${PORT_FORWARD_PIDS[*]:-}"
  deployments="$(K -n "$NAMESPACE" get deployments -l "$owner_selector" -o name)" || {
    echo "RESTORE FAILED: cannot list owned deployments"
    failures=$((failures + 1))
    deployments=""
  }
  for resource in $deployments; do
    if K -n "$NAMESPACE" scale "$resource" --replicas=0 >/dev/null; then
      echo "RESTORE OK: $resource scaled to 0"
    else
      echo "RESTORE FAILED: could not scale $resource"
      failures=$((failures + 1))
    fi
  done

  services="$(K -n "$NAMESPACE" get services -l "$owner_selector" -o name)" || {
    echo "RESTORE FAILED: cannot list owned services"
    failures=$((failures + 1))
    services=""
  }
  [ -z "$services" ] || echo "RETAINED owned services (no deletion): $services"

  for pid in $pids; do
    if kill -0 "$pid" 2>/dev/null; then
      if kill "$pid" 2>/dev/null; then
        wait "$pid" 2>/dev/null || true
        echo "RESTORE OK: stopped port-forward $pid"
      else
        echo "RESTORE FAILED: could not stop port-forward $pid"
        failures=$((failures + 1))
      fi
    fi
  done

  wait_for_owned_pods_gone "$owner_selector" "${RESTORE_TIMEOUT:-60}" "${RESTORE_POLL:-2}" || failures=$((failures + 1))

  [ "$failures" -eq 0 ]
}
