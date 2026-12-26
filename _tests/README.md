# Registry tests

## E2E harness (kind)

`registry-e2e.sh` is the component E2E orchestrator; `e2e_lib.sh` holds the
shared helpers (`log`, `warn`, `fail`, `require_cmd`, `wait_for`,
`e2e_cluster_name`, `setup_kind`, `cleanup`, `dump_diagnostics`,
`kind_load_image`, `install_storage_fixture`, `build_and_load`,
`install_chart`, `wait_registry_ready`, `registry_pod_exec`,
`registry_unauthenticated_401`, `registry_credentials`, `registry_tls_ca`,
`registry_image_client_config`, `registry_podman`, `registry_tls_snapshot`,
`e2e_curl`, `port_forward_registry`,
`stop_port_forward`, `restart_port_forward`, `assert_v2_status`,
`push_test_image`, `pull_test_image`,
`registry_catalog_has`, `registry_tag_has`, `registry_path_exists`,
`registry_path_listing`, `push_test_image_v2`, `pull_test_image_v2`,
`registry_blob_path`, `registry_path_absent`,
`registry_manifest_config_digest`, `registry_manifest_status`,
`registry_delete_manifest`, `registry_tag_absent`, `run_real_gc`,
`verify_gc_cronjob`, `ensure_base_install`, `upgrade_chart`,
`replace_registry_pod`, `registry_storage_redirect_disable`,
`registry_blob_headers`, `port_forward_storage`,
`stop_port_forward_storage`, `registry_manifest_blob_digests`,
`fetch_blob_verified`, `registry_redirect_location`,
`verify_redirected_blob`, `port_forward_proxy`,
`stop_port_forward_proxy`, `proxy_catalog_has`, and
`proxy_write_status`), mirroring the Passport/Gateway harness
conventions.

The core scenario registry holds `install`, `auth`, `push-pull`,
`persistence`, `upgrade-idempotency`, and `delete-gc`. The extended profile
adds `redirect` and `proxy` (after the core list).

`install`: build and preload the images,
install the RustFS storage fixture and the registry chart in its default
on-cluster storage mode, then assert the install contract with bounded
waits — the registry Deployment is Ready, the `registry` bucket exists
(created by `init-registry`, checked with
`/opt/drycc/rclone/bin/rclone lsd storage:registry` — the absolute path is
required because `install-stack` adds rclone to PATH only for the image
entrypoint, while `kubectl exec` sees the image ENV PATH),
the htpasswd file exists and is non-empty in the pod (presence only; its
contents and the password are never printed), and an unauthenticated
host-side HTTPS `GET /v2/` returns 401 with `WWW-Authenticate: Basic
realm="basic-realm"`. The install smoke establishes the registry forward and
uses the same disposable CA and `drycc-registry` DNS SAN verification as the
other host requests, so the registry container continues to mount only its
serving keypair and no E2E client uses `--insecure`.

`auth`: verify the htpasswd Basic challenge end-to-end from the host
through a `kubectl port-forward` of the registry Deployment
(`127.0.0.1:15000 -> 5000`). `registry_credentials` reads the
`username`/`password` from the chart's `registry-secret` in
`drycc-registry` (base64-decoded, never printed; fails loudly when the
Secret is unreadable or either value is empty). The forward targets the
Deployment because the `drycc-registry` Service is headless and declares
no ports, so a service forward cannot resolve a service port.
`registry_tls_ca` copies only `ca.crt` from the disposable
`drycc-registry-tls` Secret into `$E2E_TMP` without printing it. `e2e_curl`
uses that CA and `--resolve drycc-registry:15000:127.0.0.1`, so requests to
`https://drycc-registry:15000/v2/` retain both chain and hostname verification.
`port_forward_registry` records the forward PID (stopped by `cleanup` and
re-established by `restart_port_forward`) and waits until `/v2/` answers
with any HTTP status. Three assertions follow, each capturing response
headers with `e2e_curl -sS -D - -o /dev/null` and failing with the
expected/actual code and headers (never the request credential):

- unauthenticated `GET /v2/` → **401** with `WWW-Authenticate: Basic
  realm="basic-realm"` (case-insensitive header match; Go canonicalizes
  the header to `Www-Authenticate` on the wire);
- `GET /v2/` with a **wrong password** → **401**;
- `GET /v2/` with the **registry-secret credentials** → **200** and body
  `{}` (the empty JSON object; a trailing newline is tolerated).

`auth` runs after `install` in the core profile and depends on the chart
being installed; `E2E_ONLY=auth` therefore requires an already-installed
(reused) cluster.

