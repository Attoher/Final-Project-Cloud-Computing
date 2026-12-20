#!/usr/bin/env bash
# Router 03: the load test for D4: the autoscaler runs while loadgen.py sends a stepped load
# through the router; graph.py then draws scale up and scale down. Takes about 12 minutes.
#   sudo paas/router/tests/03-autoscale.sh
# Writes 03-autoscale.txt (the summary) and 03-autoscale-log.txt, .csv, -load.csv, -load-log.txt
# and -graph.svg.
# Settings (environment), the values of our run as defaults:
#   APP=demo  PHASES="60:15,60:70,150:150,60:70,30:10"   SECONDS:REQUESTS-PER-SECOND, per step
#   TARGET=20 MIN=1 MAX=10 INTERVAL=10 DOWN_AFTER=2 KEEP_HOSTS=0   (paasrouter.py autoscale)
#   QUIET=300   seconds without load at the end, to watch it scale down
set -u
GROUP=router
. "$(dirname "$0")/../../../provider/tests/common.sh"
: "${PHASES:=60:15,60:70,150:150,60:70,30:10}" "${TARGET:=20}" "${MIN:=1}" "${MAX:=10}"
: "${INTERVAL:=10}" "${DOWN_AFTER:=2}" "${KEEP_HOSTS:=0}" "${QUIET:=300}"
host_count() { vdc GET /addon/containers/hosts | python3 -c 'import sys, json; print(len(json.load(sys.stdin)))'; }
need_cluster
drop_base
need_app
$P scale "$APP" "$MIN" --allow-new-hosts --yes
$SD --apply
if has web; then
  echo "note: container web keeps a container host in use. To see the number of hosts go up and down"
  echo "      (the D4 graph), delete web, or allow a third host (--max-hosts 3 and the tenant's quota)"
elif [ "$APP" = demo ] && [ "$(host_count)" -gt 1 ]; then
  # an earlier test left the router and the replica on two hosts: the number of hosts could not go up
  echo "demo uses more than one container host: creating it again with 1 replica, to start from one host"
  $P delete demo || die "could not delete demo"
  $SD --apply
  $P create demo traefik/whoami --port 80 --replicas 1 --allow-new-hosts --campus-port "${PORT:-47100}" || die "could not create demo"
  RA=$(router_addr)
  [ -n "$RA" ] || die "no router for demo"
fi
rm -f "$D/$NAME.csv" "$D/$NAME-load.csv"

echo "autoscaler on $APP (target $TARGET req/s per replica, $MIN..$MAX); load $PHASES; then ${QUIET}s quiet"
$P autoscale "$APP" --min "$MIN" --max "$MAX" --target "$TARGET" --interval "$INTERVAL" \
   --down-after "$DOWN_AFTER" --keep-hosts "$KEEP_HOSTS" --allow-new-hosts --csv "$D/$NAME.csv" >"$D/$NAME-log.txt" 2>&1 &
AS=$!
trap 'kill -TERM $AS 2>/dev/null; own' EXIT
sleep 30
python3 paas/router/loadgen.py "http://$RA/" --phases "$PHASES" --csv "$D/$NAME-load.csv" >"$D/$NAME-load-log.txt" 2>&1
sleep "$QUIET"
kill -TERM $AS 2>/dev/null; wait $AS        # the autoscaler stops cleanly on SIGTERM
trap own EXIT

{
  echo "=== load: ok / errors per offered rate"
  awk -F, 'NR>1 {o[$2]+=$3; e[$2]+=$4} END {for (k in o) printf "offered %s/s: ok %d, errors %d (%.1f%%)\n", k, o[k], e[k], 100*e[k]/(o[k]+e[k])}' \
    "$D/$NAME-load.csv" | sort -t' ' -k2 -n
  echo; echo "=== scaling actions"
  grep -E "scale (up|down)|host .* deleting|does not answer|heal" "$D/$NAME-log.txt"
  echo; echo "=== final"
  $P status "$APP"
} >"$OUT" 2>&1
python3 paas/router/graph.py "$D/$NAME.csv" "$D/$NAME-load.csv" -o "$D/$NAME-graph.svg" \
  --title "$APP: autoscaling under a stepped load (target $TARGET req/s per replica)"
cat "$OUT"
check 'scale up to' 'scale down to' '^router .* ok '
[ -s "$D/$NAME-graph.svg" ] || die "no graph: $D/$NAME-graph.svg"
