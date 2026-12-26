#!/usr/bin/env bash
# Shared helpers for the Registry E2E suite.
#
# This file is sourced by registry-e2e.sh. It intentionally does not enable
# `set -e`; the orchestrator owns shell options.

if [ -z "${E2E_TMP:-}" ]; then
  E2E_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drycc-registry-e2e.XXXXXX")
  # shellcheck disable=SC2034  # read by registry-e2e.sh --list
  E2E_TMP_OWNED=1
fi
mkdir -p "$E2E_TMP/bin"

log() { printf '\033[32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARN: %s\033[0m\n' "$*" >&2; }
fail() {
  printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2
  dump_diagnostics
  exit 1
}

require_cmd() {
  local name
  for name in "$@"; do
    if ! command -v "$name" > /dev/null 2>&1; then
      fail "required command not found: $name"
    fi
  done
}

# wait_for <timeout-seconds> <command...>
wait_for() {
  local timeout=$1
  shift
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

# e2e_cluster_name: fixed name for reuse runs, unique per-invocation otherwise.
e2e_cluster_name() {
  if [ "${E2E_REUSE:-0}" = "1" ]; then
    printf 'drycc-registry-e2e-dev\n'
  else
    printf 'drycc-registry-e2e-%s-%s\n' "$$" "$(date +%s)"
  fi
}

# Fixed namespace the drycc registry chart and the storage fixture are
# installed in; the _tests manifests hardcode it and the chart's on-cluster
# storage mode resolves http://drycc-storage:9000 namespace-locally. Not
# configurable (Storage's fixed NAMESPACE convention).
REGISTRY_NAMESPACE=drycc-registry

# RustFS object-storage fixture image, pinned by digest (Database E2E
# precedent): MinIO's former public repositories no longer allow anonymous
# manifest reads, and RustFS provides the S3 core API the registry's S3
# storage driver needs. The digest was verified against the upstream
# manifest list (linux/amd64 + linux/arm64). The Deployment references the
# tag only: podman save rewrites the manifest, so a digest-pinned reference
# can never resolve from a preloaded archive. kind_load_image pulls the
# digest-pinned reference (content verification) and re-tags before saving.
RUSTFS_IMAGE=${RUSTFS_IMAGE:-docker.io/rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c}

# require_dev_registry: DEV_REGISTRY comes from the Woodpecker dev_registry
# secret and has no harness default. It is the build source: the built image
# tag, the preloaded python-dev init-container image, and the chart's
# imageRegistry, so preloaded images always match the rendered pods.
require_dev_registry() {
  : "${DEV_REGISTRY:?DEV_REGISTRY must be set by Woodpecker; no default is allowed}"
}

# require_e2e_env: guard the Woodpecker-injected build variables and derive
# the image references the chart renders once install_chart/upgrade_chart
# pass imageRegistry=$DEV_REGISTRY (imageOrg: drycc): the built registry
# image and the python-dev init-container image. The preloaded references
# must match what the chart renders.
require_e2e_env() {
  require_dev_registry
  : "${CODENAME:?CODENAME must be set by Woodpecker; no default is allowed}"
  REGISTRY_IMAGE_REPO=$DEV_REGISTRY/drycc/registry
  PYTHON_DEV_IMAGE=$DEV_REGISTRY/drycc/python-dev:latest
}

# ------------------------------------------------------- install helpers

# kind_load_retry <archive>: kind load image-archive with bounded retries
# (Controller/Passport harness convention).
kind_load_retry() {
  local archive=$1
  local attempt
  for attempt in 1 2 3; do
    if kind load image-archive "$archive" --name "$CLUSTER"; then
      return 0
    fi
    warn "kind load failed, retry $attempt/3"
    sleep 3
  done
  return 1
}

# kind_load_image <image>: pull on the host if absent, then load into this
# run's kind cluster so pods never depend on in-cluster registry egress.
# `kind load docker-image` shells out to the docker CLI for the host-side
# inspect/save even under the podman provider, so save a docker-archive
# with podman and load that instead. A digest-pinned reference is always
# pulled (verifying the pinned content) and re-tagged so the saved archive
# carries the tag the manifests reference (Database E2E precedent).
kind_load_image() {
  local image=$1
  local tagged=${image%%@*}
  log "preload image $image into kind cluster $CLUSTER"
  case "$image" in
    *@*)
      podman pull "$image"
      podman tag "$image" "$tagged"
      ;;
    *)
      podman image exists "$image" || podman pull "$image"
      ;;
  esac
  local archive
  archive="$E2E_TMP/$(printf '%s' "$tagged" | tr '/:@' '___').tar"
  podman save --format docker-archive -o "$archive" "$tagged" > /dev/null
  kind_load_retry "$archive"
  rm -f "$archive"
}

# install_storage_fixture: the RustFS S3 backend the chart's default
# on-cluster storage mode expects. The chart helper hardcodes
# DRYCC_STORAGE_ENDPOINT=http://drycc-storage:9000 and reads the
# storage-creds Secret (accesskey/secretkey), so the fixture Service and
# Secret names are fixed by the chart, not by this harness. The registry
# bucket is NOT pre-created here: init-registry creates it at startup and
# later scenarios assert that.
install_storage_fixture() {
  log "install RustFS storage fixture into $REGISTRY_NAMESPACE"
  kind_load_image "$RUSTFS_IMAGE"
  # The fixture runs before the chart install, so it owns namespace
  # creation; helm --create-namespace later is a no-op on the same name.
  kubectl create namespace "$REGISTRY_NAMESPACE" --dry-run=client -o yaml \
    | kubectl apply -f -
  kubectl apply -f "$REPO_ROOT/_tests/rustfs.yaml"
  kubectl -n "$REGISTRY_NAMESPACE" rollout status deployment/drycc-storage --timeout=300s
}

