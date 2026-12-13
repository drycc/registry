#!/usr/bin/env bash
# Rendered-chart regression tests. These tests require only Helm and Python 3;
# they do not contact a Kubernetes cluster.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CHART_DIR="$REPO_ROOT/charts/registry"

for command_name in helm openssl python3; do
  command -v "$command_name" > /dev/null 2>&1 \
    || { printf 'not ok - required command not found: %s\n' "$command_name" >&2; exit 1; }
done

rendered=$(mktemp)
rendered_custom_namespace=$(mktemp)
trap 'rm -f "$rendered" "$rendered_custom_namespace"' EXIT

helm dependency build "$CHART_DIR" > /dev/null
helm template drycc-registry "$CHART_DIR" --namespace drycc-registry > "$rendered"
helm template drycc-registry "$CHART_DIR" --namespace registry-tls-test > "$rendered_custom_namespace"

python3 - "$rendered" <<'PY'
from pathlib import Path
import re
import sys


def field(document, key):
    prefix = key + ":"
    for line in document.splitlines():
        if line.startswith(prefix):
            return line[len(prefix):].strip()
    return None


def metadata_name(document):
    lines = document.splitlines()
    for index, line in enumerate(lines):
        if line != "metadata:":
            continue
        for child in lines[index + 1:]:
            if child and not child.startswith((" ", "\t")):
                break
            match = re.match(r"^  name:\s*[\"']?([^\"'\s]+)", child)
            if match:
                return match.group(1)
    return None


documents = re.split(r"(?m)^---\s*$", Path(sys.argv[1]).read_text())
service_accounts = {
    metadata_name(document)
    for document in documents
    if field(document, "kind") == "ServiceAccount"
}
gc_accounts = []
for document in documents:
    if field(document, "kind") != "CronJob":
        continue
    if metadata_name(document) != "drycc-registry-cronjob-daily":
        continue
    match = re.search(
        r"(?m)^\s+serviceAccount(?:Name)?:\s*[\"']?([^\"'\s]+)", document
    )
    gc_accounts.append(match.group(1) if match else None)

if len(gc_accounts) != 1:
    print(
        "not ok - expected one drycc-registry-cronjob-daily CronJob, "
        f"found {len(gc_accounts)}",
        file=sys.stderr,
    )
    sys.exit(1)

# Both resources are unconditional: the chart has no GC or ServiceAccount
# enable/create switch whose disabled behavior needs a separate rendering.
expected = "drycc-registry"
actual = gc_accounts[0]
if actual != expected:
    print(
        "not ok - GC CronJob ServiceAccount: "
        f"expected chart-owned {expected}, got {actual}",
        file=sys.stderr,
    )
    sys.exit(1)
if actual not in service_accounts:
    print(
        "not ok - GC CronJob ServiceAccount is not rendered by this chart: "
        f"{actual}; rendered ServiceAccounts: {sorted(service_accounts)}",
        file=sys.stderr,
    )
    sys.exit(1)

print("ok - GC CronJob uses the drycc-registry ServiceAccount rendered by the chart")
PY

python3 - "$rendered" "$rendered_custom_namespace" <<'PY'
import base64
from datetime import datetime, timedelta, timezone
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def fail(message):
    print(f"not ok - {message}", file=sys.stderr)
    sys.exit(1)


def field(document, key):
    prefix = key + ":"
    for line in document.splitlines():
        if line.startswith(prefix):
            return line[len(prefix):].strip()
    return None


def metadata_name(document):
    lines = document.splitlines()
    for index, line in enumerate(lines):
        if line != "metadata:":
            continue
        for child in lines[index + 1:]:
            if child and not child.startswith((" ", "\t")):
                break
            match = re.match(r"^  name:\s*[\"']?([^\"'\s]+)", child)
            if match:
                return match.group(1)
    return None


def documents(path):
    return re.split(r"(?m)^---\s*$", Path(path).read_text())


def resource(rendered, kind, name):
    matches = [
        document
        for document in rendered
        if field(document, "kind") == kind and metadata_name(document) == name
    ]
    if len(matches) != 1:
        fail(f"expected one {kind}/{name}, found {len(matches)}")
    return matches[0]


def secret_data(document, key):
    match = re.search(
        rf"(?m)^  {re.escape(key)}:\s*[\"']?([A-Za-z0-9+/=]+)", document
    )
    if not match:
        fail(f"drycc-registry-tls has no non-empty data.{key}")
    return match.group(1)


def decode_secret(rendered, destination):
    secret = resource(rendered, "Secret", "drycc-registry-tls")
    for key in ("ca.key", "ca.crt", "tls.key", "tls.crt"):
        try:
            value = base64.b64decode(secret_data(secret, key), validate=True)
        except (ValueError, TypeError) as error:
            fail(f"drycc-registry-tls data.{key} is not valid base64: {error}")
        if not value:
            fail(f"drycc-registry-tls data.{key} decodes to an empty value")
        Path(destination, key).write_bytes(value)


