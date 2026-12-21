#!/usr/bin/env bash
# Offline regression tests for the smoke workflow's loopback URL guard.
# No network is used.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SMOKE="$HERE/../smoke/synthetic-workflow.sh"
# shellcheck source=../smoke/loopback-guard.sh
. "$HERE/../smoke/loopback-guard.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

VALID=(
  'http://127.0.0.1:18090'
  'http://localhost:18090'
  'http://127.0.0.1:1'
  'http://localhost:65535'
)

INVALID=(
  ''
  'http://127.0.0.1:111@example.com:18090'
  'http://user@127.0.0.1:18090'
  'http://example.com:18090'
  'http://127.0.0.1.example.com:18090'
  'http://localhost.evil:18090'
  'http://127.0.0.1'
  'http://127.0.0.1:'
  'http://127.0.0.1:abc'
  'http://127.0.0.1:0'
  'http://127.0.0.1:65536'
  'http://127.0.0.1:018090'
  'http://127.0.0.1:+18090'
  'http://127.0.0.1:18090/'
  'http://127.0.0.1:18090/api'
  'http://127.0.0.1:18090?x=1'
  'http://127.0.0.1:18090#frag'
  'http://127.0.0.1:18090 '
  'https://127.0.0.1:18090'
  'http://[::1]:18090'
  'ftp://127.0.0.1:18090'
)

for url in "${VALID[@]}"; do
  validate_loopback_base_url "$url" || fail "valid URL rejected: $url"
done
for url in "${INVALID[@]}"; do
  validate_loopback_base_url "$url" && fail "unsafe URL accepted: $url"
done

if grep -nE '(^|[[:space:]])(-L|--location)([[:space:]]|$)' "$SMOKE"; then
  fail "smoke workflow follows redirects"
fi
if ! grep -q -- "--noproxy" "$SMOKE"; then
  fail "smoke workflow does not disable ambient proxies"
fi

echo "PASS smoke URL guard tests (${#VALID[@]} valid, ${#INVALID[@]} invalid incl. userinfo bypass; no redirect following)"