# assert_preloaded_images <repository:tag>...: every reference must exist
# in the owned control-plane node's containerd image store, so no pod ever
# needs in-cluster registry egress. Only names are printed, never content.
assert_preloaded_images() {
  local node="$CLUSTER-control-plane"
  local listing ref repo tag
  listing=$(podman exec "$node" crictl images) \
    || fail "crictl images failed in $node"
  for ref in "$@"; do
    repo=${ref%:*}
    tag=${ref##*:}
    if ! printf '%s\n' "$listing" | awk -v r="$repo" -v t="$tag" \
      '$1 == r && $2 == t { found = 1 } END { exit !found }'; then
      fail "preloaded image missing from $node: $ref"
    fi
    log "preloaded image present in $node: $repo:$tag"
  done
}

# build_and_load: build the registry image with a unique per-run tag and
# preload it, the python-dev init image, and the RustFS fixture image into
# this run's kind cluster. VERSION defaults to e2e-<git short sha>-<epoch>
# (unique per run, traceable to the commit) and is exported for
# install_chart's --set imageTag. CODENAME selects the base image tag the
# Dockerfile builds from; DEV_REGISTRY supplies the image repository and the
# registry the base image is pulled from.
build_and_load() {
  require_cmd make git
  require_e2e_env
  VERSION=${VERSION:-e2e-$(git -C "$REPO_ROOT" rev-parse --short HEAD)-$(date +%s)}
  export VERSION
  log "build registry image $REGISTRY_IMAGE_REPO:$VERSION"
  make -C "$REPO_ROOT" podman-build \
    DRYCC_REGISTRY="$DEV_REGISTRY" VERSION="$VERSION" CODENAME="$CODENAME"
  kind_load_image "$REGISTRY_IMAGE_REPO:$VERSION"
  kind_load_image "$PYTHON_DEV_IMAGE"
  kind_load_image "$RUSTFS_IMAGE"
  assert_preloaded_images \
    "$REGISTRY_IMAGE_REPO:$VERSION" "$PYTHON_DEV_IMAGE" "${RUSTFS_IMAGE%%@*}"
}

# install_chart: resolve the common library dependency from the Drycc OCI
# registry, then install the chart in its DEFAULT on-cluster storage mode
# (_tests/values.yaml carries no storage overrides). Images are preloaded
# into kind, so the pull policy must be IfNotPresent, never Always.
install_chart() {
  local tag=${VERSION:?VERSION is not set; build_and_load must run first}
  require_dev_registry
  log "helm dependency build charts/registry (common from oci://registry.drycc.dev)"
  helm dependency build "$REPO_ROOT/charts/registry"
  log "install registry chart into $REGISTRY_NAMESPACE with imageTag=$tag"
  helm upgrade --install registry "$REPO_ROOT/charts/registry" \
    -n "$REGISTRY_NAMESPACE" --create-namespace \
    -f "$REPO_ROOT/_tests/values.yaml" \
    --set imageRegistry="$DEV_REGISTRY" \
    --set imageTag="$tag" \
    --set imagePullPolicy=IfNotPresent
}

# ensure_base_install: make the default chart install exist before an extended
# scenario runs, so `E2E_ONLY=redirect`/`E2E_ONLY=proxy` are self-contained on a
# fresh cluster (the established convention: a standalone scenario ensures its
# own prerequisites). When the registry release is already installed (a reused
# cluster, or an earlier scenario in the same run) it is reused as-is; otherwise
# the full install path runs (build/preload, storage fixture, chart, rollout).
ensure_base_install() {
  if helm status registry -n "$REGISTRY_NAMESPACE" > /dev/null 2>&1; then
    log "base registry release already installed in $REGISTRY_NAMESPACE; reusing it"
    wait_registry_ready
    return 0
  fi
  log "no base registry release in $REGISTRY_NAMESPACE; running the self-contained install"
  build_and_load
  install_storage_fixture
  install_chart
  wait_registry_ready
}

# upgrade_chart <values-file>: helm upgrade the existing registry release with
# <values-file>, keeping the installed imageTag and the preloaded IfNotPresent
# policy. The tag comes from VERSION when this process built the image; on a
# reused cluster (VERSION unset) it is derived from the live Deployment image so
# the upgrade never resets the tag to the chart default. The release must already
# exist (ensure_base_install guarantees it); this is `helm upgrade`, not
# `--install`. The common dependency is (re)built first, matching install_chart.
upgrade_chart() {
  local values=$1 tag image
  tag=${VERSION:-}
  if [ -z "$tag" ]; then
    image=$(kubectl -n "$REGISTRY_NAMESPACE" get deployment drycc-registry \
      -o jsonpath='{.spec.template.spec.containers[0].image}') \
      || fail "could not read the installed registry image to derive imageTag"
    tag=${image##*:}
  fi
  [ -n "$tag" ] || fail "could not determine an imageTag for the chart upgrade"
  require_dev_registry
  log "helm dependency build charts/registry (common from oci://registry.drycc.dev)"
  helm dependency build "$REPO_ROOT/charts/registry"
  log "helm upgrade registry with $(basename "$values") (imageTag=$tag)"
  helm upgrade registry "$REPO_ROOT/charts/registry" \
    -n "$REGISTRY_NAMESPACE" \
    -f "$values" \
    --set imageRegistry="$DEV_REGISTRY" \
    --set imageTag="$tag" \
    --set imagePullPolicy=IfNotPresent
}

# wait_registry_ready: bounded wait for the registry Deployment rollout.
wait_registry_ready() {
  kubectl -n "$REGISTRY_NAMESPACE" rollout status deployment/drycc-registry --timeout=300s
}

# replace_registry_pod: delete the registry pod and wait for the replacement to
# become Ready, then re-establish the host forward. A values change that only
# touches registry-secret (e.g. redirect) does not alter the Deployment pod
# template, so helm upgrade alone never rolls the pods; the secretKeyRef env is
# resolved at pod start, so the pod must be replaced to pick up the new value.
# Mirrors the persistence scenario's pod-replacement + bounded Ready re-wait.
replace_registry_pod() {
  kubectl -n "$REGISTRY_NAMESPACE" delete pod -l app=drycc-registry \
    || fail "could not delete the registry pod"
  wait_registry_ready
  wait_for 120 kubectl -n "$REGISTRY_NAMESPACE" wait --for=condition=Ready \
    pod -l app=drycc-registry --timeout=10s \
    || fail "replacement registry pod did not become Ready"
  restart_port_forward
}

# registry_pod_exec <command...>: run a command in the registry pod.
registry_pod_exec() {
  kubectl -n "$REGISTRY_NAMESPACE" exec deploy/drycc-registry -- "$@"
}

# registry_unauthenticated_401: a host-side unauthenticated GET /v2/ through
# the verified registry forward must answer 401 with the Basic challenge
# main.go configures (REGISTRY_AUTH_HTPASSWD_REALM=basic-realm). Keeping this
# smoke on the host lets it verify the disposable CA and service DNS SAN without
# mounting the CA into the registry container. Header names are matched
# case-insensitively: Go canonicalizes WWW-Authenticate to Www-Authenticate on
# the wire. Only response headers are printed, never credentials.
registry_unauthenticated_401() {
  local headers
  headers=$(e2e_curl -sS -o /dev/null -D - --max-time 10 "$REGISTRY_V2_URL") || return 1
  printf '%s' "$headers" | grep -Eq '^HTTP/[0-9.]+ 401' || return 1
  printf '%s' "$headers" | grep -Fqi 'WWW-Authenticate: Basic realm="basic-realm"'
}

# ------------------------------------------------------------- auth helpers

# Host endpoint the auth scenario reaches the registry through. The forward
# targets the Deployment: the drycc-registry Service is headless and declares
# no ports, so `kubectl port-forward svc/...` cannot resolve a service port.
REGISTRY_LOCAL_PORT=15000
REGISTRY_V2_URL=https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/
REGISTRY_CA_CERT=${REGISTRY_CA_CERT:-$E2E_TMP/registry-ca.crt}
REGISTRY_IMAGE_CLIENT_CERT_DIR=${REGISTRY_IMAGE_CLIENT_CERT_DIR:-$E2E_TMP/registry-image-client-certs}
REGISTRY_PORT_FORWARD_PID=

# e2e_curl adds the disposable registry CA and maps the certificate's service
# DNS name to the host port-forward. HTTP storage/proxy requests accept these
# options unchanged; only the registry HTTPS connection uses them.
e2e_curl() {
  curl --cacert "$REGISTRY_CA_CERT" \
    --resolve "drycc-registry:$REGISTRY_LOCAL_PORT:127.0.0.1" "$@"
}

# registry_credentials: read the chart's registry-secret username/password
# (base64-decoded) into REGISTRY_USERNAME/REGISTRY_PASSWORD. The values are
# never printed; fail loudly when the Secret is unreadable or either is empty.
# shellcheck disable=SC2034  # REGISTRY_USERNAME/PASSWORD read by scenario_auth
registry_credentials() {
  local raw username password
  raw=$(kubectl -n "$REGISTRY_NAMESPACE" get secret registry-secret \
    -o jsonpath='{.data.username}') \
    || fail "could not read username from registry-secret in $REGISTRY_NAMESPACE"
  username=$(printf '%s' "$raw" | base64 -d) \
    || fail "could not decode username from registry-secret in $REGISTRY_NAMESPACE"
  raw=$(kubectl -n "$REGISTRY_NAMESPACE" get secret registry-secret \
    -o jsonpath='{.data.password}') \
    || fail "could not read password from registry-secret in $REGISTRY_NAMESPACE"
  password=$(printf '%s' "$raw" | base64 -d) \
    || fail "could not decode password from registry-secret in $REGISTRY_NAMESPACE"
  if [ -z "$username" ] || [ -z "$password" ]; then
    fail "registry-secret in $REGISTRY_NAMESPACE has an empty username or password"
  fi
  REGISTRY_USERNAME=$username
  REGISTRY_PASSWORD=$password
}

# registry_tls_ca: copy only the CA certificate from the disposable test
# cluster into this run's temporary directory. Never print certificate or key
# material. The cached file is reused when a port-forward is restarted.
registry_tls_ca() {
  if [ -s "$REGISTRY_CA_CERT" ]; then
    return 0
  fi
  local encoded temporary
  encoded=$(kubectl -n "$REGISTRY_NAMESPACE" get secret drycc-registry-tls \
    -o jsonpath='{.data.ca\.crt}') || {
    printf 'could not read ca.crt from drycc-registry-tls\n' >&2
    return 1
  }
  if [ -z "$encoded" ]; then
    printf 'drycc-registry-tls has an empty ca.crt\n' >&2
    return 1
  fi
  temporary="$REGISTRY_CA_CERT.tmp"
  if ! printf '%s' "$encoded" | base64 -d > "$temporary" || [ ! -s "$temporary" ]; then
    rm -f "$temporary"
    printf 'could not decode ca.crt from drycc-registry-tls\n' >&2
    return 1
  fi
  chmod 600 "$temporary"
  mv "$temporary" "$REGISTRY_CA_CERT"
}

# registry_image_client_config: prepare the disposable CA used only by host
# Podman pushes/pulls. The serving certificate includes a loopback IP SAN, so
# clients connect directly to 127.0.0.1 with CA and hostname verification and
# never depend on host DNS aliases or /etc/hosts.
registry_image_client_config() {
  registry_tls_ca || return 1
  mkdir -p "$REGISTRY_IMAGE_CLIENT_CERT_DIR" || return 1
  cp "$REGISTRY_CA_CERT" "$REGISTRY_IMAGE_CLIENT_CERT_DIR/ca.crt" || return 1
}

registry_podman() {
  HTTPS_PROXY='' HTTP_PROXY='' https_proxy='' http_proxy='' \
    podman "$@"
}

# registry_tls_snapshot <output>: capture all four generated fields for a
# byte-for-byte comparison across an ordinary upgrade. Values are validated
# and written without being logged; the file and cluster are disposable.
registry_tls_snapshot() {
  local destination=$1 secret_json
  secret_json=$(kubectl -n "$REGISTRY_NAMESPACE" get secret drycc-registry-tls \
    -o json) || {
    printf 'could not read drycc-registry-tls for the upgrade comparison\n' >&2
    return 1
  }
  printf '%s' "$secret_json" | python3 -c '
import base64
import binascii
import json
import os
import sys

try:
    data = json.load(sys.stdin).get("data", {})
    lines = []
    for field in ("ca.key", "ca.crt", "tls.key", "tls.crt"):
        encoded = data[field]
        if not encoded:
            raise ValueError(f"{field} is empty")
        base64.b64decode(encoded, validate=True)
        lines.append(f"{field}={encoded}\n")
except (KeyError, TypeError, ValueError, binascii.Error) as error:
    raise SystemExit(f"invalid drycc-registry-tls data: {error}")

destination = sys.argv[1]
temporary = destination + ".tmp"
with open(temporary, "w", encoding="utf-8") as output:
    output.writelines(lines)
os.chmod(temporary, 0o600)
os.replace(temporary, destination)
' "$destination"
}

# port_forward_registry: forward the registry API to the host in the
# background and wait until /v2/ answers with any HTTP status (the
# unauthenticated 401 proves the tunnel works). Records the PID so cleanup
# and restart_port_forward can stop it.
port_forward_registry() {
  registry_tls_ca || fail "could not prepare the disposable registry CA"
  log "port-forward registry 127.0.0.1:$REGISTRY_LOCAL_PORT -> 5000"
  kubectl -n "$REGISTRY_NAMESPACE" port-forward deploy/drycc-registry \
    "$REGISTRY_LOCAL_PORT:5000" > "$E2E_TMP/port-forward-registry.log" 2>&1 &
  REGISTRY_PORT_FORWARD_PID=$!
  if ! wait_for 60 e2e_curl -s -o /dev/null --max-time 5 "$REGISTRY_V2_URL"; then
    fail "registry did not become reachable at $REGISTRY_V2_URL (port-forward log: $E2E_TMP/port-forward-registry.log)"
  fi
}

# stop_port_forward: kill and reap the recorded forward, if any.
stop_port_forward() {
  if [ -n "${REGISTRY_PORT_FORWARD_PID:-}" ]; then
    kill "$REGISTRY_PORT_FORWARD_PID" 2> /dev/null || true
    wait "$REGISTRY_PORT_FORWARD_PID" 2> /dev/null || true
    REGISTRY_PORT_FORWARD_PID=
  fi
}

# restart_port_forward: stop the current forward and establish a fresh one.
restart_port_forward() {
  stop_port_forward
  port_forward_registry
}

# Host endpoint for the RustFS storage fixture. With the storage redirect
# enabled, a blob GET answers 307 with a Location pointing at the in-cluster
# S3 endpoint (http://drycc-storage:9000). To let a host-side client follow that
# redirect, the fixture Service is forwarded to the host loopback and curl
# maps the `drycc-storage` name to 127.0.0.1 with --resolve (see
# verify_redirected_blob); no hosts file manipulation or root is needed. The
# drycc-storage Service declares port 9000, so a service forward resolves
# (unlike the headless registry Service).
STORAGE_LOCAL_PORT=9000
STORAGE_PORT_FORWARD_PID=

# port_forward_storage: forward the RustFS fixture Service to the host loopback
# in the background and wait until it answers with any HTTP status. Records the
# PID so cleanup and stop_port_forward_storage can stop it.
port_forward_storage() {
  log "port-forward RustFS 127.0.0.1:$STORAGE_LOCAL_PORT -> drycc-storage:9000"
  kubectl -n "$REGISTRY_NAMESPACE" port-forward svc/drycc-storage \
    "$STORAGE_LOCAL_PORT:9000" > "$E2E_TMP/port-forward-storage.log" 2>&1 &
  STORAGE_PORT_FORWARD_PID=$!
  if ! wait_for 60 e2e_curl -s -o /dev/null --max-time 5 "http://127.0.0.1:$STORAGE_LOCAL_PORT/"; then
    fail "RustFS did not become reachable at 127.0.0.1:$STORAGE_LOCAL_PORT (port-forward log: $E2E_TMP/port-forward-storage.log)"
  fi
}

# stop_port_forward_storage: kill and reap the recorded storage forward, if any.
stop_port_forward_storage() {
  if [ -n "${STORAGE_PORT_FORWARD_PID:-}" ]; then
    kill "$STORAGE_PORT_FORWARD_PID" 2> /dev/null || true
    wait "$STORAGE_PORT_FORWARD_PID" 2> /dev/null || true
    STORAGE_PORT_FORWARD_PID=
  fi
}

# assert_v2_status <expected> [curl-args...]: GET /v2/ through the local
# forward with `curl -sS -D - -o /dev/null`, print the response headers on
# stdout, and verify the status code. On a mismatch or curl failure, report
# the expected/actual code and the response headers on stderr and return 1.
# The curl arguments (which may carry a -u credential) are never printed.
assert_v2_status() {
  local expected=$1
  shift
  local headers status
  if ! headers=$(e2e_curl -sS -D - -o /dev/null --max-time 10 "$@" "$REGISTRY_V2_URL"); then
    printf 'curl request to %s failed\n' "$REGISTRY_V2_URL" >&2
    return 1
  fi
  status=$(printf '%s\n' "$headers" | awk 'NR == 1 { print $2 }')
  if [ "$status" != "$expected" ]; then
    printf 'expected HTTP %s from %s, got %s\n%s\n' \
      "$expected" "$REGISTRY_V2_URL" "${status:-none}" "$headers" >&2
    return 1
  fi
  printf '%s\n' "$headers"
}

# -------------------------------------------------------- push/pull helpers

# Test image pushed/pulled by the push-pull and persistence scenarios: the
# same tag-pinned echo image the Gateway E2E suite uses, pulled on the host
# (never in-cluster). Overridable for development.
E2E_TEST_IMAGE=${E2E_TEST_IMAGE:-docker.io/hashicorp/http-echo:0.2.3}
E2E_TEST_REPO=e2e
E2E_TEST_TAG=v1
# S3 rootdirectory the registry config sets (main.go:
# REGISTRY_STORAGE_S3_ROOTDIRECTORY="/registry"). Bucket object keys are
# <root>/docker/registry/v2/..., so the repository prefix carries the root
# segment ahead of the standard distribution layout (verified against the
# stored _manifests/revisions links in the RustFS bucket).
# shellcheck disable=SC2034  # read by the push-pull/persistence scenarios
REGISTRY_S3_ROOT=registry
# Manifest digest recorded by push_test_image and compared by pull_test_image.
REGISTRY_PUSHED_DIGEST=

# Second, distinct image for the delete-gc scenario: a pinned small alpine
# tag with no layers in common with the echo image, so each image's config
# blob is a unique, concrete garbage-collection target. Overridable for
# development. E2E_TEST_TAG_V2 is its tag in the same e2e repository.
E2E_TEST_IMAGE_V2=${E2E_TEST_IMAGE_V2:-docker.io/library/alpine:3.20}
E2E_TEST_TAG_V2=v2
# Manifest digest recorded by push_test_image_v2 / compared by pull_test_image_v2.
REGISTRY_PUSHED_DIGEST_V2=

# push_image_ref <image> <tag> <digestfile> <out-var>: pull <image> on the
# host (exists-or-pull, the kind_load_image convention for tag-only
# references), retag it to the local forward reference with <tag>, push it
# with the registry-secret credentials (never printed), and store the pushed
# manifest digest into the variable named by <out-var>. The digest comes
# from podman push --digestfile (the pushed manifest itself): podman can
# recompress blobs on push, so the local image's .Digest may differ from
# the manifest the registry actually stores.
push_image_ref() {
  local image=$1 tag=$2 digestfile=$3 outvar=$4 digest
  local ref="127.0.0.1:$REGISTRY_LOCAL_PORT/$E2E_TEST_REPO:$tag"
  registry_image_client_config || fail "could not configure verified registry image clients"
  log "push $ref (from $image)"
  podman image exists "$image" || podman pull "$image" \
    || fail "could not pull the test image $image"
  podman tag "$image" "$ref" \
    || fail "could not tag $image as $ref"
  # Never read a stale digest file from an earlier push.
  rm -f "$digestfile"
  registry_podman push --creds "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    --cert-dir "$REGISTRY_IMAGE_CLIENT_CERT_DIR" --tls-verify=true \
    --digestfile "$digestfile" "$ref" \
    || fail "podman push to $ref failed"
  digest=$(cat "$digestfile" 2> /dev/null) \
    || fail "podman push did not record a digest file for $ref"
  case "$digest" in
    sha256:*) ;;
    *) fail "pushed manifest digest is not a sha256 digest: ${digest:-empty}" ;;
  esac
  printf -v "$outvar" '%s' "$digest"
  log "pushed manifest digest $digest"
}

