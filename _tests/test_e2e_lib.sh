#!/usr/bin/env bash
# Unit tests for _tests/e2e_lib.sh and the registry-e2e.sh orchestrator.
#
# Runs with host bash only. It must not create a kind cluster or call real
# cluster tools: fake executables live in a temporary PATH directory and
# record their arguments for assertions.
#
# Asserts:
#   - require_cmd fails (non-zero, clear message) for a missing tool and
#     succeeds for present tools.
#   - e2e_cluster_name honors E2E_REUSE: prints the fixed dev name when
#     E2E_REUSE=1, otherwise drycc-registry-e2e-<pid>-<epoch>.
#   - cleanup deletes only the named cluster (never a blanket
#     `kind delete clusters`) and only $E2E_TMP; a KUBECONFIG inherited
#     from outside $E2E_TMP is never deleted; E2E_KEEP/E2E_REUSE
#     suppress the deletions they must suppress.
#   - setup_kind asserts podman/kind/kubectl/helm/curl/python3, records
#     versions, accepts the host kind/helm versions (kind v0.33.0 and
#     helm v3.22.1 as on the CI e2e agent), rejects helm v2 and rootless
#     cgroup v1, selects the podman provider unless one is inherited,
#     creates or reuses the named cluster, and waits for node Ready on
#     both paths.
#   - install_storage_fixture preloads the digest-pinned RustFS image
#     (pull by digest, re-tag, save the tagged archive, kind load),
#     ensures the fixed drycc-registry namespace, applies rustfs.yaml,
#     and waits for the drycc-storage rollout; a tag-only RUSTFS_IMAGE
#     override uses the exists-or-pull path.
#   - the rustfs.yaml fixture wires Service/drycc-storage:9000 and
#     Secret/storage-creds (accesskey/secretkey) in drycc-registry, pins
#     the RustFS image with IfNotPresent, probes readiness, uses a
#     disposable emptyDir, and never pre-creates the registry bucket.
#   - values.yaml keeps the chart's default on-cluster storage mode (no
#     storage overrides) and fixes the registry credentials and redirect.
#   - build_and_load builds via `make podman-build` with a unique per-run
#     VERSION (git short sha + epoch by default, overridable), the
#     Woodpecker-injected DEV_REGISTRY and CODENAME (both required, no
#     defaults; the failure is loud when either is unset), preloads the
#     built registry image, python-dev:latest, and the digest-pinned RustFS
#     image, and asserts every repository:tag with crictl images inside the
#     owned control-plane container; a missing image fails the run.
#   - install_chart runs `helm dependency build` before `helm upgrade
#     --install` with the fixed namespace, _tests/values.yaml, the injected
#     DEV_REGISTRY as imageRegistry, the built imageTag, and
#     imagePullPolicy=IfNotPresent (never Always, no storage overrides); it
#     fails loudly when VERSION is unset.
#   - wait_registry_ready bounds the Deployment rollout wait;
#     registry_pod_exec execs into deploy/drycc-registry in the fixed
#     namespace; registry_unauthenticated_401 accepts only a CA- and
#     hostname-verified host-side 401 with the Basic realm="basic-realm"
#     challenge (case-insensitive header match), never an in-pod --insecure one.
#   - registry_credentials reads username/password from registry-secret
#     (base64-decoded), never prints them, and fails loudly when empty or
#     unreadable; registry_tls_ca/registry_tls_snapshot handle only disposable
#     TLS material without printing it; e2e_curl verifies the CA and service
#     DNS SAN; port_forward_registry forwards 15000:5000 in the background,
#     waits for HTTPS /v2/, records the PID; restart_port_forward kills and
#     re-runs it; cleanup stops the recorded forward; assert_v2_status captures
#     headers with `e2e_curl -sS -D - -o /dev/null`, accepts only the expected
#     status, and reports code/headers on failure without leaking the -u credential.
#   - registry-e2e.sh --list matches the scenario registry for both
#     PROFILE=core and PROFILE=extended, and unknown scenarios fail.
#   - push_test_image pulls the pinned echo image (exists-or-pull,
#     E2E_TEST_IMAGE overridable), retags to 127.0.0.1:15000/e2e:v1,
#     pushes and pulls with --creds (redacted in logs), the disposable
#     --cert-dir and --tls-verify=true using the serving certificate's loopback
#     IP SAN, without any HOSTALIASES/cgo mapping or /etc/hosts dependency.
#     records the pushed manifest digest from
#     --digestfile (never a stale file), and fails loudly on pull/push error,
#     a missing digest file, a bad digest, a digest mismatch, a missing pushed
#     digest, or a pull error. No E2E image client may disable TLS verification.
#   - registry_catalog_has/registry_tag_has match exact JSON membership
#     (never substrings), reject null tags, curl errors, and invalid JSON,
#     and never log the -u credential; registry_path_exists requires a
#     non-empty listing via rclone's absolute path, and
#     registry_path_listing lists recursively and sorts; the push-pull and
#     persistence scenarios wire these helpers, the pod replacement by app
#     label, the Ready re-wait, and the forward restart.
#   - push_test_image_v2/pull_test_image_v2 push/pull the distinct alpine
#     image as e2e:v2 (shared push_image_ref/pull_image_ref cores);
#     registry_blob_path formats the blob data object path;
#     registry_path_absent requires an empty listing AND a succeeding rclone;
#     registry_manifest_config_digest parses .config.digest as JSON;
#     registry_manifest_status prints the HTTP code; registry_delete_manifest
#     accepts only 202; registry_tag_absent matches exact non-membership —
#     all without leaking the -u credential and none treating a curl/rclone
#     error as success. run_real_gc execs start-registry garbage-collect
#     --delete-untagged with the pod config and a rclone-augmented PATH, and
#     fails on a GC error or empty config. verify_gc_cronjob asserts the daily
#     CronJob and its --dry-run --delete-untagged template, asserts the
#     chart-owned drycc-registry ServiceAccount exists, runs a one-off job,
#     waits for completion, and always deletes the job (even when the wait
#     fails). The delete-gc scenario wires the two pushes, the v1 delete, the
#     real GC, the v1-blob-gone/v2-blob-present assertions, the v2 pull-back,
#     and the CronJob check.
#   - the extended helpers: ensure_base_install reuses an existing release and
#     otherwise runs the full install; upgrade_chart upgrades (never --install)
#     with VERSION or a tag derived from the live Deployment; replace_registry_pod
#     forces the secret-driven pod replacement; registry_storage_redirect_disable
#     reads the server process env (not the container printenv);
#     registry_blob_headers captures the 307/200 blob response; port_forward_storage
#     forwards svc/drycc-storage 9000:9000 (stopped by cleanup);
#     registry_manifest_blob_digests parses the config + unique layer blob
#     digests from the stored manifest (stdlib JSON, sha256-only, loud failure
#     on bad JSON/empty/non-sha256/curl error); fetch_blob_verified requires a
#     final HTTP 200 whose body sha256 equals the blob digest (fake curl serves
#     a known body; mismatch/non-200/curl error fail without leaking the -u
#     credential); registry_redirect_location accepts only a 307 with a
#     drycc-storage:9000 Location and prints the URL; verify_redirected_blob
#     fetches the registry-forward chain (-L --resolve) and the manual Location
#     target (--resolve, no credential to storage), sha256-verifying both, and
#     fails on bad bytes or a missing redirect; no nested podman client, image,
#     or hosts overlay remains anywhere in the suite; port_forward_proxy
#     forwards the proxy DaemonSet 15555:8080 (stopped by cleanup);
#     proxy_catalog_has matches without client credentials and
#     proxy_write_status prints the 403; values-redirect.yaml equals values.yaml
#     except redirect: "true"; and the redirect/proxy scenarios wire these
#     helpers. --list extended = core + redirect proxy.

# The tests deliberately set CLUSTER/KUBECONFIG/E2E_*/PATH/FAKE_* inside
# subshells for isolation; the sourced library (cleanup/setup_kind) reads
# them. Suppress the resulting unused-variable and subshell-modification
# notices file-wide rather than annotating every assignment.
# shellcheck disable=SC2030,SC2031,SC2034
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB="$SCRIPT_DIR/e2e_lib.sh"

PASS=0
FAILED=0

check() {
  local desc=$1
  shift
  if "$@"; then
    printf 'ok - %s\n' "$desc"
    PASS=$((PASS + 1))
  else
    printf 'not ok - %s\n' "$desc" >&2
    FAILED=$((FAILED + 1))
  fi
}

TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/registry-e2e-lib-test.XXXXXX")
cleanup_test_tmp() { rm -rf "$TEST_TMP"; }
trap cleanup_test_tmp EXIT

# Fake `kind` records every invocation so we can prove cleanup is surgical.
FAKE_BIN="$TEST_TMP/fakebin"
KIND_LOG="$TEST_TMP/kind.log"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$KIND_LOG"
EOF
chmod +x "$FAKE_BIN/kind"
export PATH="$FAKE_BIN:$PATH"

# Pin E2E_TMP so sourcing the library does not allocate its own directory.
export E2E_TMP="$TEST_TMP/e2e"
mkdir -p "$E2E_TMP/bin"

if [ ! -f "$LIB" ]; then
  printf 'not ok - %s exists\n' "$LIB" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$LIB"

# Test fixtures only: the harness itself requires Woodpecker to inject
# DEV_REGISTRY and CODENAME and has no defaults for either.
export DEV_REGISTRY=registry.drycc.dev
export CODENAME=trixie

# ---------------------------------------------------------------- require_cmd

require_cmd_present_ok() {
  require_cmd sh bash
}

require_cmd_missing_fails() {
  local out status
  out=$(
    E2E_TMP="$TEST_TMP/require-cmd" \
      bash -c "source '$LIB'; require_cmd no-such-tool-e2e-xyz" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'no-such-tool-e2e-xyz' || return 1
}

check "require_cmd succeeds for present commands" require_cmd_present_ok
check "require_cmd exits non-zero naming the missing tool" require_cmd_missing_fails

# ------------------------------------------------------------ e2e_cluster_name

cluster_name_reuse() {
  local name
  name=$(E2E_REUSE=1 e2e_cluster_name)
  [ "$name" = "drycc-registry-e2e-dev" ]
}

cluster_name_fresh() {
  local name
  name=$(E2E_REUSE=0 e2e_cluster_name)
  case "$name" in
    drycc-registry-e2e-[0-9]*-[0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

check "e2e_cluster_name prints the fixed dev name when E2E_REUSE=1" cluster_name_reuse
check "e2e_cluster_name prints drycc-registry-e2e-<pid>-<epoch> otherwise" cluster_name_fresh

# -------------------------------------------------------------------- wait_for

wait_for_true_ok() {
  wait_for 0 true
}

wait_for_false_times_out() {
  ! wait_for 0 false
}

check "wait_for returns 0 when the command succeeds" wait_for_true_ok
check "wait_for returns 1 when the deadline passes" wait_for_false_times_out

# --------------------------------------------------------------------- cleanup

# cleanup must delete exactly one kind cluster, by name, and remove only
# $E2E_TMP. A decoy outside $E2E_TMP must survive.
cleanup_deletes_named_cluster_and_tmp_only() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-delete"
  mkdir -p "$dir/sub"
  local kc="$dir/kubeconfig"
  touch "$kc"
  local decoy="$TEST_TMP/decoy"
  mkdir -p "$decoy"
  touch "$decoy/keep"

  (
    CLUSTER=drycc-registry-e2e-4242-1700000000
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # Exactly one kind invocation, `delete cluster` with the explicit name.
  [ "$(wc -l < "$KIND_LOG")" -eq 1 ] || return 1
  grep -q '^kind delete cluster --name drycc-registry-e2e-4242-1700000000 --kubeconfig '"$dir"'/kubeconfig$' "$KIND_LOG" || return 1
  # Never the blanket multi-cluster form.
  grep -q 'delete clusters' "$KIND_LOG" && return 1
  grep -q -- '--all' "$KIND_LOG" && return 1
  # Only $E2E_TMP (including the kubeconfig inside it) was removed.
  [ ! -e "$dir" ] || return 1
  [ -e "$decoy/keep" ] || return 1
}

cleanup_keeps_cluster_and_tmp_when_e2e_keep() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-keep"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-registry-e2e-keep
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=1
    cleanup
  )

  [ ! -s "$KIND_LOG" ] || return 1
  [ -d "$dir" ]
}

cleanup_reuse_keeps_cluster_deletes_tmp() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-reuse"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-registry-e2e-dev
    KUBECONFIG="$HOME/.cache/drycc-registry-e2e/kubeconfig-drycc-registry-e2e-dev"
    E2E_TMP="$dir"
    E2E_REUSE=1
    E2E_KEEP=0
    cleanup
  )

  [ ! -s "$KIND_LOG" ] || return 1
  [ ! -e "$dir" ]
}

check "cleanup deletes only the named cluster and \$E2E_TMP" \
  cleanup_deletes_named_cluster_and_tmp_only
check "cleanup keeps cluster and artifacts when E2E_KEEP=1" \
  cleanup_keeps_cluster_and_tmp_when_e2e_keep
check "cleanup keeps the cluster when E2E_REUSE=1" \
  cleanup_reuse_keeps_cluster_deletes_tmp

# cleanup must never delete an inherited KUBECONFIG: only a kubeconfig the
# harness created under $E2E_TMP may be removed. The fake kind binary keeps
# the cluster deletion observable without a real cluster.
cleanup_preserves_inherited_kubeconfig() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-inherited-tmp"
  local inherited_dir="$TEST_TMP/inherited"
  mkdir -p "$dir" "$inherited_dir"
  local kc="$inherited_dir/kubeconfig"
  printf 'inherited user kubeconfig\n' > "$kc"

  (
    CLUSTER=drycc-registry-e2e-inherited
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # The inherited file survives with its content; only $E2E_TMP is removed.
  [ -f "$kc" ] || return 1
  grep -q 'inherited user kubeconfig' "$kc" || return 1
  [ ! -e "$dir" ] || return 1
  # The cluster deletion still targets exactly the named cluster.
  grep -q '^kind delete cluster --name drycc-registry-e2e-inherited ' "$KIND_LOG" || return 1
}

cleanup_removes_harness_kubeconfig_under_tmp() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-harness-kc"
  mkdir -p "$dir"
  local kc="$dir/kubeconfig"
  touch "$kc"

  (
    CLUSTER=drycc-registry-e2e-harness-kc
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # The harness-created kubeconfig (and its $E2E_TMP) is gone.
  [ ! -e "$kc" ] || return 1
  [ ! -e "$dir" ]
}

check "cleanup preserves an inherited KUBECONFIG outside \$E2E_TMP" \
  cleanup_preserves_inherited_kubeconfig
check "cleanup removes a harness kubeconfig under \$E2E_TMP" \
  cleanup_removes_harness_kubeconfig_under_tmp

# ------------------------------------------------------------------ setup_kind

# make_setup_sandbox <dir> <kind-log> <kubectl-log> <podman-log>: a PATH
# directory with fake cluster tools plus symlinks to the coreutils
# setup_kind needs. Restricting PATH to this directory makes Docker
# presence deterministic: absent by default, or add a fake `docker` to
# simulate a host that has the CLI.
make_setup_sandbox() {
  local dir=$1 kind_log=$2 kubectl_log=$3 podman_log=$4
  mkdir -p "$dir"
  : > "$kind_log"; : > "$kubectl_log"; : > "$podman_log"
  local tool
  for tool in awk bash cat curl env grep head mkdir nproc python3 tail; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$kind_log"
if [ "\$1" = "version" ]; then
  printf 'kind %s go1.26.3 linux/amd64\n' "\${FAKE_KIND_VERSION:-v0.32.0}"
fi
if [ "\$1" = "get" ] && [ "\$2" = "clusters" ]; then
  printf '%s\n' "\${FAKE_KIND_CLUSTERS:-}"
fi
exit 0
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$kubectl_log"
if [ "\$1" = "version" ]; then
  printf 'Client Version: v1.36.1\n'
fi
exit 0
EOF
  cat > "$dir/helm" << 'EOF'
#!/usr/bin/env bash
if [ "$1" = "version" ]; then
  printf '%s\n' "${FAKE_HELM_VERSION:-v4.2.0+g0646808}"
fi
exit 0
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$podman_log"
if [ "\$1" = "--version" ]; then
  printf 'podman version 5.8.1\n'
fi
if [ "\$1" = "info" ]; then
  if [ "\${FAKE_PODMAN_INFO_FAIL:-0}" = "1" ]; then
    exit 1
  fi
  case "\$3" in
    '{{.Host.Security.Rootless}}') printf '%s\n' "\${FAKE_PODMAN_ROOTLESS:-true}" ;;
    '{{.Host.CgroupsVersion}}')
      if [ "\${FAKE_PODMAN_LEGACY_FIELD:-0}" != "1" ]; then
        printf '%s\n' "\${FAKE_PODMAN_CGROUP:-v2}"
      fi
      ;;
    '{{.Host.CgroupVersion}}') printf '%s\n' "\${FAKE_PODMAN_CGROUP:-v2}" ;;
  esac
