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
CORE_SCENARIOS=(install auth)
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
