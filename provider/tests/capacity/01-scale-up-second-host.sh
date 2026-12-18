#!/usr/bin/env bash
# Capacity 01: a container that fits on no host makes a second container host by itself, placed by
# spread. Leaves container big running, for 02 and 03.
#   sudo provider/tests/capacity/01-scale-up-second-host.sh
set -u
GROUP=capacity
. "$(dirname "$0")/../common.sh"
need_cluster
need_web
no_big

{ echo "### hosts before"; $SD
  h "container big (600 MB) does not fit on the first host: the add-on makes a second one"
  time add big 600
  h "hosts after"; $SD
  h "where the hub put it (scheduler spread, active)"
  $K hubctl vms
  $K hubctl sched log -n 5
  $K hubctl vm placement ctr-tenant-a-2
} 2>&1 | tee "$OUT"
check 'job ended: finished' '^ctr-tenant-a-2 .*running' 'ctr-tenant-a-2 .*by=plugin'
