#!/usr/bin/env bash
# vdc: start, stop and check the whole lab with one command (run as root).
#   vdc start    hub, spokes, cloud API, containers add-on, meter, portal
#   vdc stop     everything, cleanly (before switching the PC off)
#   vdc status   what runs, and the admin login
#   vdc restart  stop, then start
# Settings (environment): VDC_SPOKES="hv101" (spokes to start),
#   VDC_PUBLIC_API=http://localhost:36100 (address of the API as browsers reach it),
#   VDC_MAX_HOSTS=2 (container hosts per tenant, see provider/placement.md),
#   VDC_METER_USER=meter (provider account of vdc_meter.py, see provider/runbook-billing.md),
#   VDC_AUDITOR_USER=auditor (read-only auditor account, same runbook)
set -uo pipefail

ROOT=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
KIT=$ROOT/vdc-cluster
PORTAL=$ROOT/vdc-portal
CONTAINERS=$ROOT/vdc-containers
SPOKES=${VDC_SPOKES:-hv101}
PUBLIC_API=${VDC_PUBLIC_API:-http://localhost:36100}
MAX_HOSTS=${VDC_MAX_HOSTS:-2}
API=http://127.0.0.1:36100
METER_USER=${VDC_METER_USER:-meter}
METER_PW=$PORTAL/state/meter-password       # state/ is not committed (.gitignore)
METER_CFG=$PORTAL/metrics.json
AUDITOR_USER=${VDC_AUDITOR_USER:-auditor}
AUDITOR_PW=$PORTAL/state/auditor-password   # read-only account for the audit log (Role 4)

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

api_account() {   # USER ROLE PWFILE: make sure a provider/auditor account exists, its password in PWFILE
  local user=$1 role=$2 pwfile=$3 admin_pw token code
  if [ -s "$pwfile" ]; then echo "  $role account  $user (password in $pwfile)"; return 0; fi
  admin_pw=$(cat "$KIT/state/cloud/admin-password" 2>/dev/null) || { echo "  $role account  no admin password yet"; return 1; }
  token=$(curl -fs "$API/auth/token" --data-urlencode username=admin --data-urlencode "password=$admin_pw" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])') ||
    { echo "  $role account  admin login refused"; return 1; }
  mkdir -p "$(dirname "$pwfile")"
  ( umask 077; head -c 18 /dev/urandom | base64 | tr -d '/+=' | cut -c1-16 >"$pwfile" )
  code=$(U=$user R=$role python3 -c 'import json,os,sys
print(json.dumps({"username": os.environ["U"], "password": sys.stdin.read().strip(), "role": os.environ["R"]}))' \
    <"$pwfile" | curl -s -o /dev/null -w '%{http_code}' -X POST "$API/provider/users" \
    -H "Authorization: Bearer $token" -H 'Content-Type: application/json' --data-binary @-)
  case $code in
    201) echo "  $role account  $user created (password in $pwfile)" ;;
    409) rm -f "$pwfile"
         echo "  $role account  $user exists but its password is unknown here:"
         echo "                 sudo $PORTAL/vdc-passwd.sh -k $KIT -r $user, then write it to $pwfile"
         return 1 ;;
    *)   rm -f "$pwfile"; echo "  $role account  creating $user failed (HTTP $code)"; return 1 ;;
  esac
}

do_start() {
  cd "$KIT" || exit 1
  echo "== cluster"
  ./cluster.sh up || { echo "the hub did not come up: see above"; exit 1; }
  local s
  for s in $SPOKES; do ./cluster.sh start "$s" || true; done
  "$ROOT/provider/fix-tunnel-offload.sh" || true    # else guests on spokes may have no working downloads
  echo "== cloud API"
  ./cluster.sh cloud start
  wait_url "$API/docs" 30 || echo "  warning: the cloud API does not answer yet (./cluster.sh cloud logs api)"
  echo "== containers add-on, meter and portal"
  svc_run vdc-containers "$CONTAINERS" /usr/bin/python3 vdc_containers.py --api "$API" --bind 127.0.0.1 \
    --max-hosts "$MAX_HOSTS"
  api_account "$AUDITOR_USER" auditor "$AUDITOR_PW"
  if api_account "$METER_USER" provider "$METER_PW"; then
    svc_run vdc-meter "$PORTAL" /usr/bin/python3 vdc_meter.py --config "$METER_CFG" \
      --user "$METER_USER" --password-file "$METER_PW"
  else
    echo "  vdc-meter  NOT started: extra metrics are not metered (VM-hours still are)"
  fi
  svc_run vdc-portal "$PORTAL" /usr/bin/python3 portal.py --api "$API" \
    --public-api "$PUBLIC_API" --bind 127.0.0.1 --port 8080 --addon containers=http://127.0.0.1:8091 \
    --meter-config "$METER_CFG"
  wait_url http://127.0.0.1:8080/ 15 || echo "  warning: the portal does not answer (journalctl -u vdc-portal)"
  echo
  do_info
}

do_stop() {
  echo "== portal, meter and containers add-on"
  systemctl stop vdc-portal vdc-meter vdc-containers 2>/dev/null
  echo "== cluster (spokes, hub, cloud API)"
  cd "$KIT" && ./cluster.sh shutdown
}

do_info() {
  echo "portal:  http://localhost:8080/"
  echo "login:   admin / $(cat "$KIT/state/cloud/admin-password" 2>/dev/null || echo '?')"
  if [ -s "$AUDITOR_PW" ]; then echo "auditor: $AUDITOR_USER / $(cat "$AUDITOR_PW")"; fi
}

do_status() {
  cd "$KIT" || exit 1
  ./cluster.sh list
  echo
  ./cluster.sh cloud status
  echo
  local u
  for u in vdc-containers vdc-meter vdc-portal; do printf '  %-15s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null)"; done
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