fi
exit 0
EOF
  chmod +x "$dir/kind" "$dir/kubectl" "$dir/helm" "$dir/podman"
}

setup_kind_creates_cluster_and_waits_ready() {
  local dir="$TEST_TMP/setup-ok"
  local kind_log="$TEST_TMP/setup-ok-kind.log"
  local kubectl_log="$TEST_TMP/setup-ok-kubectl.log"
  local podman_log="$TEST_TMP/setup-ok-podman.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  (
    export PATH="$dir"
    unset KIND_EXPERIMENTAL_PROVIDER
    CLUSTER=drycc-registry-e2e-setup-ok
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-ok"
    E2E_REUSE=0
    setup_kind || exit 1
    # Docker is absent from the sandbox PATH, so podman must be selected.
    [ "${KIND_EXPERIMENTAL_PROVIDER:-}" = "podman" ]
  ) || return 1
  grep -q '^kind create cluster --name drycc-registry-e2e-setup-ok --config .* --kubeconfig ' "$kind_log" || return 1
  grep -q '^kubectl wait --for=condition=Ready nodes --all --timeout=180s$' "$kubectl_log" || return 1
  # Preflight recorded the tool versions.
  grep -q '^kind version$' "$kind_log" || return 1
  grep -q '^podman --version$' "$podman_log" || return 1
}

setup_kind_keeps_existing_provider_with_docker() {
  local dir="$TEST_TMP/setup-docker"
  make_setup_sandbox "$dir" "$TEST_TMP/setup-docker-kind.log" \
    "$TEST_TMP/setup-docker-kubectl.log" "$TEST_TMP/setup-docker-podman.log"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/docker"
  chmod +x "$dir/docker"
  (
    export PATH="$dir"
    export KIND_EXPERIMENTAL_PROVIDER=docker
    CLUSTER=drycc-registry-e2e-setup-docker
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-docker"
    E2E_REUSE=0
    setup_kind || exit 1
    [ "$KIND_EXPERIMENTAL_PROVIDER" = "docker" ]
  )
}

setup_kind_selects_podman_even_with_docker() {
  local dir="$TEST_TMP/setup-docker-unset"
  make_setup_sandbox "$dir" "$TEST_TMP/setup-docker-unset-kind.log" \
    "$TEST_TMP/setup-docker-unset-kubectl.log" "$TEST_TMP/setup-docker-unset-podman.log"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/docker"
  chmod +x "$dir/docker"
  (
    export PATH="$dir"
    unset KIND_EXPERIMENTAL_PROVIDER
    CLUSTER=drycc-registry-e2e-setup-docker-unset
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-docker-unset"
    E2E_REUSE=0
    setup_kind || exit 1
    # The harness always runs kind on podman, even when the docker CLI
    # exists on the host (a shared agent may have no Docker daemon).
    [ "${KIND_EXPERIMENTAL_PROVIDER:-}" = "podman" ]
  )
}

setup_kind_reuse_waits_ready() {
  local dir="$TEST_TMP/setup-reuse"
  local kind_log="$TEST_TMP/setup-reuse-kind.log"
  local kubectl_log="$TEST_TMP/setup-reuse-kubectl.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" \
    "$TEST_TMP/setup-reuse-podman.log"
  (
    export PATH="$dir"
    export FAKE_KIND_CLUSTERS=drycc-registry-e2e-dev
    CLUSTER=drycc-registry-e2e-dev
    KUBECONFIG="$HOME/.cache/drycc-registry-e2e/kubeconfig-drycc-registry-e2e-dev"
    E2E_REUSE=1
    setup_kind
  ) || return 1
  # The existing cluster is reused, never recreated, and node Ready is
  # still asserted before scenarios run.
  grep -q 'create cluster' "$kind_log" && return 1
  grep -q '^kind get clusters$' "$kind_log" || return 1
  grep -q '^kubectl wait --for=condition=Ready nodes --all --timeout=180s$' "$kubectl_log"
}

# The host kind is authoritative: the CI e2e agent runs kind v0.33.0 and
# helm v3.22.1, and both must be accepted as-is and recorded, never pinned.
setup_kind_accepts_host_kind_version() {
  local dir="$TEST_TMP/setup-hostkind" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-hostkind-kind.log" \
    "$TEST_TMP/setup-hostkind-kubectl.log" "$TEST_TMP/setup-hostkind-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_KIND_VERSION=v0.33.0
    CLUSTER=drycc-registry-e2e-hostkind
    KUBECONFIG="$E2E_TMP/kubeconfig-hostkind"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'kind=v0.33.0' || return 1
  grep -q 'create cluster' "$TEST_TMP/setup-hostkind-kind.log"
}

setup_kind_accepts_helm_v3() {
  local dir="$TEST_TMP/setup-helmv3" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-helmv3-kind.log" \
    "$TEST_TMP/setup-helmv3-kubectl.log" "$TEST_TMP/setup-helmv3-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_HELM_VERSION=v3.22.1+gd6c1a0e
    CLUSTER=drycc-registry-e2e-helmv3
    KUBECONFIG="$E2E_TMP/kubeconfig-helmv3"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'helm=v3.22.1' || return 1
}

setup_kind_rejects_helm_v2() {
  local dir="$TEST_TMP/setup-helmv2" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-helmv2-kind.log" \
    "$TEST_TMP/setup-helmv2-kubectl.log" "$TEST_TMP/setup-helmv2-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_HELM_VERSION=v2.17.0
    CLUSTER=drycc-registry-e2e-helmv2
    KUBECONFIG="$E2E_TMP/kubeconfig-helmv2"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'helm v3 or v4 required' || return 1
  ! grep -q 'create cluster' "$TEST_TMP/setup-helmv2-kind.log"
}

setup_kind_fails_on_rootless_cgroup_v1() {
  local dir="$TEST_TMP/setup-cgv1" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-cgv1-kind.log" \
    "$TEST_TMP/setup-cgv1-kubectl.log" "$TEST_TMP/setup-cgv1-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_PODMAN_ROOTLESS=true
    export FAKE_PODMAN_CGROUP=v1
    CLUSTER=drycc-registry-e2e-cgv1
    KUBECONFIG="$E2E_TMP/kubeconfig-cgv1"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'cgroup v2' || return 1
  ! grep -q 'create cluster' "$TEST_TMP/setup-cgv1-kind.log"
}

setup_kind_rootful_cgroup_v1_ok() {
  local dir="$TEST_TMP/setup-rootful"
  local kind_log="$TEST_TMP/setup-rootful-kind.log"
  make_setup_sandbox "$dir" "$kind_log" \
    "$TEST_TMP/setup-rootful-kubectl.log" "$TEST_TMP/setup-rootful-podman.log"
  (
    export PATH="$dir"
    export FAKE_PODMAN_ROOTLESS=false
    export FAKE_PODMAN_CGROUP=v1
    CLUSTER=drycc-registry-e2e-rootful
    KUBECONFIG="$E2E_TMP/kubeconfig-rootful"
    E2E_REUSE=0
    setup_kind
  ) || return 1
  grep -q '^kind create cluster --name drycc-registry-e2e-rootful ' "$kind_log"
}

setup_kind_legacy_podman_field_ok() {
  local dir="$TEST_TMP/setup-legacy"
  local kind_log="$TEST_TMP/setup-legacy-kind.log"
  make_setup_sandbox "$dir" "$kind_log" \
    "$TEST_TMP/setup-legacy-kubectl.log" "$TEST_TMP/setup-legacy-podman.log"
  (
    export PATH="$dir"
    export FAKE_PODMAN_LEGACY_FIELD=1
    CLUSTER=drycc-registry-e2e-legacy
    KUBECONFIG="$E2E_TMP/kubeconfig-legacy"
    E2E_REUSE=0
    setup_kind
  ) || return 1
  grep -q '^kind create cluster --name drycc-registry-e2e-legacy ' "$kind_log"
}

setup_kind_fails_when_podman_unusable() {
  local dir="$TEST_TMP/setup-podman-fail" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-podman-fail-kind.log" \
    "$TEST_TMP/setup-podman-fail-kubectl.log" "$TEST_TMP/setup-podman-fail-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_PODMAN_INFO_FAIL=1
    CLUSTER=drycc-registry-e2e-podman-fail
    KUBECONFIG="$E2E_TMP/kubeconfig-podman-fail"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'podman info failed' || return 1
}

setup_kind_fails_without_podman() {
  local dir="$TEST_TMP/setup-no-podman" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-no-podman-kind.log" \
    "$TEST_TMP/setup-no-podman-kubectl.log" "$TEST_TMP/setup-no-podman-podman.log"
  rm -f "$dir/podman"
  out=$(
    export PATH="$dir"
    CLUSTER=drycc-registry-e2e-no-podman
    KUBECONFIG="$E2E_TMP/kubeconfig-no-podman"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'podman' || return 1
}

check "setup_kind creates the named cluster, waits Ready, selects podman" \
  setup_kind_creates_cluster_and_waits_ready
check "setup_kind reuse path waits for node Ready without recreating" \
  setup_kind_reuse_waits_ready
check "setup_kind keeps an inherited provider when Docker is present" \
  setup_kind_keeps_existing_provider_with_docker
check "setup_kind selects podman even when Docker is present" \
  setup_kind_selects_podman_even_with_docker
check "setup_kind accepts a host kind version and records it" \
  setup_kind_accepts_host_kind_version
check "setup_kind accepts helm v3 as well as v4" \
  setup_kind_accepts_helm_v3
check "setup_kind rejects helm v2 loudly" \
  setup_kind_rejects_helm_v2
check "setup_kind fails loudly on rootless podman with cgroup v1" \
  setup_kind_fails_on_rootless_cgroup_v1
check "setup_kind allows rootful podman with cgroup v1" \
  setup_kind_rootful_cgroup_v1_ok
check "setup_kind falls back to the legacy podman cgroup template field" \
  setup_kind_legacy_podman_field_ok
check "setup_kind fails loudly when podman info is unusable" \
  setup_kind_fails_when_podman_unusable
check "setup_kind fails when podman is missing" \
  setup_kind_fails_without_podman

# ------------------------------------------------- storage fixture helpers

# make_install_sandbox <dir>: a restricted PATH directory with fake
# helm/kubectl/podman/kind/make that record invocations, plus coreutils
# symlinks. podman `image exists` succeeds unless FAKE_IMAGE_EXISTS=1
# (forces a pull). podman `exec <node> crictl images` prints
# FAKE_CRICTL_IMAGES lines (and, with FAKE_CRICTL_REGISTRY_VERSION=1, a
# registry row tagged with the exported VERSION, for the default-tag test).
# kubectl `exec` prints FAKE_EXEC_OUTPUT and exits FAKE_EXEC_STATUS.
make_install_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  local tool
  for tool in awk bash cat chmod cp date env git grep head mkdir mv rm sleep tail tr; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/helm" << EOF
#!/usr/bin/env bash
printf 'helm %s\n' "\$*" >> "$dir/helm.log"
exit 0
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
if [ "\$1" = "create" ] && [ "\$2" = "namespace" ]; then
  # Model --dry-run=client -o yaml so the piped apply sees a real manifest.
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "\$3"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "exec" ]; then
  printf '%s' "\${FAKE_EXEC_OUTPUT:-}"
  exit "\${FAKE_EXEC_STATUS:-0}"
fi
case "\$*" in
  *' -f -') cat > "$dir/apply-stdin.yaml" ;;
esac
exit 0
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$dir/podman.log"
if [ "\$1" = "image" ] && [ "\$2" = "exists" ]; then
  [ "\${FAKE_IMAGE_EXISTS:-0}" = "1" ] && exit 1
fi
if [ "\$1" = "exec" ] && [ "\$3" = "crictl" ]; then
  printf 'IMAGE TAG IMAGE ID SIZE\n'
  [ -n "\${FAKE_CRICTL_IMAGES:-}" ] && printf '%s\n' "\$FAKE_CRICTL_IMAGES"
  if [ "\${FAKE_CRICTL_REGISTRY_VERSION:-0}" = "1" ]; then
    printf 'registry.drycc.dev/drycc/registry %s fakeid 100MB\n' "\${VERSION:-missing}"
  fi
  exit 0
fi
exit 0
EOF
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$dir/kind.log"
exit 0
EOF
  cat > "$dir/make" << EOF
#!/usr/bin/env bash
printf 'make %s\n' "\$*" >> "$dir/make.log"
exit 0
EOF
  chmod +x "$dir/helm" "$dir/kubectl" "$dir/podman" "$dir/kind" "$dir/make"
}

# The default RUSTFS_IMAGE is digest-pinned (database precedent): pull by
# digest to verify content, re-tag so the saved archive carries the tag the
# Deployment references, then kind load. podman save rewrites the manifest,
# so a digest-pinned reference could never resolve from a preloaded archive.
install_storage_fixture_preloads_digest_and_applies() {
  local dir="$TEST_TMP/install-fixture"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_storage_fixture
  ) > /dev/null 2>&1 || return 1
  local pinned='docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c'
  local tagged='docker.io/rustfs/rustfs:1.0.7'
  grep -q "^podman pull $pinned$" "$dir/podman.log" || return 1
  grep -q "^podman tag $pinned $tagged$" "$dir/podman.log" || return 1
  grep -q "^podman save --format docker-archive -o $E2E_TMP/docker.io_rustfs_rustfs_1.0.7.tar $tagged$" "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_rustfs_rustfs_1.0.7.tar --name drycc-registry-e2e-test$" "$dir/kind.log" || return 1
  # The fixed namespace is ensured before the fixture is applied.
  grep -q '^kubectl create namespace drycc-registry --dry-run=client -o yaml$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl apply -f -$' "$dir/kubectl.log" || return 1
  grep -q '^kind: Namespace' "$dir/apply-stdin.yaml" || return 1
  grep -q '^  name: drycc-registry' "$dir/apply-stdin.yaml" || return 1
  grep -q '^kubectl apply -f '"$TEST_TMP"'/fake-repo/_tests/rustfs.yaml$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl -n drycc-registry rollout status deployment/drycc-storage --timeout=300s$' "$dir/kubectl.log"
}

install_storage_fixture_tag_only_override_uses_exists_path() {
  local dir="$TEST_TMP/install-fixture-tagonly"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    export RUSTFS_IMAGE=docker.io/rustfs/rustfs:9.9.9
    export FAKE_IMAGE_EXISTS=1
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_storage_fixture
  ) > /dev/null 2>&1 || return 1
  grep -q '^podman image exists docker.io/rustfs/rustfs:9.9.9$' "$dir/podman.log" || return 1
  grep -q '^podman pull docker.io/rustfs/rustfs:9.9.9$' "$dir/podman.log" || return 1
  # No digest: no re-tag step, and the archive keeps the given reference.
  ! grep -q '^podman tag ' "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_rustfs_rustfs_9.9.9.tar --name drycc-registry-e2e-test$" "$dir/kind.log"
}

check "install_storage_fixture pulls by digest, re-tags, preloads, applies, waits rollout" \
  install_storage_fixture_preloads_digest_and_applies
check "install_storage_fixture honors a tag-only RUSTFS_IMAGE override" \
  install_storage_fixture_tag_only_override_uses_exists_path

# ------------------------------------------------- build_and_load / install

