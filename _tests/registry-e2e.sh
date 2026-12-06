#!/usr/bin/env bash
# Registry component E2E orchestrator (kind).
#
# Usage:
#   _tests/registry-e2e.sh --list
#   _tests/registry-e2e.sh [--only <scenario>]
#
# Environment:
#   PROFILE=core|extended  scenario profile (default: core)
#   E2E_REUSE=1            reuse a fixed kind cluster for development
#   E2E_KEEP=1             keep the cluster and artifacts when the run fails
#   E2E_ONLY=<scenario>    run one scenario
#   RUSTFS_IMAGE           digest-pinned RustFS fixture image preloaded into
#                          kind (see _tests/README.md for the default)
#   E2E_TEST_IMAGE         pinned image pushed/pulled by push-pull and
#                          persistence (default: hashicorp/http-echo:0.2.3,
#                          the Gateway E2E image)
#   VERSION                registry image tag built and installed
#                          (default: e2e-<git short sha>-<epoch>)
#   CODENAME               base image codename for make podman-build
#                          (default: trixie)
#
# Scenario names use hyphens everywhere the user sees them; they map to
# scenario_<underscored> shell functions below.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/e2e_lib.sh"

PROFILE=${PROFILE:-core}
E2E_REUSE=${E2E_REUSE:-0}
E2E_KEEP=${E2E_KEEP:-0}
E2E_ONLY=${E2E_ONLY:-}
export REPO_ROOT
export PROFILE E2E_REUSE E2E_KEEP E2E_ONLY

CLUSTER=${CLUSTER:-$(e2e_cluster_name)}
if [ "$E2E_REUSE" = "1" ]; then
  mkdir -p "$HOME/.cache/drycc-registry-e2e"
  export KUBECONFIG=${KUBECONFIG:-$HOME/.cache/drycc-registry-e2e/kubeconfig-$CLUSTER}
else
  export KUBECONFIG=${KUBECONFIG:-$E2E_TMP/kubeconfig}
fi
export CLUSTER KUBECONFIG
export PATH="$E2E_TMP/bin:$PATH"

# Scenario registry. `install` builds and preloads the images, installs
# the RustFS storage fixture and the registry chart in its default
# on-cluster storage mode, and asserts the install contract: Deployment
# Ready, the init-created bucket, the htpasswd file, and the 401 Basic
# challenge on unauthenticated /v2/. `auth` verifies the htpasswd Basic
# challenge end-to-end through a local port-forward: unauthenticated /v2/
# answers 401 with the Basic realm, a wrong password answers 401, and the
# chart's registry-secret credentials answer 200 with body {}.
# `push-pull` pushes the pinned echo image through the forward, asserts
# the catalog/tags API and the stored repository objects in RustFS, then
# pulls the image back and compares manifest digests. `persistence`
# replaces the registry pod and proves the pushed image survives: the
# stored object listing is unchanged and the pull-back digest still
# matches.
CORE_SCENARIOS=(install auth push-pull persistence)
EXTENDED_SCENARIOS=()

scenario_install() {
  build_and_load
  install_storage_fixture
  install_chart
  wait_registry_ready

  log "assert the registry bucket exists (created by init-registry)"
  # install-stack adds /opt/drycc/rclone/bin to PATH only for the image
  # entrypoint; kubectl exec sees the image ENV PATH, so use the absolute
  # path of the same rclone binary init-registry used to create the bucket.
  wait_for 60 registry_pod_exec /opt/drycc/rclone/bin/rclone lsd storage:registry \
    || fail "bucket registry not found (rclone lsd storage:registry)"

  # Presence only: the htpasswd contents and the password are never printed.
  log "assert the htpasswd file exists and is non-empty in the registry pod"
  registry_pod_exec test -s /opt/drycc/registry/etc/htpasswd \
    || fail "htpasswd file missing or empty in the registry pod"

  log "assert unauthenticated GET /v2/ returns 401 with Basic realm=basic-realm"
  wait_for 60 registry_unauthenticated_401 \
    || fail 'unauthenticated GET /v2/ did not return 401 with WWW-Authenticate: Basic realm="basic-realm"'
}

