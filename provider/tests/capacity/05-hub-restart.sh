#!/usr/bin/env bash
# Capacity 05: "After the hub host restarts" (provider/runbook-capacity.md): the container host is
# shut off, and the tenant starts it again through the API.
# Run it right after a reboot and "sudo ./vdc.sh start", BEFORE any other test:
#   sudo provider/tests/capacity/05-hub-restart.sh [HOST]          HOST: default ctr-tenant-a-1
set -u
GROUP=capacity
. "$(dirname "$0")/../common.sh"
need_cluster
HOST=${1:-ctr-tenant-a-1}
vm_state() { $K hubctl vms | tr -d '\r' | awk -v v="$HOST" '$1==v {sub(/.* [0-9]+ +/, ""); print}'; }
s=$(vm_state)
[ "$s" = "shut off" ] || die "$HOST is '${s:-not there}', not 'shut off': reboot, sudo ./vdc.sh start, then this test first"

{ echo "### $(date +%H:%M:%S) after a restart of the hub host"
  $K hubctl vms
  $SD
  h "start $HOST through the API, as the tenant"
  vdc POST "/tenant/vms/$HOST/start"; echo
  for i in $(seq 24); do [ "$(vm_state)" = running ] && break; sleep 5; done
  sleep 30   # the containers inside come back with the host
  h "after"
  $K hubctl vms
  $SD
} 2>&1 | tee "$OUT"
check "^$HOST .*shut off" "^$HOST .*running"