def openssl(*args):
    result = subprocess.run(
        ["openssl", *map(str, args)],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if result.returncode != 0:
        fail(f"openssl {' '.join(map(str, args))} failed: {result.stdout.strip()}")
    return result.stdout


def assert_certificate(path, expected_sans, expected_ips=None):
    dates = openssl("x509", "-in", path, "-noout", "-startdate", "-enddate")
    parsed = {}
    for line in dates.splitlines():
        key, value = line.split("=", 1)
        parsed[key] = datetime.strptime(value, "%b %d %H:%M:%S %Y %Z").replace(
            tzinfo=timezone.utc
        )
    validity = parsed["notAfter"] - parsed["notBefore"]
    if validity != timedelta(days=3650):
        fail(f"{path.name} validity is {validity}, expected exactly 3650 days")

    if expected_sans is not None or expected_ips is not None:
        extension = openssl("x509", "-in", path, "-noout", "-ext", "subjectAltName")
        actual_sans = re.findall(r"DNS:([^,\s]+)", extension)
        if actual_sans != expected_sans:
            fail(f"tls.crt DNS SANs are {actual_sans}, expected {expected_sans}")
        actual_ips = re.findall(r"IP Address:([^,\s]+)", extension)
        if actual_ips != expected_ips:
            fail(f"tls.crt IP SANs are {actual_ips}, expected {expected_ips}")


def assert_matching_key(cert_path, key_path):
    cert_public_key = openssl("x509", "-in", cert_path, "-noout", "-pubkey")
    private_public_key = openssl("pkey", "-in", key_path, "-pubout")
    if cert_public_key != private_public_key:
        fail(f"{key_path.name} does not match {cert_path.name}")


def assert_tls_volume(document, volume_name, expected_items, expected_mount):
    volume_match = re.search(
        rf"(?ms)^      - name: {re.escape(volume_name)}\n.*?(?=^      - |\Z)",
        document,
    )
    if not volume_match:
        fail(f"volume {volume_name} is missing")
    volume = volume_match.group(0)
    if "secretName: drycc-registry-tls" not in volume:
        fail(f"volume {volume_name} does not reference drycc-registry-tls")
    actual_items = re.findall(r"(?m)^          - key:\s*([^\s]+)", volume)
    if actual_items != expected_items:
        fail(f"volume {volume_name} items are {actual_items}, expected {expected_items}")

    mount_match = re.search(
        rf"(?ms)^        - name: {re.escape(volume_name)}\n.*?(?=^        - |^      volumes:|\Z)",
        document,
    )
    if not mount_match:
        fail(f"volume mount {volume_name} is missing")
    mount = mount_match.group(0)
    if f"mountPath: {expected_mount}" not in mount or "readOnly: true" not in mount:
        fail(f"volume mount {volume_name} is not read-only at {expected_mount}")


rendered = documents(sys.argv[1])
custom_rendered = documents(sys.argv[2])
expected_sans = [
    "drycc-registry",
    "drycc-registry.drycc-registry",
    "drycc-registry.drycc-registry.svc",
]
custom_sans = [
    "drycc-registry",
    "drycc-registry.registry-tls-test",
    "drycc-registry.registry-tls-test.svc",
]

with tempfile.TemporaryDirectory(prefix="registry-chart-tls-test.") as temporary:
    temporary_path = Path(temporary)
    decode_secret(rendered, temporary_path)
    assert_certificate(temporary_path / "ca.crt", None)
    assert_certificate(temporary_path / "tls.crt", expected_sans, ["127.0.0.1"])
    assert_matching_key(temporary_path / "ca.crt", temporary_path / "ca.key")
    assert_matching_key(temporary_path / "tls.crt", temporary_path / "tls.key")
    constraints = openssl(
        "x509", "-in", temporary_path / "ca.crt", "-noout", "-ext", "basicConstraints"
    )
    if "CA:TRUE" not in constraints:
        fail("ca.crt is not a CA certificate")
    for hostname in expected_sans:
        openssl(
            "verify",
            "-CAfile",
            temporary_path / "ca.crt",
            "-verify_hostname",
            hostname,
            temporary_path / "tls.crt",
        )
    openssl(
        "verify",
        "-CAfile",
        temporary_path / "ca.crt",
        "-verify_ip",
        "127.0.0.1",
        temporary_path / "tls.crt",
    )

    custom_path = temporary_path / "custom"
    custom_path.mkdir()
    decode_secret(custom_rendered, custom_path)
    assert_certificate(custom_path / "tls.crt", custom_sans, ["127.0.0.1"])

print("ok - TLS Secret contains matching CA/server pairs with 3650-day validity, namespace SANs and loopback IP SAN")

deployment = resource(rendered, "Deployment", "drycc-registry")
for env_name, env_value in (
    ("REGISTRY_HTTP_TLS_CERTIFICATE", "/opt/drycc/registry/tls/tls.crt"),
    ("REGISTRY_HTTP_TLS_KEY", "/opt/drycc/registry/tls/tls.key"),
):
    if not re.search(
        rf'(?ms)- name: ["\']?{env_name}["\']?\n\s+value: ["\']?{re.escape(env_value)}["\']?',
        deployment,
    ):
        fail(f"registry Deployment does not set {env_name}={env_value}")
if deployment.count("scheme: HTTPS") != 2:
    fail("registry liveness and readiness probes must both use HTTPS")
assert_tls_volume(
    deployment,
    "registry-tls",
    ["tls.crt", "tls.key"],
    "/opt/drycc/registry/tls",
)
print("ok - registry serves HTTPS on port 5000 with HTTPS probes and only its serving keypair mounted")

proxy = resource(rendered, "DaemonSet", "drycc-registry-proxy")
assert_tls_volume(
    proxy,
    "registry-proxy-tls",
    ["ca.crt"],
    "/opt/drycc/nginx/tls",
)
if "scheme: HTTPS" in proxy:
    fail("registry-proxy HTTP listener probes must remain HTTP")
if "containerPort: 8080" not in proxy:
    fail("registry-proxy HTTP listener port 8080 is missing")
print("ok - registry-proxy mounts only ca.crt and keeps its HTTP listener")
PY
