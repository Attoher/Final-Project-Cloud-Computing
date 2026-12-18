#!/usr/bin/env bash
# test-rollout.sh: rolling update under load. A good image must replace every replica with no
# failed request; a bad image must stop at the first replica and keep the old ones.
# Run on the hub host, as root, for an app made with `paasrouter.py create`:
#
#   VDC_USER=<tenant user> VDC_PASS=... paas/router/test-rollout.sh APP GOOD_IMAGE [BAD_IMAGE] [OUTFILE]
#
# example: paas/router/test-rollout.sh demo traefik/whoami:v1.10.1
# BAD_IMAGE  default <repository of GOOD_IMAGE>:no-such-tag
# OUTFILE    default evidence/router/04-rolling-update.txt
# Settings (environment): REPLICAS=3, RATE=30 (requests/s during the test), SECONDS_LOAD=200
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
[ $# -ge 2 ] || { sed -n '2,11p' "$0"; exit 1; }
APP=$1 GOOD=$2 BAD=${3:-${2%:*}:no-such-tag} OUT=${4:-evidence/router/04-rolling-update.txt}
: "${REPLICAS:=3}" "${RATE:=30}" "${SECONDS_LOAD:=200}"
P=paas/router/paasrouter.py
CSV=$(dirname "$OUT")/rollout-load.csv
ts() { date +%H:%M:%S; }
h() { echo; echo "### $(ts) $*"; }
RA=$($P status "$APP" | awk '$1=="router" {print $5}')
[ -n "$RA" ] || { echo "no router for $APP: paasrouter.py create $APP ... first" >&2; exit 1; }

{
h "0. start: $REPLICAS replicas"
$P scale "$APP" "$REPLICAS"
$P status "$APP"
h "1. load $RATE req/s through the router for $SECONDS_LOAD s, in the background"
python3 paas/router/loadgen.py "http://$RA/" --phases "$SECONDS_LOAD:$RATE" --csv "$CSV" >/dev/null 2>&1 &
LG=$!
sleep 10
h "2. rollout $APP $GOOD (a good image)"
time $P rollout "$APP" "$GOOD"
$P status "$APP"
h "3. rollout $APP $BAD (a bad image): must stop and keep the old replicas"
$P rollout "$APP" "$BAD"; echo "exit code $?"
$P status "$APP"
wait $LG
h "4. requests during both rollouts (from loadgen, per 10 s)"
awk -F, 'NR>1 {b=substr($1,12,7); o[b]+=$2; k[b]+=$3; e[b]+=$4; if(!(b in s)){s[b]=1; n[++m]=b}}
         END {for(i=1;i<=m;i++) printf "  %s0  offered %4d  ok %4d  errors %d\n", n[i], o[n[i]], k[n[i]], e[n[i]]}' "$CSV"
awk -F, 'NR>1 {k+=$3; e+=$4} END {printf "  total: ok %d, errors %d (%.2f%%)\n", k, e, 100*e/(k+e)}' "$CSV"
} 2>&1 | tee "$OUT"
