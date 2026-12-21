#!/usr/bin/env bash
# Whole-driver tests: live execution is hard-disabled and cannot be enabled by
# environment variables. A kubectl stub proves no cluster command is invoked.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
DRIVER="$ROOT/scripts/minimal-slice-ci.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/outbib-driver-test.XXXXXX")"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

MARKER="$TMP/kubectl-called"
cat > "$TMP/kubectl" <<EOF
#!/usr/bin/env bash
echo called >> "$MARKER"
exit 1
EOF
chmod +x "$TMP/kubectl"

# Every combination of toggles must still refuse, with no kubectl invocation.
run_live() {
  rm -f "$MARKER"
  if KUBECTL="$TMP/kubectl" \
    OUTBIB_LIVE_REVIEWED=1 LIVE_EXECUTION_ENABLED=1 ALLOW_LIVE=1 \
    AVAILABLE_MEMORY_MIB=999999 REQUIRED_MIB=1 \
    EXPECTED_API_SERVER=https://127.0.0.1:6443 EXPECTED_API_FINGERPRINT=aabb \
    "$DRIVER" --live --confirm-synthetic --context kind-test > "$TMP/live.log" 2>&1; then
    fail "live mode was accepted"
  fi
  grep -q 'hard-disabled' "$TMP/live.log" || fail "live refusal message missing"
  [ ! -e "$MARKER" ] || fail "live mode invoked kubectl"
}

run_live

if "$DRIVER" --live >/dev/null 2>&1; then fail "bare --live was accepted"; fi

# --context consumes exactly one value and the value is not reprocessed.
OUT="$("$DRIVER" --context kind-test --dry-run)" || fail "context parsing failed"
case "$OUT" in *"unknown argument"*) fail "context value was reprocessed as an argument" ;; esac
grep -q 'context:   kind-test' <<< "$OUT" || fail "context not shown in the plan"
grep -q 'HARD-DISABLED' <<< "$OUT" || fail "plan does not report the hard-disabled live mode"
grep -q 'no cluster calls' <<< "$OUT" || fail "plan does not state that no cluster is contacted"

if "$DRIVER" --context >/dev/null 2>&1; then fail "--context without a value was accepted"; fi
if "$DRIVER" --bogus >/dev/null 2>&1; then fail "unknown argument was accepted"; fi

rm -rf "$TMP"
echo "PASS whole-driver tests (hard-disabled live mode despite env toggles, no kubectl invocation, argument parsing, dry-run plan)"
