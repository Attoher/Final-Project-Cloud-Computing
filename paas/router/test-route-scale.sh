#!/usr/bin/env bash
# test-route-scale.sh: evidence for the router (README.md): an app behind its router, requests
# shared over the replicas, the control path closed without the key, the request rate, and
# manual scaling with requests running.
# Run on the hub host, as root, with the cluster up (vdc start) and a tenant login:
#
#   VDC_USER=<tenant user> VDC_PASS=... paas/router/test-route-scale.sh [APP] [CAMPUS_PORT] [OUTDIR]
#
# APP          default demo (deleted first if it exists, then made again)
# CAMPUS_PORT  default 47100
# OUTDIR       default evidence/router; writes 01- and 02-*.txt there
# Needs ab (apt install apache2-utils).
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
APP=${1:-demo} PORT=${2:-47100} OUT=${3:-evidence/router}
P=paas/router/paasrouter.py
chmod +x "$P"
command -v ab >/dev/null || { echo "needs ab: apt install apache2-utils" >&2; exit 1; }
mkdir -p "$OUT"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
h() { echo; echo "### $*"; }
upstreams() { local i; for i in $(seq "$1"); do curl -s -m 5 -D - -o /dev/null "http://$RA/" | grep -i '^x-upstream' | tr -d '\r'; done; }

$P delete "$APP" >/dev/null 2>&1

echo "01: create and route"
{ echo "### create $APP: traefik/whoami, 2 replicas, campus port $PORT"
  $P create "$APP" traefik/whoami --port 80 --replicas 2 --campus-port "$PORT"
  $P status "$APP"
  RA=$($P status "$APP" | awk '$1=="router" {print $5}')
  h "6 requests through the router: which replica answered"
  upstreams 6
  h "the control path needs the key"
  echo "status without key: HTTP $(curl -s -o /dev/null -w '%{http_code}' "http://$RA/__router/status")"
  echo "PUT without key:    HTTP $(curl -s -o /dev/null -w '%{http_code}' -X PUT --data x "http://$RA/__router/upstreams.conf")"
} 2>&1 | tee "$OUT/01-create-and-route.txt"

RA=$($P status "$APP" | awk '$1=="router" {print $5}')
[ -n "$RA" ] || { echo "no router for $APP: create failed" >&2; exit 1; }

echo "02: rate and scale"
{ echo "### rate, idle"; $P rate "$APP" --seconds 5
  h "rate while ab sends 3000 requests, 20 at a time"
  (sleep 1; ab -q -n 3000 -c 20 "http://$RA/" > "$TMP/ab1.txt" 2>&1) &
  $P rate "$APP" --seconds 6; wait
  grep -E 'Complete requests|Failed requests|Requests per second' "$TMP/ab1.txt"
  h "scale to 4"; $P scale "$APP" 4; $P status "$APP"
  h "8 requests: shared over 4 replicas"; upstreams 8 | sort | uniq -c
  h "scale to 2 with requests running: none may fail"
  (ab -q -t 15 -c 5 "http://$RA/" > "$TMP/ab2.txt" 2>&1) &
  sleep 2; $P scale "$APP" 2; wait
  grep -E 'Complete requests|Failed requests' "$TMP/ab2.txt"
  $P status "$APP"
} 2>&1 | tee "$OUT/02-rate-and-scale.txt"