`push-pull`: push and pull a real image through the same host forward and
verify the storage backend. `push_test_image` pulls the tag-pinned
`E2E_TEST_IMAGE` (default `docker.io/hashicorp/http-echo:0.2.3`, the
Gateway E2E image) on the host with the exists-or-pull convention, retags
it to `127.0.0.1:15000/e2e:v1`, and pushes with
`podman push --creds <registry-secret credentials> --cert-dir
<tmp>/registry-image-client-certs --tls-verify=true --digestfile
<tmp>/registry-pushed-digest` (the credentials are never printed).
`registry_image_client_config` copies the disposable CA into that dedicated
certificate directory. The serving certificate has DNS SANs plus a loopback IP
SAN, so the image client connects directly to `127.0.0.1:15000` with CA and IP
hostname verification; no `HOSTALIASES`, cgo resolver override, or `/etc/hosts`
change is needed. The pushed manifest digest is recorded from the digest file
into `REGISTRY_PUSHED_DIGEST`. The
digest file — not a local `podman inspect` — is authoritative: podman can
recompress blobs on push, so the local image's `.Digest` may differ from the
manifest the registry actually stores (verified against the stored revision
link). Four assertions follow:

- `GET /v2/_catalog` (authenticated) lists `e2e` — exact JSON membership
  via `registry_catalog_has`, never a substring match;
- `GET /v2/e2e/tags/list` contains `v1` (`registry_tag_has`; a null `tags`
  field matches nothing);
- stored objects exist under
  `registry/docker/registry/v2/repositories/e2e` in the RustFS bucket,
  listed with
  `/opt/drycc/rclone/bin/rclone lsf storage:registry/<prefix>`
  (`registry_path_exists`; the absolute path is required for the same
  reason as the install bucket assertion, and `lsf` exits 0 with empty
  output for an absent prefix, so existence means a non-empty listing).
  The leading `registry/` segment is the S3 rootdirectory `main.go` sets
  (`REGISTRY_STORAGE_S3_ROOTDIRECTORY="/registry"`), ahead of the standard
  distribution `docker/registry/v2` layout;
- `podman pull --creds ... --cert-dir <tmp>/registry-image-client-certs
  --tls-verify=true 127.0.0.1:15000/e2e:v1` succeeds with the same CA and IP
  hostname verification, and the pulled manifest digest equals the pushed one
  (`pull_test_image`). Thus both the chain and loopback IP SAN are authenticated
  for the real image pull; no independent curl assertion is needed to
  compensate for an unverified image client.

`persistence`: prove the pushed image survives a registry pod replacement
(the RustFS fixture keeps its data; only the registry pod is disposable).
The scenario captures the sorted recursive object listing under
`registry/docker/registry/v2/repositories/e2e` (`registry_path_listing`,
`rclone lsf --recursive`), deletes the registry pod
(`kubectl delete pod -l app=drycc-registry`), waits for the Deployment
rollout plus a bounded pod-level Ready wait (rollout status can briefly
report the stale pre-deletion status), re-establishes the port-forward
(`restart_port_forward` — the old tunnel died with the pod), and asserts
the listing is unchanged and the image pulls back with the same manifest
digest. When run alone on a reused cluster (`E2E_ONLY=persistence`) it
pushes the test image first if this process has no recorded digest.

`upgrade-idempotency`: prove an ordinary chart upgrade preserves TLS material.
The scenario is self-contained through `ensure_base_install`, snapshots
`ca.key`, `ca.crt`, `tls.key`, and `tls.crt` into mode-0600 files under the
disposable `$E2E_TMP`, upgrades with the same values, and compares all four
fields byte-for-byte without printing them. It then makes a CA-verified HTTPS
API request and pulls the test image again. The temporary snapshots and test
certificates are removed with the kind cluster and run directory.

`delete-gc`: verify manifest deletion and real garbage collection with two
**distinct** images (not two tags of one image), so the GC assertion is
concrete. It pushes the echo image as `e2e:v1` (`push_test_image`) and a
pinned small alpine (`E2E_TEST_IMAGE_V2`, default
`docker.io/library/alpine:3.20`, no shared layers with the echo image) as
`e2e:v2` (`push_test_image_v2`), each recording its pushed manifest digest
via `podman push --digestfile`. It then reads each stored manifest's config
blob digest (`registry_manifest_config_digest`, `.config.digest` parsed as
JSON) and asserts the two differ, so each config blob is a unique GC target.
The blob's storage object path is
`registry/docker/registry/v2/blobs/sha256/<first2>/<full-hex>/data`
(`registry_blob_path`); both must exist before the delete
(`registry_path_exists`). The scenario then:

- DELETEs the `v1` manifest by digest through the forward
  (`registry_delete_manifest`, `curl -X DELETE` with the registry-secret
  credentials and an OCI+Docker manifest `Accept` header; accepts only
  **202**), and asserts `v1` is gone from the tags list
  (`registry_tag_absent`, exact JSON non-membership) and its manifest
  answers **404** (`registry_manifest_status`);
