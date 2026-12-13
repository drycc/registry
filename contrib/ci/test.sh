#!/usr/bin/env bash

set -eoxf pipefail

DRYCC_STORAGE_ACCESSKEY=f4c4281665bc11ee8e0400163e04a9cd
DRYCC_STORAGE_SECRETKEY=f4c4281665bc11ee8e0400163e04a9cd

# Generate a disposable CA and serving certificate for this smoke run only.
# The registry and proxy mounts mirror the chart's least-privilege items.
TLS_TMP=$(mktemp -d "${TMPDIR:-/tmp}/registry-test-tls.XXXXXX")
# shellcheck disable=SC2317
function clean_before_exit {
  rm -rf "${TLS_TMP}"
  if [ -n "${REGISTRY_JOB:-}" ]; then podman kill "${REGISTRY_JOB}"; fi
  if [ -n "${STORAGE_JOB:-}" ]; then podman kill "${STORAGE_JOB}"; fi
  if [ -n "${PROXY_JOB:-}" ]; then podman kill "${PROXY_JOB}"; fi
}
trap clean_before_exit EXIT

mkdir -p "${TLS_TMP}/registry" "${TLS_TMP}/proxy"
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -subj "/CN=drycc-registry-ca" \
  -keyout "${TLS_TMP}/ca.key" -out "${TLS_TMP}/ca.crt"
openssl req -new -newkey rsa:2048 -nodes \
  -subj "/CN=drycc-registry" \
  -keyout "${TLS_TMP}/registry/tls.key" -out "${TLS_TMP}/tls.csr"
printf 'subjectAltName=DNS:drycc-registry\n' > "${TLS_TMP}/san.ext"
openssl x509 -req -in "${TLS_TMP}/tls.csr" \
  -CA "${TLS_TMP}/ca.crt" -CAkey "${TLS_TMP}/ca.key" -CAcreateserial \
  -out "${TLS_TMP}/registry/tls.crt" -days 3650 -extfile "${TLS_TMP}/san.ext"
cp "${TLS_TMP}/ca.crt" "${TLS_TMP}/proxy/ca.crt"
chmod 0755 "${TLS_TMP}"
chmod 0644 "${TLS_TMP}/registry/tls.key" "${TLS_TMP}/registry/tls.crt" \
  "${TLS_TMP}/proxy/ca.crt"


STORAGE_JOB=$(podman run -d --rm --entrypoint init-stack \
  -e RUSTFS_ACCESS_KEY="${DRYCC_STORAGE_ACCESSKEY}" \
  -e RUSTFS_SECRET_KEY="${DRYCC_STORAGE_SECRETKEY}" \
  "${DEV_REGISTRY}"/drycc/storage:canary rustfs /data)

# wait for port
STORAGE_IP=$(podman inspect --format "{{ .NetworkSettings.IPAddress }}" "${STORAGE_JOB}")
echo -e "\\033[32m---> Waitting for ${STORAGE_IP}:9000\\033[0m"
wait-for-port --host="${STORAGE_IP}" 9000
echo -e "\\033[32m---> S3 service ${STORAGE_IP}:9000 ready...\\033[0m"
podman logs "${STORAGE_JOB}"

REGISTRY_JOB=$(podman run -d --rm \
  -e DRYCC_REGISTRY_REDIRECT=false \
  -e DRYCC_REGISTRY_USERNAME=admin \
  -e DRYCC_REGISTRY_PASSWORD=admin \
  -e DRYCC_STORAGE_BUCKET=registry \
  -e DRYCC_STORAGE_ENDPOINT="http://${STORAGE_IP}:9000" \
  -e DRYCC_STORAGE_ACCESSKEY="${DRYCC_STORAGE_ACCESSKEY}" \
  -e DRYCC_STORAGE_SECRETKEY="${DRYCC_STORAGE_SECRETKEY}" \
  -e DRYCC_STORAGE_PATH_STYLE=true \
  -e REGISTRY_HTTP_TLS_CERTIFICATE=/opt/drycc/registry/tls/tls.crt \
  -e REGISTRY_HTTP_TLS_KEY=/opt/drycc/registry/tls/tls.key \
  -v "${TLS_TMP}/registry:/opt/drycc/registry/tls:ro" \
  "$1" start-registry)

# let the registry run for a few seconds
REGISTRY_IP=$(podman inspect --format "{{ .NetworkSettings.IPAddress }}" "${REGISTRY_JOB}")
echo -e "\\033[32m---> Waitting for ${REGISTRY_IP}:5000\\033[0m"
wait-for-port --host="${REGISTRY_IP}" 5000
echo -e "\\033[32m---> S3 service ${REGISTRY_IP}:5000 ready...\\033[0m"

# proxy job
PROXY_JOB=$(podman run -d \
  -p 15555:8080 \
  --add-host "drycc-registry:${REGISTRY_IP}" \
  -e DRYCC_REGISTRY_HOST="drycc-registry:5000" \
  -e DRYCC_REGISTRY_USERNAME=admin \
  -e DRYCC_REGISTRY_PASSWORD=admin \
  -v "${TLS_TMP}/proxy:/opt/drycc/nginx/tls:ro" \
  "$1" start-proxy)

# let the registry proxy run for a few seconds
REGISTRY_PROXY_IP=$(podman inspect --format "{{ .NetworkSettings.IPAddress }}" "${PROXY_JOB}")
echo -e "\\033[32m---> Waitting for ${REGISTRY_PROXY_IP}:8080\\033[0m"
wait-for-port --host="${REGISTRY_PROXY_IP}" 8080
echo -e "\\033[32m---> S3 service ${REGISTRY_PROXY_IP}:8080 ready...\\033[0m"

# check that the registry is still up
http_status_code=$(curl -X GET -s -o /dev/null -w "%{http_code}" "http://${REGISTRY_PROXY_IP}:8080/v2/")
if [ "$http_status_code" != "200" ]; then
    echo "Expected http status code: 200, actual: ${http_status_code}"
    exit 1
fi

http_status_code=$(curl -X POST -s -o /dev/null -w "%{http_code}" "http://${REGISTRY_PROXY_IP}:8080/v2/")
if [ "$http_status_code" != "403" ]; then
    echo "Expected http status code: 403, actual: ${http_status_code}"
    exit 1
fi

echo -e "\\033[32m---> All test success...\\033[0m"