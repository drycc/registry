#!/usr/bin/env bash
# Rendered-chart regression tests. These tests require only Helm and Python 3;
# they do not contact a Kubernetes cluster.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CHART_DIR="$REPO_ROOT/charts/registry"

for command_name in helm python3; do
  command -v "$command_name" > /dev/null 2>&1 \
    || { printf 'not ok - required command not found: %s\n' "$command_name" >&2; exit 1; }
done

rendered=$(mktemp)
trap 'rm -f "$rendered"' EXIT

helm dependency build "$CHART_DIR" > /dev/null
helm template drycc-registry "$CHART_DIR" --namespace drycc-registry > "$rendered"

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