- runs the **real** garbage collection in the pod (`run_real_gc`):
  `kubectl exec deploy/drycc-registry -- env PATH=/opt/drycc/rclone/bin:$PATH
  /bin/start-registry garbage-collect $DRYCC_REGISTRY_CONFIG
  --delete-untagged`. The config path is read from the pod env
  (`printenv DRYCC_REGISTRY_CONFIG`). Going through `start-registry`
  (main.go) is required: it translates the `DRYCC_STORAGE_*` env into the S3
  driver env so the GC targets the RustFS bucket, not the filesystem config.
  `start-registry` re-runs `init-registry`, which calls `rclone`/`htpasswd`
  by name; `kubectl exec` sees the image ENV PATH (not the install-stack
  entrypoint PATH), so the rclone bin dir is prepended to the pod PATH for
  this invocation. The GC rewrites storage and must exit 0;
- asserts the `v1` config blob is **gone** (`registry_path_absent` — rclone
  must succeed AND list nothing, so a storage outage is never mistaken for a
  successful GC) while the `v2` config blob **remains**
  (`registry_path_exists`), and that `v2` still pulls with an unchanged
  digest (`pull_test_image_v2`);
- asserts the daily CronJob `drycc-registry-cronjob-daily` exists and its
  template carries the documented
  `garbage-collect ${DRYCC_REGISTRY_CONFIG} --dry-run --delete-untagged`
  command. The check captures `kubectl get cronjob -o yaml` and matches the
  individual `garbage-collect` / `--dry-run` / `--delete-untagged` tokens
  rather than one contiguous string: kubectl's YAML re-marshaling can fold the
  multi-line GC script across output lines (folding breaks only at spaces,
  never within a token), and capturing first keeps a kubectl failure from being
  masked under `pipefail`. It then runs a one-off job from it
  (`kubectl create job --from=cronjob/drycc-registry-cronjob-daily
  registry-e2e-gc-check`), waits for completion, and deletes the job
  (`verify_gc_cronjob`). The CronJob and registry Deployment both use the
  chart-owned `drycc-registry` ServiceAccount; the harness asserts that account
  exists before the job run rather than scaffolding an account owned by another
  component. The job is always deleted, even if the wait fails.

`push-pull`, `persistence`, and `delete-gc` run after `auth` in the core
profile and depend on the chart being installed; `E2E_ONLY=push-pull` /
`E2E_ONLY=persistence` / `E2E_ONLY=delete-gc` therefore require an
already-installed (reused) cluster. `delete-gc` pushes both images itself,
so it is self-contained on a reused cluster. `upgrade-idempotency` calls
`ensure_base_install`, so it also works on a fresh cluster.

### Extended scenarios (`PROFILE=extended`)

The extended profile appends `redirect` and `proxy` after the core list.
Both are **self-contained on a fresh cluster**: each calls
`ensure_base_install`, which reuses the registry release when it already
exists (a reused cluster or an earlier scenario in the same run) and
otherwise runs the full install path (`build_and_load`,
`install_storage_fixture`, `install_chart`, `wait_registry_ready`). So
`E2E_ONLY=redirect` / `E2E_ONLY=proxy` work without a pre-installed cluster.

`redirect`: prove the S3 storage redirect end-to-end. After ensuring the
base install and pushing `e2e:v1`, it upgrades the chart with
`_tests/values-redirect.yaml` (identical to `values.yaml` except
`redirect: "true"`) via `upgrade_chart` (which keeps the installed
`imageTag` — from `VERSION`, or derived from the live Deployment image on a
reused cluster — and the preloaded `IfNotPresent` policy). The redirect
value is stored in `registry-secret/redirect`, so the Deployment pod
template is unchanged and `helm upgrade` alone never rolls the pods;
`replace_registry_pod` deletes the registry pod and waits for the
replacement (the `secretKeyRef` env is resolved at pod start), then
re-establishes the forward. Assertions:

- the registry **server process** sets `REGISTRY_STORAGE_REDIRECT_DISABLE=false`.
  `main.go` sets this at runtime via `os.Setenv` (translating
  `DRYCC_REGISTRY_REDIRECT`), so it lives in the `start-registry`/`registry`
  process environment, **not** the container env a `kubectl exec … printenv`
  sees (the container is `init-stack` → `tini` → `start-registry`).
  `registry_storage_redirect_disable` reads it from `/proc/<pid>/environ`;
- the stored v1 manifest is fetched through the forward (credentials,
  OCI+Docker `Accept`) and its **config blob digest and unique layer blob
  digests** are parsed with `python3` stdlib JSON
  (`registry_manifest_blob_digests`; every digest must be `sha256`);
