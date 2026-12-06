# Registry Component E2E Design

**Date:** 2026-12-06
**Status:** Not implemented

## 1. Purpose

Add a Registry-owned end-to-end suite that runs the real Registry image and
Helm chart against a disposable kind cluster and a real S3-compatible object
store. It verifies the runtime contract that no current test covers: htpasswd
authentication, image push/pull through the Docker Registry v2 API, blob
persistence in S3, manifest deletion plus garbage collection, storage
redirect, and the read-only node proxy.

## 2. Why this suite exists

The Registry repository has no tests beyond a container smoke script
(`make test` builds the image and runs `contrib/ci/test.sh`), and the chart is
published without any runtime verification. The Registry is the storage
backbone for every application image on the platform: builder pushes to it and
nodes pull from it through the proxy. Its failure modes are all runtime:

- The htpasswd credentials or the S3 wiring can be broken by a chart change.
- `init-registry` must wait for object storage, create the bucket, and
  generate the htpasswd file before the registry starts.
- The on-cluster storage mode forces path style; a regression would break RustFS endpoints without wildcard DNS.
- Manifest deletion and garbage collection can remove live blobs.
- The storage `redirect` mode changes how blobs are served.
- The node proxy injects credentials and restricts methods; a regression can
  either expose the registry unauthenticated or break node pulls.

The Passport, Gateway, Controller, Database, and Storage suites each proved
exactly this class of defect; the Registry has no equivalent.

## 3. Goals

- One command (`make test-e2e`) installs the Registry chart into a disposable
  kind cluster with a pinned RustFS fixture and runs the core scenarios.
- A PR-sized core profile; extended profile on main/tag/cron.
- Every assertion crosses a real boundary: the Docker Registry v2 HTTP API,
  real image push/pull with podman, blob inspection in RustFS through rclone
  inside the registry pod, and real Kubernetes objects.
- Publication gated on the E2E result, mirroring the Passport/Gateway
  pipelines.

## 4. Non-goals

- The Storage component itself — the suite uses a single-node **RustFS**
  fixture (the same S3 implementation the Storage component ships), pinned by
  digest like the database E2E; Storage owns its own E2E.
- Registry token authentication (not used; htpasswd only).
- TLS on the registry endpoint (in-cluster HTTP behind the platform proxy).
- Multi-replica HA, performance, or upstream pull-through caching beyond the
  node proxy smoke assertions.
- The full builder push pipeline (Builder E2E is a separate suite).

## 5. Anti-goals

- Mocks for S3 or the registry HTTP API.
- A slow, flaky suite on every Registry PR.
- Printing the htpasswd file, passwords, or secret keys.
- Deleting clusters, namespaces, or buckets the run did not create.

## 6. Constraints

- The registry image is built from the current commit (`make podman-build`)
  and loaded into kind; the `python-dev:latest` init image and the RustFS
  fixture image are preloaded. The kind node cannot reach Docker Hub.
- `start-registry` forces `REGISTRY_STORAGE=s3` and translates
  `DRYCC_STORAGE_*` into `REGISTRY_STORAGE_S3_*`.
- **On-cluster storage mode is the production path.** With the chart default
  `storage.enabled: true` (and no `storageEndpoint`), `registry.envs`
  hardcodes `DRYCC_STORAGE_BUCKET=registry`,
  `DRYCC_STORAGE_ENDPOINT=http://drycc-storage:9000`,
  `DRYCC_STORAGE_PATH_STYLE="true"`, and reads the access/secret keys from a
  Secret named `storage-creds`. The E2E installs the chart in this mode with
  a RustFS fixture that provides that Service and Secret — not the external
  `storageEndpoint` mode.
- `init-registry` waits for storage, creates the bucket with rclone, and
  generates the htpasswd file from `registry-secret` credentials.
- The chart has no `values.schema`; `username`/`password` default to random
  32-character strings unless set. The E2E sets fixed values.
- `REGISTRY_STORAGE_DELETE_ENABLED` is always `true`; the daily GC CronJob
  runs `start-registry garbage-collect ... --dry-run --delete-untagged`.
- The rclone remote inside the registry pod is preconfigured by
  `init-registry`, so blob inspection uses `kubectl exec ... rclone lsf`.
- The suite runs on the shared `type: e2e` Woodpecker agent (podman, kind,
  kubectl, helm, python3, curl); the host kind/helm versions are used as-is
  and recorded, matching the Passport/Gateway preflight convention.
