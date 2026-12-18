#!/usr/bin/env bash
# test-autoscale.sh: the load test for D4. The autoscaler runs while loadgen.py sends a stepped
# load through the app's router; afterwards graph.py draws scale up and scale down.
# Run on the hub host, as root, for an app made with `paasrouter.py create`:
#
#   VDC_USER=<tenant user> VDC_PASS=... paas/router/test-autoscale.sh [APP] [OUTDIR]
#
# APP      default demo
# OUTDIR   default evidence/router
# Settings (environment), the values of our run as defaults:
#   PHASES="60:15,60:70,150:150,60:70,30:10"   SECONDS:REQUESTS-PER-SECOND, one per load step
#   TARGET=20 MIN=1 MAX=10 INTERVAL=10 DOWN_AFTER=2 KEEP_HOSTS=0   (paasrouter.py autoscale)
#   QUIET=300   seconds without load at the end, to watch it scale down
#
# Writes 03-autoscale-log.txt, 03-load-log.txt, 03-autoscale-summary.txt, autoscale.csv,
# load.csv and scaling.svg in OUTDIR.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
APP=${1:-demo}
E=${2:-evidence/router}
P=paas/router/paasrouter.py
: "${PHASES:=60:15,60:70,150:150,60:70,30:10}" "${TARGET:=20}" "${MIN:=1}" "${MAX:=10}"
: "${INTERVAL:=10}" "${DOWN_AFTER:=2}" "${KEEP_HOSTS:=0}" "${QUIET:=300}"
mkdir -p "$E"
RA=$($P status "$APP" | awk '$1=="router" {print $5}')
[ -n "$RA" ] || { echo "no router for $APP: paasrouter.py create $APP ... first" >&2; exit 1; }
rm -f "$E/autoscale.csv" "$E/load.csv"

echo "autoscaler on $APP (target $TARGET req/s per replica, $MIN..$MAX); load $PHASES; then ${QUIET}s quiet"
$P autoscale "$APP" --min "$MIN" --max "$MAX" --target "$TARGET" --interval "$INTERVAL" \
   --down-after "$DOWN_AFTER" --keep-hosts "$KEEP_HOSTS" --csv "$E/autoscale.csv" >"$E/03-autoscale-log.txt" 2>&1 &
AS=$!
trap 'kill -TERM $AS 2>/dev/null' EXIT
sleep 30
python3 paas/router/loadgen.py "http://$RA/" --phases "$PHASES" --csv "$E/load.csv" >"$E/03-load-log.txt" 2>&1
sleep "$QUIET"
kill -TERM $AS 2>/dev/null; wait $AS        # the autoscaler stops cleanly on SIGTERM
trap - EXIT

{
  echo "=== load: ok / errors per offered rate"
  awk -F, 'NR>1 {o[$2]+=$3; e[$2]+=$4} END {for (k in o) printf "offered %s/s: ok %d, errors %d (%.1f%%)\n", k, o[k], e[k], 100*e[k]/(o[k]+e[k])}' \
    "$E/load.csv" | sort -t' ' -k2 -n
  echo; echo "=== scaling actions"
  grep -E "scale (up|down)|host .* deleting|does not answer|heal" "$E/03-autoscale-log.txt"
  echo; echo "=== final"
  $P status "$APP"
} >"$E/03-autoscale-summary.txt" 2>&1
python3 paas/router/graph.py "$E/autoscale.csv" "$E/load.csv" -o "$E/scaling.svg" \
  --title "$APP: autoscaling under a stepped load (target $TARGET req/s per replica)"
cat "$E/03-autoscale-summary.txt"