- the **manifest body itself** is sha256-verified inline through the
  manifests endpoint (`fetch_blob_verified` against the pushed digest):
  manifests never redirect, and a manifest digest is **not** a
  repository-linked blob — `GET /v2/e2e/blobs/<manifest-digest>` answers
  **404 BLOB_UNKNOWN** (verified live against the distribution 3.1.2
  server), so the manifest's own endpoint is the correct byte source;
- **byte-level redirect verification with `curl --resolve`** — no nested
  podman, no client image, no hosts manipulation. The RustFS fixture Service
  is forwarded to the host loopback (`port_forward_storage`,
  `127.0.0.1:9000`), and for the **config blob** and **every unique layer
  blob**, `verify_redirected_blob` proves twice that the exact bytes are
  served:
  1. a fetch through the registry forward
     (`GET /v2/e2e/blobs/<digest>`, credentials) with
     `-L --resolve drycc-storage:9000:127.0.0.1` follows the live 307 to the
     forwarded RustFS endpoint; the final response must be **200** and the
     body's `sha256` (`sha256sum`) must equal the blob digest
     (`fetch_blob_verified`);
  2. the manual redirect path: `registry_redirect_location` asserts the
     blob GET answers **307** with a `Location` pointing at the RustFS
     endpoint (`drycc-storage:9000`), then the `Location` URL is re-fetched
     with `curl --resolve drycc-storage:9000:127.0.0.1` (no registry
     credential is sent to the storage target) — again **200** and the same
     `sha256` match.

  `--resolve` maps the in-cluster `drycc-storage` name to the host loopback
  for curl only (no root, no `/etc/hosts` edit) while keeping
  `Host: drycc-storage:9000`, so the presigned `Location`'s RustFS signature
  still validates. This replaces the former host-network podman pull
  container, which was environment-fragile on CI (nested podman/userns
  keyring quota); a 200 alone never proved the bytes, the sha256 comparison
  does.

It then reverts with `upgrade_chart _tests/values.yaml`, replaces the pod
again, and asserts `REGISTRY_STORAGE_REDIRECT_DISABLE=true`, the blob GET
is **200** (no redirect — the registry serves the bytes inline,
sha256-verified with `fetch_blob_verified`), and the image still pulls
(`pull_test_image`, ordinary host podman).

`proxy`: prove the node registry-proxy DaemonSet. After ensuring the base
install and pushing `e2e:v1`, it waits for `daemonset/drycc-registry-proxy`
to roll out and a pod to become Ready, then reaches the proxy nginx through a
host port-forward (`port_forward_proxy`, `127.0.0.1:15555 -> 8080`,
`REGISTRY_PROXY_BASE=http://127.0.0.1:15555`). The chart exposes the proxy via
hostPort `5555` on the node, and in principle the host could reach
`http://<nodeIP>:5555` directly; under rootless podman, however, the
host→node hostPort DNAT return path does not deliver the response (verified:
node-local `127.0.0.1:5555` and node→`podIP:8080` both answer 200, while the
host curl to `nodeIP:5555` gets `Empty reply from server`). The port-forward to
the DaemonSet pod is the portable, root-free path that exercises the identical
nginx behavior. The proxy mounts only `ca.crt`, uses an HTTPS upstream with
`proxy_ssl_verify on`, and verifies the `drycc-registry` service hostname;
its own listener remains HTTP. Through the proxy:

- an **unauthenticated** `GET /v2/_catalog` lists `e2e`
  (`proxy_catalog_has`, exact JSON membership) — the proxy nginx injects the
  registry-secret `Authorization: Basic …` header, so no client credential
  is sent;
- `POST` and `PUT` to `/v2/e2e/blobs/uploads/` are **denied (403)**
  (`proxy_write_status`) — nginx `limit_except GET HEAD OPTIONS { deny all; }`
  rejects writes before they reach the registry;
- the registry's **own** endpoint (the `15000` forward) still requires auth:
  unauthenticated `GET /v2/` answers **401** (`assert_v2_status 401`).

### Build, preload, and chart install

`build_and_load` runs `make podman-build` with a unique per-run
`VERSION=e2e-<git short sha>-<epoch>` (overridable via the environment) and
`DRYCC_REGISTRY=$DEV_REGISTRY`, so the built image reference matches
the `imageRegistry` passed to the chart. `CODENAME` (required; Woodpecker
injects it) selects the base image tag. It then preloads three images into
the run's kind cluster via `kind_load_image`: the built `registry:$VERSION`,
the `$DEV_REGISTRY/drycc/python-dev:latest` init-container image, and the
digest-pinned RustFS fixture image. Every `repository:tag` is asserted
with `crictl images` inside the run's own control-plane container
(`podman exec <cluster>-control-plane crictl images`), so no pod depends
on in-cluster registry egress.