# The crictl listing every image preloaded: the built registry image, the
# python-dev init image, and the tag form of the digest-pinned RustFS image.
FAKE_CRICTL_ALL='registry.drycc.dev/drycc/registry e2e-unit-tag fakeid1 100MB
registry.drycc.dev/drycc/python-dev latest fakeid2 200MB
docker.io/rustfs/rustfs 1.0.7 fakeid3 300MB'

build_and_load_builds_preloads_and_asserts_all_images() {
  local dir="$TEST_TMP/build-load"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    export VERSION=e2e-unit-tag
    export FAKE_CRICTL_IMAGES="$FAKE_CRICTL_ALL"
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    build_and_load
  ) > /dev/null 2>&1 || return 1
  # make podman-build with the chart's image repository and the run's tag.
  grep -q "^make -C $TEST_TMP/fake-repo podman-build DRYCC_REGISTRY=registry.drycc.dev VERSION=e2e-unit-tag CODENAME=trixie$" "$dir/make.log" || return 1
  # The built registry image is saved by tag and loaded with retries helper.
  grep -q "^podman save --format docker-archive -o $E2E_TMP/registry.drycc.dev_drycc_registry_e2e-unit-tag.tar registry.drycc.dev/drycc/registry:e2e-unit-tag$" "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/registry.drycc.dev_drycc_registry_e2e-unit-tag.tar --name drycc-registry-e2e-test$" "$dir/kind.log" || return 1
  # The init-container image is preloaded via the exists-or-pull path.
  grep -q "^podman image exists registry.drycc.dev/drycc/python-dev:latest$" "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/registry.drycc.dev_drycc_python-dev_latest.tar --name drycc-registry-e2e-test$" "$dir/kind.log" || return 1
  # The RustFS fixture image keeps the digest pull + re-tag preload path.
  local pinned='docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c'
  grep -q "^podman pull $pinned$" "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_rustfs_rustfs_1.0.7.tar --name drycc-registry-e2e-test$" "$dir/kind.log" || return 1
  # Every repository:tag is asserted in the owned control-plane container.
  grep -q "^podman exec drycc-registry-e2e-test-control-plane crictl images$" "$dir/podman.log"
}

build_and_load_default_version_is_git_sha_plus_epoch() {
  local dir="$TEST_TMP/build-load-default-version"
  make_install_sandbox "$dir"
  # Remove the symlink first: writing through it would target the host git.
  rm -f "$dir/git"
  cat > "$dir/git" << 'EOF'
#!/usr/bin/env bash
printf 'abc1234\n'
EOF
  chmod +x "$dir/git"
  (
    export PATH="$dir"
    unset VERSION
    export FAKE_CRICTL_REGISTRY_VERSION=1
    export FAKE_CRICTL_IMAGES='registry.drycc.dev/drycc/python-dev latest fakeid2 200MB
docker.io/rustfs/rustfs 1.0.7 fakeid3 300MB'
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    build_and_load
  ) > /dev/null 2>&1 || return 1
  grep -Eq "^make -C $TEST_TMP/fake-repo podman-build DRYCC_REGISTRY=registry.drycc.dev VERSION=e2e-abc1234-[0-9]+ CODENAME=trixie$" "$dir/make.log"
}

build_and_load_honors_codename_override() {
  local dir="$TEST_TMP/build-load-codename"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    export VERSION=e2e-unit-tag
    export CODENAME=bookworm
    export FAKE_CRICTL_IMAGES="$FAKE_CRICTL_ALL"
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    build_and_load
  ) > /dev/null 2>&1 || return 1
  grep -q 'CODENAME=bookworm$' "$dir/make.log"
}

build_and_load_fails_without_codename() {
  local dir="$TEST_TMP/build-load-no-codename" out status
  make_install_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export VERSION=e2e-unit-tag
    export FAKE_CRICTL_IMAGES="$FAKE_CRICTL_ALL"
    unset CODENAME
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    build_and_load 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'CODENAME must be set' || return 1
  # No build may start without the injected codename.
  [ ! -s "$dir/make.log" ]
}

build_and_load_fails_without_dev_registry() {
  local dir="$TEST_TMP/build-load-no-dev-registry" out status
  make_install_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export VERSION=e2e-unit-tag
    export FAKE_CRICTL_IMAGES="$FAKE_CRICTL_ALL"
    unset DEV_REGISTRY
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    build_and_load 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'DEV_REGISTRY must be set' || return 1
  # No build may start without the injected registry.
  [ ! -s "$dir/make.log" ]
}

install_chart_fails_without_dev_registry() {
  local dir="$TEST_TMP/install-chart-no-dev-registry" out status
  make_install_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export VERSION=e2e-unit-tag
    unset DEV_REGISTRY
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_chart 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'DEV_REGISTRY must be set' || return 1
  [ ! -s "$dir/helm.log" ]
}

build_and_load_fails_when_an_image_is_missing_from_crictl() {
  local dir="$TEST_TMP/build-load-missing" out status
  make_install_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export VERSION=e2e-unit-tag
    # The built registry image never made it into the node's image store.
    export FAKE_CRICTL_IMAGES='registry.drycc.dev/drycc/python-dev latest fakeid2 200MB
docker.io/rustfs/rustfs 1.0.7 fakeid3 300MB'
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    build_and_load 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'registry.drycc.dev/drycc/registry:e2e-unit-tag'
}

install_chart_builds_dependency_then_installs_with_preloaded_policy() {
  local dir="$TEST_TMP/install-chart"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    export VERSION=e2e-unit-tag
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_chart
  ) > /dev/null 2>&1 || return 1
  # The OCI common dependency is built before the install.
  [ "$(head -n 1 "$dir/helm.log")" = "helm dependency build $TEST_TMP/fake-repo/charts/registry" ] || return 1
  grep -q "^helm upgrade --install registry $TEST_TMP/fake-repo/charts/registry -n drycc-registry --create-namespace -f $TEST_TMP/fake-repo/_tests/values.yaml --set imageRegistry=registry.drycc.dev --set imageTag=e2e-unit-tag --set imagePullPolicy=IfNotPresent$" "$dir/helm.log" || return 1
  # Images are preloaded: never Always; the chart default storage mode
  # stays untouched (no storage overrides on the command line).
  ! grep -q 'imagePullPolicy=Always' "$dir/helm.log" || return 1
  ! grep -Eq 'storage(Endpoint|Accesskey|Secretkey|Bucket|PathStyle)' "$dir/helm.log"
}

install_chart_fails_without_version() {
  local dir="$TEST_TMP/install-chart-no-version" out status
  make_install_sandbox "$dir"
  out=$(
    export PATH="$dir"
    unset VERSION
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_chart 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'VERSION' || return 1
  [ ! -s "$dir/helm.log" ]
}

wait_registry_ready_bounds_the_rollout_wait() {
  local dir="$TEST_TMP/wait-registry"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    wait_registry_ready
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc-registry rollout status deployment/drycc-registry --timeout=300s$' "$dir/kubectl.log"
}

registry_pod_exec_targets_the_deployment_in_the_fixed_namespace() {
  local dir="$TEST_TMP/pod-exec"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    registry_pod_exec /opt/drycc/rclone/bin/rclone lsd storage:registry
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc-registry exec deploy/drycc-registry -- /opt/drycc/rclone/bin/rclone lsd storage:registry$' "$dir/kubectl.log"
}

# kubectl exec sees the image ENV PATH, not init-stack's profile.d PATH:
# the bucket assertion must use rclone's absolute install-stack path.
install_scenario_uses_absolute_rclone_path() {
  grep -q 'registry_pod_exec /opt/drycc/rclone/bin/rclone lsd storage:registry' \
    "$SCRIPT_DIR/registry-e2e.sh"
}

registry_unauthenticated_401_accepts_the_basic_realm_challenge() {
  local dir="$TEST_TMP/auth-401-ok"
  make_auth_sandbox "$dir"
  : > "$dir/kubectl.log"
  (
    export PATH="$dir"
    # Go canonicalizes the header to Www-Authenticate; curl -D emits CRLF.
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 401 Unauthorized\r\nWww-Authenticate: Basic realm="basic-realm"\r\nContent-Type: application/json\r\n\r\n')
    registry_unauthenticated_401
  ) > /dev/null 2>&1 || return 1
  grep -q "^curl --cacert $E2E_TMP/registry-ca.crt --resolve drycc-registry:15000:127.0.0.1 -sS -o /dev/null -D - --max-time 10 https://drycc-registry:15000/v2/$" "$dir/curl.log" || return 1
  ! grep -q -- '--insecure' "$dir/kubectl.log" "$dir/curl.log" || return 1
  ! grep -q 'exec deploy/drycc-registry -- curl' "$dir/kubectl.log"
}

registry_unauthenticated_401_rejects_other_responses() {
  local dir="$TEST_TMP/auth-401-bad"
  make_auth_sandbox "$dir"
  local response
  for response in \
    'HTTP/1.1 200 OK' \
    'HTTP/1.1 401 Unauthorized' \
    'HTTP/1.1 401 Unauthorized\r\nWww-Authenticate: Basic realm="other-realm"'
  do
    (
      export PATH="$dir"
      export FAKE_CURL_HEADERS
      FAKE_CURL_HEADERS=$(printf '%b\r\n\r\n' "$response")
      registry_unauthenticated_401
    ) > /dev/null 2>&1 && return 1
  done
  # A failing verified host curl (forward unreachable) must also be rejected.
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=1
    registry_unauthenticated_401
  ) > /dev/null 2>&1 && return 1
  return 0
}

check "build_and_load builds with a unique tag, preloads all images, asserts crictl" \
  build_and_load_builds_preloads_and_asserts_all_images
check "build_and_load derives a git-sha+epoch VERSION when unset" \
  build_and_load_default_version_is_git_sha_plus_epoch
check "build_and_load honors a CODENAME override" \
  build_and_load_honors_codename_override
check "build_and_load fails loudly when CODENAME is unset" \
  build_and_load_fails_without_codename
check "build_and_load fails loudly when DEV_REGISTRY is unset" \
  build_and_load_fails_without_dev_registry
check "build_and_load fails when an image is missing from the node" \
  build_and_load_fails_when_an_image_is_missing_from_crictl
check "install_chart builds the OCI dependency then installs with IfNotPresent" \
  install_chart_builds_dependency_then_installs_with_preloaded_policy
check "install_chart fails loudly when VERSION is unset" \
  install_chart_fails_without_version
check "install_chart fails loudly when DEV_REGISTRY is unset" \
  install_chart_fails_without_dev_registry
check "wait_registry_ready bounds the registry rollout wait" \
  wait_registry_ready_bounds_the_rollout_wait
check "registry_pod_exec execs into deploy/drycc-registry in drycc-registry" \
  registry_pod_exec_targets_the_deployment_in_the_fixed_namespace
check "install scenario asserts the bucket via rclone's absolute path" \
  install_scenario_uses_absolute_rclone_path

# ------------------------------------------------------------- auth helpers

# make_auth_sandbox <dir>: extend the install sandbox with the fakes the
# auth helpers need: kubectl `get secret registry-secret` (base64 of
# FAKE_REGISTRY_USERNAME/PASSWORD), kubectl `port-forward` (a background
# process that records its live PID in pf.pid then stays alive), and a host
# `curl` whose response headers/body/status are canned via FAKE_CURL_*.
# kubectl `exec` is modeled too (FAKE_EXEC_OUTPUT/FAKE_EXEC_STATUS), which
# the push/pull sandbox reuses for the rclone listing helpers.
# The curl readiness probe (`-o /dev/null` without `-D`, as port_forward_registry
# uses) succeeds only while a live forward is recorded, so wait_for cannot
# return before the forward has started and logged — mirroring real tunnel
# readiness. The fake curl redacts any -u credential in its invocation log
# so test secrets never land in a log file.
make_auth_sandbox() {
  local dir=$1
  make_install_sandbox "$dir"
  ln -sf "$(command -v base64)" "$dir/base64"
  ln -sf "$(command -v python3)" "$dir/python3"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "secret" ]; then
  if [ "\${5:-}" = "drycc-registry-tls" ]; then
    case "\$*" in
      *' -o json')
        if [ -n "\${FAKE_TLS_SECRET_JSON:-}" ]; then
          printf '%s' "\$FAKE_TLS_SECRET_JSON"
        else
          printf '%s' '{"data":{"ca.key":"Y2Eta2V5","ca.crt":"Y2EtY3J0","tls.key":"dGxzLWtleQ==","tls.crt":"dGxzLWNydA=="}}'
        fi ;;
      *'{.data.ca\.crt}'*) printf '%s' "\${FAKE_REGISTRY_CA_CRT:-ZGlzcG9zYWJsZS1jYQ==}" ;;
    esac
    exit "\${FAKE_SECRET_GET_STATUS:-0}"
  fi
  case "\$*" in
    *'{.data.username}'*) printf '%s' "\${FAKE_REGISTRY_USERNAME-test-user}" | base64 | tr -d '\n' ;;
    *'{.data.password}'*) printf '%s' "\${FAKE_REGISTRY_PASSWORD-test-password}" | base64 | tr -d '\n' ;;
  esac
  exit "\${FAKE_SECRET_GET_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "port-forward" ]; then
  printf '%s\n' "\$\$" > "$dir/pf.pid"
  exec sleep "\${FAKE_PORT_FORWARD_SLEEP:-30}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "exec" ]; then
  printf '%s' "\${FAKE_EXEC_OUTPUT:-}"
  exit "\${FAKE_EXEC_STATUS:-0}"
fi
exit 0
EOF
  cat > "$dir/curl" << EOF
#!/usr/bin/env bash
logged=()
redact=0
for a in "\$@"; do
  if [ "\$redact" = 1 ]; then logged+=(REDACTED); redact=0
  elif [ "\$a" = "-u" ]; then logged+=("\$a"); redact=1
  else logged+=("\$a"); fi
done
printf 'curl %s\n' "\${logged[*]}" >> "$dir/curl.log"
case " \$* " in
  *" -D "*) printf '%s' "\${FAKE_CURL_HEADERS:-}"; exit "\${FAKE_CURL_STATUS:-0}" ;;
  *" -o /dev/null "*)
    if [ -f "$dir/pf.pid" ] && kill -0 "\$(cat "$dir/pf.pid" 2> /dev/null)" 2> /dev/null; then
      exit 0
    fi
    exit 7 ;;
  *) printf '%s' "\${FAKE_CURL_BODY:-}"; exit "\${FAKE_CURL_STATUS:-0}" ;;
esac
EOF
  chmod +x "$dir/kubectl" "$dir/curl"
}

check "registry_unauthenticated_401 verifies CA and hostname for the Basic challenge" \
  registry_unauthenticated_401_accepts_the_basic_realm_challenge
check "registry_unauthenticated_401 rejects 200, missing/wrong realm, curl failure" \
  registry_unauthenticated_401_rejects_other_responses

registry_credentials_reads_secret_and_never_prints() {
  local dir="$TEST_TMP/creds-ok" out
  make_auth_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_REGISTRY_USERNAME=test-user
    export FAKE_REGISTRY_PASSWORD=test-password
    registry_credentials 2>&1
  ) || return 1
  # The helper is silent: no log line, no credential, on success.
  [ -z "$out" ] || return 1
  (
    export PATH="$dir"
    export FAKE_REGISTRY_USERNAME=test-user
    export FAKE_REGISTRY_PASSWORD=test-password
    registry_credentials
    [ "$REGISTRY_USERNAME" = "test-user" ] || exit 1
    [ "$REGISTRY_PASSWORD" = "test-password" ] || exit 1
  ) > /dev/null 2>&1 || return 1
  grep -q "^kubectl -n drycc-registry get secret registry-secret -o jsonpath={.data.username}$" "$dir/kubectl.log" || return 1
  grep -q "^kubectl -n drycc-registry get secret registry-secret -o jsonpath={.data.password}$" "$dir/kubectl.log"
}

