#!/usr/bin/env bash
# Placement 01: the policies spread, firstfit and binpack compared in the simulator, on four node
# sets. Needs no running cluster.
#   sudo provider/tests/placement/01-simulator-spread-vs-firstfit-vs-binpack.sh
set -u
GROUP=placement
. "$(dirname "$0")/../common.sh"

( cd vdc-cluster/scheduler || exit 1
  for n in basic full noisy newnode; do
    echo "### nodes=examples/$n.txt requests=examples/requests.txt"
    ./simulate.py --nodes "examples/$n.txt" --requests examples/requests.txt ./spread.sh ./firstfit.sh ./binpack.py
    echo
  done ) 2>&1 | tee "$OUT"
check 'newnode' 'spread' 'firstfit' 'binpack'