`install_chart` runs `helm dependency build charts/registry` first (the
chart depends on `common ~1.1.6` from `oci://registry.drycc.dev/drycc/charts`;
the generated `Chart.lock` and `charts/*/charts/` are gitignored, matching
the Controller/Passport convention), then:

```bash
helm upgrade --install registry charts/registry \
  -n drycc-registry --create-namespace \
  -f _tests/values.yaml \
  --set imageRegistry=$DEV_REGISTRY \
  --set imageTag=$VERSION --set imagePullPolicy=IfNotPresent
```

Images are preloaded, so the pull policy is `IfNotPresent`, never
`Always`. No storage overrides are passed: the chart default on-cluster
mode is the production path.

### Storage fixture (RustFS) and the chart's on-cluster storage mode

The registry chart has two storage modes (`charts/registry/templates/_helper.tpl`,
`registry.envs`):

- `storageEndpoint` set: external S3, credentials from `registry-secret`.
- otherwise, with `storage.enabled: true` (the chart default): **on-cluster
  mode** — `DRYCC_STORAGE_BUCKET=registry`,
  `DRYCC_STORAGE_ENDPOINT=http://drycc-storage:9000`,
  `DRYCC_STORAGE_ACCESSKEY`/`SECRETKEY` from a Secret named `storage-creds`
  (keys `accesskey`/`secretkey`), `DRYCC_STORAGE_PATH_STYLE="true"`
  (hardcoded).

The Workflow umbrella chart sets no registry storage overrides, so
production uses the on-cluster mode backed by the Storage component's
RustFS server. The E2E suite exercises exactly that path:
`_tests/values.yaml` carries **no storage overrides**, and
`_tests/rustfs.yaml` provides the Service and Secret the chart expects:

- `Service/drycc-storage` on port 9000 in the fixed `drycc-registry`
  namespace (the chart helper hardcodes `http://drycc-storage:9000`, so
  the name is fixed by the chart, not by the harness).
- `Secret/storage-creds` with `accesskey: e2e-access-key` and a fixed
  strong `secretkey`; the RustFS container reads the same values through
  `RUSTFS_ACCESS_KEY`/`RUSTFS_SECRET_KEY` `secretKeyRef`s, so the served
  credentials can never drift from what the chart consumes.
- A single-replica `Deployment/drycc-storage` running
  `rustfs server /data --address=:9000` on a disposable `emptyDir`, with
  an HTTP readiness probe on `/health/ready:9000` (verified against the
  pinned image; Database E2E precedent).

The fixture image is RustFS, pinned by digest in `e2e_lib.sh`
(`RUSTFS_IMAGE`):
`docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`
(Database E2E precedent). MinIO's former public repositories no longer
allow anonymous manifest reads; RustFS provides the S3 core API the
registry's S3 storage driver needs. The Deployment references the tag
only: `podman save` rewrites the manifest, so a digest-pinned reference
can never resolve from a preloaded archive. `install_storage_fixture`
pulls the digest-pinned reference (verifying the pinned content), re-tags
it, saves a docker-archive, and loads it with `kind load image-archive`
so the fixture never depends on in-cluster registry egress.

The registry bucket is **not** pre-created by the fixture: the registry
image's `init-registry` creates it at startup (`rclone mkdir`), and later
scenarios assert that behavior.

### Prerequisites

- `podman`, `kind`, `kubectl`, `helm`, `python3`, and `curl` on `PATH`.
  The host kind is authoritative (Controller/Database convention): any
  valid version is used as-is and recorded, not pinned. Helm v3 and v4
  both run the chart commands; the CI e2e agent currently provides
  kind v0.33.0 and helm v3.22.1. `setup_kind` records the tool versions
  and fails loudly when a required command is missing or helm is not
  v3/v4.
