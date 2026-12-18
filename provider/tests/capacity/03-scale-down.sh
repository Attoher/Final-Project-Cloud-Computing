#!/usr/bin/env bash
# Capacity 03: the scale-down procedure: find the empty container host and delete it, never a
# busy one. Deletes container big and the second host.
#   sudo provider/tests/capacity/03-scale-down.sh
set -u
GROUP=capacity
. "$(dirname "$0")/../common.sh"
need_cluster
need_web
need_big

{ echo "### 0. dry run: both hosts run something"; $SD
  h "1. delete big, the only container on ctr-tenant-a-2"; del big
  h "2. dry run: finds the empty host"; $SD
  h "3. the add-on refuses to delete a host that still runs a container"
  vdc DELETE /addon/containers/hosts/ctr-tenant-a-1; echo
  h "4. --keep 1: nothing is deleted"; $SD --keep 1
  h "5. --apply"; $SD --apply
  h "6. after"; $SD; $K hubctl vms; $K hubctl nodes
} 2>&1 | tee "$OUT"
check 'empty, to delete: ctr-tenant-a-2' 'still runs' 'ctr-tenant-a-2 +finished'
