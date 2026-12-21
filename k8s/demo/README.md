# Outbib Kubernetes demo (isolated, synthetic-only)

A Kubernetes configuration for the Outbib backend services that fit in a safe,
isolated demo, plus the static validation around it. It is **not** a production
deployment, a clinical system, or a verified end-to-end run.

**What has been verified for this demo:** local rendering, static manifest
policy checks, shell/Node syntax, the smoke script's refusal guards and the
image-build dry run (all via `scripts/demo-validate.sh`). **What has not:**
this full multi-service demo was never deployed. A separate minimal slice
(gateway + auth + users + PostgreSQL) was exercised manually on Docker Desktop;
see `k8s/minimal-slice/README.md`. Do not present this demo as running.

## Scope

- Namespace `outbib-demo`, isolated from `outbib` and
  `outbib-users-k8s-prototype`. Nothing outside this namespace is referenced.
- Six backend services: `api-gateway`, `auth-service`, `users-service`,
  `doctors-service`, `pharmacies-service`, `reminders-service`.
- Three infrastructure dependencies: PostgreSQL, Redis and NATS JetStream.
- ClusterIP Services only. No Ingress, NodePort, LoadBalancer or public
  exposure; access is an operator-run loopback port-forward.
- Synthetic configuration only. No API keys, provider credentials, patient
  data or real secrets are in this tree; the one Secret is created out of band.

## Service inventory (from the real source)

Every app listens on `PORT` (default 3000) and exposes `GET /health`.

| Workload | Port | Health | Hard startup dependencies | Notes / source |
| --- | --- | --- | --- | --- |
| `api-gateway` | 3000 (Service 80) | `/health` | none | Routes to the five services below; `apps/api-gateway/src/main.ts:264`, health at `:41` |
| `auth-service` | 3000 | `/health` | PostgreSQL, NATS | Publishes user events; `apps/auth-service/src/main.ts:28` |
| `users-service` | 3000 | `/health` | PostgreSQL, NATS | JetStream consumer creates the profile; `apps/users-service/src/main.ts:28` |
| `doctors-service` | 3000 | `/health` | PostgreSQL | Run read-only (`DOCTORS_READ_ONLY=true`); `apps/doctors-service/src/main.ts:6` |
| `pharmacies-service` | 3000 | `/health` | PostgreSQL, Redis (degrades without it) | No Maps key is configured; `apps/pharmacies-service/src/main.ts:26` |
| `reminders-service` | 3000 | `/health` | PostgreSQL, Redis | Redis `ping` at startup; scheduler disabled; `apps/reminders-service/src/main.ts:30` |
| `postgres` | 5432 | `pg_isready` | - | One instance, five databases from `postgres-init.yaml` |
| `redis` | 6379 | `redis-cli ping` | - | Cache only, no persistence |
| `nats` | 4222 (8222 monitoring) | HTTP `/healthz` | - | JetStream with ephemeral storage |

The machine-readable version is `inventory.json`; the validator checks the
render against it.

## Explicit exclusions

| Excluded | Why |
| --- | --- |
| `ai-service` | Calls the external OpenRouter provider; no offline synthetic model is configured here. Its database is excluded too. |
| `emergencies-service` | `apps/emergencies-service/src/main.ts:9` binds `127.0.0.1` only (unreachable through a Service), it has no `/health` endpoint, and its Dockerfile never generates the Prisma client. Its database is excluded too. |
| Frontend | It lives in the separate `outbib-frontend` repository. |
| Ingress / NodePort / LoadBalancer | The demo must not be publicly exposed. |
| HPA / PDB | One replica each: nothing to scale, and a `minAvailable=1` PDB blocks node drains. |
| Google Maps / OpenRouter | Credentials are deliberately absent and the NetworkPolicy denies non-cluster egress. |

The gateway's `AI_URL` and `EMERGENCIES_URL` point at `http://127.0.0.1:1`
instead of a dangling in-cluster name, so those routes fail closed and never
pull an excluded image.

## Safety properties in the manifests

- Pod Security `baseline` enforced on the namespace (`restricted` only warned).
- App containers: `runAsNonRoot`, non-zero UID/GID, no privilege escalation,
  `ALL` capabilities dropped, `RuntimeDefault` seccomp, no service account
  token mounted.
- Egress default-deny NetworkPolicy, allowing only DNS and same-namespace
  traffic. Ingress is intentionally left unrestricted: with some CNIs an
  ingress default-deny breaks `kubectl port-forward`.
- No `Secret` objects in the render; only `postgres-data` (2Gi RWO) persists.
- Doctors read-only, reminder scheduler disabled, sync concurrency 1.

## Render and validate (no cluster)

```sh
scripts/demo-validate.sh
```

It renders with `kubectl kustomize`, decodes the YAML offline (Ruby stdlib),
runs the policy validator and its self-test, checks shell/Node syntax, verifies
that each app Dockerfile copies the Prisma client from the path its schema
actually generates into, proves the smoke script refuses to run without
`--confirm-synthetic` or against a non-loopback URL, and self-tests plus
dry-runs the image automation (allowlisted contexts with a heuristic content scan,
no Docker invoked).
It points `KUBECONFIG` at an empty file so it cannot touch a real cluster.
Requirements: `kubectl`, `node`, `ruby`.

