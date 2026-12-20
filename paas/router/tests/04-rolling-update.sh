#!/usr/bin/env bash
# Router 04: a rolling update under load. A good image replaces every replica with no failed
# request; a bad image stops at the first replica and keeps the old ones. Takes about 4 minutes.
#   sudo paas/router/tests/04-rolling-update.sh
# Also writes 04-rolling-update-load.csv.
# Settings (environment): APP=demo GOOD=traefik/whoami:v1.10.1 BAD=traefik/whoami:no-such-tag
#   REPLICAS=3  RATE=30 (requests/s)  SECONDS_LOAD=200
set -u
GROUP=router
. "$(dirname "$0")/../../../provider/tests/common.sh"
: "${GOOD:=traefik/whoami:v1.10.1}" "${BAD:=${GOOD%:*}:no-such-tag}"
: "${REPLICAS:=3}" "${RATE:=30}" "${SECONDS_LOAD:=200}"
need_cluster
need_app
CSV=$D/$NAME-load.csv
rm -f "$CSV"

{
h "0. start: $REPLICAS replicas"
$P scale "$APP" "$REPLICAS" --allow-new-hosts --yes
$P status "$APP"
h "1. load $RATE req/s through the router for $SECONDS_LOAD s, in the background"
python3 paas/router/loadgen.py "http://$RA/" --phases "$SECONDS_LOAD:$RATE" --csv "$CSV" >/dev/null 2>&1 &
LG=$!
sleep 10
h "2. rollout $APP $GOOD (a good image)"
time $P rollout "$APP" "$GOOD" --allow-new-hosts
$P status "$APP"
h "3. rollout $APP $BAD (a bad image): must stop and keep the old replicas"
$P rollout "$APP" "$BAD" --allow-new-hosts; echo "exit code $?"
$P status "$APP"
wait $LG
h "4. requests during both rollouts (from loadgen, per 10 s)"
per_10s "$CSV"
} 2>&1 | tee "$OUT"
check '^exit code 1' 'total: ok [1-9]'
