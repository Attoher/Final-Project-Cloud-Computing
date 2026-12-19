#!/usr/bin/env bash
# Placement 04: the scheduler in active mode: spread places the guests. Places and deletes one
# small CirrOS guest of tenant-a.
#   sudo provider/tests/placement/04-active-after.sh
set -u
GROUP=placement
. "$(dirname "$0")/../common.sh"
need_cluster

$K sched mode active
{ echo "### sched list (after)"; $K sched list
  h "a guest in active mode: spread places it"
  $K hubctl vm add tenant-a sched-active; $K hubctl vm placement sched-active; $K hubctl vm del sched-active
  h "sched log"; $K hubctl sched log -n 5
  h "place --explain, 1024 MB, tenant-a"; $K hubctl place --mem 1024 --tenant tenant-a --explain
  h "place --explain, 512 MB, tenant-a"; $K hubctl place --mem 512 --tenant tenant-a --explain
} 2>&1 | tee "$OUT"
check 'sched-active .*by=plugin'