- English only in tracked files.

## 7. Approaches considered

| Approach | What it covers | Trade-offs | Decision |
|---|---|---|---|
| **A. Component E2E with a RustFS fixture** | Real registry image, chart, htpasswd auth, S3 persistence, GC, redirect, proxy | RustFS fixture must be pinned and preloaded | **Chosen** |
| B. Reuse the Storage component E2E | Covers the object storage stack end to end | Couples Registry's gate to Storage's pipeline; Registry-specific runtime paths (htpasswd, GC, proxy, redirect) still untested | Rejected |
| C. Static render gate only | Chart shape | Cannot prove auth, push/pull, GC, redirect, or the proxy | Rejected |

## 8. Design

### 8.1 Topology

- One kind cluster per run, `drycc-registry-e2e-<suffix>`; `E2E_REUSE=1` keeps
  a development cluster.
- `drycc-gateway`-style single namespace: `drycc-registry` holds the RustFS
  fixture, the chart release, and the echo image tooling.
- RustFS fixture: digest-pinned upstream image, fixed access/secret keys,
  ClusterIP service `drycc-storage` on 9000, preloaded into kind.
- The chart installs in its default on-cluster storage mode: no
  `storageEndpoint` overrides; `storage.enabled: true`; fixed
  `username`/`password`; `redirect: "false"` (core) / `"true"` (redirect
  scenario in extended).

### 8.2 Harness layout

```text
_tests/
  registry-e2e.sh     # orchestrator: preflight, kind, RustFS, chart, scenarios, cleanup
  e2e_lib.sh          # helpers: waits, image preloads, port-forward, diagnostics
  rustfs.yaml         # pinned RustFS Deployment + drycc-storage Service + storage-creds Secret
  values.yaml         # core chart values (fixed creds, no storage overrides)
  values-redirect.yaml# redirect: "true" override for the extended scenario
  test_e2e_lib.sh     # fake-binary unit tests for the harness
  README.md           # prerequisites, profiles, failure artifacts
```

Bash orchestration; HTTP assertions use `curl`; image push/pull uses `podman`
against a port-forwarded registry endpoint; blob inspection uses
`kubectl exec ... rclone` inside the registry pod. No Python client is needed.

### 8.3 Scenario matrix

**Core profile (PR gate)**

1. `install`
   - Start RustFS, wait Ready; build and load the registry image; install the
     chart; wait for the Deployment.
   - Assert the bucket was created by `init-registry` and the htpasswd file
     exists in the registry pod.
   - Assert unauthenticated `GET /v2/` returns 401 with a
     `WWW-Authenticate: Basic realm="basic-realm"` header.
2. `auth`
   - With the chart credentials: `GET /v2/` returns 200 `{}`.
   - With a wrong password: 401. Without credentials: 401.
3. `push-pull`
   - Port-forward the registry service; tag the pinned echo image as
     `localhost:<port>/e2e:v1` and `podman push --creds u:p --tls-verify=false`.
   - Assert `/v2/_catalog` contains `e2e`; `/v2/e2e/tags/list` contains `v1`.
   - Assert the manifest and blobs exist in RustFS via
     `kubectl exec ... rclone lsf storage:registry-e2e/docker/registry/v2/...`.
   - `podman pull` the image back and assert the digest matches the pushed
     manifest digest.
4. `persistence`
   - Delete the registry pod; wait for Ready; assert the image still pulls and
     the stored objects are unchanged.

**Extended profile (main/tag/cron)**

5. `delete-gc`
   - Push `e2e:v2` (different content, shares base layers with `v1`).
   - Delete the `v1` manifest via the HTTP DELETE API.
   - Run a real GC in the registry pod
     (`start-registry garbage-collect $DRYCC_REGISTRY_CONFIG --delete-untagged`)
     and assert the `v1` manifest is 404 and its unreferenced blobs are removed
     from RustFS while `v2` still pulls.
   - Assert the daily CronJob exists, triggers successfully via
     `kubectl create job --from=...`, and completes (its `--dry-run` mode is
     the documented safe default).
6. `redirect`
   - `helm upgrade` with `values-redirect.yaml` (`redirect: "true"`); wait for
     rollout.
   - Assert a blob `GET` returns a 307 redirect to a RustFS URL and that
     `podman pull` still works through the redirect.
   - Revert to `redirect: "false"` and assert the pull works again.