- The chart release and the storage fixture always install into the fixed
  namespace `drycc-registry`: the `_tests` manifests hardcode it and the
  chart's on-cluster storage endpoint is namespace-local. There is no
  namespace override (matching Storage's fixed `NAMESPACE` convention).
- Rootless podman requires cgroup v2 with user delegation; the preflight
  fails loudly on rootless cgroup v1 instead of deep inside cluster
  creation. The harness always selects the podman provider
  (`KIND_EXPERIMENTAL_PROVIDER=podman`), even on hosts with the docker
  CLI; an inherited provider choice is never overridden. Reused clusters
  also wait for node Ready before scenarios run.

### Running

```bash
make test-e2e             # PROFILE=core
make test-e2e-extended    # PROFILE=extended
_tests/registry-e2e.sh --list
_tests/registry-e2e.sh --only install
_tests/registry-e2e.sh --only auth         # needs an installed (reused) cluster
_tests/registry-e2e.sh --only push-pull    # needs an installed (reused) cluster
_tests/registry-e2e.sh --only persistence # needs an installed (reused) cluster
_tests/registry-e2e.sh --only upgrade-idempotency  # self-contained (fresh ok)
_tests/registry-e2e.sh --only delete-gc   # needs an installed (reused) cluster
PROFILE=extended _tests/registry-e2e.sh --only redirect  # self-contained (fresh ok)
PROFILE=extended _tests/registry-e2e.sh --only proxy     # self-contained (fresh ok)
```

Environment:

- `PROFILE=core|extended` — scenario profile (default `core`).
- `E2E_REUSE=1` — reuse the fixed `drycc-registry-e2e-dev` cluster;
  its kubeconfig lives under `~/.cache/drycc-registry-e2e/`.
- `E2E_KEEP=1` — keep the cluster and artifacts after the run.
- `E2E_ONLY=<scenario>` — run one scenario (hyphenated name).
- `RUSTFS_IMAGE` — RustFS fixture image preloaded into kind (default: the
  digest-pinned `docker.io/rustfs/rustfs:1.0.7` above). A tag-only override
  uses the exists-or-pull preload path.
- `E2E_TEST_IMAGE` — image pushed/pulled by `push-pull` and `persistence`,
  and pushed as `e2e:v1` by `delete-gc` (default: the tag-pinned
  `docker.io/hashicorp/http-echo:0.2.3`, the Gateway E2E image; pulled on the
  host, never in-cluster).
- `E2E_TEST_IMAGE_V2` — second, distinct image pushed as `e2e:v2` by
  `delete-gc` (default: the tag-pinned `docker.io/library/alpine:3.20`; no
  shared layers with `E2E_TEST_IMAGE`, so each config blob is a unique GC
  target).
- `VERSION` — registry image tag built and installed (default:
  `e2e-<git short sha>-<epoch>`, unique per run).
- `CODENAME` — base image codename passed to `make podman-build`
  (required; Woodpecker injects it; no default).
- `DEV_REGISTRY` — registry for the built image, the preloaded
  `python-dev` init image, and the chart's `imageRegistry` (required;
  Woodpecker injects it; no default).

Each fresh run creates a unique `drycc-registry-e2e-<pid>-<epoch>` cluster.
`cleanup` deletes only that cluster (never a blanket `kind delete
clusters`) and removes only a kubeconfig the harness created under
`$E2E_TMP`; an inherited user `KUBECONFIG` outside `$E2E_TMP` is preserved.
Scenario names use hyphens in `E2E_ONLY` and on the command line; the
orchestrator maps them to `scenario_<underscored>` functions.

### Rendered chart regression tests

```bash
make test-chart
# or: bash _tests/test_chart.sh
```

Requires Helm, OpenSSL, and Python 3, downloads the chart's `common`
dependency, and renders the chart without contacting a Kubernetes cluster. In
addition to the GC ServiceAccount assertion, the test decodes only newly
rendered disposable certificates and verifies matching keypairs, exactly 3650
days of validity, the three required service DNS SANs, and the loopback IP SAN
in both the default and a custom namespace. It also asserts the registry HTTPS probes and restricted
TLS mounts, plus the proxy's CA-only mount and unchanged HTTP listener. The TLS
Secret is unconditional; there is no disabled rendering to exercise.

### Harness unit tests

```bash
bash _tests/test_e2e_lib.sh
```

