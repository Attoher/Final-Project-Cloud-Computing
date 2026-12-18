#!/usr/bin/env bash
# test-scale.sh: evidence for adding and removing container hosts (runbook-capacity.md):
# a second host made by itself, the --max-hosts limit, and the scale-down procedure.
# Run on the hub host, as root, with the cluster up (vdc start) and a tenant login:
#
#   VDC_USER=<tenant user> VDC_PASS=... provider/capacity/test-scale.sh [OUTDIR]
#
# OUTDIR  default evidence/capacity; writes 01-, 02- and 03-*.txt there
# It needs the tenant to have one container host (ctr-tenant-a-1) with no container named big or
# extra. It creates "big" and "extra" (600 MB each) and removes them again.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
OUT=${1:-evidence/capacity}
K=vdc-cluster/cluster.sh
SD=provider/capacity/scale-down.sh
chmod +x "$SD"
mkdir -p "$OUT"
. provider/capacity/vdcapi.sh
vdc_login || { echo "login failed: is the cluster up (vdc start), VDC_USER/VDC_PASS right?" >&2; exit 1; }
h() { echo; echo "### $*"; }
job() {
  local url
  url=$(printf '%s' "$1" | python3 -c 'import sys, json; print(json.load(sys.stdin).get("status_url", ""))' 2>/dev/null)
  [ -n "$url" ] || { echo "  no job: $1"; return 0; }
  echo "  job ended: $(vdc_wait_job "$url" 900)"
}
add() { job "$(vdc POST /addon/containers "{\"name\": \"$1\", \"image\": \"nginx:alpine\", \"mem_mb\": 600, \"expose\": \"internal\"}")"; }

echo "01: a second container host"
{ echo "### hosts before"; $SD
  h "container big (600 MB) does not fit on ctr-tenant-a-1: the add-on makes a second host"
  time add big
  h "hosts after"; $SD
  h "where the hub put it (scheduler spread, active)"
  $K hubctl vms
  $K hubctl sched log -n 5
  $K hubctl vm placement ctr-tenant-a-2
} 2>&1 | tee "$OUT/01-scale-up-second-host.txt"

echo "02: the --max-hosts limit"
{ echo "### container extra (600 MB): no host has room and the tenant already has --max-hosts (2) hosts"
  add extra
  h "its record (the error)"; vdc GET /addon/containers/extra; echo
  h "remove the record"; job "$(vdc DELETE /addon/containers/extra)"
} 2>&1 | tee "$OUT/02-limit-max-hosts.txt"

echo "03: scale down"
{ echo "### 0. dry run: both hosts run something"; $SD
  h "1. delete big, the only container on ctr-tenant-a-2"; job "$(vdc DELETE /addon/containers/big)"
  h "2. dry run: finds the empty host"; $SD
  h "3. the add-on refuses to delete a host that still runs a container"
  vdc DELETE /addon/containers/hosts/ctr-tenant-a-1; echo
  h "4. --keep 1: nothing is deleted"; $SD --keep 1
  h "5. --apply"; $SD --apply
  h "6. after"; $SD; $K hubctl vms; $K hubctl nodes
} 2>&1 | tee "$OUT/03-scale-down.txt"
