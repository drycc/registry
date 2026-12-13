# Registry Component E2E Design

**Date:** 2026-12-06
**Status:** Implemented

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
- Alternative registry TLS termination, cert-manager integration, or a plaintext
  listener on another Service/port. The built-in registry is always HTTPS-only
  on `drycc-registry:5000`; the node proxy keeps its HTTP listener.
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
- The always-rendered `drycc-registry-tls` Secret contains `ca.key`, `ca.crt`,
  `tls.key`, and `tls.crt`. Helm generates both certificates for exactly 3650
  days with DNS SANs `drycc-registry`, `drycc-registry.<namespace>`,
  `drycc-registry.<namespace>.svc`, and the loopback IP SAN `127.0.0.1`.
  `common.secrets.lookup` preserves every
  field byte-for-byte on ordinary upgrades. The registry mounts only
  `tls.crt`/`tls.key`; the proxy mounts only `ca.crt` and verifies its HTTPS
  upstream. There is no TLS disable flag or HTTP fallback.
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

**Core profile (PR gate)** — `install → auth → push-pull → persistence →
upgrade-idempotency → delete-gc`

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
   - Port-forward the registry Deployment (`127.0.0.1:15000 -> 5000`; the
     `drycc-registry` Service is headless and declares no ports); tag the
     pinned echo image as `127.0.0.1:15000/e2e:v1` and
     `podman push --creds u:p --cert-dir <disposable-ca-dir> --tls-verify=true
     --digestfile ...`. The serving certificate's loopback IP SAN lets the
     client verify both CA and IP hostname without any DNS alias or
     `/etc/hosts` change.
   - Assert `/v2/_catalog` contains `e2e`; `/v2/e2e/tags/list` contains `v1`.
   - Assert the stored repository objects exist in RustFS via
     `kubectl exec ... rclone lsf storage:registry/docker/registry/v2/repositories/e2e`
     (the leading `registry/` segment is the S3 rootdirectory `main.go` sets).
   - `podman pull` the image back and assert the digest matches the pushed
     manifest digest recorded from the digest file.
4. `persistence`
   - Delete the registry pod; wait for Ready; re-establish the forward; assert
     the stored object listing is unchanged and the image still pulls with the
     same digest.
5. `upgrade-idempotency`
   - Snapshot all four `drycc-registry-tls` fields without printing them, run
     an ordinary `helm upgrade` with the same values, and snapshot them again.
   - Require `ca.key`, `ca.crt`, `tls.key`, and `tls.crt` to be byte-identical.
   - Verify the registry API with the disposable CA and pull the test image
     again after the upgrade.
6. `delete-gc`
   - Push two **distinct** images: the echo image as `e2e:v1` and a pinned
     alpine (`E2E_TEST_IMAGE_V2`, no shared layers with `v1`) as `e2e:v2`, so
     each config blob is a unique GC target.
   - Delete the `v1` manifest via the HTTP DELETE API (202); assert `v1` is
     gone from the tags list and its manifest answers 404.
   - Run a real GC in the registry pod
     (`start-registry garbage-collect $DRYCC_REGISTRY_CONFIG --delete-untagged`)
     and assert the `v1` config blob is removed from RustFS while the `v2`
     config blob remains and `v2` still pulls with an unchanged digest.
   - Assert the daily CronJob exists with its documented
     `--dry-run --delete-untagged` template and the chart-owned
     `drycc-registry` ServiceAccount exists, then run a one-off job via
     `kubectl create job --from=...` and wait for completion (see §10).

**Extended profile (main/tag/cron)** — appends `redirect` and `proxy` after
the core list; both are self-contained on a fresh cluster
(`ensure_base_install`).

7. `redirect`
   - `helm upgrade` with `values-redirect.yaml` (`redirect: "true"`), then
     replace the registry pod: the redirect value lives in `registry-secret`,
     so the pod template is unchanged and helm alone never rolls the pods.
   - Assert the server process sets `REGISTRY_STORAGE_REDIRECT_DISABLE=false`,
     then verify the redirect at byte level with `curl --resolve` (no nested
     podman, no client image, no hosts manipulation): the manifest body is
     sha256-verified inline through the manifests endpoint (a manifest digest
     is not a repository-linked blob; the blobs endpoint answers 404 for it),
     and for the config blob and every unique layer blob a fetch through the
     registry forward following the 307 (`-L --resolve
     drycc-storage:9000:127.0.0.1` via a RustFS port-forward) and a manual
     re-fetch of the asserted 307 `Location` both serve bodies whose sha256
     equals the blob digest.
   - Revert to `values.yaml`, replace the pod again, and assert the blob GET
     is 200 (no redirect; the inline bytes are sha256-verified) and the pull
     works again.
8. `proxy`
   - Assert the `drycc-registry-proxy` DaemonSet has a Ready pod.
   - Through a host port-forward to the proxy pod
     (`127.0.0.1:15555 -> 8080`; the rootless-podman host→node hostPort 5555
     return path does not deliver responses), an unauthenticated
     `GET /v2/_catalog` lists `e2e` (nginx injects Basic auth).
   - `POST`/`PUT` through the proxy are denied 403
     (`limit_except GET HEAD OPTIONS`), and the registry's own endpoint still
     answers 401 without credentials.

