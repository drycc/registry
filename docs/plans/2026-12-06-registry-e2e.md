# Registry Component E2E Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a Registry-owned kind E2E suite that installs the real chart against a pinned RustFS fixture and verifies htpasswd auth, image push/pull, S3 blob persistence, delete/GC, storage redirect, and the read-only node proxy.

**Architecture:** Bash orchestrator + shared library mirroring the Passport/Gateway harness conventions, a pinned RustFS fixture, and podman push/pull against a port-forwarded registry endpoint. Fake-binary unit tests lock in preflight, cleanup, and version-acceptance behavior.

**Tech Stack:** Bash, podman, kind, kubectl, Helm, RustFS, rclone (inside the registry image), curl, Woodpecker.

**Spec:** `docs/specs/2026-12-06-registry-e2e-design.md`

## Global Constraints

- Repository: `../registry`. Build the registry image from the current commit with `make podman-build` and a unique tag; load it into kind.
- The kind node cannot reach Docker Hub: preload the registry image, the `python-dev:latest` init image, and the RustFS fixture image.
- The host kind/helm are authoritative and recorded, never pinned (Passport/Gateway convention). Helm v3 and v4 are accepted.
- The chart installs into the fixed namespace `drycc-registry`; `_tests`
  manifests hardcode it.
- **The chart is installed in its default on-cluster storage mode**: no
  `storageEndpoint` overrides; the helper hardcodes bucket `registry`,
  endpoint `http://drycc-storage:9000`, and `DRYCC_STORAGE_PATH_STYLE="true"`,
  reading the access/secret keys from a Secret named `storage-creds`. The
  fixture provides that Service and Secret.
- The RustFS fixture image is digest-pinned upstream (matching the database
  E2E precedent): `docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`.
- Never print the htpasswd file, passwords, or secret keys.
- Unique kind cluster, image tag, and temp directory per run; cleanup deletes only this run's resources.
- English only in tracked files.

## Review Focus

- **Auth bypass:** unauthenticated and wrong-password requests must return 401 with the `basic-realm` challenge; a test must cover both.
- **Objects exist but images do not pull:** push/pull must compare the pulled manifest digest against the pushed digest, not just an HTTP 200.
- **GC deletes live data:** after delete+GC, the surviving tag must still pull and its blobs must remain in RustFS; the deleted tag must be 404 with its unreferenced blobs gone.
- **Run deletes foreign resources:** cleanup and preflight never blanket-delete clusters, namespaces, or buckets; covered by fake-binary tests.
- **Tool version drift:** the host kind/helm are used as-is and recorded; a different kind version must not fail preflight (the CI agent runs kind v0.33.0/helm v3.22.1).

---

### Task 1: Harness skeleton, preflight, and RustFS fixture

**Files:**
- Create: `_tests/registry-e2e.sh`, `_tests/e2e_lib.sh`, `_tests/test_e2e_lib.sh`, `_tests/rustfs.yaml`, `_tests/values.yaml`, `_tests/README.md`
- Modify: `Makefile` (`test-e2e`, `test-e2e-extended`)