registry_credentials_fails_on_empty_or_unreadable_secret() {
  local dir="$TEST_TMP/creds-bad" out status
  make_auth_sandbox "$dir"
  # Empty password in the Secret must fail loudly, never silently pass.
  out=$(
    export PATH="$dir"
    export FAKE_REGISTRY_USERNAME=test-user
    export FAKE_REGISTRY_PASSWORD=
    registry_credentials 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -qi 'empty' || return 1
  # A failing kubectl (Secret missing/unreadable) must also fail loudly.
  out=$(
    export PATH="$dir"
    export FAKE_SECRET_GET_STATUS=1
    registry_credentials 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -qi 'registry-secret' || return 1
  return 0
}

registry_tls_ca_writes_disposable_ca_without_printing() {
  local dir="$TEST_TMP/tls-ca" out
  make_auth_sandbox "$dir"
  out=$(
    export PATH="$dir"
    REGISTRY_CA_CERT="$dir/ca.crt"
    registry_tls_ca
  ) || return 1
  [ -z "$out" ] || return 1
  [ "$(cat "$dir/ca.crt")" = "disposable-ca" ] || return 1
  grep -Fq 'kubectl -n drycc-registry get secret drycc-registry-tls -o jsonpath={.data.ca\.crt}' "$dir/kubectl.log"
}

registry_tls_snapshot_captures_all_fields_without_printing() {
  local dir="$TEST_TMP/tls-snapshot" out
  make_auth_sandbox "$dir"
  out=$(
    export PATH="$dir"
    registry_tls_snapshot "$dir/tls.before"
  ) || return 1
  [ -z "$out" ] || return 1
  [ "$(cat "$dir/tls.before")" = 'ca.key=Y2Eta2V5
ca.crt=Y2EtY3J0
tls.key=dGxzLWtleQ==
tls.crt=dGxzLWNydA==' ] || return 1
  grep -q '^kubectl -n drycc-registry get secret drycc-registry-tls -o json$' "$dir/kubectl.log"
}

registry_tls_helpers_fail_on_unreadable_or_empty_material() {
  local dir="$TEST_TMP/tls-bad"
  make_auth_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_SECRET_GET_STATUS=1
    REGISTRY_CA_CERT="$dir/ca.crt"
    registry_tls_ca
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_TLS_SECRET_JSON='{"data":{"ca.crt":"Y2EtY3J0"}}'
    registry_tls_snapshot "$dir/tls.bad"
  ) > /dev/null 2>&1 && return 1
  return 0
}

port_forward_registry_starts_waits_and_records_pid() {
  local dir="$TEST_TMP/pf-ok"
  make_auth_sandbox "$dir"
  (
    export PATH="$dir"
    port_forward_registry
    pid=$REGISTRY_PORT_FORWARD_PID
    [ -n "$pid" ] || exit 1
    kill -0 "$pid" 2> /dev/null || exit 1
    stop_port_forward
    ! kill -0 "$pid" 2> /dev/null || exit 1
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc-registry port-forward deploy/drycc-registry 15000:5000$' "$dir/kubectl.log"
}

restart_port_forward_kills_old_and_starts_new() {
  local dir="$TEST_TMP/pf-restart"
  make_auth_sandbox "$dir"
  (
    export PATH="$dir"
    port_forward_registry
    old=$REGISTRY_PORT_FORWARD_PID
    restart_port_forward
    new=$REGISTRY_PORT_FORWARD_PID
    [ -n "$new" ] && [ "$new" != "$old" ] || exit 1
    ! kill -0 "$old" 2> /dev/null || exit 1
    kill -0 "$new" 2> /dev/null || exit 1
    stop_port_forward
  ) > /dev/null 2>&1 || return 1
  [ "$(grep -c 'port-forward deploy/drycc-registry 15000:5000' "$dir/kubectl.log")" -eq 2 ]
}

cleanup_stops_the_port_forward() {
  local dir="$TEST_TMP/pf-cleanup"
  make_auth_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-registry-e2e-pf-cleanup
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    port_forward_registry
    pid=$REGISTRY_PORT_FORWARD_PID
    cleanup
    ! kill -0 "$pid" 2> /dev/null || exit 1
  ) > /dev/null 2>&1
}

assert_v2_status_accepts_matching_status() {
  local dir="$TEST_TMP/v2-ok" headers
  make_auth_sandbox "$dir"
  headers=$(
    export PATH="$dir"
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 401 Unauthorized\r\nWww-Authenticate: Basic realm="basic-realm"\r\n\r\n')
    assert_v2_status 401
  ) || return 1
  printf '%s' "$headers" | grep -q '401' || return 1
  grep -q "^curl --cacert $E2E_TMP/registry-ca.crt --resolve drycc-registry:15000:127.0.0.1 -sS -D - -o /dev/null" "$dir/curl.log" || return 1
  grep -q 'https://drycc-registry:15000/v2/' "$dir/curl.log"
}

assert_v2_status_rejects_wrong_status_and_curl_failure() {
  local dir="$TEST_TMP/v2-bad" err
  make_auth_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_HEADERS='HTTP/1.1 200 OK'
    assert_v2_status 401
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=7
    assert_v2_status 401
  ) > /dev/null 2>&1 && return 1
  # The failure message carries the expected/actual code and the response
  # headers, but never the request credential passed via -u.
  err=$(
    export PATH="$dir"
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 200 OK\r\n\r\n')
    assert_v2_status 401 -u test-user:test-password 2>&1 > /dev/null
  )
  printf '%s' "$err" | grep -q 'expected HTTP 401' || return 1
  printf '%s' "$err" | grep -q '200' || return 1
  ! printf '%s' "$err" | grep -q 'test-password' || return 1
  return 0
}

check "registry_credentials reads registry-secret and never prints credentials" \
  registry_credentials_reads_secret_and_never_prints
check "registry_credentials fails loudly on an empty or unreadable secret" \
  registry_credentials_fails_on_empty_or_unreadable_secret
check "registry_tls_ca writes the disposable CA without printing it" \
  registry_tls_ca_writes_disposable_ca_without_printing
check "registry_tls_snapshot captures all four fields without printing key material" \
  registry_tls_snapshot_captures_all_fields_without_printing
check "registry TLS helpers fail loudly on unreadable or incomplete material" \
  registry_tls_helpers_fail_on_unreadable_or_empty_material
check "port_forward_registry forwards 15000:5000, waits, records and stops the PID" \
  port_forward_registry_starts_waits_and_records_pid
check "restart_port_forward kills the old forward and starts a new one" \
  restart_port_forward_kills_old_and_starts_new
check "cleanup stops the recorded port-forward" \
  cleanup_stops_the_port_forward
check "assert_v2_status accepts the expected status and captures headers" \
  assert_v2_status_accepts_matching_status
check "assert_v2_status rejects wrong status/curl failure without leaking credentials" \
  assert_v2_status_rejects_wrong_status_and_curl_failure

# -------------------------------------------------------- push/pull helpers

# make_push_sandbox <dir>: extend the auth sandbox with the fakes the
# push/pull helpers need: python3/sort for the JSON and listing helpers,
# and a podman whose push/pull/inspect outcomes are canned via
# FAKE_PUSH_STATUS/FAKE_PULL_STATUS/FAKE_IMAGE_DIGEST/FAKE_INSPECT_STATUS
# (FAKE_IMAGE_EXISTS=1 forces the base-image pull path). A successful fake
# push writes FAKE_IMAGE_DIGEST to the --digestfile path, like real podman
# (FAKE_DIGESTFILE_SKIP=1 models a push that records no digest file). The
# fake podman redacts any --creds credential in its invocation log, like
# the fake curl.
make_push_sandbox() {
  local dir=$1
  make_auth_sandbox "$dir"
  ln -sf "$(command -v python3)" "$dir/python3"
  ln -sf "$(command -v sort)" "$dir/sort"
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
logged=()
redact=0
for a in "\$@"; do
  if [ "\$redact" = 1 ]; then logged+=(REDACTED); redact=0
  elif [ "\$a" = "--creds" ]; then logged+=("\$a"); redact=1
  else logged+=("\$a"); fi
done
printf 'podman %s\n' "\${logged[*]}" >> "$dir/podman.log"
if [ "\$1" = "push" ] || [ "\$1" = "pull" ]; then
  printf 'podman-%s HOSTALIASES=%s GODEBUG=%s HTTPS_PROXY=%s HTTP_PROXY=%s\n' \
    "\$1" "\${HOSTALIASES:-}" "\${GODEBUG:-}" "\${HTTPS_PROXY:-}" "\${HTTP_PROXY:-}" >> "$dir/podman-tls.log"
fi
if [ "\$1" = "image" ] && [ "\$2" = "exists" ]; then
  [ "\${FAKE_IMAGE_EXISTS:-0}" = "1" ] && exit 1
  exit 0
fi
if [ "\$1" = "push" ]; then
  if [ "\${FAKE_PUSH_STATUS:-0}" = "0" ] && [ "\${FAKE_DIGESTFILE_SKIP:-0}" != "1" ]; then
    prev=
    for a in "\$@"; do
      if [ "\$prev" = "--digestfile" ]; then
        printf '%s\n' "\${FAKE_IMAGE_DIGEST:-}" > "\$a"
      fi
      prev=\$a
    done
  fi
  exit "\${FAKE_PUSH_STATUS:-0}"
fi
if [ "\$1" = "pull" ]; then
  exit "\${FAKE_PULL_STATUS:-0}"
fi
if [ "\$1" = "inspect" ]; then
  printf '%s\n' "\${FAKE_IMAGE_DIGEST:-}"
  exit "\${FAKE_INSPECT_STATUS:-0}"
fi
exit 0
EOF
  chmod +x "$dir/podman"
}

# Assert the observable Podman invocation and disposable inputs, not just the
# helper's exit status: verified clients connect to the loopback IP SAN directly
# and never rely on a DNS alias or an untrusted certificate.
assert_podman_registry_tls() {
  local dir=$1 operation=$2
  grep -q "^podman-$operation HOSTALIASES= GODEBUG= HTTPS_PROXY= HTTP_PROXY=$" "$dir/podman-tls.log" || return 1
  [ "$(cat "$E2E_TMP/registry-image-client-certs/ca.crt" 2> /dev/null)" = "disposable-ca" ] || return 1
  [ ! -e "$E2E_TMP/registry-image-client-hostaliases" ] || return 1
  grep -q '127\.0\.0\.1:15000' "$dir/podman.log" || return 1
  ! grep -Eq -- '--tls-verify=false|drycc-registry:15000/e2e:' "$dir/podman.log"
}

push_test_image_pulls_tags_pushes_and_records_digest() {
  local dir="$TEST_TMP/push-ok"
  make_push_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_IMAGE_EXISTS=1
    export FAKE_IMAGE_DIGEST=sha256:pushed-digest-e2e
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    push_test_image || exit 1
    [ "$REGISTRY_PUSHED_DIGEST" = "sha256:pushed-digest-e2e" ] || exit 1
  ) > /dev/null 2>&1 || return 1
  grep -q '^podman pull docker.io/hashicorp/http-echo:0.2.3$' "$dir/podman.log" || return 1
  grep -q '^podman tag docker.io/hashicorp/http-echo:0.2.3 127.0.0.1:15000/e2e:v1$' "$dir/podman.log" || return 1
  grep -q "^podman push --creds REDACTED --cert-dir $E2E_TMP/registry-image-client-certs --tls-verify=true --digestfile $E2E_TMP/registry-pushed-digest 127.0.0.1:15000/e2e:v1$" "$dir/podman.log" || return 1
  # The digest is read from the push --digestfile, not a local inspect:
  # podman can recompress blobs on push, changing the pushed manifest.
  ! grep -q '^podman inspect ' "$dir/podman.log" || return 1
  assert_podman_registry_tls "$dir" push || return 1
  # The credential never lands in the invocation log.
  ! grep -q 'test-password' "$dir/podman.log" || return 1
}

push_test_image_reuses_present_image_and_honors_override() {
  local dir="$TEST_TMP/push-exists"
  make_push_sandbox "$dir"
  (
    export PATH="$dir"
    export E2E_TEST_IMAGE=docker.io/hashicorp/http-echo:9.9.9
    export FAKE_IMAGE_DIGEST=sha256:pushed-digest-e2e
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    push_test_image
  ) > /dev/null 2>&1 || return 1
  grep -q '^podman image exists docker.io/hashicorp/http-echo:9.9.9$' "$dir/podman.log" || return 1
  ! grep -q '^podman pull docker.io/hashicorp/http-echo:9.9.9$' "$dir/podman.log" || return 1
  grep -q '^podman tag docker.io/hashicorp/http-echo:9.9.9 127.0.0.1:15000/e2e:v1$' "$dir/podman.log"
}