7. `proxy`
   - Assert the `drycc-registry-proxy` DaemonSet has a Ready pod.
   - From the host, `curl http://<nodeIP>:5555/v2/_catalog` returns 200
     **without credentials** (nginx injects Basic auth).
   - `POST`/`PUT` through 5555 is denied (`limit_except GET HEAD OPTIONS`).
8. `upgrade-idempotency`
   - Re-run `helm upgrade` with the same values; the secret lookup must
     preserve credentials and the registry must stay Ready with data intact.

### 8.4 Assertion rules

- Assert the Docker Registry v2 API responses, real status conditions, RustFS
  object listings, and image digests — never internal logs for pass/fail.
- Bounded condition waits; no fixed sleeps.
- Never print the htpasswd file, passwords, or secret keys.

### 8.5 Diagnostics and cleanup

- `E2E_KEEP=1` preserves the cluster; cleanup deletes only this run's cluster,
  RustFS fixture, and temporary directory.
- On failure, dump Pods, Events, registry logs, the rendered values (redacted),
  and RustFS bucket listings.

### 8.6 CI and local entry points

- New `.woodpecker/e2e-linux.yml` (`labels: type: e2e`): core on
  `pull_request`/`push`/`tag`/`cron`; extended on `push`/`tag`/`cron`;
  `depends_on: test-linux`.
- `build-linux` and `chart.yaml` gain `e2e-linux` in their `depends_on`, so
  publication waits for the E2E, matching Passport/Gateway.
- `Makefile`: `test-e2e` and `test-e2e-extended` targets.
- Local development uses `E2E_REUSE=1` and optionally `E2E_KEEP=1`.

## 9. Decisions made in this design

These are my calls, open to correction:

- **Fixture = single-node RustFS** (the same S3 implementation the Storage
  component ships), digest-pinned upstream image, exposed as the Service
  `drycc-storage` with a `storage-creds` Secret. The registry chart is
  installed in its default on-cluster storage mode (bucket `registry`,
  endpoint `http://drycc-storage:9000`, path style forced) — exactly the
  production wiring — rather than overriding `storageEndpoint`.
- Fixed `username`/`password` chart values so the auth and proxy scenarios are
  deterministic; the random-secret default path is covered implicitly because
  `common.secrets.lookup` preserves values across upgrades.
- `podman push/pull` against a port-forwarded endpoint rather than requiring
  skopeo or a Docker daemon on the runner.
- Blob inspection through `kubectl exec ... rclone` (the registry image ships
  rclone with a preconfigured remote) instead of extra S3 client tooling.
- Real GC is exercised by exec; the daily CronJob is only asserted to run in
  its documented `--dry-run` mode.
- The redirect scenario asserts both the API-level 307 and a successful pull.
- Publication gated on the E2E.

## 10. Left to the builder

- Pin the RustFS fixture image (digest-pinned upstream, matching the Storage
  component's S3 API version) and the node image version.
- Choose the exact pinned echo image for push/pull and its digest assertions.
- Decide whether `cross-namespace`-style checks or additional object-store
  consistency checks are worth extending.
- Decide runner timeouts and artifact retention.
- Decide whether a product follow-up (GC CronJob without `--dry-run`, or a
  documented GC runbook) should be filed separately.

## 11. Risks

- **RustFS fixture compatibility:** `init-registry` creates the bucket with
  rclone (`provider=Other`) and the registry S3 driver talks to RustFS; both
  are asserted by the install scenario, which is the fastest way to catch an
  S3 API gap.
- **GC is destructive:** the real GC scenario runs against a disposable
  cluster and fixture only; the daily CronJob stays `--dry-run`.
- **Registry image build time:** building from source adds minutes to every
  run; preloading the base/dependency images mitigates it.
- **kind version drift:** the host kind is authoritative and recorded, not
  pinned (matching Passport/Gateway after their CI fixes).
- **Shared e2e agent capacity:** RustFS plus the registry build is heavier than
  a pure render gate; keep extended scenarios off PRs.

## 12. Rollout

1. Harness, RustFS fixture, chart install, and the install scenario.
2. Auth and push/pull with RustFS blob verification.
3. Persistence and delete/GC.
4. Redirect, proxy, and upgrade idempotency.
5. CI pipeline, publication gating, evidence record, and design status.