`upgrade-idempotency` runs against the disposable kind release and compares
only temporary, base64-encoded snapshots; it never logs private keys. Credential
preservation is additionally exercised by the `redirect` scenario's
upgrade/revert cycle.

### 8.4 Assertion rules

- Assert the Docker Registry v2 API responses, real status conditions, RustFS
  object listings, and image digests — never internal logs for pass/fail.
- Host-side registry API requests use HTTPS with the disposable `ca.crt` and
  `--resolve drycc-registry:15000:127.0.0.1`, preserving hostname verification.
  The install-time unauthenticated 401 smoke uses this host path rather than an
  in-pod `--insecure` loopback request, so the registry container needs no CA
  mount. Podman pushes/pulls use the same CA in a dedicated `--cert-dir`,
  `--tls-verify=true`, and the SAN-matching `127.0.0.1:15000` image reference,
  with no DNS alias or resolver override. No E2E HTTPS client
  disables certificate or hostname verification. The proxy listener remains
  plain HTTP on its existing port.
- Bounded condition waits; no fixed sleeps.
- Never print the htpasswd file, passwords, CA/private keys, or TLS Secret
  values. Test certificates and snapshots exist only in the disposable run.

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
  component's S3 API version). The node image is not pinned: the host kind
  is authoritative and its default node image is used as-is and recorded
  (matching the Passport/Gateway convention).
- Choose the exact pinned echo image for push/pull and its digest assertions.
- Decide whether `cross-namespace`-style checks or additional object-store
  consistency checks are worth extending.
- Decide runner timeouts and artifact retention.
- Decide whether a product follow-up (GC CronJob without `--dry-run`, or a
  documented GC runbook) should be filed separately.

Observations recorded during implementation:

- **Chart-owned GC ServiceAccount.** The daily GC CronJob and registry
  Deployment use the `drycc-registry` ServiceAccount rendered unconditionally
  by this chart. `verify_gc_cronjob` asserts that account exists before running
  the one-off job; the harness does not scaffold an account owned by another
  component.
- **CronJob `--dry-run` product observation.** The daily CronJob runs
  `garbage-collect ${DRYCC_REGISTRY_CONFIG} --dry-run --delete-untagged`, so
  scheduled GC only reports what it would reclaim and never deletes
  anything; real reclamation requires a manual non-dry-run GC. The suite
  asserts this documented dry-run default and exercises real GC only via
  exec on the disposable cluster. Whether to ship a non-dry-run CronJob or
  a documented GC runbook remains a separate product decision (the
  follow-up item above); no product change was made in this delivery.

## 11. TLS maintenance windows

Ordinary upgrades preserve `drycc-registry-tls`; they must never delete it or
rotate certificates as a side effect.

**One-time HTTP-to-HTTPS migration.** Upgrading a release that previously used
plaintext requires a scheduled maintenance window. Registry pushes/pulls and
proxy traffic can fail while the registry and proxy roll onto the new protocol.
Upgrade with the reviewed chart and existing release values, then coordinate
both rollouts and wait for them before resuming clients:

```bash
helm upgrade registry charts/registry -n drycc-registry --reuse-values
kubectl -n drycc-registry rollout restart deployment/drycc-registry daemonset/drycc-registry-proxy
kubectl -n drycc-registry rollout status deployment/drycc-registry --timeout=300s
kubectl -n drycc-registry rollout status daemonset/drycc-registry-proxy --timeout=300s
```

There is no supported plaintext fallback on port 5000. The proxy's own HTTP
listener and read-only method restrictions do not change.

**Full CA and serving-certificate rotation.** Rotation is a separate, explicit
maintenance-window operation, never a normal upgrade. Delete the whole Secret,
recreate it with an upgrade, and restart both workloads together so neither
keeps using the old mounted material:

```bash
kubectl -n drycc-registry delete secret drycc-registry-tls
helm upgrade registry charts/registry -n drycc-registry --reuse-values
kubectl -n drycc-registry rollout restart deployment/drycc-registry daemonset/drycc-registry-proxy
kubectl -n drycc-registry rollout status deployment/drycc-registry --timeout=300s
kubectl -n drycc-registry rollout status daemonset/drycc-registry-proxy --timeout=300s
```

Re-run or restart every CA consumer, including builder-created gateway Jobs,
so they fetch the new `ca.crt` before pulling. Never print the deleted or newly
created Secret values during either procedure.

## 12. Risks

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

## 13. Rollout

Delivered in this order, each step verified before the next:

1. Harness, RustFS fixture, chart install, and the `install` scenario.
2. `auth` and `push-pull` with RustFS blob verification.
3. `persistence`, `upgrade-idempotency`, then `delete-gc`, completing the core
   profile: `install → auth → push-pull → persistence → upgrade-idempotency →
   delete-gc`.
4. Extended profile: `redirect`, then `proxy` (appended after the core list).
5. CI pipeline, publication gating, evidence record, and design status.