push_test_image_fails_on_pull_push_error_or_bad_digest() {
  local dir="$TEST_TMP/push-bad" out status
  make_push_sandbox "$dir"
  # A failing base-image pull must fail the helper.
  out=$(
    export PATH="$dir"
    export FAKE_IMAGE_EXISTS=1
    export FAKE_PULL_STATUS=1
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    push_test_image 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  # A failing push must fail the helper.
  out=$(
    export PATH="$dir"
    export FAKE_PUSH_STATUS=1
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    push_test_image 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'push' || return 1
  # An empty or non-sha256 digest must fail loudly, never pass silently.
  out=$(
    export PATH="$dir"
    export FAKE_IMAGE_DIGEST=
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    push_test_image 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  out=$(
    export PATH="$dir"
    export FAKE_IMAGE_DIGEST=not-a-digest
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    push_test_image 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  # A push that records no digest file must fail, never read a stale one.
  out=$(
    export PATH="$dir"
    export FAKE_IMAGE_DIGEST=sha256:pushed-digest-e2e
    export FAKE_DIGESTFILE_SKIP=1
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    push_test_image 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'digest file' || return 1
  ! printf '%s' "$out" | grep -q 'test-password' || return 1
}

pull_test_image_pulls_and_compares_digest() {
  local dir="$TEST_TMP/pull-ok"
  make_push_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_IMAGE_DIGEST=sha256:pushed-digest-e2e
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    REGISTRY_PUSHED_DIGEST=sha256:pushed-digest-e2e
    pull_test_image
  ) > /dev/null 2>&1 || return 1
  grep -q "^podman pull --creds REDACTED --cert-dir $E2E_TMP/registry-image-client-certs --tls-verify=true 127.0.0.1:15000/e2e:v1$" "$dir/podman.log" || return 1
  assert_podman_registry_tls "$dir" pull || return 1
  ! grep -q 'test-password' "$dir/podman.log" || return 1
}

pull_test_image_fails_on_mismatch_missing_digest_or_pull_error() {
  local dir="$TEST_TMP/pull-bad" out status
  make_push_sandbox "$dir"
  # A digest mismatch must fail with both digests, never the credential.
  out=$(
    export PATH="$dir"
    export FAKE_IMAGE_DIGEST=sha256:different-digest
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    REGISTRY_PUSHED_DIGEST=sha256:pushed-digest-e2e
    pull_test_image 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'sha256:different-digest' || return 1
  printf '%s' "$out" | grep -q 'sha256:pushed-digest-e2e' || return 1
  ! printf '%s' "$out" | grep -q 'test-password' || return 1
  # No recorded pushed digest: fail loudly instead of comparing to empty.
  out=$(
    export PATH="$dir"
    unset REGISTRY_PUSHED_DIGEST
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    pull_test_image 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  # A failing pull must fail the helper.
  out=$(
    export PATH="$dir"
    export FAKE_PULL_STATUS=1
    export FAKE_IMAGE_DIGEST=sha256:pushed-digest-e2e
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    REGISTRY_PUSHED_DIGEST=sha256:pushed-digest-e2e
    pull_test_image 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
}

registry_catalog_has_matches_exact_membership() {
  local dir="$TEST_TMP/catalog-ok"
  make_push_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='{"repositories":["e2e","other"]}'
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    registry_catalog_has e2e || exit 1
    # Exact JSON membership: a prefix or an absent repo must not match.
    registry_catalog_has e2 && exit 1
    registry_catalog_has missing && exit 1
    exit 0
  ) > /dev/null 2>&1 || return 1
  grep -q 'https://drycc-registry:15000/v2/_catalog' "$dir/curl.log" || return 1
  grep -q -- '-u REDACTED' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log" || return 1
}

registry_catalog_has_fails_on_curl_error_or_invalid_json() {
  local dir="$TEST_TMP/catalog-bad"
  make_push_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=7
    export FAKE_CURL_BODY='{"repositories":["e2e"]}'
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    registry_catalog_has e2e
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='not-json'
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    registry_catalog_has e2e
  ) > /dev/null 2>&1 && return 1
  return 0
}

registry_tag_has_matches_exact_membership() {
  local dir="$TEST_TMP/tags-ok"
  make_push_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='{"name":"e2e","tags":["v1","v2"]}'
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    registry_tag_has e2e v1 || exit 1
    registry_tag_has e2e v && exit 1
    registry_tag_has e2e missing && exit 1
    exit 0
  ) > /dev/null 2>&1 || return 1
  grep -q 'https://drycc-registry:15000/v2/e2e/tags/list' "$dir/curl.log" || return 1
  grep -q -- '-u REDACTED' "$dir/curl.log" || return 1
}

registry_tag_has_fails_on_null_tags_or_curl_error() {
  local dir="$TEST_TMP/tags-bad"
  make_push_sandbox "$dir"
  # A null tags field (repository without tags) must not match anything.
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='{"name":"e2e","tags":null}'
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    registry_tag_has e2e v1
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=7
    export FAKE_CURL_BODY='{"name":"e2e","tags":["v1"]}'
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    registry_tag_has e2e v1
  ) > /dev/null 2>&1 && return 1
  return 0
}

registry_path_exists_requires_a_nonempty_listing() {
  local dir="$TEST_TMP/path-ok"
  make_push_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_EXEC_OUTPUT='_manifests/
_layers/
'
    registry_path_exists registry/docker/registry/v2/repositories/e2e || exit 1
    # rclone lsf exits 0 with empty output for an absent prefix.
    export FAKE_EXEC_OUTPUT=
    registry_path_exists registry/docker/registry/v2/repositories/e2e && exit 1
    exit 0
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc-registry exec deploy/drycc-registry -- /opt/drycc/rclone/bin/rclone lsf storage:registry/registry/docker/registry/v2/repositories/e2e$' "$dir/kubectl.log" || return 1
  (
    export PATH="$dir"
    export FAKE_EXEC_STATUS=1
    registry_path_exists registry/docker/registry/v2/repositories/e2e
  ) > /dev/null 2>&1 && return 1
  return 0
}

registry_path_listing_is_recursive_and_sorted() {
  local dir="$TEST_TMP/listing-ok" out
  make_push_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_EXEC_OUTPUT='_manifests/tags/v1/current/link
_layers/sha256/aa/link
_manifests/revisions/sha256/bb/link
'
    registry_path_listing registry/docker/registry/v2/repositories/e2e
  ) || return 1
  [ "$out" = "_layers/sha256/aa/link
_manifests/revisions/sha256/bb/link
_manifests/tags/v1/current/link" ] || return 1
  grep -q '^kubectl -n drycc-registry exec deploy/drycc-registry -- /opt/drycc/rclone/bin/rclone lsf --recursive storage:registry/registry/docker/registry/v2/repositories/e2e$' "$dir/kubectl.log" || return 1
  (
    export PATH="$dir"
    export FAKE_EXEC_STATUS=1
    registry_path_listing registry/docker/registry/v2/repositories/e2e
  ) > /dev/null 2>&1 && return 1
  return 0
}

# Static scenario wiring: persistence replaces the pod by its app label,
# waits Ready again, and re-establishes the forward; push-pull asserts the
# catalog, the tags list, and the stored repository prefix. The grep
# patterns match the scenario source literally, so the $variables inside
# single quotes are intentional (SC2016).
persistence_scenario_replaces_pod_and_restarts_forward() {
  local f="$SCRIPT_DIR/registry-e2e.sh"
  grep -q 'delete pod -l app=drycc-registry' "$f" || return 1
  grep -q 'wait_registry_ready' "$f" || return 1
  grep -q 'restart_port_forward' "$f" || return 1
  grep -q 'registry_path_listing' "$f" || return 1
}

# shellcheck disable=SC2016
push_pull_scenario_asserts_catalog_tags_and_repository_objects() {
  local f="$SCRIPT_DIR/registry-e2e.sh"
  grep -q 'registry_catalog_has "$E2E_TEST_REPO"' "$f" || return 1
  grep -q 'registry_tag_has "$E2E_TEST_REPO" "$E2E_TEST_TAG"' "$f" || return 1
  # The repository prefix carries the S3 rootdirectory segment (main.go
  # sets REGISTRY_STORAGE_S3_ROOTDIRECTORY="/registry").
  grep -q 'registry_path_exists "$REGISTRY_S3_ROOT/docker/registry/v2/repositories/$E2E_TEST_REPO"' "$f" || return 1
  grep -q 'pull_test_image' "$f" || return 1
}

check "push_test_image pulls, retags, pushes with redacted creds, records the digest" \
  push_test_image_pulls_tags_pushes_and_records_digest
check "push_test_image reuses a present host image and honors E2E_TEST_IMAGE" \
  push_test_image_reuses_present_image_and_honors_override
check "push_test_image fails loudly on pull/push error or a bad digest" \
  push_test_image_fails_on_pull_push_error_or_bad_digest
check "pull_test_image pulls with redacted creds and matches the pushed digest" \
  pull_test_image_pulls_and_compares_digest
check "pull_test_image fails on digest mismatch, missing digest, or pull error" \
  pull_test_image_fails_on_mismatch_missing_digest_or_pull_error
check "registry_catalog_has matches exact JSON membership without leaking credentials" \
  registry_catalog_has_matches_exact_membership
check "registry_catalog_has fails on curl error or invalid JSON" \
  registry_catalog_has_fails_on_curl_error_or_invalid_json
check "registry_tag_has matches exact JSON membership" \
  registry_tag_has_matches_exact_membership
check "registry_tag_has fails on null tags or curl error" \
  registry_tag_has_fails_on_null_tags_or_curl_error
check "registry_path_exists requires a non-empty absolute-path rclone listing" \
  registry_path_exists_requires_a_nonempty_listing
check "registry_path_listing lists recursively and sorts the output" \
  registry_path_listing_is_recursive_and_sorted
check "persistence scenario replaces the pod, waits Ready, restarts the forward" \
  persistence_scenario_replaces_pod_and_restarts_forward
check "push-pull scenario asserts catalog, tags, and stored repository objects" \
  push_pull_scenario_asserts_catalog_tags_and_repository_objects

# ------------------------------------------------------- delete / GC helpers

# make_gc_sandbox <dir>: extend the push sandbox with GC-aware fakes. The
# curl fake gains a `-w` branch (prints FAKE_CURL_STATUS_CODE) so the
# manifest status/DELETE helpers can read a canned HTTP code, distinct from
# the port-forward readiness probe. The kubectl fake models `exec` for
# `printenv DRYCC_REGISTRY_CONFIG` / `printenv PATH` / the garbage-collect
# invocation (FAKE_GC_CONFIG/FAKE_GC_PATH/FAKE_GC_STATUS) and rclone lsf
# (FAKE_EXEC_OUTPUT/FAKE_EXEC_STATUS), plus the CronJob get/create-job/wait/
# delete-job/ServiceAccount calls verify_gc_cronjob makes.
make_gc_sandbox() {
  local dir=$1
  make_push_sandbox "$dir"
  cat > "$dir/curl" << EOF
#!/usr/bin/env bash
logged=()
redact=0
for a in "\$@"; do
  if [ "\$redact" = 1 ]; then logged+=(REDACTED); redact=0
  elif [ "\$a" = "-u" ]; then logged+=("\$a"); redact=1
  else logged+=("\$a"); fi
done
printf 'curl %s\n' "\${logged[*]}" >> "$dir/curl.log"
case " \$* " in
  *" -w "*) printf '%s' "\${FAKE_CURL_STATUS_CODE:-200}"; exit "\${FAKE_CURL_STATUS:-0}" ;;
  *" -D "*) printf '%s' "\${FAKE_CURL_HEADERS:-}"; exit "\${FAKE_CURL_STATUS:-0}" ;;
  *" -o /dev/null "*)
    if [ -f "$dir/pf.pid" ] && kill -0 "\$(cat "$dir/pf.pid" 2> /dev/null)" 2> /dev/null; then
      exit 0
    fi
    exit 7 ;;
  *) printf '%s' "\${FAKE_CURL_BODY:-}"; exit "\${FAKE_CURL_STATUS:-0}" ;;
esac
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "secret" ]; then
  if [ "\${5:-}" = "drycc-registry-tls" ]; then
    case "\$*" in
      *' -o json')
        if [ -n "\${FAKE_TLS_SECRET_JSON:-}" ]; then
          printf '%s' "\$FAKE_TLS_SECRET_JSON"
        else
          printf '%s' '{"data":{"ca.key":"Y2Eta2V5","ca.crt":"Y2EtY3J0","tls.key":"dGxzLWtleQ==","tls.crt":"dGxzLWNydA=="}}'
        fi ;;
      *'{.data.ca\.crt}'*) printf '%s' "\${FAKE_REGISTRY_CA_CRT:-ZGlzcG9zYWJsZS1jYQ==}" ;;
    esac
    exit "\${FAKE_SECRET_GET_STATUS:-0}"
  fi
  case "\$*" in
    *'{.data.username}'*) printf '%s' "\${FAKE_REGISTRY_USERNAME-test-user}" | base64 | tr -d '\n' ;;
    *'{.data.password}'*) printf '%s' "\${FAKE_REGISTRY_PASSWORD-test-password}" | base64 | tr -d '\n' ;;
  esac
  exit "\${FAKE_SECRET_GET_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "port-forward" ]; then
  printf '%s\n' "\$\$" > "$dir/pf.pid"
  exec sleep "\${FAKE_PORT_FORWARD_SLEEP:-30}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "exec" ]; then
  case "\$*" in
    *"printenv DRYCC_REGISTRY_CONFIG"*) printf '%s' "\${FAKE_GC_CONFIG-/opt/drycc/registry/etc/config.yml}"; exit 0 ;;
    *"printenv PATH"*) printf '%s' "\${FAKE_GC_PATH:-/usr/bin:/bin}"; exit 0 ;;
    *"garbage-collect"*) printf '%s' "\${FAKE_GC_OUTPUT:-}"; exit "\${FAKE_GC_STATUS:-0}" ;;
    *) printf '%s' "\${FAKE_EXEC_OUTPUT:-}"; exit "\${FAKE_EXEC_STATUS:-0}" ;;
  esac
fi
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "cronjob" ]; then
  case "\$*" in
    *"-o yaml"*) printf '%s' "\${FAKE_CRONJOB_YAML:-}" ;;
  esac
  exit "\${FAKE_CRONJOB_GET_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "serviceaccount" ]; then
  exit "\${FAKE_SERVICEACCOUNT_GET_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "create" ] && [ "\$4" = "job" ]; then
  exit "\${FAKE_JOB_CREATE_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "wait" ]; then
  exit "\${FAKE_JOB_WAIT_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "delete" ] && [ "\$4" = "job" ]; then
  exit 0
fi
case "\$*" in
  *' -f -') cat > "$dir/gc-apply-stdin.yaml" ;;
esac
exit 0
EOF
  chmod +x "$dir/curl" "$dir/kubectl"
}

push_test_image_v2_pulls_tags_pushes_and_records_digest() {
  local dir="$TEST_TMP/push-v2-ok"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_IMAGE_EXISTS=1
    export FAKE_IMAGE_DIGEST=sha256:pushed-digest-v2
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    push_test_image_v2 || exit 1
    [ "$REGISTRY_PUSHED_DIGEST_V2" = "sha256:pushed-digest-v2" ] || exit 1
  ) > /dev/null 2>&1 || return 1
  grep -q '^podman pull docker.io/library/alpine:3.20$' "$dir/podman.log" || return 1
  grep -q '^podman tag docker.io/library/alpine:3.20 127.0.0.1:15000/e2e:v2$' "$dir/podman.log" || return 1
  grep -q "^podman push --creds REDACTED --cert-dir $E2E_TMP/registry-image-client-certs --tls-verify=true --digestfile $E2E_TMP/registry-pushed-digest-v2 127.0.0.1:15000/e2e:v2$" "$dir/podman.log" || return 1
  assert_podman_registry_tls "$dir" push || return 1
  ! grep -q 'test-password' "$dir/podman.log" || return 1
}

pull_test_image_v2_pulls_and_compares_digest() {
  local dir="$TEST_TMP/pull-v2-ok"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_IMAGE_DIGEST=sha256:pushed-digest-v2
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    REGISTRY_PUSHED_DIGEST_V2=sha256:pushed-digest-v2
    pull_test_image_v2
  ) > /dev/null 2>&1 || return 1
  grep -q "^podman pull --creds REDACTED --cert-dir $E2E_TMP/registry-image-client-certs --tls-verify=true 127.0.0.1:15000/e2e:v2$" "$dir/podman.log" || return 1
  assert_podman_registry_tls "$dir" pull || return 1
  ! grep -q 'test-password' "$dir/podman.log" || return 1
}

registry_blob_path_formats_the_data_object() {
  local out
  out=$(registry_blob_path sha256:abcdef0123456789)
  [ "$out" = "registry/docker/registry/v2/blobs/sha256/ab/abcdef0123456789/data" ]
}

registry_path_absent_requires_empty_listing_and_rclone_success() {
  local dir="$TEST_TMP/path-absent"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_EXEC_OUTPUT=
    registry_path_absent registry/docker/registry/v2/blobs/sha256/ab/abcdef/data || exit 1
    # A non-empty listing means the blob is still present.
    export FAKE_EXEC_OUTPUT='data'
    registry_path_absent registry/docker/registry/v2/blobs/sha256/ab/abcdef/data && exit 1
    exit 0
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc-registry exec deploy/drycc-registry -- /opt/drycc/rclone/bin/rclone lsf storage:registry/registry/docker/registry/v2/blobs/sha256/ab/abcdef/data$' "$dir/kubectl.log" || return 1
  # A failing rclone must never be treated as "absent".
  (
    export PATH="$dir"
    export FAKE_EXEC_STATUS=1
    registry_path_absent registry/docker/registry/v2/blobs/sha256/ab/abcdef/data
  ) > /dev/null 2>&1 && return 1
  return 0
}

registry_manifest_config_digest_parses_config() {
  local dir="$TEST_TMP/config-digest-ok" out
  make_gc_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_CURL_BODY='{"config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:cfgdigest"}}'
    REGISTRY_USERNAME=test-user
    REGISTRY_PASSWORD=test-password
    registry_manifest_config_digest e2e sha256:manifestdigest
  ) || return 1
  [ "$out" = "sha256:cfgdigest" ] || return 1
  grep -q 'https://drycc-registry:15000/v2/e2e/manifests/sha256:manifestdigest' "$dir/curl.log" || return 1
  grep -q -- '-u REDACTED' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log" || return 1
}

registry_manifest_config_digest_fails_on_bad_json_missing_config_or_curl_error() {
  local dir="$TEST_TMP/config-digest-bad"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='not-json'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_config_digest e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='{"layers":[]}'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_config_digest e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=7
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_config_digest e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  return 0
}

registry_manifest_status_prints_the_http_code() {
  local dir="$TEST_TMP/manifest-status" out
  make_gc_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_CURL_STATUS_CODE=404
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_status e2e sha256:m
  ) || return 1
  [ "$out" = "404" ] || return 1
  grep -q 'https://drycc-registry:15000/v2/e2e/manifests/sha256:m' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log" || return 1
}

registry_delete_manifest_accepts_202_only() {
  local dir="$TEST_TMP/delete-ok"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS_CODE=202
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_delete_manifest e2e sha256:m
  ) > /dev/null 2>&1 || return 1
  grep -q -- '-X DELETE' "$dir/curl.log" || return 1
  grep -q 'https://drycc-registry:15000/v2/e2e/manifests/sha256:m' "$dir/curl.log" || return 1
  grep -q -- '-u REDACTED' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log" || return 1
  # Any non-202 status or a curl error must fail.
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS_CODE=404
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_delete_manifest e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=7
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_delete_manifest e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  return 0
}

