#!/usr/bin/env bash
# Router 05: the laptop pull under load. The app is scaled until its replicas sit on two container
# hosts; the spoke under the second host is powered off while loadgen.py sends requests; the
# autoscaler (fixed size) notices and heals. Then the spoke comes back and all is cleaned up.
#   sudo paas/router/tests/05-laptop-pull.sh
# Also writes 05-laptop-pull-load.csv, -autoscale.csv and -autoscaler-log.txt.
# Settings (environment): APP=demo  N=9 (replicas: enough that a second host comes)
#   RATE=20 (requests/s)  LIMIT=600 (seconds to wait for the recovery)
# Needs a second spoke with room for a container host, or the replacements have nowhere to go.
set -u
GROUP=router
. "$(dirname "$0")/../../../provider/tests/common.sh"
: "${N:=9}" "${RATE:=20}" "${LIMIT:=600}"
need_cluster
need_spokes 2
no_big
need_app
RH=$($P status "$APP" | awk '$1=="router" {print $3}')
rm -f "$D/$NAME-load.csv" "$D/$NAME-autoscale.csv"

{
h "0. the spokes"
$K hubctl nodes
h "1. scale to $N: the first container host fills up, so a second one comes (placed by spread)"
$P scale "$APP" "$N" --allow-new-hosts --yes
$P status "$APP"
$K hubctl vms
LOSTHOST=$($P status "$APP" | awk -v r="$RH" '$1=="replica" && $3!=r {print $3; exit}')
NODE=$($K hubctl vms | awk -v h="$LOSTHOST" '$1==h {print $3}')
if [ -z "$NODE" ] || [ "$NODE" = hub ]; then
  echo "no replica on a spoke away from the router's host: nothing to pull (more replicas?)"; exit 1
fi
echo "the replicas on $LOSTHOST run on spoke $NODE: that laptop is pulled"
h "2. load $RATE req/s; the autoscaler holds $N replicas (heals after 2 failed rounds)"
SECS=$((LIMIT + 120))
python3 paas/router/loadgen.py "http://$RA/" --phases "$SECS:$RATE" --csv "$D/$NAME-load.csv" >/dev/null 2>&1 &
LG=$!
$P autoscale "$APP" --min "$N" --max "$N" --interval 10 --allow-new-hosts --no-host-scale-down --csv "$D/$NAME-autoscale.csv" \
   >"$D/$NAME-autoscaler-log.txt" 2>&1 &
AS=$!
trap 'kill -TERM $AS $LG 2>/dev/null' EXIT
sleep 30
h "3. PULL: $NODE powered off"
T0=$(date +%s)
pull_spoke "$NODE"
on_this_pc "$NODE" || T0=$(date +%s)      # from the moment Enter was pressed
while :; do
  sleep 10
  s=$($P status "$APP" 2>&1)
  okn=$(echo "$s" | grep -c "^replica .* ok ")
  rt=$(echo "$s" | awk '$1=="router" {print $4}')
  echo "  +$(( $(date +%s) - T0 )) s: router $rt, $okn/$N replicas answer, $NODE $(node_state "$NODE")"
  if [ "$okn" -ge "$N" ] && [ "$rt" = ok ]; then echo "  RECOVERED $(( $(date +%s) - T0 )) s after the pull"; break; fi
  [ $(( $(date +%s) - T0 )) -gt "$LIMIT" ] && { echo "  NOT recovered in $LIMIT s"; break; }
done
$P status "$APP"
$K hubctl vms
kill -TERM $LG $AS 2>/dev/null; wait $LG $AS 2>/dev/null
trap - EXIT
h "4. the autoscaler's log"
cat "$D/$NAME-autoscaler-log.txt"
h "5. requests during the pull (from loadgen, per 10 s; the pull is about 30 s in)"
per_10s "$D/$NAME-load.csv"
h "6. the laptop comes back: rejoin, wait until Ready, remove the orphans (Part 1 runbook)"
return_spoke "$NODE"
until [ "$(node_state "$NODE")" = Ready ]; do sleep 3; done
echo "$NODE Ready again"
provider/fix-tunnel-offload.sh
$OR
$OR --apply --tenant "$TENANT"
h "7. back to 1 replica, empty hosts deleted"
$P scale "$APP" 1 --yes
$SD --apply
$K hubctl vms
} 2>&1 | tee "$OUT"
check '  RECOVERED ' 'Ready again' 'hv[0-9]+ +ctr-[^ ]+ +removed' 'total: ok [1-9]'
