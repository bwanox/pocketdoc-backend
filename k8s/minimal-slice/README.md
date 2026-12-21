# Minimal Outbib slice (gateway + auth + users + PostgreSQL)

The smallest honest slice of the real Outbib backend that can exercise a real
credential flow in Kubernetes. The automated path is dry-run and offline
validation only. A separate, manually reviewed integration was executed once on
2026-12-21 and passed; it is described below and is **not** automated CI/CD.

## Per-service inclusion

| Workload | Included | Why |
| --- | --- | --- |
| `api-gateway` | Yes | Single entry point; routes `/api/auth`, `/api/users` to the included services and fails closed for everything else. |
| `auth-service` | Yes | Real registration/login/JWT issuance. It only needs PostgreSQL, so actual auth is feasible in this slice. |
| `users-service` | Yes | Real profile read/update. `NATS_DISABLED=true`, so the auth event projection is off and `/users/me` may use the JWT fallback; `PATCH /users/me` upserts. |
| `postgres` | Yes | One synthetic PostgreSQL instance with `outbib_auth` and `outbib_users`. Ephemeral `emptyDir`; no PVC. |
| `nats` | No | Users would consume auth events, but the slice can run without it and the projection is documented as untested. |
| `doctors`, `pharmacies`, `reminders` | No | Not needed for the auth/users workflow; they add databases, Redis or external providers. |
| `ai-service`, `emergencies-service` | No | External provider and an unreachable loopback-only service with no health endpoint, respectively. |
| frontend | No | Separate `outbib-frontend` repository. |

The smoke workflow's `--core-only` mode skips reminders and discovery and only
exercises register, login, profile read, profile update and update persistence.
The auth-to-users NATS projection is **not** proven.

## Images

The committed manifests use image placeholders that must be replaced by
immutable digest references with source provenance; tags, `:local` and
`:latest` are refused by the reviewed primitives in `minimal-lib.sh`.
`scripts/demo-images.sh` describes the source-driven build, which was **not**
executed in this environment.

The 2026-12-21 manual integration instead reused four images that already
existed in Docker and containerd: `outbib-gateway-k8s:verify1`,
`outbib-auth-k8s:verify2`, `outbib-users-build-verify:2` and
`outbib-postgres:verify`. The preloaded images were used with `imagePullPolicy: Never`; local image IDs
are not evidence of registry-manifest digests or build provenance. They were
built on 2026-12-18, **predate the current HEAD**, and are **not tied to the
current source**. They must not be presented as current builds.

## Resource requests (estimates, not measured)

| Workload | Requests | Limits |
| --- | --- | --- |
| PostgreSQL | 100m / 128Mi | 300m / 256Mi |
| auth-service | 50m / 64Mi | 200m / 160Mi |
| users-service | 50m / 64Mi | 200m / 160Mi |
| api-gateway | 50m / 48Mi | 200m / 96Mi |
| **Total** | **250m / 304Mi** | **900m / 672Mi** |

These are estimates from typical NestJS/Node and small PostgreSQL usage, not
measurements of service usage. The namespace ResourceQuota caps the slice at
1 CPU / 768Mi of requests, 2 CPU / 1536Mi of limits and 8 pods; the LimitRange
bounds any extra container. During the manual run the Docker guest reported
5910 MiB total with 3753 MiB available before the run and 3591 MiB after
cleanup; the quota bounds this slice but does not reserve capacity.

## Offline validation

```sh
scripts/minimal-slice-validate.sh
```

It substitutes a test namespace and synthetic digest references, decodes the
YAML offline, runs the manifest validator and its self-test, checks shell/Node
syntax, runs mock tests of helper primitives and verifies that the driver
refuses live execution without invoking kubectl, exercises the driver's dry run
(which makes no cluster calls), and checks that the docs
contain no live cluster or deletion commands.

These mock tests exercise guards and cleanup helpers only. They are not a live
run and must not be reported as one.