registry_tag_absent_matches_exact_non_membership() {
  local dir="$TEST_TMP/tag-absent"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='{"name":"e2e","tags":["v2"]}'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_tag_absent e2e v1 || exit 1
    registry_tag_absent e2e v2 && exit 1
    # A null tags field means nothing is present.
    export FAKE_CURL_BODY='{"name":"e2e","tags":null}'
    registry_tag_absent e2e v1 || exit 1
    exit 0
  ) > /dev/null 2>&1 || return 1
  # A curl error must never be treated as "absent".
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=7
    export FAKE_CURL_BODY='{"name":"e2e","tags":["v2"]}'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_tag_absent e2e v1
  ) > /dev/null 2>&1 && return 1
  return 0
}

run_real_gc_execs_garbage_collect_with_delete_untagged() {
  local dir="$TEST_TMP/gc-ok"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    run_real_gc
  ) > /dev/null 2>&1 || return 1
  grep -q 'printenv DRYCC_REGISTRY_CONFIG' "$dir/kubectl.log" || return 1
  grep -q '/bin/start-registry garbage-collect /opt/drycc/registry/etc/config.yml --delete-untagged' "$dir/kubectl.log" || return 1
  # The rclone bin dir is prepended to the pod PATH for the exec invocation.
  grep -q 'PATH=/opt/drycc/rclone/bin:' "$dir/kubectl.log" || return 1
}

run_real_gc_fails_on_gc_error_or_empty_config() {
  local dir="$TEST_TMP/gc-bad"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_GC_STATUS=1
    run_real_gc
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_GC_CONFIG=
    run_real_gc
  ) > /dev/null 2>&1 && return 1
  return 0
}

# The FAKE_CRONJOB_YAML literal carries ${DRYCC_REGISTRY_CONFIG} verbatim to
# match the chart template, not a shell expansion (SC2016).
# shellcheck disable=SC2016
verify_gc_cronjob_asserts_template_runs_and_deletes_job() {
  local dir="$TEST_TMP/cronjob-ok"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CRONJOB_YAML='args:
- /usr/bin/env
- bash
- -ec
- |
  start-registry garbage-collect ${DRYCC_REGISTRY_CONFIG} --dry-run --delete-untagged'
    verify_gc_cronjob
  ) > /dev/null 2>&1 || return 1
  grep -q 'get cronjob drycc-registry-cronjob-daily' "$dir/kubectl.log" || return 1
  grep -q 'get serviceaccount drycc-registry' "$dir/kubectl.log" || return 1
  ! grep -q 'create serviceaccount' "$dir/kubectl.log" || return 1
  grep -q 'create job --from=cronjob/drycc-registry-cronjob-daily registry-e2e-gc-check' "$dir/kubectl.log" || return 1
  grep -q 'wait --for=condition=complete job/registry-e2e-gc-check --timeout=300s' "$dir/kubectl.log" || return 1
  grep -q 'delete job registry-e2e-gc-check' "$dir/kubectl.log" || return 1
}

# shellcheck disable=SC2016
verify_gc_cronjob_fails_on_missing_cronjob_or_args() {
  local dir="$TEST_TMP/cronjob-bad"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CRONJOB_GET_STATUS=1
    verify_gc_cronjob
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CRONJOB_YAML='args: ["something-else"]'
    verify_gc_cronjob
  ) > /dev/null 2>&1 && return 1
  # garbage-collect and --dry-run present but --delete-untagged missing: the
  # documented command is incomplete, so it must still fail.
  (
    export PATH="$dir"
    export FAKE_CRONJOB_YAML='start-registry garbage-collect ${DRYCC_REGISTRY_CONFIG} --dry-run'
    verify_gc_cronjob
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CRONJOB_YAML='start-registry garbage-collect ${DRYCC_REGISTRY_CONFIG} --dry-run --delete-untagged'
    export FAKE_SERVICEACCOUNT_GET_STATUS=1
    verify_gc_cronjob
  ) > /dev/null 2>&1 && return 1
  return 0
}

# kubectl's YAML re-marshaling can fold the multi-line GC script across output
# lines, breaking a contiguous full-command match. The token-level check must
# still accept it (YAML folding breaks only at spaces, never within a token).
# shellcheck disable=SC2016
verify_gc_cronjob_matches_folded_gc_script() {
  local dir="$TEST_TMP/cronjob-folded"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CRONJOB_YAML='args:
- /usr/bin/env
- bash
- -ec
- "# run garbage collect\nstart-registry garbage-collect ${DRYCC_REGISTRY_CONFIG}
  --dry-run --delete-untagged\n"'
    verify_gc_cronjob
  ) > /dev/null 2>&1 || return 1
  grep -q 'create job --from=cronjob/drycc-registry-cronjob-daily registry-e2e-gc-check' "$dir/kubectl.log" || return 1
}

# shellcheck disable=SC2016
verify_gc_cronjob_deletes_job_even_when_wait_fails() {
  local dir="$TEST_TMP/cronjob-waitfail"
  make_gc_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CRONJOB_YAML='start-registry garbage-collect ${DRYCC_REGISTRY_CONFIG} --dry-run --delete-untagged'
    export FAKE_JOB_WAIT_STATUS=1
    verify_gc_cronjob
  ) > /dev/null 2>&1 && return 1
  # The one-off job is still deleted even though the wait failed.
  grep -q 'delete job registry-e2e-gc-check' "$dir/kubectl.log" || return 1
}

# Static scenario wiring: delete-gc pushes both images, deletes the v1
# manifest, runs the real GC, asserts the v1 blob gone / v2 blob present,
# pulls v2 back, and verifies the CronJob. The grep patterns match the
# scenario source literally ($variables inside single quotes are intentional).
# shellcheck disable=SC2016
delete_gc_scenario_wires_delete_gc_and_cronjob() {
  local f="$SCRIPT_DIR/registry-e2e.sh"
  grep -q 'push_test_image_v2' "$f" || return 1
  grep -q 'registry_delete_manifest "$E2E_TEST_REPO" "$REGISTRY_PUSHED_DIGEST"' "$f" || return 1
  grep -q 'run_real_gc' "$f" || return 1
  grep -q 'registry_path_absent "$v1_blob"' "$f" || return 1
  grep -q 'registry_path_exists "$v2_blob"' "$f" || return 1
  grep -q 'pull_test_image_v2' "$f" || return 1
  grep -q 'verify_gc_cronjob' "$f" || return 1
}

check "push_test_image_v2 pulls alpine, retags e2e:v2, pushes, records the digest" \
  push_test_image_v2_pulls_tags_pushes_and_records_digest
check "pull_test_image_v2 pulls e2e:v2 with redacted creds and matches the digest" \
  pull_test_image_v2_pulls_and_compares_digest
check "registry_blob_path formats the blob data object path" \
  registry_blob_path_formats_the_data_object
check "registry_path_absent requires an empty listing and a succeeding rclone" \
  registry_path_absent_requires_empty_listing_and_rclone_success
check "registry_manifest_config_digest parses the config digest without leaking creds" \
  registry_manifest_config_digest_parses_config
check "registry_manifest_config_digest fails on bad JSON, missing config, or curl error" \
  registry_manifest_config_digest_fails_on_bad_json_missing_config_or_curl_error
check "registry_manifest_status prints the HTTP status code" \
  registry_manifest_status_prints_the_http_code
check "registry_delete_manifest accepts only 202 and never leaks the credential" \
  registry_delete_manifest_accepts_202_only
check "registry_tag_absent matches exact non-membership and rejects curl errors" \
  registry_tag_absent_matches_exact_non_membership
check "run_real_gc execs start-registry garbage-collect --delete-untagged" \
  run_real_gc_execs_garbage_collect_with_delete_untagged
check "run_real_gc fails loudly on a GC error or an empty config" \
  run_real_gc_fails_on_gc_error_or_empty_config
check "verify_gc_cronjob asserts the template, runs the job, and deletes it" \
  verify_gc_cronjob_asserts_template_runs_and_deletes_job
check "verify_gc_cronjob fails on a missing CronJob, GC args, or ServiceAccount" \
  verify_gc_cronjob_fails_on_missing_cronjob_or_args
check "verify_gc_cronjob matches a folded multi-line GC script (token-level)" \
  verify_gc_cronjob_matches_folded_gc_script
check "verify_gc_cronjob deletes the job even when the wait fails" \
  verify_gc_cronjob_deletes_job_even_when_wait_fails
check "delete-gc scenario wires delete, real GC, blob assertions, and the CronJob" \
  delete_gc_scenario_wires_delete_gc_and_cronjob

# ------------------------------------------- extended (redirect/proxy) helpers

# make_extended_sandbox <dir>: extend the GC sandbox with the fakes the extended
# helpers need: helm `status` (FAKE_HELM_STATUS, for ensure_base_install's reuse
# vs install path); kubectl `get deployment` image (FAKE_DEPLOY_IMAGE, for
# upgrade_chart's tag derivation), `get node` InternalIP (FAKE_NODE_IP),
# `port-forward svc/drycc-storage` (a background process recording storage-pf.pid),
# and the daemonset rollout/Ready wait; a curl whose `-w` body fetch writes
# FAKE_CURL_BODY to the -o output file (the byte-level redirect verification
# hashes it with the real sha256sum); and a URL-aware curl readiness probe so the
# registry (15000) and storage (9000) forwards each wait on their own live PID.
make_extended_sandbox() {
  local dir=$1
  make_gc_sandbox "$dir"
  ln -sf "$(command -v sha256sum)" "$dir/sha256sum"
  cat > "$dir/helm" << EOF
#!/usr/bin/env bash
printf 'helm %s\n' "\$*" >> "$dir/helm.log"
if [ "\$1" = "status" ]; then exit "\${FAKE_HELM_STATUS:-1}"; fi
if [ "\$1" = "version" ]; then printf 'v4.2.0+g0646808\n'; fi
exit 0
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "secret" ]; then
  if [ "\${5:-}" = "drycc-registry-tls" ]; then
    case "\$*" in
      *' -o json')
        if [ -n "\${FAKE_TLS_SECRET_JSON:-}" ]; then
          printf '%s' "\$FAKE_TLS_SECRET_JSON"
        else
          printf '%s' '{"data":{"ca.key":"Y2Eta2V5","ca.crt":"Y2EtY3J0","tls.key":"dGxzLWtleQ==","tls.crt":"dGxzLWNydA=="}}'
        fi ;;
      *'{.data.ca\.crt}'*) printf '%s' "\${FAKE_REGISTRY_CA_CRT:-ZGlzcG9zYWJsZS1jYQ==}" ;;
    esac
    exit "\${FAKE_SECRET_GET_STATUS:-0}"
  fi
  case "\$*" in
    *'{.data.username}'*) printf '%s' "\${FAKE_REGISTRY_USERNAME-test-user}" | base64 | tr -d '\n' ;;
    *'{.data.password}'*) printf '%s' "\${FAKE_REGISTRY_PASSWORD-test-password}" | base64 | tr -d '\n' ;;
  esac
  exit "\${FAKE_SECRET_GET_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "deployment" ]; then
  printf '%s' "\${FAKE_DEPLOY_IMAGE:-registry.drycc.dev/drycc/registry:e2e-live-tag}"
  exit 0
fi
if [ "\$1" = "-n" ] && [ "\$3" = "port-forward" ]; then
  case "\$4" in
    svc/drycc-storage) printf '%s\n' "\$\$" > "$dir/storage-pf.pid" ;;
    daemonset/drycc-registry-proxy) printf '%s\n' "\$\$" > "$dir/proxy-pf.pid" ;;
    *) printf '%s\n' "\$\$" > "$dir/pf.pid" ;;
  esac
  exec sleep "\${FAKE_PORT_FORWARD_SLEEP:-30}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "exec" ]; then
  case "\$*" in
    *"printenv DRYCC_REGISTRY_CONFIG"*) printf '%s' "\${FAKE_GC_CONFIG-/opt/drycc/registry/etc/config.yml}"; exit 0 ;;
    *"printenv PATH"*) printf '%s' "\${FAKE_GC_PATH:-/usr/bin:/bin}"; exit 0 ;;
    *"garbage-collect"*) printf '%s' "\${FAKE_GC_OUTPUT:-}"; exit "\${FAKE_GC_STATUS:-0}" ;;
    *) printf '%s' "\${FAKE_EXEC_OUTPUT:-}"; exit "\${FAKE_EXEC_STATUS:-0}" ;;
  esac
fi
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "cronjob" ]; then
  case "\$*" in *"-o yaml"*) printf '%s' "\${FAKE_CRONJOB_YAML:-}" ;; esac
  exit "\${FAKE_CRONJOB_GET_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "serviceaccount" ]; then
  exit "\${FAKE_SERVICEACCOUNT_GET_STATUS:-0}"
fi
if [ "\$1" = "-n" ] && [ "\$3" = "create" ] && [ "\$4" = "job" ]; then exit "\${FAKE_JOB_CREATE_STATUS:-0}"; fi
if [ "\$1" = "-n" ] && [ "\$3" = "wait" ]; then exit "\${FAKE_JOB_WAIT_STATUS:-0}"; fi
if [ "\$1" = "-n" ] && [ "\$3" = "delete" ] && [ "\$4" = "job" ]; then exit 0; fi
if [ "\$1" = "create" ] && [ "\$2" = "namespace" ]; then
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "\$3"
fi
case "\$*" in *' -f -') cat > "$dir/apply-stdin.yaml" ;; esac
exit 0
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
logged=()
redact=0
for a in "\$@"; do
  if [ "\$redact" = 1 ]; then logged+=(REDACTED); redact=0
  elif [ "\$a" = "--creds" ]; then logged+=("\$a"); redact=1
  else logged+=("\$a"); fi
done
printf 'podman %s\n' "\${logged[*]}" >> "$dir/podman.log"
if [ "\$1" = "push" ] || [ "\$1" = "pull" ]; then
  printf 'podman-%s HOSTALIASES=%s GODEBUG=%s HTTPS_PROXY=%s HTTP_PROXY=%s\n' \
    "\$1" "\${HOSTALIASES:-}" "\${GODEBUG:-}" "\${HTTPS_PROXY:-}" "\${HTTP_PROXY:-}" >> "$dir/podman-tls.log"
fi
if [ "\$1" = "image" ] && [ "\$2" = "exists" ]; then
  [ "\${FAKE_IMAGE_EXISTS:-0}" = "1" ] && exit 1
  exit 0
fi
if [ "\$1" = "exec" ] && [ "\$3" = "crictl" ]; then
  printf 'IMAGE TAG IMAGE ID SIZE\n'
  [ -n "\${FAKE_CRICTL_IMAGES:-}" ] && printf '%s\n' "\$FAKE_CRICTL_IMAGES"
  exit 0
fi
if [ "\$1" = "push" ]; then
  if [ "\${FAKE_PUSH_STATUS:-0}" = "0" ] && [ "\${FAKE_DIGESTFILE_SKIP:-0}" != "1" ]; then
    prev=
    for a in "\$@"; do
      if [ "\$prev" = "--digestfile" ]; then printf '%s\n' "\${FAKE_IMAGE_DIGEST:-}" > "\$a"; fi
      prev=\$a
    done
  fi
  exit "\${FAKE_PUSH_STATUS:-0}"
fi
if [ "\$1" = "pull" ]; then exit "\${FAKE_PULL_STATUS:-0}"; fi
if [ "\$1" = "inspect" ]; then printf '%s\n' "\${FAKE_IMAGE_DIGEST:-}"; exit "\${FAKE_INSPECT_STATUS:-0}"; fi
exit 0
EOF
  cat > "$dir/curl" << EOF
#!/usr/bin/env bash
logged=()
redact=0
for a in "\$@"; do
  if [ "\$redact" = 1 ]; then logged+=(REDACTED); redact=0
  elif [ "\$a" = "-u" ]; then logged+=("\$a"); redact=1
  else logged+=("\$a"); fi
