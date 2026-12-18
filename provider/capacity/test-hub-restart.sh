#!/usr/bin/env bash
# test-hub-restart.sh: evidence for "After the hub host restarts" (runbook-capacity.md): the
# container host on the hub is shut off, and the tenant starts it again through the API.
# Run right after a restart of the hub host (on WSL: wsl --shutdown, then vdc start), BEFORE
# anything else starts ctr-tenant-a-1, as root, with a tenant login:
#
#   VDC_USER=<tenant user> VDC_PASS=... provider/capacity/test-hub-restart.sh [HOST] [OUTFILE]
#
# HOST     default ctr-tenant-a-1
# OUTFILE  default evidence/capacity/08-hub-restart-host-off.txt
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
HOST=${1:-ctr-tenant-a-1}
OUT=${2:-evidence/capacity/08-hub-restart-host-off.txt}
K=vdc-cluster/cluster.sh
SD=provider/capacity/scale-down.sh
chmod +x "$SD"
. provider/capacity/vdcapi.sh
vdc_login || { echo "login failed: is the cluster up (vdc start), VDC_USER/VDC_PASS right?" >&2; exit 1; }
h() { echo; echo "### $(date +%H:%M:%S) $*"; }
state() { $K hubctl vms | awk -v v="$HOST" '$1==v {print $NF}'; }

{ echo "### $(date +%H:%M:%S) after a restart of the hub host"
  $K hubctl vms
  $SD
  h "start $HOST through the API, as the tenant"
  vdc POST "/tenant/vms/$HOST/start"; echo
  for i in $(seq 24); do [ "$(state)" = running ] && break; sleep 5; done
  sleep 30   # the containers inside come back with the host
  h "after"
  $K hubctl vms
  $SD
} 2>&1 | tee "$OUT"