## Automated driver status

`scripts/minimal-slice-ci.sh` is dry-run only. `--live` is **unconditionally
refused in source**: there is no environment toggle, and it stays disabled until
independent security and runtime validation exists. The whole-driver test
asserts that refusal and that kubectl is never invoked.

## Manual live evidence (2026-12-21, not automated)

A manually reviewed path ran once against the Docker Desktop cluster
(context and cluster `docker-desktop`, node `desktop-control-plane`, matching
kind cluster `desktop`). A fresh isolated namespace
`outbib-min-live-20261221221133-97888` (UID
`2757f522-8bb5-4801-8b27-0e6e7c052cd0`) was created atomically; the quota was
applied before pods; credentials were generated at runtime and sent over stdin;
the PostgreSQL data directory is `emptyDir`.

Result: gateway `/health`, synthetic register, login, profile read, profile
`PATCH` and a second profile read proving persistence all passed for a
fictional `@example.test` user. Both Prisma migrations (auth, users) completed
in-cluster. NetworkPolicy was observed enforced: migration pods were blocked
from PostgreSQL until they carried the matching app labels. Afterwards the
three stateless deployments were scaled to 0 and the namespace, PostgreSQL
database and Secret were retained; no namespace or database was deleted.

Limitations: the reused images predate HEAD and are not tied to the current
source; NATS and the auth-to-users projection were disabled and untested; AI,
emergencies, doctors, pharmacies, reminders and the frontend were excluded.
The script used for this run is intentionally **untracked** and is not part of
the publication.

## Complete paths

- `k8s/minimal-slice/namespace.yaml` - namespace template with ownership labels
- `k8s/minimal-slice/configmap.yaml` - non-secret configuration (`NATS_DISABLED=true`)
- `k8s/minimal-slice/postgres-init.yaml` - creates the two service databases
- `k8s/minimal-slice/postgres.yaml` - ephemeral PostgreSQL Deployment and Service
- `k8s/minimal-slice/auth-service.yaml` - auth Deployment and Service
- `k8s/minimal-slice/users-service.yaml` - users Deployment and Service
- `k8s/minimal-slice/api-gateway.yaml` - gateway Deployment and Service
- `k8s/minimal-slice/quota.yaml` - ResourceQuota and LimitRange
- `k8s/minimal-slice/networkpolicy.yaml` - ingress/egress default deny, DNS and narrow allows
- `k8s/minimal-slice/minimal-lib.sh` - identity, ownership, image policy and cleanup helpers
- `k8s/minimal-slice/tests/minimal-lib.test.sh` - offline primitive tests
- `k8s/minimal-slice/tests/validate-slice.cjs` - manifest validator and self-test
- `k8s/minimal-slice/tests/driver.test.sh` - whole-driver fail-closed tests
- `scripts/minimal-slice-ci.sh` - dry-run driver (live hard-disabled)
- `scripts/minimal-slice-validate.sh` - offline validation entry point
- `k8s/demo/smoke/synthetic-workflow.sh` - shared smoke workflow (`--core-only` for this slice)

## Limitations and residual risks

- The manual run's images predate HEAD and are not tied to the current source.
  No current-source image was built or validated here.
- The automated driver remains hard-disabled; there is no automated live path.
- Retaining the namespace, PostgreSQL data and Secret means repeated manual runs
  would accumulate fixtures without a retention policy. The retained database
  is `emptyDir` and is **ephemeral**: it is lost if the PostgreSQL pod is
  removed or rescheduled.
- The gateway `/health` is liveness only, not downstream readiness.
- The NATS auth-to-users projection is disabled and untested.
- NetworkPolicy was observed enforced on Docker Desktop's CNI for pod-to-pod
  traffic; enforcement is CNI-dependent. Loopback port-forward to the gateway
  worked, and there is no in-cluster ingress allow to the gateway.
- The full multi-service demo in `k8s/demo` was not deployed.