**Interfaces:**
- `e2e_cluster_name` (`drycc-registry-e2e-dev` on reuse, otherwise unique), `require_cmd`, `wait_for`, `setup_kind` (host kind/helm authoritative, recorded; podman provider forced; helm v3/v4 accepted), `cleanup` (only the run's cluster; preserves an inherited `KUBECONFIG` outside `$E2E_TMP`), `install_storage_fixture`, `dump_diagnostics`.
- `PROFILE=core|extended`, `E2E_REUSE`, `E2E_KEEP`, `E2E_ONLY`.
- `rustfs.yaml`: digest-pinned RustFS Deployment (`server /data --address=:9000`, `RUSTFS_ACCESS_KEY`/`RUSTFS_SECRET_KEY` env, emptyDir data, readiness probe), Service **`drycc-storage`** on 9000, and Secret **`storage-creds`** (`accesskey`/`secretkey`) — all in namespace `drycc-registry`.

- [ ] **Step 1: Write the failing fake-binary tests**

Cover: missing-tool failure; host kind/helm versions accepted and recorded (e.g. kind v0.33.0, helm v3.22.1); cleanup preserves an inherited `KUBECONFIG` outside `$E2E_TMP` and removes only the run-owned one; no blanket `kind delete clusters`.

- [ ] **Step 2: Implement the library and skeleton, run green**

- [ ] **Step 3: Verify syntax and run the preflight live**

`bash -n _tests/*.sh`, ShellCheck; `PROFILE=core E2E_ONLY=smoke _tests/gateway-e2e.sh`-style live preflight creates and cleans up a cluster (register a temporary `smoke` scenario or skip scenarios).

- [ ] **Step 4: Commit**

`test(registry): add e2e harness skeleton`.

---

### Task 2: Chart install and the install scenario

**Files:**
- Modify: `_tests/e2e_lib.sh` (`build_and_load`, `install_chart`, `wait_registry_ready`, `registry_pod_exec`)
- Modify: `_tests/registry-e2e.sh` (register `install`)

**Interfaces:**
- `build_and_load`: `make podman-build` with a unique tag, `podman save` + `kind load image-archive` with retries; preload `python-dev:latest` and the RustFS image; assert all `repository:tag`s with `crictl images`.
- `install_chart`: `helm upgrade --install registry charts/registry -n drycc-registry --create-namespace -f _tests/values.yaml` with `imageTag=$VERSION` — **no storage overrides** (the chart defaults select the on-cluster storage mode).
- `scenario_install`: RustFS Ready → chart install → Deployment Ready → bucket `registry` exists (`kubectl exec ... rclone lsd storage:registry`) → htpasswd exists in the pod → unauthenticated `GET /v2/` returns 401 with `Basic realm="basic-realm"`.

- [ ] **Step 1: Write the failing `install` assertions; confirm RED before install exists**
- [ ] **Step 2: Implement the helpers**
- [ ] **Step 3: Run live: `PROFILE=core E2E_ONLY=install _tests/registry-e2e.sh`; expect PASS**
- [ ] **Step 4: Commit**

`test(registry): install registry against rustfs`.

---

### Task 3: Auth scenario

**Files:**
- Modify: `_tests/registry-e2e.sh` (register `auth`)
- Modify: `_tests/e2e_lib.sh` (`registry_credentials`, `port_forward_registry`, `restart_port_forward`)

**Interfaces:**
- `registry_credentials`: reads `username`/`password` from `registry-secret` (never printed).
- `auth`: without credentials `GET /v2/` → 401; wrong password → 401; correct credentials → 200 `{}`; `WWW-Authenticate` header contains `Basic realm="basic-realm"` on the 401.

- [ ] **Step 1: Failing assertions (RED before the scenario exists)**
- [ ] **Step 2: Implement**
- [ ] **Step 3: Live run: `PROFILE=core E2E_ONLY=auth`; expect PASS**
- [ ] **Step 4: Commit**

`test(registry): verify htpasswd auth`.

---

### Task 4: Push/pull with RustFS blob verification

**Files:**
- Modify: `_tests/e2e_lib.sh` (`push_test_image`, `registry_catalog_has`, `registry_path_exists`)
- Modify: `_tests/registry-e2e.sh` (register `push-pull`, `persistence`)

**Interfaces:**
- `push_test_image`: pull the pinned echo image, retag `127.0.0.1:<port>/e2e:v1`, record the pushed manifest digest, `podman push --creds u:p --tls-verify=false` through the port-forward.
- `registry_path_exists <prefix>`: `kubectl exec deploy/drycc-registry -- rclone lsf storage:registry/<prefix>`.
- `push-pull`: catalog contains `e2e`; tags list `v1`; blobs exist under `docker/registry/v2/repositories/e2e`; `podman pull` back; pulled digest == pushed digest.
- `persistence`: delete the registry pod, wait Ready, pull again, stored objects unchanged.

- [ ] **Step 1: Failing assertions (RED)**
- [ ] **Step 2: Implement**
- [ ] **Step 3: Live run: `PROFILE=core E2E_ONLY=push-pull` then `E2E_ONLY=persistence`; expect PASS**
- [ ] **Step 4: Commit**

`test(registry): push pull and verify s3 persistence`.

---

### Task 5: Delete and garbage collection

**Files:**
- Modify: `_tests/registry-e2e.sh` (register `delete-gc`)
- Modify: `_tests/e2e_lib.sh` (`run_real_gc`, `registry_delete_manifest`)

**Interfaces:**
- `registry_delete_manifest`: HTTP DELETE of the `v1` manifest by digest with credentials.
- `run_real_gc`: `kubectl exec ... start-registry garbage-collect $DRYCC_REGISTRY_CONFIG --delete-untagged`.
- `delete-gc`: push `v2`; delete `v1`; assert `v1` manifest 404; run real GC; assert unreferenced blobs removed from RustFS (`rclone lsf` blob count drops / specific blob gone) and `v2` still pulls; assert the daily CronJob exists and a `kubectl create job --from` run completes.

- [ ] **Step 1: Failing assertions (RED)**
- [ ] **Step 2: Implement**
- [ ] **Step 3: Live run: `PROFILE=core E2E_ONLY=delete-gc`; expect PASS**
- [ ] **Step 4: Commit**

`test(registry): verify manifest delete and garbage collection`.

---

### Task 6: Extended redirect and proxy scenarios

**Files:**
- Create: `_tests/values-redirect.yaml`
- Modify: `_tests/e2e_lib.sh` (`upgrade_chart`, `node_ip`, `port_forward_proxy`)
- Modify: `_tests/registry-e2e.sh` (register `redirect`, `proxy`)

**Interfaces:**
- `values-redirect.yaml`: same values with `redirect: "true"`.
- `redirect`: `helm upgrade -f values-redirect.yaml` → wait rollout → assert `REGISTRY_STORAGE_REDIRECT_DISABLE=false` in the pod env → a blob GET through the port-forward returns 307 with a RustFS `Location` → `podman pull` still works → revert to `values.yaml` and pull again.
- `proxy`: DaemonSet `drycc-registry-proxy` has a Ready pod; `curl http://<nodeIP>:5555/v2/_catalog` returns 200 without credentials; `POST`/`PUT` to 5555 returns 403; the registry endpoint on 5000 still requires auth.

- [ ] **Step 1: Failing assertions (RED)**
- [ ] **Step 2: Implement**
- [ ] **Step 3: Live run: `PROFILE=extended E2E_ONLY=redirect` and `E2E_ONLY=proxy`; expect PASS**
- [ ] **Step 4: Commit**

`test(registry): verify storage redirect and node proxy`.

---

### Task 7: CI pipeline and publication gating

**Files:**
- Create: `.woodpecker/e2e-linux.yml`
- Modify: `.woodpecker/build-linux.yml` and `.woodpecker/chart.yaml` (`depends_on` gains `e2e-linux`)
- Modify: `_tests/README.md` (CI profiles, agent prerequisites)

**Interfaces:**
- `labels: type: e2e`; `e2e-smoke` core on `pull_request`/`push`/`tag`/`cron`; `e2e-extended` on `push`/`tag`/`cron`; `depends_on: test-linux`; no publish credentials.

- [ ] **Step 1: Write the pipeline; validate YAML and resolve every `depends_on` name**
- [ ] **Step 2: Update the README**
- [ ] **Step 3: Commit**

`ci(registry): gate publication on e2e`.

---

### Task 8: Full verification and status

**Files:**
- Modify: `docs/specs/2026-12-06-registry-e2e-design.md` (status)
- Modify: `_tests/README.md` (evidence record)

- [ ] **Step 1: Run `PROFILE=core` and `PROFILE=extended` on the current HEAD; both must PASS**
- [ ] **Step 2: Record evidence: date, commit, kind/node, RustFS image, scenario durations, commands**
- [ ] **Step 3: Set the design status to `Implemented` only if both profiles pass; otherwise `Partially implemented` with the gaps**
- [ ] **Step 4: Commit**

`docs(registry): record e2e verification`.