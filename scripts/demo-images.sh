#!/usr/bin/env bash
# Builds the six demo images from an explicit allowlist of build inputs.
# Never pushes. Dry-run by default. --execute additionally requires an external
# secret scanner: the built-in content scan is heuristic, not proof.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXECUTE=0
SELF_TEST=0

for arg in "$@"; do
  case "$arg" in
    --execute) EXECUTE=1 ;;
    --dry-run) EXECUTE=0 ;;
    --self-test) SELF_TEST=1 ;;
    --help|-h) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

IMAGES=(
  "api-gateway|apps/api-gateway/Dockerfile"
  "auth-service|apps/auth-service/Dockerfile"
  "users-service|apps/users-service/Dockerfile"
  "doctors-service|apps/doctors-service/Dockerfile"
  "pharmacies-service|apps/pharmacies-service/Dockerfile"
  "reminders-service|apps/reminders-service/Dockerfile"
)

TMP="$(mktemp -d "${TMPDIR:-/tmp}/outbib-demo-images.XXXXXX")"
trap '[ "$PPID" != "$$" ] && rm -rf "$TMP"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# The only paths a demo image build may consume. Anything else (tests, docs,
# env files, extra configs) is excluded by construction.
allowed_path() {
  local app="$1" p="$2"
  case "$p" in
    package.json|package-lock.json|tsconfig.json|nest-cli.json) return 0 ;;
    packages/contracts/package.json|packages/contracts/tsconfig.json) return 0 ;;
    packages/contracts/src/*) return 0 ;;
    "apps/$app/package.json"|"apps/$app"/tsconfig*.json|"apps/$app/nest-cli.json") return 0 ;;
    "apps/$app"/src/*|"apps/$app"/prisma/*) return 0 ;;
  esac
  return 1
}

# Heuristic content scan. Prints file:line matches only; it is a safety net,
# not a proof that the context is secret-free.
scan_context() {
  local dest="$1" hits
  hits="$(grep -rInE -e \
    '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----|AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{36,}|sk-[A-Za-z0-9]{20,}|AIza[0-9A-Za-z_-]{35}|postgres(ql)?://[^:/[:space:]]+:[^@[:space:]]+@|eyJ[A-Za-z0-9_-]{10,}\\.eyJ' \
    "$dest" || true)"
  if [ -n "$hits" ]; then
    printf '%s\n' "$hits" | sed "s|$dest/||" | cut -d: -f1,2
    echo "REFUSING: credential-like content in the build context" >&2
    return 1
  fi

  hits="$(grep -rInE -e '(SECRET|TOKEN|PASSWORD|API_KEY|PRIVATE_KEY)[A-Z_]*[[:space:]]*[:=][[:space:]]*["'\''][^"'\'']{8,}' "$dest" || true)"
  if [ -n "$hits" ]; then
    hits="$(printf '%s\n' "$hits" | grep -vE 'process\.env|change-me|dev-secret|example|placeholder|your_|REDACTED|synthetic|\$' || true)"
  fi
  if [ -n "$hits" ]; then
    printf '%s\n' "$hits" | sed "s|$dest/||" | cut -d: -f1,2
    echo "REFUSING: secret-like assignment in the build context" >&2
    return 1
  fi
  return 0
}

# Stages only allowlisted files into an empty directory, verifies the staged
# tree again, then scans its content.
stage_context() {
  local root="$1" app="$2" dest="$3" f
  local list="$TMP/filelist-$app.txt"
  mkdir -p "$dest"
  : > "$list"
  (
    cd "$root"
    {
      printf '%s\n' package.json package-lock.json tsconfig.json nest-cli.json
      printf '%s\n' packages/contracts/package.json packages/contracts/tsconfig.json
      find packages/contracts/src -type f 2>/dev/null || true
      if [ -d "apps/$app" ]; then
        find "apps/$app" -type f \
          \( -path '*/prisma/*' -o -path '*/src/*' -o -name package.json -o -name 'tsconfig*.json' -o -name nest-cli.json \)
      fi
    } | while IFS= read -r f; do
      [ -f "$f" ] || continue
      allowed_path "$app" "$f" || continue
      case "$f" in
        *.spec.ts|*/test/*|*/.env|*/.env.*) continue ;;
      esac
      printf '%s\n' "$f"
    done | sort -u > "$list"
  )

  [ -s "$list" ] || { echo "REFUSING: empty allowlisted context for $app" >&2; return 1; }
  tar -C "$root" -cf - -T "$list" | tar -C "$dest" -xf -

  while IFS= read -r f; do
    allowed_path "$app" "${f#./}" || { echo "REFUSING: non-allowlisted file staged: $f" >&2; return 1; }
  done < <(cd "$dest" && find . -type f)

  scan_context "$dest"
}