Runs with host bash only: fake `kind`/`kubectl`/`helm`/`podman`/`make`/`curl`
executables record their arguments (the fake `curl` redacts any `-u`
credential and the fake push/pull `podman` redacts any `--creds`
credential), so no cluster is created and no image is pulled. Covers
missing-tool failure, cluster naming, cleanup surgery
(including the inherited-KUBECONFIG case, the never-blanket-delete
guarantee, and stopping the recorded port-forward), the podman
provider/cgroup preflight, host kind/helm version
acceptance and recording (kind v0.33.0, helm v3.22.1) plus helm v2
rejection, `install_storage_fixture` (digest pull, re-tag, archive preload,
namespace ensure, apply, rollout wait, and the tag-only override path),
`build_and_load` (the `make podman-build` invocation, all three image
preloads, the `crictl images` assertion in the owned control-plane
container, the git-sha+epoch default VERSION, the CODENAME override, and
loud failure when an image is missing), `install_chart` (dependency build
before install, the exact install command with `IfNotPresent` and no
storage overrides, loud failure when VERSION is unset),
`wait_registry_ready`, `registry_pod_exec` (plus the scenario's
absolute-path rclone bucket assertion), `registry_unauthenticated_401`
(CA/hostname-verified HTTPS 401 + Basic realm acceptance, with explicit rejection
of the former in-pod `--insecure` invocation; 200, missing/wrong realm, and curl
failure rejection), the TLS helpers (`registry_tls_ca` writes only the disposable CA;
`registry_tls_snapshot` captures all four fields; neither prints Secret values
and both fail loudly on unreadable material), the auth helpers
(`registry_credentials` reads and decodes `registry-secret` without printing
and fails loudly on an empty/unreadable Secret;
`port_forward_registry` forwards `15000:5000`, waits, records and
stops the PID; `restart_port_forward` kills the old forward and starts a
new one; `assert_v2_status` accepts the expected status, captures headers,
and reports code/headers on failure without leaking the `-u` credential),
the push/pull helpers (`push_test_image` pulls the pinned echo image with
the exists-or-pull convention, retags to `127.0.0.1:15000/e2e:v1`, and
pushes with redacted `--creds`, the disposable `--cert-dir`, and
`--tls-verify=true`; assertions also require the loopback IP SAN path without
`HOSTALIASES` and reject `--tls-verify=false` and DNS-name image references. The
helper records the pushed manifest digest from `--digestfile` and fails loudly
on pull/push error, a missing digest file, or a bad digest;
`pull_test_image` pulls back with the same verified configuration and fails on
a digest mismatch, a missing pushed digest, or a pull error;
`registry_catalog_has`/`registry_tag_has` match exact JSON membership and
reject null tags, curl errors, and invalid JSON without leaking the
credential; `registry_path_exists` requires a non-empty listing via
rclone's absolute path; `registry_path_listing` lists recursively and
sorts; static checks wire the scenarios to the pod replacement by app
label, the Ready re-wait, and the forward restart),
the delete/GC helpers (`push_test_image_v2`/`pull_test_image_v2` push/pull
the distinct alpine image as `e2e:v2`; `registry_blob_path` formats the blob
data object path; `registry_path_absent` requires an empty listing and a
succeeding rclone; `registry_manifest_config_digest` parses `.config.digest`;
`registry_manifest_status` prints the HTTP code; `registry_delete_manifest`
accepts only 202; `registry_tag_absent` matches exact non-membership — none
leak the credential or treat a curl/rclone error as success; `run_real_gc`
execs `start-registry garbage-collect --delete-untagged` with the pod config
and a rclone-augmented PATH and fails on a GC error or empty config;
`verify_gc_cronjob` asserts the daily CronJob and its
`--dry-run --delete-untagged` template, asserts the chart-owned
`drycc-registry` ServiceAccount exists, runs a one-off job, waits for
completion, and always deletes the job; a static check wires the `delete-gc`
scenario to the two pushes, the v1 delete, the real GC, the blob assertions,
the v2 pull-back, and the CronJob check),
static checks on `rustfs.yaml` (Service/Secret wiring, image
pin, readiness probe, emptyDir, no bucket pre-creation) and `values.yaml`
(default on-cluster storage mode, fixed credentials), the extended helpers
(`ensure_base_install` reuse/install paths, `upgrade_chart` tag handling,
`registry_storage_redirect_disable` process-env read, `registry_blob_headers`,
`port_forward_storage` + cleanup, the curl byte-level redirect verification —
`registry_manifest_blob_digests` parses config + unique layer digests from the
stored manifest, `fetch_blob_verified` requires a final 200 whose body sha256
equals the blob digest (the fake curl serves a known body to the `-o` file and
the real `sha256sum` hashes it), `registry_redirect_location` accepts only a
307 with a `drycc-storage:9000` Location, and `verify_redirected_blob` fetches
both the `-L --resolve` chain and the manual `--resolve` Location target,
failing on bad bytes or a missing redirect; a static check asserts no nested
podman client, client image, or hosts overlay remains — `port_forward_proxy` +
cleanup, `proxy_catalog_has`/`proxy_write_status`), a `values-redirect.yaml`-equals-
`values.yaml`-except-`redirect` check, static wiring checks for the
`redirect`/`proxy` scenarios, and the orchestrator `--list`/unknown-scenario
behavior (extended `--list` = core + `redirect proxy`).

### Verification evidence

Full verification of the curl-based redirect redesign — harness unit tests
plus the standalone redirect scenario and the full extended profile, each on
a fresh disposable cluster:

- **Date:** 2026-12-06
- **Commit:** `5e8e168` (branch `feat/registry-e2e`)
- **Runner:** 16 CPUs, 63502136 kB RAM; rootless podman on cgroup v2
- **Tools:** kind v0.33.0 (go1.26.7 linux/amd64), podman 5.8.1,
  kubectl client v1.36.1, helm v4.2.0+g0646808
