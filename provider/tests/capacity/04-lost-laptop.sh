#!/usr/bin/env bash
# Capacity 04: "Recover after a laptop is lost" (provider/runbook-capacity.md), end to end.
#   sudo provider/tests/capacity/04-lost-laptop.sh [SPOKE]
# SPOKE: the spoke to power off, as if its laptop was pulled (default: the one that gets the second
# container host); on the team cluster, a spoke of another laptop.
# Container big (600 MB) needs a second container host; the spoke under it is powered off; the
# runbook steps follow; the spoke comes back, its orphan is removed, the host name is used again.
set -u
GROUP=capacity
. "$(dirname "$0")/../common.sh"
need_cluster
need_spokes 2
need_web
no_big
NODE=${1:-}
host_of_big() { vdc GET /addon/containers/big | python3 -c 'import sys, json; print(json.load(sys.stdin).get("host") or "")'; }

{
  h "setup: container 'big' (600 MB) needs a second container host"
  add big 600
  H=$(host_of_big)
  $K hubctl vms
  WHERE=$($K hubctl vms | awk -v h="$H" '$1==h {print $3}')
  echo "big runs on $H, on spoke $WHERE"
  NODE=${NODE:-$WHERE}
  if [ -z "$WHERE" ] || [ "$WHERE" = hub ] || [ "$WHERE" != "$NODE" ]; then
    echo "it must be on a spoke (${1:-not the hub}): nothing to rehearse; cleaning up"
    del big; $SD --apply; exit 1
  fi
  h "the laptop is pulled ($NODE off)"
  $K stop "$NODE" 2>&1 | tail -1
  T0=$SECONDS
  h "step 1, notice: the hub marks the spoke NotReady; scale-down.sh shows the host LOST"
  until [ "$(node_state "$NODE")" = NotReady ]; do sleep 3; done
  echo "NotReady after $((SECONDS - T0)) s"
  $SD
  echo "what the tenant still sees (container, host, recorded status, live state):"
  vdc GET "/addon/containers?state=true" | python3 -c 'import sys, json
d = json.load(sys.stdin)
for c in d if isinstance(d, list) else d.get("containers", []):
    print("  ", c.get("name"), c.get("host"), c.get("status"), c.get("state"))'
  echo "could a new container host go somewhere? (1024 MB)"
  $K hubctl place --mem 1024 --tenant tenant-a --explain
  h "step 2, recover: delete what ran on the lost host, then the host (API, as the tenant)"
  del big
  job "$(vdc DELETE /addon/containers/hosts/$H)"
  $SD
  echo "capacity recovered after $((SECONDS - T0)) s (the workload itself is recreated by its owner: PaaS / IaC)"
  h "step 3, the laptop comes back: rejoin, wait until Ready, remove the orphans"
  echo "(if the kit was updated while it was off: ./cluster.sh update spokes, see the runbook)"
  $K start "$NODE" 2>&1 | tail -1
  until [ "$(node_state "$NODE")" = Ready ]; do sleep 3; done
  echo "$NODE Ready again"
  provider/fix-tunnel-offload.sh
  $OR
  $OR --apply
  h "step 4, check: the same host name can be used again on that spoke"
  if ! add big 600; then
    # seen once: right after the spoke rejoined, the new host could not pull the image yet
    echo "first try failed (the spoke has just rejoined); again in 30 s"
    del big
    sleep 30
    add big 600
  fi
  $K hubctl vms
  $SD
  h "clean up: back to one host"
  del big
  $SD --apply
  $K hubctl vms
} 2>&1 | tee "$OUT"
check 'NotReady after' 'LOST' 'capacity recovered' 'ctr-tenant-a-2 +removed' 'clean up: back to one host'
