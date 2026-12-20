#!/usr/bin/env bash
# Router 01: an app behind its router: requests shared over the replicas, the control path closed
# without the key. Deletes the app first if it exists, and leaves the new one for 02 to 05.
#   sudo paas/router/tests/01-create-and-route.sh
# Settings (environment): APP=demo, PORT=47100 (campus port)
set -u
GROUP=router
. "$(dirname "$0")/../../../provider/tests/common.sh"
need_cluster
: "${PORT:=47100}"
need_hosts
drop_base
need_room 2
$P delete "$APP" >/dev/null 2>&1

{ echo "### create $APP: traefik/whoami, 2 replicas, campus port $PORT"
  $P create "$APP" traefik/whoami --port 80 --replicas 2 --allow-new-hosts --campus-port "$PORT"
  $P status "$APP"
  RA=$(router_addr)
  h "6 requests through the router: which replica answered"
  for i in 1 2 3 4 5 6; do curl -s -m 5 -D - -o /dev/null "http://$RA/" | grep -i '^x-upstream' | tr -d '\r'; done
  h "the control path needs the key"
  echo "status without key: HTTP $(curl -s -o /dev/null -w '%{http_code}' "http://$RA/__router/status")"
  echo "PUT without key:    HTTP $(curl -s -o /dev/null -w '%{http_code}' -X PUT --data x "http://$RA/__router/upstreams.conf")"
} 2>&1 | tee "$OUT"
check '^spread +2 replica\(s\) on 2 host' '^replica .* ok ' '^X-Upstream' 'status without key: HTTP 403' 'PUT without key: +HTTP 403'