# push_test_image: push the pinned echo image as e2e:v1, recording the pushed
# manifest digest into REGISTRY_PUSHED_DIGEST for the pull-back comparison.
push_test_image() {
  push_image_ref "$E2E_TEST_IMAGE" "$E2E_TEST_TAG" \
    "$E2E_TMP/registry-pushed-digest" REGISTRY_PUSHED_DIGEST
}

# push_test_image_v2: push the distinct alpine image as e2e:v2, recording the
# pushed manifest digest into REGISTRY_PUSHED_DIGEST_V2.
push_test_image_v2() {
  push_image_ref "$E2E_TEST_IMAGE_V2" "$E2E_TEST_TAG_V2" \
    "$E2E_TMP/registry-pushed-digest-v2" REGISTRY_PUSHED_DIGEST_V2
}

# pull_image_ref <tag> <expected-digest>: pull the forward reference with
# <tag> back through the forward and verify the pulled manifest digest equals
# <expected-digest>. Fails loudly when no digest was recorded (the matching
# push must run first).
pull_image_ref() {
  local tag=$1 expected=$2 pulled
  local ref="127.0.0.1:$REGISTRY_LOCAL_PORT/$E2E_TEST_REPO:$tag"
  [ -n "$expected" ] \
    || fail "no pushed digest recorded for $ref; the push must run first"
  registry_image_client_config || fail "could not configure verified registry image clients"
  log "pull $ref back through the forward"
  registry_podman pull --creds "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    --cert-dir "$REGISTRY_IMAGE_CLIENT_CERT_DIR" --tls-verify=true "$ref" \
    || fail "podman pull of $ref failed"
  pulled=$(podman inspect --format '{{.Digest}}' "$ref") \
    || fail "could not inspect the pulled image digest for $ref"
  if [ "$pulled" != "$expected" ]; then
    fail "pulled digest $pulled does not match pushed digest $expected"
  fi
  log "pulled manifest digest matches the pushed digest"
}