- **kind node:** `kindest/node:v1.37.0` (the kind v0.33.0 default; kubelet
  v1.37.0; node container image digest
  `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`)
- **RustFS fixture:**
  `docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c`
- **Chart dependency:** `common` 1.1.6 from
  `oci://registry.drycc.dev/drycc/charts`
- **Test images:** `docker.io/hashicorp/http-echo:0.2.3` (pushed as `e2e:v1`),
  `docker.io/library/alpine:3.20` (pushed as `e2e:v2`). The redirect scenario
  needs **no client image**: the byte verification runs on host curl.

Commands (from the repository root, with the recorded kind on `PATH`):

```bash
bash _tests/test_e2e_lib.sh                                            # 103 passed, 0 failed
PROFILE=extended E2E_ONLY=redirect _tests/registry-e2e.sh              # PASS redirect
PROFILE=extended _tests/registry-e2e.sh                                # 7/7 PASS
```

Scenario durations are wall-clock, derived from per-line timestamps added
while capturing the run output (the harness log lines themselves carry no
timestamps).

Standalone redirect run — cluster `drycc-registry-e2e-2933162-1796557252`,
built image tag `e2e-44c2822-1796557281`; 3 m 11 s total including cluster
creation (~29 s) and the self-contained base install; the `redirect` scenario
itself took 2 m 42 s. The manifest body was sha256-verified inline, and the
config blob (`sha256:a6838e9a…`) and the layer blob (`sha256:7fbceed9…`) were
each byte-verified through both the `-L --resolve` chain and the manual
307 → `Location` → `--resolve` path; the revert lifecycle (env `true`, inline
200 blob GET sha256-verified, pull-back digest match) passed.

Extended run — cluster `drycc-registry-e2e-2950135-1796557585`, built image
tag `e2e-44c2822-1796557614`; 4 m 15 s total including cluster creation
(~29 s):

| Scenario | Result | Duration |
|---|---|---|
| `install` | PASS | 79 s |
| `auth` | PASS | 3 s |
| `push-pull` | PASS | 2 s |
| `persistence` | PASS | 40 s |
| `delete-gc` | PASS | 7 s |
| `redirect` | PASS | 86 s |
| `proxy` | PASS | 9 s |

Each run created its own fresh cluster and cleanup deleted only that cluster;
no reused or development (`-dev`) cluster was touched.

## Woodpecker pipelines

`.woodpecker/` holds one file per pipeline, so each can target a different
agent label:

| Pipeline | Agent label | Steps | Events |
|---|---|---|---|
| `test-linux.yml` | `type: exec` | `test-linux` (`make test`) | `push`, `tag`, `cron` |
| `e2e-linux.yml` | `type: e2e` | `e2e-smoke` (`PROFILE=core _tests/registry-e2e.sh`), `e2e-extended` (`PROFILE=extended _tests/registry-e2e.sh`) | smoke: `pull_request`, `push`, `tag`, `cron`; extended: `push`, `tag`, `cron` |
| `build-linux.yml` | `type: exec` | `publish-linux` (`make podman-build podman-immutable-push`) | `push`, `tag`, `cron` |
| `manifest.yml` | `type: exec` | `generate-manifest`, `publish-manifest` | `tag`, `push`, `cron` |
| `chart.yaml` | `type: exec` | `generate-chart` (package and `helm push`) | `push`, `tag`, `cron` |

The E2E steps run only `_tests/registry-e2e.sh` with `image: bash` and an
`environment` that injects only the build-source secrets `CODENAME` and
`DEV_REGISTRY`: the harness needs no publish or registry credentials. It
builds the image locally (`make podman-build` with the injected variables,
which are required and have no defaults) in the injected development
registry, and every fixture image it preloads into kind comes from the
public upstream registries in its documented defaults.

Gating: `e2e-linux` declares `depends_on: test-linux`, so the unit-test gate
runs first. `build-linux.yml` declares `depends_on: [test-linux, e2e-linux]`
and `chart.yaml` declares `depends_on: [manifest, e2e-linux]` (the manifest
chain stays: `manifest` still depends on `build-linux`). Publication therefore
waits for **both** the unit-test gate and the E2E pipelines: a failing E2E run
blocks the image push, the manifest push, and the chart push, on `push` and on
`tag` alike.

The CI agents have hard prerequisites; the pipelines assume provisioned
runners and never create or configure one:

- The `type: exec` agents (unit tests, publication) need `make`, `podman`,
  `helm`, and the registry secrets already configured.
- The `type: e2e` agent needs `podman`, `kind`, `kubectl`, `helm`, `python3`,
  `curl`, and nested-container support (kind nodes run inside the agent).
  Extended runs need more CPU and memory than the core profile. The suite
  does not provision runners.
