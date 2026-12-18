#!/usr/bin/env bash
# test-placement.sh: evidence for the placement policy (placement.md): the simulator comparison,
# then the hub scheduler in shadow mode and in active mode.
# Run on the hub host, as root, with the cluster up (vdc start):
#
#   provider/capacity/test-placement.sh [OUTDIR]
#
# OUTDIR  default evidence/placement; writes 01-, 02-, 03- and 04-*.txt there
# Step 02 sets the scheduler to shadow for a moment; step 04 sets it back to active (the mode the
# cluster runs in). Note both in provider/team-log.md.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
OUT=${1:-evidence/placement}
K=vdc-cluster/cluster.sh
S=vdc-cluster/scheduler
mkdir -p "$OUT"
h() { echo; echo "### $*"; }

echo "01: simulator, spread vs firstfit vs binpack"
( cd "$S" || exit 1
  for n in basic full noisy newnode; do
    echo "### nodes=examples/$n.txt requests=examples/requests.txt"
    ./simulate.py --nodes "examples/$n.txt" --requests examples/requests.txt ./spread.sh ./firstfit.sh ./binpack.py
    echo
  done ) 2>&1 | tee "$OUT/01-simulator-spread-vs-firstfit-vs-binpack.txt"

echo "02: scheduler in shadow mode"
$K sched mode shadow
{ echo "### sched list (before)"; $K sched list
  h "sched log (shadow: what spread would have chosen)"; $K hubctl sched log -n 50
  h "place --explain, 1024 MB, tenant-a"; $K hubctl place --mem 1024 --tenant tenant-a --explain
  h "nodes"; $K hubctl nodes
} 2>&1 | tee "$OUT/02-shadow-before.txt"

echo "03: simulator trace"
( cd "$S" || exit 1
  ./simulate.py --trace --nodes examples/basic.txt --requests examples/requests.txt ./spread.sh ./firstfit.sh
) 2>&1 | tee "$OUT/03-simulator-trace-basic.txt"

echo "04: scheduler in active mode"
$K sched mode active
{ echo "### sched list (after)"; $K sched list
  h "place --explain, 1024 MB, tenant-a"; $K hubctl place --mem 1024 --tenant tenant-a --explain
  h "place --explain, 512 MB, tenant-a"; $K hubctl place --mem 512 --tenant tenant-a --explain
} 2>&1 | tee "$OUT/04-active-after.txt"
