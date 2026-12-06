#!/usr/bin/env bash
# vdc: start, stop and check the whole lab with one command (run as root).
#   vdc start    hub, spokes, cloud API, containers add-on, portal
#   vdc stop     everything, cleanly (before switching the PC off)
#   vdc status   what runs, and the admin login
#   vdc restart  stop, then start
# Settings (environment): VDC_SPOKES="hv101" (spokes to start),
#   VDC_PUBLIC_API=http://localhost:36100 (address of the API as browsers reach it),
#   VDC_MAX_HOSTS=2 (container hosts per tenant, see provider/placement.md)
set -uo pipefail

ROOT=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
KIT=$ROOT/vdc-cluster
PORTAL=$ROOT/vdc-portal
CONTAINERS=$ROOT/vdc-containers
SPOKES=${VDC_SPOKES:-hv101}
PUBLIC_API=${VDC_PUBLIC_API:-http://localhost:36100}
MAX_HOSTS=${VDC_MAX_HOSTS:-2}
API=http://127.0.0.1:36100

[ "$(id -u)" = 0 ] || { echo "run as root (sudo vdc $*)"; exit 1; }

svc_run() {   # UNIT DIR COMMAND...: (re)start a background service
  local unit=$1 dir=$2; shift 2
  systemctl stop "$unit" 2>/dev/null
  systemctl reset-failed "$unit" 2>/dev/null
  systemd-run --quiet --unit="$unit" --working-directory="$dir" "$@" &&
    echo "  $unit  started" || echo "  $unit  FAILED (journalctl -u $unit)"
}

wait_url() {   # URL SECONDS
  local i
  for ((i = 0; i < $2; i++)); do curl -fs -o /dev/null "$1" && return 0; sleep 1; done
  return 1
}

do_start() {
  cd "$KIT" || exit 1
  echo "== cluster"
  ./cluster.sh up || { echo "the hub did not come up: see above"; exit 1; }
  local s
  for s in $SPOKES; do ./cluster.sh start "$s" || true; done
  echo "== cloud API"
  ./cluster.sh cloud start
  wait_url "$API/docs" 30 || echo "  warning: the cloud API does not answer yet (./cluster.sh cloud logs api)"
  echo "== containers add-on and portal"
  svc_run vdc-containers "$CONTAINERS" /usr/bin/python3 vdc_containers.py --api "$API" --bind 127.0.0.1 \
    --max-hosts "$MAX_HOSTS"
  svc_run vdc-portal "$PORTAL" /usr/bin/python3 portal.py --api "$API" \
    --public-api "$PUBLIC_API" --bind 127.0.0.1 --port 8080 --addon containers=http://127.0.0.1:8091
  wait_url http://127.0.0.1:8080/ 15 || echo "  warning: the portal does not answer (journalctl -u vdc-portal)"
  echo
  do_info
}

do_stop() {
  echo "== portal and containers add-on"
  systemctl stop vdc-portal vdc-containers 2>/dev/null
  echo "== cluster (spokes, hub, cloud API)"
  cd "$KIT" && ./cluster.sh shutdown
}

do_info() {
  echo "portal:  http://localhost:8080/"
  echo "login:   admin / $(cat "$KIT/state/cloud/admin-password" 2>/dev/null || echo '?')"
}

do_status() {
  cd "$KIT" || exit 1
  ./cluster.sh list
  echo
  ./cluster.sh cloud status
  echo
  local u
  for u in vdc-containers vdc-portal; do printf '  %-15s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null)"; done
  echo
  do_info
}

case ${1:-} in
  start)   do_start ;;
  stop)    do_stop ;;
  restart) do_stop; do_start ;;
  status)  do_status ;;
  *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
