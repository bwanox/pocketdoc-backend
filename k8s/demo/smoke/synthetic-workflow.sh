#!/usr/bin/env bash
# Synthetic-only gateway workflow for the isolated demo.
#
# Usage:
#   k8s/demo/smoke/synthetic-workflow.sh --confirm-synthetic [--base-url URL] [--core-only]
#
# --core-only skips the reminders and discovery checks (used by the minimal
# slice, which runs only gateway + auth + users + postgres).
#
# Refuses any non-loopback target and never calls the excluded AI or
# emergencies routes. It creates a fictional user, a fictional reminder and
# then deletes the reminder; the disposable demo database is not cleaned up.
# It does NOT prove the asynchronous auth->users NATS projection: /me falls
# back to token claims, and PATCH upserts. Only PATCH persistence is checked.
set -euo pipefail

BASE_URL="http://127.0.0.1:18090"
CONFIRMED=0
CORE_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --confirm-synthetic) CONFIRMED=1 ;;
    --base-url) shift; BASE_URL="${1:-}" ;;
    --core-only) CORE_ONLY=1 ;;
    --help|-h) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

[ "$CONFIRMED" -eq 1 ] || { echo "REFUSING: pass --confirm-synthetic (synthetic data only)" >&2; exit 2; }
# shellcheck source=loopback-guard.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/loopback-guard.sh"
validate_loopback_base_url "$BASE_URL" \
  || { echo "REFUSING: base URL must be http://127.0.0.1:<port> or http://localhost:<port> (no userinfo/path/query), got $BASE_URL" >&2; exit 2; }

command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }
command -v node >/dev/null 2>&1 || { echo "node is required" >&2; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/outbib-smoke.XXXXXX")"
trap '[ "$PPID" != "$$" ] && rm -rf "$TMP"' EXIT

EMAIL="synthetic-$(date +%s)-$$@example.test"
PASSWORD="SyntheticPass123!"

json_field() {
  node -e 'const o=JSON.parse(require("fs").readFileSync(0,"utf8"));let v=o;for(const k of process.argv[1].split("."))v=v?.[k];if(v===undefined||v===null)process.exit(1);process.stdout.write(String(v));' "$1"
}

request() {
  local method="$1" path="$2" body="${3:-}" auth="${4:-}"
  local args=(-q -sS --noproxy '*' --proto '=http' --max-time 10 -o "$TMP/body" -w '%{http_code}' -X "$method" "$BASE_URL$path" -H 'Content-Type: application/json')
  [ -n "$auth" ] && args+=(-H "Authorization: Bearer $auth")
  [ -n "$body" ] && args+=(-d "$body")
  curl "${args[@]}"
}

expect_code() {
  local got="$1" allowed="$2" what="$3"
  case " $allowed " in
    *" $got "*) ;;
    *) echo "FAIL: $what returned HTTP $got (expected one of: $allowed)" >&2; exit 1 ;;
  esac
}

echo "== gateway health"
code="$(request GET /health)"
expect_code "$code" "200" "GET /health"
grep -q '"status":"ok"' "$TMP/body" || { echo "FAIL: gateway health body unexpected" >&2; exit 1; }

echo "== register synthetic user $EMAIL"
code="$(request POST /api/auth/register "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}")"
expect_code "$code" "200 201" "POST /api/auth/register"
USER_ID="$(json_field id < "$TMP/body")"

echo "== login"
code="$(request POST /api/auth/login "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}")"
expect_code "$code" "200 201" "POST /api/auth/login"
TOKEN="$(json_field accessToken < "$TMP/body")"
[ -n "$TOKEN" ] || { echo "FAIL: empty access token" >&2; exit 1; }

echo "== profile endpoint (may be the JWT fallback; the NATS projection is NOT asserted)"
code="$(request GET /api/users/me "" "$TOKEN")"
expect_code "$code" "200" "GET /api/users/me"
[ "$(json_field id < "$TMP/body")" = "$USER_ID" ] || { echo "FAIL: profile id mismatch" >&2; exit 1; }

echo "== update profile"
code="$(request PATCH /api/users/me '{"firstName":"Synthetic","lastName":"Demo"}' "$TOKEN")"
expect_code "$code" "200" "PATCH /api/users/me"
[ "$(json_field firstName < "$TMP/body")" = "Synthetic" ] || { echo "FAIL: profile update response did not contain the update" >&2; exit 1; }

echo "== prove the update persisted (the JWT fallback carries no firstName)"
code="$(request GET /api/users/me "" "$TOKEN")"
expect_code "$code" "200" "GET /api/users/me after PATCH"
[ "$(json_field firstName < "$TMP/body")" = "Synthetic" ] || { echo "FAIL: profile update was not persisted" >&2; exit 1; }

if [ "$CORE_ONLY" -eq 0 ]; then
  echo "== create and list synthetic reminder"
  code="$(request POST /api/reminders '{"type":"NOTE","title":"Synthetic demo reminder","timezone":"UTC"}' "$TOKEN")"
  expect_code "$code" "200 201" "POST /api/reminders"
  REMINDER_ID="$(json_field id < "$TMP/body")"
  code="$(request GET /api/reminders "" "$TOKEN")"
  expect_code "$code" "200" "GET /api/reminders"
  node -e 'const o=JSON.parse(require("fs").readFileSync(0,"utf8"));const a=Array.isArray(o)?o:(o.items||o.data||[]);if(!a.some((r)=>String(r.id)===process.argv[1]))process.exit(1);' "$REMINDER_ID" < "$TMP/body" \
    || { echo "FAIL: created reminder is not listed" >&2; exit 1; }

  echo "== delete synthetic reminder"
  code="$(request DELETE "/api/reminders/$REMINDER_ID" "" "$TOKEN")"
  expect_code "$code" "200 204" "DELETE /api/reminders/$REMINDER_ID"

  echo "== discovery health through gateway (no redirects are followed)"
  for svc in doctors pharmacies; do
    code="$(curl -q -sS --noproxy '*' --proto '=http' --max-time 10 -o "$TMP/body" -w '%{http_code}' "$BASE_URL/$svc/healthz")"
    expect_code "$code" "200" "GET /$svc/healthz"
  done

else
  echo "== core-only: reminders and discovery checks skipped"
fi

if [ "$CORE_ONLY" -eq 1 ]; then
  echo "PASS synthetic gateway workflow (register, login, profile; core-only) for $EMAIL"
else
  echo "PASS synthetic gateway workflow (register, login, profile, reminder, discovery health) for $EMAIL"
fi
echo "NOTE: no AI or emergencies request was made; those routes are excluded and fail closed."
echo "NOTE: the auth->users NATS projection was NOT verified (untested; see the header)."
