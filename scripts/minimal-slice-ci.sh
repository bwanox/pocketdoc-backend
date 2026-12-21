#!/usr/bin/env bash
# Minimal Outbib slice (gateway + auth + users + PostgreSQL) driver.
# Dry-run only. Live execution is unconditionally refused in this source
# revision: it must stay disabled until independent security and runtime
# validation exists. There is no environment toggle that can enable it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE=dry
CONTEXT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) MODE=dry ;;
    --live) MODE=live ;;
    --confirm-synthetic) ;;
    --context)
      [ $# -ge 2 ] || { echo "ABORT: --context requires a value" >&2; exit 1; }
      CONTEXT="$2"
      shift
      ;;
    --help|-h) sed -n '2,7p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

if [ "$MODE" = live ]; then
  echo "REFUSING: live execution is hard-disabled pending independent security and runtime validation." >&2
  echo "This is an unconditional source-level refusal; no environment variable can enable it." >&2
  exit 1
fi

cat <<EOF
PLAN (dry run: no cluster calls, no images built or pulled, no resources changed)
  context:   ${CONTEXT:-<unset; live mode is disabled anyway>}
  slice:     api-gateway, auth-service, users-service, postgres
  excluded:  NATS, Redis, doctors, pharmacies, reminders, ai, emergencies
  manifests: $ROOT/k8s/minimal-slice/*.yaml
  images:    unresolved digest placeholders; nothing is built or pulled
  live mode: HARD-DISABLED in source.
             Outstanding before any live work: digest-pinned images with
             verified provenance, UID-anchored atomic namespace lifecycle,
             a frozen per-run kubeconfig, ingress policy verified against the
             target CNI, and measured (not operator-supplied) runtime metrics.
EOF