self_test() {
  local fake="$TMP/selftest/repo" ctx

  reset_fixture() {
    rm -rf "$fake"
    mkdir -p "$fake/apps/demo-app/src" "$fake/apps/demo-app/prisma" "$fake/apps/demo-app/test" "$fake/packages/contracts/src"
    printf '{}\n' > "$fake/package.json"
    printf '{}\n' > "$fake/package-lock.json"
    printf '{}\n' > "$fake/tsconfig.json"
    printf '{}\n' > "$fake/nest-cli.json"
    printf '{"name":"contracts"}\n' > "$fake/packages/contracts/package.json"
    printf '{}\n' > "$fake/packages/contracts/tsconfig.json"
    printf 'export const x = 1;\n' > "$fake/packages/contracts/src/index.ts"
    printf '{"name":"demo"}\n' > "$fake/apps/demo-app/package.json"
    printf '{}\n' > "$fake/apps/demo-app/tsconfig.json"
    printf 'generator client {}\n' > "$fake/apps/demo-app/prisma/schema.prisma"
    printf 'export const ok = process.env.JWT_SECRET || "dev-secret";\n' > "$fake/apps/demo-app/src/main.ts"
    printf 'not build input\n' > "$fake/apps/demo-app/notes.txt"
    printf 'SYNTHETIC=1\n' > "$fake/apps/demo-app/.env"
    printf 'const k = "AKIAABCDEFGHIJKLMNOP";\n' > "$fake/apps/demo-app/test/leak.spec.ts"
  }

  reset_fixture
  ctx="$TMP/selftest/ctx1"
  stage_context "$fake" demo-app "$ctx" || fail "self-test: allowlisted context rejected"
  [ -e "$ctx/apps/demo-app/src/main.ts" ] || fail "self-test: app source missing"
  [ -e "$ctx/apps/demo-app/prisma/schema.prisma" ] || fail "self-test: prisma schema missing"
  [ -e "$ctx/packages/contracts/src/index.ts" ] || fail "self-test: contracts source missing"
  [ ! -e "$ctx/apps/demo-app/.env" ] || fail "self-test: .env staged"
  [ ! -e "$ctx/apps/demo-app/notes.txt" ] || fail "self-test: non-allowlisted file staged"
  [ ! -e "$ctx/apps/demo-app/test/leak.spec.ts" ] || fail "self-test: test file staged"

  reset_fixture
  printf 'const k = "AKIAABCDEFGHIJKLMNOP";\n' > "$fake/apps/demo-app/src/config.ts"
  stage_context "$fake" demo-app "$TMP/selftest/ctx2" >/dev/null 2>&1 && fail "self-test: embedded API key accepted"

  reset_fixture
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nxx\n' > "$fake/apps/demo-app/src/key.ts"
  stage_context "$fake" demo-app "$TMP/selftest/ctx3" >/dev/null 2>&1 && fail "self-test: private key accepted"

  reset_fixture
  printf 'const u = "postgresql://user:hunter2@db:5432/app";\n' > "$fake/apps/demo-app/src/db.ts"
  stage_context "$fake" demo-app "$TMP/selftest/ctx4" >/dev/null 2>&1 && fail "self-test: password-bearing URL accepted"

  echo "PASS build-context self-test (allowlist only, env/test files excluded, embedded key/private key/DB password refused, dev-secret placeholder accepted)"
}

[ "$SELF_TEST" -eq 1 ] && self_test

if [ "$EXECUTE" -eq 1 ]; then
  command -v docker >/dev/null 2>&1 || { echo "REFUSING: docker not found" >&2; exit 1; }
  [ -n "${OUTBIB_SECRET_SCANNER:-}" ] || {
    echo "REFUSING: --execute requires OUTBIB_SECRET_SCANNER (an executable that scans a directory)." >&2
    echo "The built-in content scan is heuristic and is not proof that a context is secret-free." >&2
    exit 1
  }
  [ -x "$OUTBIB_SECRET_SCANNER" ] || { echo "REFUSING: OUTBIB_SECRET_SCANNER is not executable" >&2; exit 1; }
fi

for entry in "${IMAGES[@]}"; do
  name="${entry%%|*}"
  dockerfile="${entry#*|}"
  context="$TMP/context-$name"
  stage_context "$ROOT" "$name" "$context" || fail "build context rejected for $name"

  if [ "$EXECUTE" -eq 1 ]; then
    "$OUTBIB_SECRET_SCANNER" "$context" || fail "external secret scanner rejected $name"
    echo "== building outbib-demo-$name:local from $dockerfile"
    docker build -f "$ROOT/$dockerfile" -t "outbib-demo-$name:local" "$context"
  else
    echo "CONTEXT $name: $(find "$context" -type f | wc -l | tr -d ' ') allowlisted files; heuristic scan passed (not a proof)"
    printf 'DRY-RUN:'
    printf ' %q' docker build -f "$ROOT/$dockerfile" -t "outbib-demo-$name:local" "$context"
    printf '\n'
  fi
done

if [ "$EXECUTE" -eq 0 ]; then
  echo "Dry-run only; nothing was built. --execute also requires OUTBIB_SECRET_SCANNER and never pushes."
else
  echo "Images built locally. Load them into the isolated kind demo cluster with:"
  for entry in "${IMAGES[@]}"; do
    echo "  kind load docker-image outbib-demo-${entry%%|*}:local --name outbib-demo"
  done
fi
