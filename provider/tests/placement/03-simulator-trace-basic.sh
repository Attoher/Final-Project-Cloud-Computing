#!/usr/bin/env bash
# Placement 03: every decision of spread and firstfit in the simulator, with the refusals.
# Needs no running cluster.
#   sudo provider/tests/placement/03-simulator-trace-basic.sh
set -u
GROUP=placement
. "$(dirname "$0")/../common.sh"

( cd vdc-cluster/scheduler || exit 1
  ./simulate.py --trace --nodes examples/basic.txt --requests examples/requests.txt ./spread.sh ./firstfit.sh
) 2>&1 | tee "$OUT"
check 'spread' 'firstfit'