done
printf 'curl %s\n' "\${logged[*]}" >> "$dir/curl.log"
case " \$* " in
  *" -w "*)
    # Model a body fetch: write the canned body to the -o output file (never
    # /dev/null) so sha256-based blob verification sees real bytes.
    prev=
    for a in "\$@"; do
      if [ "\$prev" = "-o" ] && [ "\$a" != "/dev/null" ]; then
        printf '%s' "\${FAKE_CURL_BODY:-}" > "\$a"
      fi
      prev=\$a
    done
    printf '%s' "\${FAKE_CURL_STATUS_CODE:-200}"; exit "\${FAKE_CURL_STATUS:-0}" ;;
  *" -D "*) printf '%s' "\${FAKE_CURL_HEADERS:-}"; exit "\${FAKE_CURL_STATUS:-0}" ;;
  *" -o /dev/null "*)
    case " \$* " in
      *9000*) pidfile="$dir/storage-pf.pid" ;;
      *15555*) pidfile="$dir/proxy-pf.pid" ;;
      *) pidfile="$dir/pf.pid" ;;
    esac
    if [ -f "\$pidfile" ] && kill -0 "\$(cat "\$pidfile" 2> /dev/null)" 2> /dev/null; then exit 0; fi
    exit 7 ;;
  *) printf '%s' "\${FAKE_CURL_BODY:-}"; exit "\${FAKE_CURL_STATUS:-0}" ;;
esac
EOF
  chmod +x "$dir/helm" "$dir/kubectl" "$dir/podman" "$dir/curl"
}

upgrade_chart_upgrades_with_version_and_preloaded_policy() {
  local dir="$TEST_TMP/upgrade-version"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    export VERSION=e2e-unit-tag
    REPO_ROOT="$TEST_TMP/fake-repo"
    upgrade_chart "$TEST_TMP/fake-repo/_tests/values-redirect.yaml"
  ) > /dev/null 2>&1 || return 1
  grep -q "^helm dependency build $TEST_TMP/fake-repo/charts/registry$" "$dir/helm.log" || return 1
  grep -q "^helm upgrade registry $TEST_TMP/fake-repo/charts/registry -n drycc-registry -f $TEST_TMP/fake-repo/_tests/values-redirect.yaml --set imageRegistry=registry.drycc.dev --set imageTag=e2e-unit-tag --set imagePullPolicy=IfNotPresent$" "$dir/helm.log" || return 1
  # An upgrade of an existing release, never a fresh --install.
  ! grep -q 'upgrade --install' "$dir/helm.log"
}

upgrade_chart_derives_tag_from_live_deployment_without_version() {
  local dir="$TEST_TMP/upgrade-derive"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    unset VERSION
    export FAKE_DEPLOY_IMAGE=registry.drycc.dev/drycc/registry:e2e-live-tag
    REPO_ROOT="$TEST_TMP/fake-repo"
    upgrade_chart "$TEST_TMP/fake-repo/_tests/values.yaml"
  ) > /dev/null 2>&1 || return 1
  grep -q 'get deployment drycc-registry' "$dir/kubectl.log" || return 1
  grep -q -- '--set imageTag=e2e-live-tag ' "$dir/helm.log"
}

ensure_base_install_reuses_existing_release() {
  local dir="$TEST_TMP/ensure-reuse"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_HELM_STATUS=0
    REPO_ROOT="$TEST_TMP/fake-repo"
    ensure_base_install
  ) > /dev/null 2>&1 || return 1
  grep -q '^helm status registry -n drycc-registry$' "$dir/helm.log" || return 1
  # Reuse never rebuilds/reinstalls; it only waits for the rollout.
  [ ! -s "$dir/make.log" ] || return 1
  ! grep -q 'upgrade --install' "$dir/helm.log" || return 1
  grep -q 'rollout status deployment/drycc-registry' "$dir/kubectl.log"
}

ensure_base_install_installs_when_release_absent() {
  local dir="$TEST_TMP/ensure-fresh"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_HELM_STATUS=1
    export VERSION=e2e-unit-tag
    export FAKE_CRICTL_IMAGES="$FAKE_CRICTL_ALL"
    CLUSTER=drycc-registry-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    ensure_base_install
  ) > /dev/null 2>&1 || return 1
  # The full self-contained install path ran: build, fixture, chart install.
  grep -q 'podman-build' "$dir/make.log" || return 1
  grep -q 'apply -f '"$TEST_TMP"'/fake-repo/_tests/rustfs.yaml' "$dir/kubectl.log" || return 1
  grep -q 'upgrade --install registry' "$dir/helm.log"
}

registry_storage_redirect_disable_reads_process_env() {
  local dir="$TEST_TMP/redirect-env" out
  make_extended_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_EXEC_OUTPUT=false
    registry_storage_redirect_disable
  ) || return 1
  [ "$out" = "false" ] || return 1
  # The value is read from a process environ scan, not the container printenv.
  grep -q 'REGISTRY_STORAGE_REDIRECT_DISABLE' "$dir/kubectl.log" || return 1
  # No process carrying the variable (empty output, non-zero exec) must fail.
  (
    export PATH="$dir"
    export FAKE_EXEC_OUTPUT=
    export FAKE_EXEC_STATUS=1
    registry_storage_redirect_disable
  ) > /dev/null 2>&1 && return 1
  return 0
}

registry_blob_headers_gets_blob_with_redacted_creds() {
  local dir="$TEST_TMP/blob-headers" headers
  make_extended_sandbox "$dir"
  headers=$(
    export PATH="$dir"
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 307 Temporary Redirect\r\nLocation: http://drycc-storage:9000/registry/docker/registry/v2/blobs/sha256/ab/abcdef/data?X-Amz-Signature=x\r\n\r\n')
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_blob_headers e2e sha256:abcdef
  ) || return 1
  printf '%s' "$headers" | grep -q '307' || return 1
  printf '%s' "$headers" | grep -q 'drycc-storage:9000' || return 1
  grep -q 'https://drycc-registry:15000/v2/e2e/blobs/sha256:abcdef' "$dir/curl.log" || return 1
  grep -q -- '-u REDACTED' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log"
}

port_forward_storage_forwards_service_and_records_pid() {
  local dir="$TEST_TMP/pf-storage"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    port_forward_storage
    pid=$STORAGE_PORT_FORWARD_PID
    [ -n "$pid" ] || exit 1
    kill -0 "$pid" 2> /dev/null || exit 1
    stop_port_forward_storage
    ! kill -0 "$pid" 2> /dev/null || exit 1
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc-registry port-forward svc/drycc-storage 9000:9000$' "$dir/kubectl.log"
}

cleanup_stops_the_storage_port_forward() {
  local dir="$TEST_TMP/pf-storage-cleanup"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-registry-e2e-pf-storage-cleanup
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    port_forward_storage
    pid=$STORAGE_PORT_FORWARD_PID
    cleanup
    ! kill -0 "$pid" 2> /dev/null || exit 1
  ) > /dev/null 2>&1
}

# ------------------------------------------- redirect byte verification (curl)

# The redirect scenario verifies bytes, not a nested podman pull: the manifest
# blob digests are parsed from the stored manifest, and every blob is fetched
# twice (registry-forward chain with -L --resolve, and the manual 307 Location
# re-fetched with --resolve), each body sha256-compared against the blob digest.

manifest_blob_digests_parses_config_and_unique_layers() {
  local dir="$TEST_TMP/manifest-blob-digests" out
  make_extended_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_CURL_BODY='{"config":{"digest":"sha256:cfg"},"layers":[{"digest":"sha256:l1"},{"digest":"sha256:l2"},{"digest":"sha256:l1"}]}'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_blob_digests e2e sha256:manifest
  ) || return 1
  # config first, then the unique layer digests in manifest order (dup gone).
  [ "$out" = "sha256:cfg
sha256:l1
sha256:l2" ] || return 1
  grep -q 'https://drycc-registry:15000/v2/e2e/manifests/sha256:manifest' "$dir/curl.log" || return 1
  grep -q -- '-u REDACTED' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log"
}

manifest_blob_digests_fails_on_bad_json_empty_or_non_sha256() {
  local dir="$TEST_TMP/manifest-blob-digests-bad"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='not-json'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_blob_digests e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  # No config and no layers: nothing to verify, must fail loudly.
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='{}'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_blob_digests e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  # A non-sha256 digest can never be sha256-verified.
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='{"config":{"digest":"md5:abc"},"layers":[]}'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_blob_digests e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=7
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_manifest_blob_digests e2e sha256:m
  ) > /dev/null 2>&1 && return 1
  return 0
}

fetch_blob_verified_matches_body_sha256() {
  local dir="$TEST_TMP/fetch-blob-ok" body digest out
  make_extended_sandbox "$dir"
  body='redirect-blob-bytes-e2e'
  digest="sha256:$(printf '%s' "$body" | sha256sum | awk '{print $1}')"
  out="$dir/blob-out"
  (
    export PATH="$dir"
    export FAKE_CURL_BODY="$body"
    export FAKE_CURL_STATUS_CODE=200
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    fetch_blob_verified "$digest" "$out" \
      "https://drycc-registry:15000/v2/e2e/blobs/$digest" \
      -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD"
  ) > /dev/null 2>&1 || return 1
  [ "$(cat "$out")" = "$body" ] || return 1
  grep -q -- '-u REDACTED' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log"
}

fetch_blob_verified_fails_on_mismatch_status_or_curl_error() {
  local dir="$TEST_TMP/fetch-blob-bad" body digest err
  make_extended_sandbox "$dir"
  body='redirect-blob-bytes-e2e'
  digest="sha256:$(printf '%s' "$body" | sha256sum | awk '{print $1}')"
  # A sha256 mismatch reports both digests, never the credential.
  err=$(
    export PATH="$dir"
    export FAKE_CURL_BODY="$body"
    export FAKE_CURL_STATUS_CODE=200
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    fetch_blob_verified sha256:wrong "$dir/blob-out" \
      "https://drycc-registry:15000/v2/e2e/blobs/sha256:wrong" \
      -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" 2>&1
  ) && return 1
  printf '%s' "$err" | grep -q "$digest" || return 1
  printf '%s' "$err" | grep -q 'sha256:wrong' || return 1
  ! printf '%s' "$err" | grep -q 'test-password' || return 1
  # A non-200 final status (e.g. an unfollowed 307) must fail.
  (
    export PATH="$dir"
    export FAKE_CURL_BODY="$body"
    export FAKE_CURL_STATUS_CODE=307
    fetch_blob_verified "$digest" "$dir/blob-out" "http://127.0.0.1:9000/x"
  ) > /dev/null 2>&1 && return 1
  # A curl transport error must fail.
  (
    export PATH="$dir"
    export FAKE_CURL_BODY="$body"
    export FAKE_CURL_STATUS=7
    fetch_blob_verified "$digest" "$dir/blob-out" "http://127.0.0.1:9000/x"
  ) > /dev/null 2>&1 && return 1
  return 0
}

redirect_location_accepts_307_with_rustfs_location() {
  local dir="$TEST_TMP/redirect-location-ok" out
  make_extended_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 307 Temporary Redirect\r\nLocation: http://drycc-storage:9000/registry/docker/registry/v2/blobs/sha256/ab/abcdef/data?X-Amz-Signature=x\r\n\r\n')
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_redirect_location e2e sha256:abcdef
  ) || return 1
  [ "$out" = "http://drycc-storage:9000/registry/docker/registry/v2/blobs/sha256/ab/abcdef/data?X-Amz-Signature=x" ] || return 1
  grep -q 'https://drycc-registry:15000/v2/e2e/blobs/sha256:abcdef' "$dir/curl.log" || return 1
  grep -q -- '-u REDACTED' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log"
}

redirect_location_rejects_non_307_missing_or_foreign_location() {
  local dir="$TEST_TMP/redirect-location-bad"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_HEADERS='HTTP/1.1 200 OK'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_redirect_location e2e sha256:abcdef
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 307 Temporary Redirect\r\n\r\n')
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_redirect_location e2e sha256:abcdef
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 307 Temporary Redirect\r\nLocation: http://other-storage:9000/data\r\n\r\n')
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_redirect_location e2e sha256:abcdef
  ) > /dev/null 2>&1 && return 1
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS=7
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    registry_redirect_location e2e sha256:abcdef
  ) > /dev/null 2>&1 && return 1
  return 0
}

verify_redirected_blob_checks_chain_and_target_with_resolve() {
  local dir="$TEST_TMP/verify-redirect-blob" body digest
  make_extended_sandbox "$dir"
  body='redirect-blob-bytes-e2e'
  digest="sha256:$(printf '%s' "$body" | sha256sum | awk '{print $1}')"
  (
    export PATH="$dir"
    export FAKE_CURL_BODY="$body"
    export FAKE_CURL_STATUS_CODE=200
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 307 Temporary Redirect\r\nLocation: http://drycc-storage:9000/registry/docker/registry/v2/blobs/sha256/ab/abcdef/data?X-Amz-Signature=x\r\n\r\n')
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    verify_redirected_blob e2e "$digest"
  ) > /dev/null 2>&1 || return 1
  # The chain fetch starts at the registry forward, follows the redirect with
  # --resolve, and carries the (redacted) credential.
  grep -q -- "-L --resolve drycc-storage:9000:127.0.0.1 -u REDACTED https://drycc-registry:15000/v2/e2e/blobs/$digest" "$dir/curl.log" || return 1
  # The manual target fetch re-fetches the Location with --resolve and never
  # sends the registry credential to the storage target.
  grep -q -- '--resolve drycc-storage:9000:127.0.0.1 http://drycc-storage:9000/registry' "$dir/curl.log" || return 1
  ! grep -q -- '-u REDACTED http://drycc-storage' "$dir/curl.log" || return 1
  ! grep -q 'test-password' "$dir/curl.log" || return 1
  # No nested podman client is involved anywhere.
  ! grep -q 'podman run' "$dir/podman.log" 2> /dev/null || return 1
}

verify_redirected_blob_fails_on_bad_bytes_or_missing_redirect() {
  local dir="$TEST_TMP/verify-redirect-blob-bad" digest
  make_extended_sandbox "$dir"
  digest="sha256:$(printf '%s' 'redirect-blob-bytes-e2e' | sha256sum | awk '{print $1}')"
  # The served bytes do not hash to the blob digest: must fail.
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='tampered-bytes'
    export FAKE_CURL_STATUS_CODE=200
    export FAKE_CURL_HEADERS
    FAKE_CURL_HEADERS=$(printf 'HTTP/1.1 307 Temporary Redirect\r\nLocation: http://drycc-storage:9000/data\r\n\r\n')
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    verify_redirected_blob e2e "$digest"
  ) > /dev/null 2>&1 && return 1
  # The blob GET does not redirect (200): the 307 assertion must fail.
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='redirect-blob-bytes-e2e'
    export FAKE_CURL_STATUS_CODE=200
    export FAKE_CURL_HEADERS='HTTP/1.1 200 OK'
    REGISTRY_USERNAME=test-user; REGISTRY_PASSWORD=test-password
    verify_redirected_blob e2e "$digest"
  ) > /dev/null 2>&1 && return 1
  return 0
}

port_forward_proxy_forwards_daemonset_and_records_pid() {
  local dir="$TEST_TMP/pf-proxy"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    port_forward_proxy
    pid=$REGISTRY_PROXY_PORT_FORWARD_PID
    [ -n "$pid" ] || exit 1
    [ "$REGISTRY_PROXY_BASE" = "http://127.0.0.1:15555" ] || exit 1
    kill -0 "$pid" 2> /dev/null || exit 1
    stop_port_forward_proxy
    ! kill -0 "$pid" 2> /dev/null || exit 1
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc-registry port-forward daemonset/drycc-registry-proxy 15555:8080$' "$dir/kubectl.log"
}

cleanup_stops_the_proxy_port_forward() {
  local dir="$TEST_TMP/pf-proxy-cleanup"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-registry-e2e-pf-proxy-cleanup
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    port_forward_proxy
    pid=$REGISTRY_PROXY_PORT_FORWARD_PID
    cleanup
    ! kill -0 "$pid" 2> /dev/null || exit 1
  ) > /dev/null 2>&1
}

proxy_catalog_has_matches_without_client_credentials() {
  local dir="$TEST_TMP/proxy-catalog"
  make_extended_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_BODY='{"repositories":["e2e","other"]}'
    REGISTRY_PROXY_BASE=http://172.18.0.2:5555
    proxy_catalog_has e2e || exit 1
    proxy_catalog_has missing && exit 1
    exit 0
  ) > /dev/null 2>&1 || return 1
  grep -q 'http://172.18.0.2:5555/v2/_catalog' "$dir/curl.log" || return 1
  # Unauthenticated: no -u credential is sent through the proxy.
  ! grep -q -- '-u ' "$dir/curl.log"
}