# pull_test_image: pull e2e:v1 back and compare against REGISTRY_PUSHED_DIGEST.
pull_test_image() {
  pull_image_ref "$E2E_TEST_TAG" "${REGISTRY_PUSHED_DIGEST:-}"
}

# pull_test_image_v2: pull e2e:v2 back and compare against
# REGISTRY_PUSHED_DIGEST_V2 (used after GC to prove the retained image is
# unchanged).
pull_test_image_v2() {
  pull_image_ref "$E2E_TEST_TAG_V2" "${REGISTRY_PUSHED_DIGEST_V2:-}"
}

# ------------------------------------------------------- redirect helpers

# registry_storage_redirect_disable: print the REGISTRY_STORAGE_REDIRECT_DISABLE
# value from the registry server process environment. main.go sets it at runtime
# via os.Setenv (translating DRYCC_REGISTRY_REDIRECT), so it lives in the
# start-registry/registry process environment, NOT the container env that a
# `kubectl exec ... printenv` sees (the container is `init-stack` -> tini ->
# start-registry). Read it from /proc/<pid>/environ of the process that carries
# it; exit non-zero when no process has it set. The $f/$v in the single-quoted
# script expand in the pod, not on the host (SC2016).
# shellcheck disable=SC2016
registry_storage_redirect_disable() {
  registry_pod_exec sh -c '
    for f in /proc/[0-9]*/environ; do
      v=$(tr "\0" "\n" < "$f" 2>/dev/null | sed -n "s/^REGISTRY_STORAGE_REDIRECT_DISABLE=//p")
      if [ -n "$v" ]; then printf "%s" "$v"; exit 0; fi
    done
    exit 1
  '
}