# scenario_auth: htpasswd Basic authentication through a host port-forward.
# Credentials come from the chart's registry-secret (registry_credentials)
# and are never printed — not in logs, not in failure messages.
scenario_auth() {
  registry_credentials
  port_forward_registry

  log "assert unauthenticated GET /v2/ returns 401 with Basic realm=basic-realm"
  local headers
  headers=$(assert_v2_status 401) \
    || fail 'unauthenticated GET /v2/ did not return 401'
  printf '%s' "$headers" | grep -Fqi 'WWW-Authenticate: Basic realm="basic-realm"' \
    || fail "unauthenticated /v2/ 401 missing the Basic realm challenge; headers:
$headers"

  log "assert GET /v2/ with a wrong password returns 401"
  assert_v2_status 401 -u "$REGISTRY_USERNAME:wrong-password-e2e" > /dev/null \
    || fail 'GET /v2/ with a wrong password did not return 401'

  log "assert GET /v2/ with the registry-secret credentials returns 200 and {}"
  assert_v2_status 200 -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" > /dev/null \
    || fail 'GET /v2/ with the registry-secret credentials did not return 200'
  local body
  body=$(curl -sS --max-time 10 -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" "$REGISTRY_V2_URL") \
    || fail 'authenticated GET /v2/ body request failed'
  # The API base endpoint answers with the empty JSON object; tolerate the
  # trailing newline some encoders emit, never any other content.
  body=${body//$'\r'/}
  body=${body//$'\n'/}
  [ "$body" = '{}' ] || fail "authenticated GET /v2/ body: expected {}, got: $body"
}

# scenario_push_pull: push the pinned echo image through the host forward,
# verify the catalog/tags API and the stored repository objects in RustFS,
# then pull the image back and compare manifest digests. Credentials come
# from registry_credentials and are never printed.
scenario_push_pull() {
  registry_credentials
  # A fresh tunnel to the current pod, whether or not a previous scenario
  # (or an E2E_ONLY run on a reused cluster) already established one.
  restart_port_forward
  push_test_image

  log "assert GET /v2/_catalog lists $E2E_TEST_REPO"
  registry_catalog_has "$E2E_TEST_REPO" \
    || fail "catalog does not list $E2E_TEST_REPO after the push"

  log "assert GET /v2/$E2E_TEST_REPO/tags/list contains $E2E_TEST_TAG"
  registry_tag_has "$E2E_TEST_REPO" "$E2E_TEST_TAG" \
    || fail "tags list for $E2E_TEST_REPO does not contain $E2E_TEST_TAG"

  log "assert stored objects exist under $REGISTRY_S3_ROOT/docker/registry/v2/repositories/$E2E_TEST_REPO"
  registry_path_exists "$REGISTRY_S3_ROOT/docker/registry/v2/repositories/$E2E_TEST_REPO" \
    || fail "no stored objects under $REGISTRY_S3_ROOT/docker/registry/v2/repositories/$E2E_TEST_REPO"

  pull_test_image
}

# scenario_persistence: replace the registry pod and prove the pushed image
# survives in RustFS — the stored object listing under the repository prefix
# is unchanged and the image pulls back with the same manifest digest.
scenario_persistence() {
  registry_credentials
  restart_port_forward
  # E2E_ONLY=persistence on a reused cluster has no pushed digest in this
  # process yet; push first so the scenario is self-contained.
  if [ -z "${REGISTRY_PUSHED_DIGEST:-}" ]; then
    push_test_image
  fi

  local prefix="$REGISTRY_S3_ROOT/docker/registry/v2/repositories/$E2E_TEST_REPO"
  local before after
  before=$(registry_path_listing "$prefix") \
    || fail "could not list stored objects under $prefix before the pod replacement"
  [ -n "$before" ] || fail "no stored objects under $prefix before the pod replacement"

  log "delete the registry pod and wait for the replacement to become Ready"
  kubectl -n "$REGISTRY_NAMESPACE" delete pod -l app=drycc-registry \
    || fail "could not delete the registry pod"
  wait_registry_ready
  # rollout status can briefly report the stale pre-deletion status; bound
  # a pod-level Ready wait on top so exec/pull never hit a starting pod.
  wait_for 120 kubectl -n "$REGISTRY_NAMESPACE" wait --for=condition=Ready \
    pod -l app=drycc-registry --timeout=10s \
    || fail "replacement registry pod did not become Ready"
  restart_port_forward

  after=$(registry_path_listing "$prefix") \
    || fail "could not list stored objects under $prefix after the pod replacement"
  if [ "$before" != "$after" ]; then
    fail "stored object listing under $prefix changed across the pod replacement"
  fi
  log "stored object listing unchanged across the pod replacement"

  pull_test_image
}

selected_scenarios() {
  local all=("${CORE_SCENARIOS[@]+"${CORE_SCENARIOS[@]}"}")
  if [ "$PROFILE" = "extended" ]; then
    all+=("${EXTENDED_SCENARIOS[@]+"${EXTENDED_SCENARIOS[@]}"}")
  fi
  if [ -n "$E2E_ONLY" ]; then
    printf '%s\n' "$E2E_ONLY"
    return
  fi
  printf '%s\n' "${all[@]+"${all[@]}"}"
}

run_scenario() {
  local name=$1
  local function_name="scenario_${name//-/_}"
  if ! declare -F "$function_name" > /dev/null; then
    fail "unknown scenario: $name"
  fi
  log "scenario $name"
  "$function_name"
  log "PASS $name"
}

main() {
  if [ "${1:-}" = "--list" ]; then
    selected_scenarios
    # --list never creates a cluster; drop only a temp dir this run owns.
    if [ "${E2E_TMP_OWNED:-0}" = "1" ]; then
      rm -rf "$E2E_TMP"
    fi
    return
  fi
  if [ "${1:-}" = "--only" ]; then
    E2E_ONLY=${2:?scenario name required}
    export E2E_ONLY
  fi

  trap cleanup EXIT
  # dump_diagnostics disables errexit while collecting; exit immediately so
  # a failing command cannot let the run continue past the first failure.
  trap 'dump_diagnostics; exit 1' ERR

  local scenario
  while IFS= read -r scenario; do
    [ -n "$scenario" ] || continue
    if ! declare -F "scenario_${scenario//-/_}" > /dev/null; then
      fail "unknown scenario: $scenario"
    fi
  done < <(selected_scenarios)

  prepare_environment

  while IFS= read -r scenario; do
    [ -n "$scenario" ] || continue
    run_scenario "$scenario"
  done < <(selected_scenarios)
}

main "$@"