proxy_write_status_prints_code_for_post_and_put() {
  local dir="$TEST_TMP/proxy-write" out
  make_extended_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_CURL_STATUS_CODE=403
    REGISTRY_PROXY_BASE=http://172.18.0.2:5555
    proxy_write_status POST
  ) || return 1
  [ "$out" = "403" ] || return 1
  grep -q -- '-X POST' "$dir/curl.log" || return 1
  grep -q 'http://172.18.0.2:5555/v2/e2e/blobs/uploads/' "$dir/curl.log" || return 1
  (
    export PATH="$dir"
    export FAKE_CURL_STATUS_CODE=403
    REGISTRY_PROXY_BASE=http://172.18.0.2:5555
    proxy_write_status PUT
  ) > /dev/null 2>&1 || return 1
  grep -q -- '-X PUT' "$dir/curl.log"
}

# Static scenario wiring: redirect upgrades to values-redirect.yaml, replaces the
# pod, asserts the process env, parses the manifest blob digests, byte-verifies
# every blob through the redirect (curl --resolve), then reverts to values.yaml,
# re-asserts the inline 200 blob GET, and pulls again. proxy waits for the
# DaemonSet, forwards it, and asserts the unauthenticated catalog, the 403
# writes, and the 401. The grep patterns match the scenario source literally
# ($variables intentional).
# shellcheck disable=SC2016
redirect_scenario_wires_upgrade_env_redirect_and_revert() {
  local f="$SCRIPT_DIR/registry-e2e.sh"
  grep -q 'ensure_base_install' "$f" || return 1
  grep -q 'upgrade_chart "$REPO_ROOT/_tests/values-redirect.yaml"' "$f" || return 1
  grep -q 'replace_registry_pod' "$f" || return 1
  grep -q 'registry_storage_redirect_disable' "$f" || return 1
  grep -q 'registry_manifest_blob_digests "$E2E_TEST_REPO" "$REGISTRY_PUSHED_DIGEST"' "$f" || return 1
  # The manifest bytes are verified inline (a manifest digest is not a
  # repository-linked blob; the blobs endpoint would answer 404).
  grep -q 'fetch_blob_verified "$REGISTRY_PUSHED_DIGEST"' "$f" || return 1
  grep -q 'port_forward_storage' "$f" || return 1
  grep -q 'verify_redirected_blob "$E2E_TEST_REPO" "$digest"' "$f" || return 1
  grep -q 'upgrade_chart "$REPO_ROOT/_tests/values.yaml"' "$f" || return 1
  grep -q 'registry_blob_headers "$E2E_TEST_REPO" "$config"' "$f" || return 1
  grep -q 'fetch_blob_verified "$config"' "$f" || return 1
  grep -q 'pull_test_image' "$f" || return 1
}

# The nested-podman redirect client is gone for good: no client image, no
# host-network pull container, no hosts overlay anywhere in the suite.
redirect_suite_has_no_nested_podman_client() {
  local lib="$SCRIPT_DIR/e2e_lib.sh" f="$SCRIPT_DIR/registry-e2e.sh"
  ! grep -q 'quay.io/podman/stable' "$lib" "$f" || return 1
  ! grep -q 'E2E_REDIRECT_PULL_IMAGE' "$lib" "$f" || return 1
  ! grep -q 'registry_redirect_hosts_file' "$lib" "$f" || return 1
  ! grep -q 'pull_image_ref_redirected' "$lib" "$f" || return 1
  ! grep -q 'podman run' "$lib" "$f" || return 1
}

# shellcheck disable=SC2016
proxy_scenario_wires_daemonset_forward_catalog_and_denied_writes() {
  local f="$SCRIPT_DIR/registry-e2e.sh"
  grep -q 'rollout status daemonset/drycc-registry-proxy' "$f" || return 1
  grep -q 'port_forward_proxy' "$f" || return 1
  grep -q 'proxy_catalog_has "$E2E_TEST_REPO"' "$f" || return 1
  grep -q 'proxy_write_status "$method"' "$f" || return 1
  grep -q 'assert_v2_status 401' "$f" || return 1
}

check "upgrade_chart upgrades with VERSION and IfNotPresent (never --install)" \
  upgrade_chart_upgrades_with_version_and_preloaded_policy
check "upgrade_chart derives imageTag from the live Deployment when VERSION is unset" \
  upgrade_chart_derives_tag_from_live_deployment_without_version
check "ensure_base_install reuses an existing release without rebuilding" \
  ensure_base_install_reuses_existing_release
check "ensure_base_install runs the full install when the release is absent" \
  ensure_base_install_installs_when_release_absent
check "registry_storage_redirect_disable reads the process env and fails when unset" \
  registry_storage_redirect_disable_reads_process_env
check "registry_blob_headers GETs the blob with redacted creds and captures headers" \
  registry_blob_headers_gets_blob_with_redacted_creds
check "port_forward_storage forwards svc/drycc-storage 9000:9000 and records/stops the PID" \
  port_forward_storage_forwards_service_and_records_pid
check "cleanup stops the recorded storage port-forward" \
  cleanup_stops_the_storage_port_forward
check "registry_manifest_blob_digests parses config + unique layer digests" \
  manifest_blob_digests_parses_config_and_unique_layers
check "registry_manifest_blob_digests fails on bad JSON, empty, non-sha256, curl error" \
  manifest_blob_digests_fails_on_bad_json_empty_or_non_sha256
check "fetch_blob_verified accepts a body whose sha256 matches the blob digest" \
  fetch_blob_verified_matches_body_sha256
check "fetch_blob_verified fails on sha256 mismatch, non-200, or curl error" \
  fetch_blob_verified_fails_on_mismatch_status_or_curl_error
check "registry_redirect_location accepts 307 and prints the RustFS Location" \
  redirect_location_accepts_307_with_rustfs_location
check "registry_redirect_location rejects non-307, missing/foreign Location, curl error" \
  redirect_location_rejects_non_307_missing_or_foreign_location
check "verify_redirected_blob fetches chain and target with --resolve and matches bytes" \
  verify_redirected_blob_checks_chain_and_target_with_resolve
check "verify_redirected_blob fails on bad bytes or a missing redirect" \
  verify_redirected_blob_fails_on_bad_bytes_or_missing_redirect
check "port_forward_proxy forwards daemonset/drycc-registry-proxy 15555:8080 and records/stops the PID" \
  port_forward_proxy_forwards_daemonset_and_records_pid
check "cleanup stops the recorded proxy port-forward" \
  cleanup_stops_the_proxy_port_forward
check "proxy_catalog_has matches exact membership without client credentials" \
  proxy_catalog_has_matches_without_client_credentials
check "proxy_write_status prints the HTTP code for POST and PUT" \
  proxy_write_status_prints_code_for_post_and_put
check "redirect scenario wires upgrade, env assertion, byte verification, and revert" \
  redirect_scenario_wires_upgrade_env_redirect_and_revert
check "redirect suite has no nested podman client, image, or hosts overlay" \
  redirect_suite_has_no_nested_podman_client
check "proxy scenario wires the DaemonSet, forward, catalog, denied writes, and 401" \
  proxy_scenario_wires_daemonset_forward_catalog_and_denied_writes

# ------------------------------------------------------- container smoke TLS

container_smoke_uses_disposable_tls_material() {
  local dir="$TEST_TMP/container-smoke-tls"
  mkdir -p "$dir"
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$dir/podman.log"
if [ "\$1" = "run" ]; then
  count=\$(cat "$dir/run-count" 2> /dev/null || printf '0')
  count=\$((count + 1))
  printf '%s\n' "\$count" > "$dir/run-count"
  printf 'job%s\n' "\$count"
  exit 0
fi
if [ "\$1" = "inspect" ]; then
  case "\$*" in
    *job1*) printf '172.18.0.2\n' ;;
    *job2*) printf '172.18.0.3\n' ;;
    *job3*) printf '172.18.0.4\n' ;;
  esac
fi
exit 0
EOF
  cat > "$dir/wait-for-port" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$dir/curl" << 'EOF'
#!/usr/bin/env bash
case " $* " in
  *' -X POST '*) printf '403' ;;
  *) printf '200' ;;
esac
EOF
  chmod +x "$dir/podman" "$dir/wait-for-port" "$dir/curl"
  PATH="$dir:$PATH" bash "$SCRIPT_DIR/../contrib/ci/test.sh" fake-registry-image \
    > "$dir/run.log" 2>&1 || return 1
  grep -q -- '-e REGISTRY_HTTP_TLS_CERTIFICATE=/opt/drycc/registry/tls/tls.crt' "$dir/podman.log" || return 1
  grep -q -- '-e REGISTRY_HTTP_TLS_KEY=/opt/drycc/registry/tls/tls.key' "$dir/podman.log" || return 1
  grep -q -- ':/opt/drycc/registry/tls:ro' "$dir/podman.log" || return 1
  grep -q -- '--add-host drycc-registry:172.18.0.3' "$dir/podman.log" || return 1
  grep -q -- '-e DRYCC_REGISTRY_HOST=drycc-registry:5000' "$dir/podman.log" || return 1
  grep -q -- ':/opt/drycc/nginx/tls:ro' "$dir/podman.log" || return 1
  ! grep -q -- 'ca.key:/opt' "$dir/podman.log" || return 1
  grep -q 'chmod 0755' "$dir/run.log" || return 1
  grep -q 'openssl req' "$dir/run.log" || return 1
  grep -q 'openssl x509' "$dir/run.log" || return 1

  # An early failure must still remove the whole disposable key directory.
  cat > "$dir/wait-for-port" << 'EOF'
#!/usr/bin/env bash
exit 1
EOF
  mkdir -p "$dir/early-tmp"
  PATH="$dir:$PATH" TMPDIR="$dir/early-tmp" \
    bash "$SCRIPT_DIR/../contrib/ci/test.sh" fake-registry-image \
    > "$dir/early.log" 2>&1 && return 1
  [ -z "$(ls -A "$dir/early-tmp")" ]
}

check "container smoke uses disposable TLS and verifies the named registry upstream" \
  container_smoke_uses_disposable_tls_material

# ------------------------------------------------------- fixture static checks

# The fixture must wire exactly what the chart's on-cluster storage mode
# reads: Service/drycc-storage:9000 and Secret/storage-creds with
# accesskey/secretkey, all in the fixed drycc-registry namespace.
rustfs_yaml_wires_storage_service_and_creds() {
  local f="$SCRIPT_DIR/rustfs.yaml"
  [ -f "$f" ] || return 1
  grep -q 'name: drycc-storage' "$f" || return 1
  grep -q 'kind: Service' "$f" || return 1
  grep -q 'port: 9000' "$f" || return 1
  grep -q 'name: storage-creds' "$f" || return 1
  grep -q 'accesskey:' "$f" || return 1
  grep -q 'secretkey:' "$f" || return 1
  grep -q 'namespace: drycc-registry' "$f" || return 1
  # The credentials the fixture serves must match the Secret the chart reads.
  grep -q 'RUSTFS_ACCESS_KEY' "$f" || return 1
  grep -q 'RUSTFS_SECRET_KEY' "$f" || return 1
  grep -q 'key: accesskey' "$f" || return 1
  grep -q 'key: secretkey' "$f" || return 1
}

rustfs_yaml_pins_image_and_probes_readiness() {
  local f="$SCRIPT_DIR/rustfs.yaml"
  [ -f "$f" ] || return 1
  # Tag reference in the manifest (the harness preload enforces the digest;
  # podman save rewrites it, so a digest reference could never resolve from
  # a preloaded archive). The verified digest is recorded in a comment.
  grep -q 'image: docker.io/rustfs/rustfs:1.0.7' "$f" || return 1
  grep -q 'sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c' "$f" || return 1
  grep -q 'imagePullPolicy: IfNotPresent' "$f" || return 1
  grep -q 'readinessProbe:' "$f" || return 1
  grep -q 'server' "$f" || return 1
  grep -q -- '--address=:9000' "$f" || return 1
  grep -q 'emptyDir: {}' "$f" || return 1
}

# init-registry creates the bucket; the fixture must never pre-create it.
rustfs_yaml_never_precreates_bucket() {
  local f="$SCRIPT_DIR/rustfs.yaml"
  [ -f "$f" ] || return 1
  ! grep -q 'kind: Job' "$f" || return 1
  ! grep -Eq 'mc |rclone|mkdir|CreateBucket' "$f" || return 1
}

values_yaml_keeps_default_on_cluster_storage_mode() {
  local f="$SCRIPT_DIR/values.yaml"
  [ -f "$f" ] || return 1
  grep -q 'username: e2e-registry' "$f" || return 1
  grep -q 'password:' "$f" || return 1
  grep -q 'redirect: "false"' "$f" || return 1
  # No external-storage overrides: the chart default (storage.enabled: true,
  # http://drycc-storage:9000, bucket registry) is the production path.
  ! grep -Eq '^(storageEndpoint|storageAccesskey|storageSecretkey|storageBucket|storagePathStyle):' "$f" || return 1
  ! grep -q '^storage:' "$f" || return 1
  # imageTag is injected at install time, never hardcoded here.
  ! grep -q '^imageTag:' "$f" || return 1
}

check "rustfs.yaml wires Service/drycc-storage:9000 and Secret/storage-creds" \
  rustfs_yaml_wires_storage_service_and_creds
check "rustfs.yaml pins the RustFS image, IfNotPresent, readiness probe, emptyDir" \
  rustfs_yaml_pins_image_and_probes_readiness
check "rustfs.yaml never pre-creates the registry bucket" \
  rustfs_yaml_never_precreates_bucket
check "values.yaml keeps the default on-cluster storage mode and fixed credentials" \
  values_yaml_keeps_default_on_cluster_storage_mode

# values-redirect.yaml must be identical to values.yaml except redirect: "true".
# Compare the non-comment lines so the variant header comment is allowed; the
# only differing data line must be the redirect value.
values_redirect_yaml_matches_base_except_redirect() {
  local base="$SCRIPT_DIR/values.yaml" variant="$SCRIPT_DIR/values-redirect.yaml"
  [ -f "$variant" ] || return 1
  # Every non-comment, non-redirect data line must be identical...
  [ "$(grep -v '^#' "$base" | grep -v '^redirect:')" \
    = "$(grep -v '^#' "$variant" | grep -v '^redirect:')" ] || return 1
  # ...and the redirect value is the only difference: false -> true.
  grep -q '^redirect: "false"$' "$base" || return 1
  grep -q '^redirect: "true"$' "$variant"
}

check "values-redirect.yaml is identical to values.yaml except redirect: true" \
  values_redirect_yaml_matches_base_except_redirect

# ------------------------------------------------------------- orchestrator

# The orchestrator must list the registered core scenarios, and must
# reject unknown scenario names with a non-zero exit. E2E_KEEP=1 avoids any
# cluster/artifact deletion while the traps run.
orchestrator_list_ok() {
  local out status
  out=$(E2E_KEEP=1 bash "$SCRIPT_DIR/registry-e2e.sh" --list 2> /dev/null)
  status=$?
  [ "$status" -eq 0 ] || return 1
  [ "$out" = "install
auth
push-pull
persistence
upgrade-idempotency
delete-gc" ]
}

orchestrator_extended_list_ok() {
  local out status
  out=$(E2E_KEEP=1 PROFILE=extended bash "$SCRIPT_DIR/registry-e2e.sh" --list \
    2> /dev/null)
  status=$?
  [ "$status" -eq 0 ] || return 1
  [ "$out" = "install
auth
push-pull
persistence
upgrade-idempotency
delete-gc
redirect
proxy" ]
}

orchestrator_unknown_scenario_fails() {
  local status
  E2E_KEEP=1 bash "$SCRIPT_DIR/registry-e2e.sh" --only does-not-exist \
    > /dev/null 2>&1
  status=$?
  [ "$status" -ne 0 ]
}

check "registry-e2e.sh --list exits 0 listing the core scenarios" \
  orchestrator_list_ok
check "registry-e2e.sh --list with PROFILE=extended lists the extended profile" \
  orchestrator_extended_list_ok
check "registry-e2e.sh fails for an unknown scenario" \
  orchestrator_unknown_scenario_fails

# ------------------------------------------------------------------- summary

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]
