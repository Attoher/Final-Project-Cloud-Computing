#!/usr/bin/env bash
# test-laptop-pull.sh: the laptop pull under load. The app is scaled until its replicas sit on
# two container hosts; the spoke under the second host is powered off while loadgen.py sends
# requests; the autoscaler (fixed size) notices and heals. It reports the errors and how long
# until every replica answers again, then brings the spoke back and cleans up.
# Run on the hub host, as root, for an app made with `paasrouter.py create`:
#
#   VDC_USER=<tenant user> VDC_PASS=... paas/router/test-laptop-pull.sh [APP] [REPLICAS] [OUTFILE]
#
# APP       default demo
# REPLICAS  default 9: enough that the first container host is full and a second one comes
# OUTFILE   default evidence/router/05-laptop-pull.txt
# Settings (environment): RATE=20 (requests/s), LIMIT=600 (seconds to wait for the recovery)
# Before: another spoke must be Ready with room for a container host (1024 MB), or the
# replacements have nowhere to go (./cluster.sh hubctl place --mem 1024 --explain).
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
[ "$(id -u)" = 0 ] || { echo "run as root (it powers a spoke off with cluster.sh)" >&2; exit 1; }
APP=${1:-demo} N=${2:-9} OUT=${3:-evidence/router/05-laptop-pull.txt}
: "${RATE:=20}" "${LIMIT:=600}"
P=paas/router/paasrouter.py
L=paas/router/loadgen.py
C=vdc-cluster/cluster.sh
D=$(dirname "$OUT")
chmod +x $P provider/capacity/*.sh
ts() { date +%H:%M:%S; }
h() { echo; echo "### $(ts) $*"; }
state() { $C hubctl nodes | awk -v n="$1" '$1==n {print $4}'; }
RA=$($P status "$APP" | awk '$1=="router" {print $5}')
RH=$($P status "$APP" | awk '$1=="router" {print $3}')
[ -n "$RA" ] || { echo "no router for $APP: paasrouter.py create $APP ... first" >&2; exit 1; }
rm -f "$D/pull-load.csv" "$D/pull-autoscale.csv"

{
h "0. the spokes"
$C hubctl nodes
h "1. scale to $N: the first container host fills up, so a second one comes (placed by spread)"
$P scale "$APP" "$N"
$P status "$APP"
$C hubctl vms
LOSTHOST=$($P status "$APP" | awk -v r="$RH" '$1=="replica" && $3!=r {print $3; exit}')
NODE=$($C hubctl vms | awk -v h="$LOSTHOST" '$1==h {print $3}')
if [ -z "$NODE" ] || [ "$NODE" = hub ]; then
  echo "no replica on a spoke away from the router's host: nothing to pull (more replicas?)"; exit 1
fi
echo "the replicas on $LOSTHOST run on spoke $NODE: that laptop is pulled"
h "2. load $RATE req/s; the autoscaler holds $N replicas (heals after 2 failed rounds)"
SECS=$((LIMIT + 120))
python3 $L "http://$RA/" --phases "$SECS:$RATE" --csv "$D/pull-load.csv" >/dev/null 2>&1 &
LG=$!
$P autoscale "$APP" --min "$N" --max "$N" --interval 10 --no-host-scale-down --csv "$D/pull-autoscale.csv" \
   >"$D/05-pull-autoscaler-log.txt" 2>&1 &
AS=$!
trap 'kill -TERM $AS $LG 2>/dev/null' EXIT
sleep 30
h "3. PULL: $NODE powered off"
T0=$(date +%s)
$C stop "$NODE" 2>&1 | tail -1
while :; do
  sleep 10
  s=$($P status "$APP" 2>&1)
  okn=$(echo "$s" | grep -c "^replica .* ok ")
  rt=$(echo "$s" | awk '$1=="router" {print $4}')
  echo "  +$(( $(date +%s) - T0 )) s: router $rt, $okn/$N replicas answer, $NODE $(state "$NODE")"
  if [ "$okn" -ge "$N" ] && [ "$rt" = ok ]; then echo "  RECOVERED $(( $(date +%s) - T0 )) s after the pull"; break; fi
  [ $(( $(date +%s) - T0 )) -gt "$LIMIT" ] && { echo "  NOT recovered in $LIMIT s"; break; }
done
$P status "$APP"
$C hubctl vms
kill -TERM $LG $AS 2>/dev/null; wait $LG $AS 2>/dev/null
trap - EXIT
h "4. the autoscaler's log"
cat "$D/05-pull-autoscaler-log.txt"
h "5. requests during the pull (from loadgen, per 10 s; the pull is about 30 s in)"
awk -F, 'NR>1 {b=substr($1,12,7); o[b]+=$2; k[b]+=$3; e[b]+=$4; if(!(b in s)){s[b]=1; n[++m]=b}}
         END {for(i=1;i<=m;i++) printf "  %s0  offered %4d  ok %4d  errors %d\n", n[i], o[n[i]], k[n[i]], e[n[i]]}' "$D/pull-load.csv"
awk -F, 'NR>1 {k+=$3; e+=$4} END {printf "  total: ok %d, errors %d (%.2f%%)\n", k, e, 100*e/(k+e)}' "$D/pull-load.csv"
h "6. the laptop comes back: rejoin, wait until Ready, remove the orphans (Part 1 runbook)"
$C start "$NODE" 2>&1 | tail -1
until [ "$(state "$NODE")" = Ready ]; do sleep 3; done
echo "$NODE Ready again"
provider/capacity/orphans.sh
provider/capacity/orphans.sh --apply
h "7. back to 1 replica, empty hosts deleted"
$P scale "$APP" 1
provider/capacity/scale-down.sh --apply
$C hubctl vms
} 2>&1 | tee "$OUT"
