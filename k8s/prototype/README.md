# Outbib Kubernetes CI/CD prototype (ONE service) - live gated

A small local CI/CD prototype for **one** service (`users-service`). It is not a
full Outbib deployment and not GitHub Actions CI. Each live run targets a
brand-new namespace with its own Postgres; it never uses the pre-existing
Outbib test namespace or its shared databases.

## Status of this revision

A previous live run passed (deploy, API gate, DB row, cleanup). Its image build
reused a Prisma client from a pre-existing image and a host-built contracts
`dist`, so it was **not reproducible**. The build is now defined as a
source/lockfile build in `users-service.Dockerfile`, but that build has **not
been executed**. Live mode therefore remains disabled unless
`OUTBIB_ENABLE_LIVE=1` is set and a trusted API identity is supplied. This
revision performed **no builds and no cluster writes**.

## Commands

```sh
scripts/k8s-prototype-ci.sh --dry-run
bash k8s/prototype/tests/prototype-lib.test.sh
```

A live run (only after the build has been verified) would be:

```sh
OUTBIB_ENABLE_LIVE=1 \
EXPECTED_API_SERVER=https://... \
EXPECTED_API_FINGERPRINT=<sha256 hex> \
scripts/k8s-prototype-ci.sh --live --confirm-synthetic
```

The example `ci-workflow.example.yml` is **not installed and not triggered
automatically**. Nothing pushes, deploys or posts anywhere.

## Safety properties implemented

- **Target identity:** exact context/cluster, kind node set equal to the kubectl
  node set, and an explicit trusted API server plus SHA-256 certificate
  fingerprint (`validate_api_identity`). Names alone are never accepted.
- **Data identity:** in a live run, the Service Endpoint IP must equal the
  Postgres pod IP, and the forwarded session's `pg_postmaster_start_time()`
  must equal the value read in that exact pod (UID and namespace checked).
- **Cleanup-armed ordering:** `require_cleanup_armed` guards every mutating
  step after the isolated namespace exists.
- **Owned-only cleanup:** discovers resources by ownership labels, scales only
  owned Deployments, kills **and waits for** recorded port-forward PIDs, and
  reports retained Services. It never touches other deployments.
- **Secrets:** generated at runtime and sent over stdin, never argv.
- **Fail-closed parsing:** memory, swap and dynamic port-forward output abort on
  unparseable values.

## Retained resources (not deleted)

- The run namespace, its Postgres PVC, the generated Secrets, database and role.
- Cleanup scales owned Deployments to zero and waits for pod termination; it
  does not delete namespaces, PVCs, Secrets or databases.
- The pre-existing Outbib test namespace and shared databases are never
  targeted or modified.

## Postgres image discrepancy

`kind load docker-image postgres:15` failed on a missing content digest. A
trivial local rebuild (`FROM postgres:15`) was loaded as
`outbib-postgres:verify` instead. The pipeline now refuses to run live unless
that expected image is already present on the verified node. This workaround is
documented, not re-verified in this revision.

## Publication concerns

- `apps/users-service/prisma/schema.prisma` and the measurement migration are
  **uncommitted local work with old history**. Do not stage or publish them.
- Legacy per-service directories here are neutralized placeholders and are
  excluded from the prototype and any publication (see `kustomization.yaml`).
- A previously exposed key remains **unrevoked**. Revoke/rotate it before any
  public write-up and never publish secrets or `.env` files.

## Limitations

- One service only; no frontend, AI overlay, ingress, TLS, HA or GitHub CI.
- The source/lockfile build and the API-identity path are unexecuted here.
- The prior live run predates the build correction and must not be presented as
  reproducible.
- Host memory pressure is high; live runs refuse to start below the script's
  thresholds.
