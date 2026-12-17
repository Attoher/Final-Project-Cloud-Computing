#!/usr/bin/env bash
set -euo pipefail

: "${VDC_API:?set VDC_API}"
: "${VDC_CONTAINERS:?set VDC_CONTAINERS}"
: "${VDC_USER:?set VDC_USER}"
: "${VDC_PASS:?set VDC_PASS}"

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

status=$(curl -fsS -o "$tmp" \
  --data-urlencode "username=$VDC_USER" \
  --data-urlencode "password=$VDC_PASS" \
  "$VDC_API/auth/token")
token=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])' <<<"$status")

curl -fsS -H "Authorization: Bearer $token" \
  "$VDC_API/tenant/vms?state=true" >/dev/null
curl -fsS -H "Authorization: Bearer $token" \
  "$VDC_CONTAINERS/addon/containers/hosts" >/dev/null
curl -fsS -H "Authorization: Bearer $token" \
  "$VDC_CONTAINERS/addon/containers" >/dev/null

python3 "$(dirname "${BASH_SOURCE[0]}")/../../paas/healthcheck.py"
echo "PaaS preflight OK"
