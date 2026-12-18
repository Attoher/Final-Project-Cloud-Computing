#!/usr/bin/env bash
# rehearse-lost-laptop.sh: rehearse "Recover after a laptop is lost" (runbook-capacity.md) end to
# end, with the scripts of provider/capacity, and keep the output as evidence.
# Run on the hub host, as root, with the cluster up (vdc start) and a tenant login:
#
#   VDC_USER=<tenant user> VDC_PASS=... provider/capacity/rehearse-lost-laptop.sh [SPOKE] [OUTFILE]
#
# SPOKE    the spoke to power off, as if its laptop was pulled (default hv101); on the team
#          cluster, a spoke of another laptop
# OUTFILE  where the output goes (default evidence/capacity/06-runbook-rehearsal.txt)
#
# It creates a 600 MB container "big" (so that it needs a second container host, which spread
# puts on SPOKE when that spoke has the most room), powers SPOKE off, follows the runbook steps,
# brings SPOKE back, removes the orphan, checks the host name can be used again, and cleans up.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
NODE=${1:-hv101}
OUT=${2:-evidence/capacity/06-runbook-rehearsal.txt}
K=vdc-cluster/cluster.sh
SD=provider/capacity/scale-down.sh
OR=provider/capacity/orphans.sh
chmod +x "$SD" "$OR"
. provider/capacity/vdcapi.sh
vdc_login || { echo "login failed: is the cluster up (vdc start), VDC_USER/VDC_PASS right?" >&2; exit 1; }
ts() { date -u '+%H:%M:%S'; }
job() {
  local url
  url=$(printf '%s' "$1" | python3 -c 'import sys, json; print(json.load(sys.stdin).get("status_url", ""))' 2>/dev/null)
  [ -n "$url" ] || { echo "  no job: $1"; return 0; }
  local st; st=$(vdc_wait_job "$url" 600)
  echo "  job ended: $st"
  vdc GET "$url" | python3 -c 'import sys, json; j = json.load(sys.stdin); print("  error:", j["error"])'
  [ "$st" = finished ]
}
big() { job "$(vdc POST /addon/containers '{"name": "big", "image": "nginx:alpine", "mem_mb": 600, "expose": "internal"}')"; }
hosts_on() {   # start the tenant's container hosts that are shut off (after a hub host restart)
  local v
  for v in $(vdc GET "/tenant/vms?state=true" | python3 -c 'import sys, json
print(" ".join(v["name"] for v in json.load(sys.stdin) if v["name"].startswith("ctr-") and v.get("state") != "running"))'); do
    echo "container host $v is off: starting it (POST /tenant/vms/$v/start)"
    vdc POST "/tenant/vms/$v/start" >/dev/null
    sleep 45
  done
}
host_of_big() { vdc GET /addon/containers/big | python3 -c 'import sys, json; print(json.load(sys.stdin).get("host") or "")'; }
state() { $K hubctl nodes | awk -v n="$NODE" '$1==n {print $4}'; }

{
  echo "### $(ts) setup: container 'big' (600 MB) needs a second container host"
  hosts_on
  big
  H=$(host_of_big)
  $K hubctl vms
  WHERE=$($K hubctl vms | awk -v h="$H" '$1==h {print $3}')
  echo "big runs on $H, on spoke $WHERE"
  if [ "$WHERE" != "$NODE" ]; then
    echo "not on $NODE: nothing to rehearse there; cleaning up"
    job "$(vdc DELETE /addon/containers/big)"; $SD --apply; exit 1
  fi
  echo
  echo "### $(ts) the laptop is pulled ($NODE off)"
  $K stop "$NODE" 2>&1 | tail -1
  T0=$SECONDS
  echo
  echo "### $(ts) step 1, notice: the hub marks the spoke NotReady; scale-down.sh shows the host LOST"
  until [ "$(state)" = NotReady ]; do sleep 3; done
  echo "NotReady after $((SECONDS - T0)) s"
  $SD
  echo
  echo "### $(ts) step 2, recover: delete what ran on the lost host, then the host (API, as the tenant)"
  job "$(vdc DELETE /addon/containers/big)"
  job "$(vdc DELETE /addon/containers/hosts/$H)"
  $SD
  echo "capacity recovered after $((SECONDS - T0)) s (the workload itself is recreated by its owner: PaaS / IaC)"
  echo
  echo "### $(ts) step 3, the laptop comes back: rejoin, wait until Ready, remove the orphans"
  echo "(if the kit was updated while it was off: ./cluster.sh update spokes, see the runbook)"
  $K start "$NODE" 2>&1 | tail -1
  until [ "$(state)" = Ready ]; do sleep 3; done
  echo "$NODE Ready again"
  $OR
  $OR --apply
  echo
  echo "### $(ts) step 4, check: the same host name can be used again on that spoke"
  if ! big; then
    # seen once: right after the spoke rejoined, the new host could not pull the image yet
    echo "first try failed (the spoke has just rejoined); again in 30 s"
    job "$(vdc DELETE /addon/containers/big)"
    sleep 30
    big
  fi
  $K hubctl vms
  $SD
  echo
  echo "### $(ts) clean up: back to one host"
  job "$(vdc DELETE /addon/containers/big)"
  $SD --apply
  $K hubctl vms
} 2>&1 | tee "$OUT"
