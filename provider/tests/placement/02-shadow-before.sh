#!/usr/bin/env bash
# Placement 02: the scheduler in shadow mode: the built-in rule places, spread's choice is only
# logged. Sets the mode to shadow for a moment and back to active at the end (note it in
# provider/team-log.md). Places and deletes one small CirrOS guest of $TENANT (default tenant-a).
#   sudo provider/tests/placement/02-shadow-before.sh
set -u
GROUP=placement
. "$(dirname "$0")/../common.sh"
need_cluster

trap '$K sched mode active; own' EXIT      # never leave the cluster in shadow mode
$K sched mode shadow
{ echo "### sched list (before)"; $K sched list
  h "a guest in shadow mode: the built-in rule places it"
  $K hubctl vm add $TENANT sched-shadow; $K hubctl vm placement sched-shadow; $K hubctl vm del sched-shadow
  h "sched log (shadow: plugin= is what spread would have chosen)"; $K hubctl sched log -n 5
  h "place --explain, 1024 MB, $TENANT"; $K hubctl place --mem 1024 --tenant $TENANT --explain
  h "nodes"; $K hubctl nodes
} 2>&1 | tee "$OUT"
check 'sched-shadow .*by=builtin'