CI: `.github/workflows/outbib-demo-validate.yml` runs the same script on
`ubuntu-latest` with read-only permissions. It never builds, deploys or pushes.

## Access model

There is no supported live access in this revision: no deployment, port-forward
or teardown command is provided. When a future integration exists, access must
be an operator-managed port-forward bound to loopback (never a NodePort or
Ingress), with the forwarded PID recorded and bounded waits. The documented
browser origin is `http://127.0.0.1:18090`; 18090 is used because the existing
local stack occupies 18086/18087.

## Resource budget

| Component | Requests | Limits |
| --- | --- | --- |
| PostgreSQL | 250m / 256Mi | 500m / 512Mi |
| Redis | 50m / 64Mi | 150m / 128Mi |
| NATS | 50m / 64Mi | 200m / 192Mi |
| `api-gateway` | 100m / 96Mi | 300m / 192Mi |
| Five services | 500m / 640Mi | 1250m / 1280Mi |
| **Total** | **950m / ~1.1Gi** | **2.4 CPU / ~2.25Gi** |

The Docker guest reported 5910 MiB total with 3753 MiB available before the
manual minimal-slice run and 3591 MiB after cleanup. These requests still are
not measured usage: the full stack's limits (~2.25Gi) fit only with little
margin next to existing workloads. Verify capacity before a live run, or remove
workloads from the overlay.

## Live integration is intentionally not provided

This revision ships manifests and offline validation only. There is no
supported command to create a cluster, apply the demo, run migrations, forward
ports or delete anything, because independently verified target identity and
port-forward management do not exist yet.

Identity is not a name. A kind cluster named `outbib-demo` appears in kubectl as
context `kind-outbib-demo` and cluster `kind-outbib-demo` (the kind cluster name
and the kubectl cluster entry differ). Even matching both names is not proof: a
future integration must verify the API server URL and its certificate
fingerprint against independently trusted values, verify namespace ownership
labels, and record and kill every port-forward by PID with bounded waits.
`validate_api_identity` in `k8s/prototype/prototype-lib.sh` is the existing
fail-closed pattern for the server/fingerprint check.

Before any live integration is added back, it must provide all of:

1. A fail-closed target preflight: explicit context plus API server URL and
   SHA-256 certificate fingerprint, never the ambient context.
2. A capacity check against the resource budget above.
3. Ownership-labelled resources and cleanup that never touches resources of
   uncertain ownership (no namespace or cluster deletion by name alone).
4. Recorded port-forward PIDs, loopback-only binds and bounded waits.
5. Verified app images. The Dockerfiles are statically checked here but remain
   unbuilt and unverified.

Until then: do not apply these manifests to a shared cluster, do not restart or
reuse the existing local stack (18086/18087), and do not delete anything. This
repository performs no cluster mutation.

The smoke workflow (`k8s/demo/smoke/synthetic-workflow.sh`) is kept for that
future integration. It strictly validates the base URL, refuses non-loopback
targets, never follows redirects and never calls AI or emergencies. It does not
prove the auth-to-users NATS projection.

## Known gaps and limitations

- Images are not built here; the per-app Dockerfiles, the non-root UID 1000
  permissions and the local Prisma CLI assumption are unverified in this
  environment. The Prisma COPY paths are now checked statically against each
  schema's generator output, but that is not proof that an image builds or runs.
- The smoke workflow does not verify the asynchronous auth-to-users NATS
  projection: `/users/me` falls back to JWT claims and `PATCH` upserts. Only the
  persistence of the PATCH is checked. Treat the projection as untested.
- The image automation stages only an explicit allowlist of build inputs and
  runs a heuristic content scan. That is not proof a context is secret-free:
  an allowlisted source file could still contain a credential the patterns
  miss. `--execute` therefore also requires an external
  `OUTBIB_SECRET_SCANNER`. Docker itself was not invoked in this revision.
- Doctors and pharmacies mutation/sync endpoints remain unauthenticated in the
  source. The demo relies on doctors read-only mode, absent Maps credentials
  and egress denial; never call `/api/pharmacies/sync` and never expose this
  stack.
- Gateway readiness only proves the gateway process is alive (`/health`), not
  that downstream services are reachable.
- NATS has no authentication and single-node JetStream stores events in
  `emptyDir`; PostgreSQL is a single instance; Redis is cache-only.
- Full Kubernetes OpenAPI schema validation was not run (no offline schema
  validator is installed here); the policy validator checks structure and the
  invariants listed above, not every API field.
- NetworkPolicy enforcement depends on the CNI. Postgres init scripts run only
  on a fresh data directory, and the 2Gi PVC needs a default StorageClass.
- The async NATS profile projection is best-effort (no transactional outbox);
  registration can succeed without a profile.
- No frontend, TLS, HA, backup, monitoring or external provider integration.
- **Never use this demo with real patient data, real credentials, or for an
  actual emergency.**

The existing `k8s/prototype` single-service prototype and its branch history
are untouched by this demo.