# registry_blob_headers <repo> <digest>: GET a blob by digest through the forward
# with the registry-secret credentials and print the response headers (no body).
# With the storage redirect enabled this is a 307 whose Location points at the
# RustFS endpoint; with it disabled the blob is served inline (200). The -u
# credential is never printed. Returns curl's exit status on a request error.
registry_blob_headers() {
  local repo=$1 digest=$2
  e2e_curl -sS -D - -o /dev/null --max-time 10 \
    -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/$repo/blobs/$digest"
}

# registry_manifest_blob_digests <repo> <manifest-digest>: GET the stored
# manifest through the forward (credentials, OCI+Docker Accept) and print the
# config blob digest followed by the unique layer blob digests, one per line,
# parsed with python3 stdlib JSON. Every digest must be sha256 (the byte
# verification hashes with sha256sum); an empty list, a non-sha256 digest, or a
# curl/JSON error fails loudly. The manifest body carries no credentials and is
# printed on a parse failure for diagnostics; the -u credential is never printed.
registry_manifest_blob_digests() {
  local repo=$1 digest=$2 body digests
  body=$(e2e_curl -sS --max-time 10 -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    -H "Accept: $REGISTRY_MANIFEST_ACCEPT" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/$repo/manifests/$digest") || return 1
  if ! digests=$(printf '%s' "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
digests = []
config = (data.get("config") or {}).get("digest")
if config:
    digests.append(config)
for layer in data.get("layers") or []:
    d = layer.get("digest")
    if d and d not in digests:
        digests.append(d)
if not digests:
    sys.exit("manifest carries no config or layer blob digests")
for d in digests:
    if not d.startswith("sha256:"):
        sys.exit("manifest blob digest is not sha256: " + d)
sys.stdout.write("\n".join(digests))
'); then
    printf 'could not parse blob digests from manifest %s; body: %s\n' "$digest" "$body" >&2
    return 1
  fi
  printf '%s\n' "$digests"
}

# fetch_blob_verified <expected-digest> <output-file> <url> [curl-args...]:
# fetch <url> with `curl -sS -o <output-file> -w '%{http_code}'`, require a
# final HTTP 200, and require the body's sha256 (sha256sum) to equal
# <expected-digest>. This is the byte-level blob assertion: a 200 alone never
# proves the redirect target served the right bytes. The extra curl arguments
# may carry a -u credential and are never printed; failure messages carry only
# the URL, the status, and the digests.
fetch_blob_verified() {
  local expected=$1 out=$2 url=$3
  shift 3
  local status sum actual
  if ! status=$(e2e_curl -sS --max-time 60 -o "$out" -w '%{http_code}' "$@" "$url"); then
    printf 'blob fetch from %s failed (curl error)\n' "$url" >&2
    return 1
  fi
  if [ "$status" != "200" ]; then
    printf 'blob fetch from %s: expected HTTP 200, got %s\n' "$url" "${status:-none}" >&2
    return 1
  fi
  sum=$(sha256sum "$out") || {
    printf 'could not hash the fetched blob body %s\n' "$out" >&2
    return 1
  }
  actual="sha256:${sum%% *}"
  if [ "$actual" != "$expected" ]; then
    printf 'blob from %s: body sha256 %s does not match the blob digest %s\n' \
      "$url" "$actual" "$expected" >&2
    return 1
  fi
}

# registry_redirect_location <repo> <digest>: GET the blob headers through the
# forward (registry_blob_headers, credentials) while the redirect is enabled,
# require HTTP 307 with a Location pointing at the RustFS endpoint
# (drycc-storage:9000), and print the Location URL. The header scan is
# case-insensitive and CRLF-tolerant. On any failure, report the status/headers
# on stderr (they carry no registry credential) and return 1.
registry_redirect_location() {
  local repo=$1 digest=$2 headers status url
  headers=$(registry_blob_headers "$repo" "$digest") || return 1
  status=$(printf '%s\n' "$headers" | awk 'NR == 1 { print $2 }')
  if [ "$status" != "307" ]; then
    printf 'blob GET for %s %s: expected HTTP 307, got %s\n%s\n' \
      "$repo" "$digest" "${status:-none}" "$headers" >&2
    return 1
  fi
  url=$(printf '%s\n' "$headers" \
    | awk 'tolower($0) ~ /^location:/ { sub(/^[^:]*:[ \t]*/, ""); sub(/\r$/, ""); print; exit }')
  if [ -z "$url" ]; then
    printf 'blob GET for %s %s: 307 without a Location header\n%s\n' \
      "$repo" "$digest" "$headers" >&2
    return 1
  fi
  case "$url" in
    *drycc-storage:9000*) ;;
    *)
      printf 'redirect Location does not point at the RustFS endpoint: %s\n' "$url" >&2
      return 1
      ;;
  esac
  printf '%s' "$url"
}

