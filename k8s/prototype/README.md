# Outbib Kubernetes CI/CD prototype (ONE service) - live gated

A small CI/CD prototype for **one** service (`users-service`). It is not a full
Outbib deployment. The local driver is not GitHub Actions CI; the disposable
kind-based CD demonstration that does run there is described under
"GitHub Actions kind CD demonstration" below. Each live run targets a brand-new
namespace with its own Postgres; it never uses the pre-existing Outbib test
namespace or its shared databases.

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

## GitHub Actions kind CD demonstration

`.github/workflows/outbib-prototype-ci.yml` runs on GitHub-hosted
`ubuntu-latest` only. On a push to `outbib-k8s-ci-prototype` (after the existing
build checks) it:

1. Creates a uniquely named disposable kind cluster and deletes only that
   cluster on exit. The cleanup trap is armed before creation and only runs
   after successful creation. The live driver deletes no namespace and no
   database; the run namespace is retained until the runner disposes the
   cluster.
2. Uses a fresh `mktemp` kubeconfig under `RUNNER_TEMP`; it never reads or
   changes the default or any pre-existing kubeconfig. A frozen copy is written
   with mode `400` and every kubectl call uses `--kubeconfig` on it.
3. Records a runner-generated identity cross-check artifact: frozen
   kubeconfig SHA-256, exact API server URL and certificate SHA-256, kind node
   container ID, node name and server-issued node UID.
4. Loads the image built in the same job from the checked-out
   `apps/users-service` source and lockfile (`users-service.Dockerfile`). The
   Deployment, migration Job and client pod use `imagePullPolicy: Never`, so no
   registry image can be substituted.
5. Runs `scripts/k8s-kind-cd-live.sh`, which re-checks that artifact before
   creating anything: private file modes, kubeconfig digest, exactly one
   context/cluster/user, loopback API server, kind node container ID and cluster
   label, single node name, node UID and API certificate fingerprint.
6. Deploys an isolated synthetic `postgres:16-alpine` with a generated
   superuser password, creates a generated app role and database, and runs the
   real `prisma migrate deploy` from the same image in a Kubernetes Job before
   the app is applied.
7. Starts a distinct client pod from the same source-built image and runs
   `smoke-test.cjs` there against the `users-service` **ClusterIP Service**:
   health `200`, anonymous `/users/me` `401`, authenticated `PATCH /users/me`
   `200`, then an authenticated reread returning the same values. The row is
   also read back from Postgres.

The trusted boundary is the isolated GitHub-hosted runner and the workflow that
created the cluster. The artifact is a cross-check of caller-supplied identity,
not target provenance, and `GITHUB_ACTIONS`/`RUNNER_OS` are environment guards,
not authentication. A missing or mismatched artifact is refused before any
namespace is created.

The live driver is internal to that workflow and is **unsafe to run against
user, shared or production clusters**. It has no standalone usage instructions
by design.

All credentials are generated at runtime and reach pods only through
Kubernetes Secrets sent over stdin; they are never printed or placed in process
arguments. No repository secret or registry credential is used.

Offline validation:

```sh
scripts/k8s-kind-cd-demo.sh --dry-run
bash k8s/prototype/tests/cd-ownership-lib.test.sh
```

The validator renders every manifest with synthetic values and checks
ClusterIP-only Services, no `hostPort`/`hostNetwork`/Ingress, secret references
instead of plain env values, `imagePullPolicy: Never`, an `ubuntu-latest`
runner, no `secrets.*`, the prototype-branch gate, the explicit kubeconfig, the
ownership artifact and the absence of the port-mapped kind config. The
ownership tests use mocks and synthetic kubeconfigs only: they reject missing,
duplicated, malformed and mismatched artifacts, assert no cluster call before a
proof failure, and assert the proof is read-only.

Exact limitations and remaining uncertainties:

- It is an ephemeral deployment test for one service, not production CD: no
  registry push, multi-environment promotion, rollback, TLS, Ingress, HA or
  frontend.
- Postgres uses `emptyDir`; the data is retained with the namespace until the
  runner-owned kind cluster is disposed.
- `postgres:16-alpine` is a floating tag, not a digest-pinned image.
- The live path has not been executed in this working copy. The Docker build,
  kind creation, Prisma migration in the image, Service reachability from the
  client pod and the real certificate fingerprint are unverified until the
  branch workflow runs.
- The live driver has no cluster-selection flag: it refuses unless the
  cross-check artifact matches the target exactly. It is unsafe against user
  clusters and provides no standalone entry point. An operator who can forge
  both the artifact and the environment is outside this threat model. The tests
  never invoke it live.
- The kind cluster is a single default control-plane node and needs the
  runner's network access for the kind node and Postgres images.

## Limitations

- One service only; no frontend, AI overlay, ingress, TLS or HA.
- The source/lockfile build and the API-identity path are unexecuted here.
- The prior live run predates the build correction and must not be presented as
  reproducible.
- Host memory pressure is high; live runs refuse to start below the script's
  thresholds.
