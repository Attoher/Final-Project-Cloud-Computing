#!/usr/bin/env bash
set -euo pipefail

: "${VDC_API:?set VDC_API}"
: "${VDC_CONTAINERS:?set VDC_CONTAINERS}"
: "${VDC_USER:?set VDC_USER}"
: "${VDC_PASS:?set VDC_PASS}"

for command in python3 ansible-playbook; do
  command -v "$command" >/dev/null || {
    echo "Missing runner tool: $command" >&2
    exit 1
  }
done

python3 "$(dirname "${BASH_SOURCE[0]}")/../../paas/healthcheck.py"
echo "PaaS preflight OK"