# verify_redirected_blob <repo> <digest>: with the storage redirect enabled and
# port_forward_storage active (127.0.0.1:9000), prove the registry redirects to
# RustFS and the exact blob bytes are served, twice over:
#   1. chain fetch through the registry forward with -L --resolve
#      drycc-storage:9000:127.0.0.1 — curl follows the 307 to the forwarded
#      RustFS endpoint (the --resolve mapping keeps Host: drycc-storage:9000,
#      so the presigned signature still validates) and the final 200 body must
#      sha256-match the blob digest;
#   2. manual redirect: registry_redirect_location asserts the 307 + RustFS
#      Location, then the Location is re-fetched with the same --resolve
#      mapping (no registry credential is sent to the storage target) and the
#      200 body must sha256-match the same digest.
# No nested podman, no client image, and no hosts manipulation: curl --resolve
# replaces the environment-fragile host-network pull container entirely.
verify_redirected_blob() {
  local repo=$1 digest=$2 hex location
  hex=${digest#sha256:}
  fetch_blob_verified "$digest" "$E2E_TMP/blob-$hex.chain" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/$repo/blobs/$digest" \
    -L --resolve "drycc-storage:9000:127.0.0.1" \
    -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" || return 1
  location=$(registry_redirect_location "$repo" "$digest") || return 1
  fetch_blob_verified "$digest" "$E2E_TMP/blob-$hex.target" "$location" \
    --resolve "drycc-storage:9000:127.0.0.1" || return 1
}

# ---------------------------------------------------------- proxy helpers

# Host endpoint for the registry-proxy DaemonSet. The chart exposes the proxy
# nginx (containerPort 8080) via hostPort 5555 on the node. In principle the
# host could reach http://<nodeIP>:5555 directly, but under rootless podman the
# host->node hostPort DNAT return path does not deliver the response (verified:
# node-local 127.0.0.1:5555 and node->podIP:8080 both answer 200, while the host
# curl to nodeIP:5555 gets "Empty reply from server"). A port-forward to the
# DaemonSet pod is the portable, root-free path that exercises the identical
# nginx behavior, so the proxy is reached through the host loopback like the
# registry API. The proxy nginx injects the registry-secret Basic Authorization
# header, so reads need no client credentials, while writes are denied
# (limit_except GET HEAD OPTIONS { deny all; }).
REGISTRY_PROXY_LOCAL_PORT=15555
REGISTRY_PROXY_PORT_FORWARD_PID=
REGISTRY_PROXY_BASE=

# port_forward_proxy: forward the proxy DaemonSet pod (8080) to the host
# loopback in the background, set REGISTRY_PROXY_BASE, and wait until /v2/
# answers with any HTTP status. Records the PID so cleanup and
# stop_port_forward_proxy can stop it.
port_forward_proxy() {
  log "port-forward registry-proxy 127.0.0.1:$REGISTRY_PROXY_LOCAL_PORT -> 8080"
  kubectl -n "$REGISTRY_NAMESPACE" port-forward daemonset/drycc-registry-proxy \
    "$REGISTRY_PROXY_LOCAL_PORT:8080" > "$E2E_TMP/port-forward-proxy.log" 2>&1 &
  REGISTRY_PROXY_PORT_FORWARD_PID=$!
  REGISTRY_PROXY_BASE="http://127.0.0.1:$REGISTRY_PROXY_LOCAL_PORT"
  if ! wait_for 60 e2e_curl -s -o /dev/null --max-time 5 "$REGISTRY_PROXY_BASE/v2/"; then
    fail "registry-proxy did not become reachable at $REGISTRY_PROXY_BASE (port-forward log: $E2E_TMP/port-forward-proxy.log)"
  fi
}

# stop_port_forward_proxy: kill and reap the recorded proxy forward, if any.
stop_port_forward_proxy() {
  if [ -n "${REGISTRY_PROXY_PORT_FORWARD_PID:-}" ]; then
    kill "$REGISTRY_PROXY_PORT_FORWARD_PID" 2> /dev/null || true
    wait "$REGISTRY_PROXY_PORT_FORWARD_PID" 2> /dev/null || true
    REGISTRY_PROXY_PORT_FORWARD_PID=
  fi
}

# proxy_catalog_has <repo>: unauthenticated GET /v2/_catalog through the node
# proxy must answer 200 and list the repository (exact JSON membership). The
# proxy injects the Authorization header, so no client credential is sent. The
# body (no credentials) is printed on a mismatch for diagnostics.
proxy_catalog_has() {
  local repo=$1 body
  body=$(e2e_curl -sS --max-time 10 "$REGISTRY_PROXY_BASE/v2/_catalog") || return 1
  if ! printf '%s' "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
sys.exit(0 if sys.argv[1] in (data.get("repositories") or []) else 1)
' "$repo"; then
    printf 'proxy catalog does not list %s; body: %s\n' "$repo" "$body" >&2
    return 1
  fi
}

# proxy_write_status <method>: send <method> (POST/PUT) to the blob-upload
# endpoint through the node proxy and print only the HTTP status code. nginx
# `limit_except GET HEAD OPTIONS { deny all; }` answers 403 for any write, so
# the request never reaches the registry. Returns curl's exit status on error.
proxy_write_status() {
  local method=$1
  e2e_curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    -X "$method" "$REGISTRY_PROXY_BASE/v2/$E2E_TEST_REPO/blobs/uploads/"
}

# registry_catalog_has <repository>: authenticated GET /v2/_catalog through
# the forward must list the repository. The body is parsed as JSON for
# exact membership (never a substring match); on a mismatch the body (which
# carries no credentials) is printed for diagnostics. The curl output and
# status are captured separately so a curl failure is never masked by a
# succeeding parser (no dependence on the caller's pipefail).
registry_catalog_has() {
  local repo=$1 body
  body=$(e2e_curl -sS --max-time 10 -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/_catalog") || return 1
  if ! printf '%s' "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
sys.exit(0 if sys.argv[1] in (data.get("repositories") or []) else 1)
' "$repo"; then
    printf 'catalog does not list %s; body: %s\n' "$repo" "$body" >&2
    return 1
  fi
}

# registry_tag_has <repository> <tag>: authenticated GET /v2/<repo>/tags/list
# through the forward must contain the tag (exact JSON membership; a null
# tags field matches nothing).
registry_tag_has() {
  local repo=$1 tag=$2 body
  body=$(e2e_curl -sS --max-time 10 -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/$repo/tags/list") || return 1
  if ! printf '%s' "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
sys.exit(0 if sys.argv[1] in (data.get("tags") or []) else 1)
' "$tag"; then
    printf 'tags list for %s does not contain %s; body: %s\n' "$repo" "$tag" "$body" >&2
    return 1
  fi
}

# registry_path_exists <prefix>: the storage bucket must hold objects under
# the prefix. Listed with the rclone binary's absolute install-stack path
# (kubectl exec sees the image ENV PATH, not install-stack's PATH). rclone
# lsf exits 0 with empty output for an absent prefix, so existence means a
# non-empty listing.
registry_path_exists() {
  local prefix=$1 listing
  listing=$(registry_pod_exec /opt/drycc/rclone/bin/rclone lsf "storage:registry/$prefix") \
    || return 1
  [ -n "$listing" ]
}

# registry_path_listing <prefix>: sorted recursive object listing under the
# prefix, for before/after comparison across a pod replacement. The exec
# output and status are captured separately so a failing rclone is never
# masked by a succeeding sort.
registry_path_listing() {
  local listing
  listing=$(registry_pod_exec /opt/drycc/rclone/bin/rclone lsf --recursive "storage:registry/$1") \
    || return 1
  printf '%s\n' "$listing" | sort
}

# ---------------------------------------------------- delete / GC helpers

# Manifest media types the registry may store for a podman push (OCI or
# Docker schema 2). Sent as the Accept header on manifest GET/DELETE so the
# registry serves/deletes the stored manifest regardless of which format
# podman negotiated.
REGISTRY_MANIFEST_ACCEPT='application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

# registry_path_absent <prefix>: the symmetric counterpart of
# registry_path_exists — rclone must succeed AND list nothing under the
# prefix. A failing rclone is never treated as "absent" (that would mask a
# storage outage as a successful garbage collection).
registry_path_absent() {
  local prefix=$1 listing
  listing=$(registry_pod_exec /opt/drycc/rclone/bin/rclone lsf "storage:registry/$prefix") \
    || return 1
  [ -z "$listing" ]
}

# registry_blob_path <sha256:hex>: the storage object path of a blob's data
# under the S3 rootdirectory: <root>/docker/registry/v2/blobs/sha256/<first2>
#/<full-hex>/data. Used to assert a specific unreferenced blob is removed by
# GC while a referenced one survives.
registry_blob_path() {
  local hex=${1#sha256:}
  printf '%s/docker/registry/v2/blobs/sha256/%s/%s/data' \
    "$REGISTRY_S3_ROOT" "${hex:0:2}" "$hex"
}

# registry_manifest_config_digest <repo> <digest>: GET the stored manifest by
# digest through the forward and print its config blob digest (.config.digest
# parsed as JSON). The config blob is unique per image here (the two test
# images share no layers), so it is a concrete GC target. On a curl/JSON
# error or a non-sha256 config digest, report on stderr (the manifest body
# carries no credentials) and return 1. The -u credential is never printed.
registry_manifest_config_digest() {
  local repo=$1 digest=$2 body config
  body=$(e2e_curl -sS --max-time 10 -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    -H "Accept: $REGISTRY_MANIFEST_ACCEPT" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/$repo/manifests/$digest") || return 1
  config=$(printf '%s' "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
sys.stdout.write((data.get("config") or {}).get("digest") or "")
') || return 1
  case "$config" in
    sha256:*) ;;
    *)
      printf 'manifest %s has no sha256 config digest; body: %s\n' "$digest" "$body" >&2
      return 1
      ;;
  esac
  printf '%s' "$config"
}

# registry_manifest_status <repo> <digest>: GET the manifest by digest through
# the forward and print only the HTTP status code (no body). Used to assert a
# deleted manifest answers 404. Returns curl's exit status on a request error.
registry_manifest_status() {
  local repo=$1 digest=$2
  e2e_curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    -H "Accept: $REGISTRY_MANIFEST_ACCEPT" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/$repo/manifests/$digest"
}

# registry_delete_manifest <repo> <digest>: DELETE the manifest by digest
# through the forward with the registry-secret credentials; accept only 202
# Accepted. On any other status or a curl error, report the expected/actual
# code on stderr (never the credential) and return 1.
registry_delete_manifest() {
  local repo=$1 digest=$2 status
  status=$(e2e_curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    -X DELETE -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    -H "Accept: $REGISTRY_MANIFEST_ACCEPT" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/$repo/manifests/$digest") || return 1
  if [ "$status" != "202" ]; then
    printf 'DELETE of %s manifest %s: expected HTTP 202, got %s\n' \
      "$repo" "$digest" "${status:-none}" >&2
    return 1
  fi
}

# registry_tag_absent <repo> <tag>: authenticated GET /v2/<repo>/tags/list
# must succeed and NOT contain the tag (exact JSON non-membership; a null
# tags field matches nothing). A curl/JSON error is never treated as
# "absent". The -u credential is never printed.
registry_tag_absent() {
  local repo=$1 tag=$2 body
  body=$(e2e_curl -sS --max-time 10 -u "$REGISTRY_USERNAME:$REGISTRY_PASSWORD" \
    "https://drycc-registry:$REGISTRY_LOCAL_PORT/v2/$repo/tags/list") || return 1
  printf '%s' "$body" | python3 -c '
import json, sys
data = json.load(sys.stdin)
sys.exit(0 if sys.argv[1] not in (data.get("tags") or []) else 1)
' "$tag"
}

# run_real_gc: run the registry's real garbage collection in the pod via
# start-registry (main.go translates the DRYCC_STORAGE_* env into the S3
# driver env, so the GC targets the RustFS bucket, not the filesystem
# config). --delete-untagged sweeps manifests no tag references and the
# blobs they alone referenced. The config path is read from the pod env
# (DRYCC_REGISTRY_CONFIG). start-registry re-runs init-registry, which calls
# rclone/htpasswd by name; kubectl exec sees the image ENV PATH (not the
# install-stack entrypoint PATH), so prepend the rclone bin dir to the pod
# PATH for this invocation. The GC rewrites storage and must exit 0.
run_real_gc() {
  local config pod_path
  config=$(registry_pod_exec printenv DRYCC_REGISTRY_CONFIG) \
    || fail "could not read DRYCC_REGISTRY_CONFIG from the registry pod"
  [ -n "$config" ] || fail "DRYCC_REGISTRY_CONFIG is empty in the registry pod"
  pod_path=$(registry_pod_exec printenv PATH) || pod_path=
  log "run real garbage collection in the registry pod (config: $config)"
  registry_pod_exec env \
    "PATH=/opt/drycc/rclone/bin:${pod_path:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}" \
    /bin/start-registry garbage-collect "$config" --delete-untagged \
    || fail "registry garbage-collect failed"
}

# verify_gc_cronjob: assert the daily GC CronJob exists and its pod template
# carries the documented dry-run GC command, assert the chart-owned registry
# ServiceAccount exists, then run a one-off job from it and wait for completion.
# The job is always deleted afterwards.
verify_gc_cronjob() {
  local cronjob=drycc-registry-cronjob-daily wait_status=0 cronjob_yaml token
  log "assert the daily GC CronJob $cronjob exists in $REGISTRY_NAMESPACE"
  kubectl -n "$REGISTRY_NAMESPACE" get cronjob "$cronjob" > /dev/null \
    || fail "CronJob $cronjob not found in $REGISTRY_NAMESPACE"
  log "assert the CronJob template runs garbage-collect --dry-run --delete-untagged"
  cronjob_yaml=$(kubectl -n "$REGISTRY_NAMESPACE" get cronjob "$cronjob" -o yaml) \
    || fail "could not read the CronJob $cronjob template"
  # kubectl's YAML re-marshaling can fold the multi-line GC script across
  # output lines, so match the individual command/flag tokens rather than one
  # contiguous string: YAML folding breaks only at spaces, never within a
  # token. Capture the YAML first so a kubectl failure is never masked by a
  # succeeding parser (no dependence on the caller's pipefail).
  for token in garbage-collect --dry-run --delete-untagged; do
    printf '%s' "$cronjob_yaml" | grep -Fq -e "$token" \
      || fail "CronJob $cronjob template lacks the documented GC token: $token"
  done

  kubectl -n "$REGISTRY_NAMESPACE" get serviceaccount drycc-registry > /dev/null \
    || fail "the chart-owned drycc-registry ServiceAccount is missing for the GC job"
  log "create a one-off job from $cronjob and wait for it to complete"
  kubectl -n "$REGISTRY_NAMESPACE" create job --from=cronjob/"$cronjob" registry-e2e-gc-check \
    || fail "could not create the GC check job from $cronjob"
  kubectl -n "$REGISTRY_NAMESPACE" wait --for=condition=complete \
    job/registry-e2e-gc-check --timeout=300s || wait_status=$?
  # Always delete the one-off job, then fail if it never completed.
  kubectl -n "$REGISTRY_NAMESPACE" delete job registry-e2e-gc-check \
    --ignore-not-found > /dev/null 2>&1 || true
  [ "$wait_status" -eq 0 ] || fail "the GC check job from $cronjob did not complete"
  log "the GC check job from $cronjob completed and was deleted"
}

# Rootless podman needs cgroup v2 (with user delegation) for kind nodes;
# fail loudly here instead of deep inside `kind create cluster`.
check_podman_prerequisites() {
  local rootless cgroup_version
  rootless=$(podman info --format '{{.Host.Security.Rootless}}' 2> /dev/null) \
    || fail "podman info failed; check that podman is usable for this user (rootless socket/service)"
  cgroup_version=$(podman info --format '{{.Host.CgroupsVersion}}' 2> /dev/null) || cgroup_version=
  if [ -z "$cgroup_version" ]; then
    # Older podman releases spell the template field without the "s".
    cgroup_version=$(podman info --format '{{.Host.CgroupVersion}}' 2> /dev/null) || cgroup_version=
  fi
  [ -n "$cgroup_version" ] || fail "could not determine the podman cgroup version"
  log "podman: rootless=$rootless cgroup=$cgroup_version"
  if [ "$rootless" = "true" ] && [ "$cgroup_version" != "v2" ]; then
    fail "rootless podman requires cgroup v2 for kind (found $cgroup_version); enable the unified cgroup hierarchy and user delegation"
  fi
}

setup_kind() {
  require_cmd podman kind kubectl helm curl python3
  # This harness always runs kind on podman, even on hosts that have the
  # docker CLI (a shared agent may have no Docker daemon); never override
  # an inherited provider choice.
  if [ -z "${KIND_EXPERIMENTAL_PROVIDER:-}" ]; then
    export KIND_EXPERIMENTAL_PROVIDER=podman
  fi
  # Preflight: record tool versions. The host kind is authoritative
  # (Controller/Database convention): any valid version is used as-is and
  # recorded, not pinned. Helm v3 and v4 both run this chart's commands.
  local kind_actual helm_actual
  kind_actual=$(kind version 2> /dev/null | awk '{print $2}')
  helm_actual=$(helm version --short 2> /dev/null)
  log "preflight: kind=${kind_actual:-unknown} helm=${helm_actual:-unknown} podman=$(podman --version 2> /dev/null) kubectl=$(kubectl version --client 2> /dev/null | head -n 1)"
  case "$helm_actual" in
    v3.* | v4.*) ;;
    *) fail "helm v3 or v4 required, found ${helm_actual:-unknown}" ;;
  esac
  check_podman_prerequisites
  if [ "${E2E_REUSE:-0}" = "1" ] && kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    log "reuse kind cluster $CLUSTER"
    kubectl wait --for=condition=Ready nodes --all --timeout=180s
    return
  fi
  log "create kind cluster $CLUSTER"
  log "runner: cpus=$(nproc 2> /dev/null || echo unknown) mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2> /dev/null || echo unknown)"
  local config="$E2E_TMP/kind-$CLUSTER.yaml"
  cat > "$config" << EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
EOF
  kind create cluster --name "$CLUSTER" --config "$config" --kubeconfig "$KUBECONFIG" \
    || fail "kind cluster creation failed; check the runner CPU/memory/disk"
  kubectl wait --for=condition=Ready nodes --all --timeout=180s
}

# prepare_environment: cluster preflight only. The storage fixture and
# chart install live in the `install` scenario so later scenarios can run
# against an uninstalled cluster (the TDD red path) or a reused one.
prepare_environment() {
  setup_kind
}

# dump_diagnostics: bounded failure diagnostics. The orchestrator's ERR
# trap (`dump_diagnostics; exit 1`) exits immediately afterwards, so
# disabling errexit here never lets a failing run continue.
dump_diagnostics() {
  trap - ERR
  set +e
  local dir="$E2E_TMP/diagnostics"
  mkdir -p "$dir"
  printf '\n===== diagnostics (%s) =====\n' "$dir" >&2
  if [ -n "${CLUSTER:-}" ] && command -v kubectl > /dev/null 2>&1 \
    && [ -f "${KUBECONFIG:-}" ]; then
    kubectl get nodes -o wide > "$dir/nodes.txt" 2>&1
    tail -n 20 "$dir/nodes.txt" >&2
    kubectl -n "$REGISTRY_NAMESPACE" get pods,deploy,svc,endpoints -o wide \
      > "$dir/namespace-resources.txt" 2>&1
    kubectl -n "$REGISTRY_NAMESPACE" logs deployment/drycc-registry --tail=100 \
      > "$dir/registry-logs.txt" 2>&1
    kubectl -n "$REGISTRY_NAMESPACE" logs deployment/drycc-storage --tail=100 \
      > "$dir/storage-fixture-logs.txt" 2>&1
    kubectl -n "$REGISTRY_NAMESPACE" get events --sort-by=.lastTimestamp \
      > "$dir/events.txt" 2>&1
    tail -n 20 "$dir/namespace-resources.txt" >&2
    tail -n 20 "$dir/events.txt" >&2
    # Any client-side logs written under $E2E_TMP are collected here; without
    # them a CI failure whose detail never reached stdout is undiagnosable.
    local log_file
    for log_file in "$E2E_TMP"/*pull*.log; do
      [ -f "$log_file" ] || continue
      cp "$log_file" "$dir/" 2> /dev/null
      echo "--- $(basename "$log_file") (tail) ---" >&2
      tail -n 40 "$log_file" >&2
    done
  fi
}

cleanup() {
  set +e
  stop_port_forward
  stop_port_forward_storage
  stop_port_forward_proxy
  if [ "${E2E_KEEP:-0}" != "1" ] && [ "${E2E_REUSE:-0}" != "1" ] && [ -n "${CLUSTER:-}" ]; then
    # Delete only the cluster this run created; never `kind delete clusters`.
    kind delete cluster --name "$CLUSTER" --kubeconfig "${KUBECONFIG:-}" 2> /dev/null
    # Remove only a kubeconfig this harness created under $E2E_TMP; an
    # inherited KUBECONFIG belongs to the developer and must survive.
    case "${KUBECONFIG:-}" in
      "$E2E_TMP"/*) rm -f "$KUBECONFIG" ;;
    esac
  fi
  if [ "${E2E_KEEP:-0}" != "1" ] && [ -n "${E2E_TMP:-}" ]; then
    rm -rf "$E2E_TMP"
  fi
}
