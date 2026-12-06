# Registry tests

## E2E harness (kind)

`registry-e2e.sh` is the component E2E orchestrator; `e2e_lib.sh` holds the
shared helpers (`log`, `warn`, `fail`, `require_cmd`, `wait_for`,
`e2e_cluster_name`, `setup_kind`, `cleanup`, `dump_diagnostics`,
`kind_load_image`, `install_storage_fixture`, `build_and_load`,
`install_chart`, `wait_registry_ready`, `registry_pod_exec`, and
`registry_unauthenticated_401`), mirroring the Passport/Gateway harness
conventions.

The core scenario registry holds `install`: build and preload the images,
install the RustFS storage fixture and the registry chart in its default
on-cluster storage mode, then assert the install contract with bounded
waits — the registry Deployment is Ready, the `registry` bucket exists
(created by `init-registry`, checked with
`/opt/drycc/rclone/bin/rclone lsd storage:registry` — the absolute path is
required because `install-stack` adds rclone to PATH only for the image
entrypoint, while `kubectl exec` sees the image ENV PATH),
the htpasswd file exists and is non-empty in the pod (presence only; its
contents and the password are never printed), and an unauthenticated
in-pod `GET /v2/` returns 401 with `WWW-Authenticate: Basic
realm="basic-realm"`.

### Build, preload, and chart install

`build_and_load` runs `make podman-build` with a unique per-run
`VERSION=e2e-<git short sha>-<epoch>` (overridable via the environment) and
`DRYCC_REGISTRY=registry.drycc.cc`, so the built image reference matches
the chart's default `imageRegistry`/`imageOrg`. `CODENAME` (default
`trixie`, the CI build secret's current value) selects the base image tag.
It then preloads three images into the run's kind cluster via
`kind_load_image`: the built `registry:$VERSION`, the
`registry.drycc.cc/drycc/python-dev:latest` init-container image, and the
digest-pinned RustFS fixture image. Every `repository:tag` is asserted
with `crictl images` inside the run's own control-plane container
(`podman exec <cluster>-control-plane crictl images`), so no pod depends
on in-cluster registry egress.

`install_chart` runs `helm dependency build charts/registry` first (the
chart depends on `common ~1.1.6` from `oci://registry.drycc.cc/drycc/charts`;
the generated `Chart.lock` and `charts/*/charts/` are gitignored, matching
the Controller/Passport convention), then:

```bash
helm upgrade --install registry charts/registry \
  -n drycc-registry --create-namespace \
  -f _tests/values.yaml \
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
- `VERSION` — registry image tag built and installed (default:
  `e2e-<git short sha>-<epoch>`, unique per run).
- `CODENAME` — base image codename passed to `make podman-build`
  (default: `trixie`).

Each fresh run creates a unique `drycc-registry-e2e-<pid>-<epoch>` cluster.
`cleanup` deletes only that cluster (never a blanket `kind delete
clusters`) and removes only a kubeconfig the harness created under
`$E2E_TMP`; an inherited user `KUBECONFIG` outside `$E2E_TMP` is preserved.
Scenario names use hyphens in `E2E_ONLY` and on the command line; the
orchestrator maps them to `scenario_<underscored>` functions.

### Harness unit tests

```bash
bash _tests/test_e2e_lib.sh
```

Runs with host bash only: fake `kind`/`kubectl`/`helm`/`podman`/`make`
executables record their arguments, so no cluster is created and no image
is pulled. Covers missing-tool failure, cluster naming, cleanup surgery
(including the inherited-KUBECONFIG case and the never-blanket-delete
guarantee), the podman provider/cgroup preflight, host kind/helm version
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
(401 + Basic realm acceptance; 200, missing/wrong realm, and curl failure
rejection), static checks on `rustfs.yaml` (Service/Secret wiring, image
pin, readiness probe, emptyDir, no bucket pre-creation) and `values.yaml`
(default on-cluster storage mode, fixed credentials), and the
orchestrator `--list`/unknown-scenario behavior.
