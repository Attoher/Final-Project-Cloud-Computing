#!/usr/bin/env bash
# Router 02: the request rate measured at the router, and scaling by hand (2, 4, 2 replicas) with
# requests running.
#   sudo paas/router/tests/02-rate-and-scale.sh
# Settings (environment): APP=demo, RATE=300 (requests/s during the scale down). A fixed rate with
# keep-alive, not ab at full speed: see "Limits we know" in README.md.
set -u
GROUP=router
. "$(dirname "$0")/../../../provider/tests/common.sh"
command -v ab >/dev/null || die "needs ab: apt install apache2-utils"
: "${RATE:=300}"
need_cluster
need_app
$P scale "$APP" 2 --allow-new-hosts --yes
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"; own' EXIT

{ echo "### rate, idle"; $P rate "$APP" --seconds 5
  h "rate while ab sends 3000 requests, 20 at a time"
  (sleep 1; ab -l -q -n 3000 -c 20 "http://$RA/" >"$TMP/ab1.txt" 2>&1) &
  $P rate "$APP" --seconds 6; wait
  # ab -l: whoami prints the caller's address, so its answers differ in length between container hosts;
  # without -l ab counts those as failed. Real failures (connect, receive, not 2xx) still count.
  grep -E 'Complete requests|Failed requests|Connect: .*Receive|Non-2xx|Requests per second' "$TMP/ab1.txt"
  h "scale to 4"; $P scale "$APP" 4 --allow-new-hosts; $P status "$APP"
  h "8 requests: shared over 4 replicas"
  for i in 1 2 3 4 5 6 7 8; do curl -s -m 5 -D - -o /dev/null "http://$RA/" | grep -i '^x-upstream' | tr -d '\r'; done | sort | uniq -c
  h "scale to 2 with $RATE requests/s running: none may fail"
  python3 paas/router/loadgen.py "http://$RA/" --phases "15:$RATE" --csv "$TMP/load.csv" >/dev/null 2>&1 &
  sleep 3; $P scale "$APP" 2 --yes; wait
  awk -F, 'NR>1 {k+=$3; e+=$4} END {printf "scale down: ok %d, errors %d\n", k, e}' "$TMP/load.csv"
  $P status "$APP"
} 2>&1 | tee "$OUT"
grep -q 'Non-2xx' "$OUT" && die "the router answered with errors: see $OUT"
check '^Complete requests: +3000$' '^Failed requests: +0$' 'Requests per second' '^spread +4 replica' '^scale down: ok [1-9][0-9]*, errors 0$'
! grep -q 'NOT ANSWERING' "$OUT" || die "something did not answer: see $OUT"
