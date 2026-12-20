#!/usr/bin/env bash
# new-tenant.sh: a new, empty tenant for the tests in provider/tests/ and paas/router/tests/. It
# checks first that the cluster can run them, and changes nothing if it cannot. After it, every test
# runs as it is, in this tenant, without asking for a password. Run on the hub host:
#
#   sudo provider/tests/new-tenant.sh            check, then make a tenant with a name never used before
#   sudo provider/tests/new-tenant.sh --check    only check
#   sudo provider/tests/new-tenant.sh --delete   delete the tenant of the last run and all it has
#
# The name is r5 + day, hour and minute (r5201612): 8 characters, because the containers add-on cuts
# longer tenant names in its host names. User = tenant name, password = the name twice (practice only).
set -u
GROUP=deliverables
. "$(dirname "$0")/common.sh"
MODE=${1:-}
case $MODE in ''|--check|--delete) ;; *) die "unknown option $MODE (--check, --delete)" ;; esac

BAD=0
ok()   { echo "  ok    $*"; }
warn() { echo "  note  $*"; }
bad()  { echo "  FAIL  $*"; BAD=1; }
admin_login() {
  ADMIN=$(try_login admin <"$VDC_KIT/state/cloud/admin-password")
  [ -n "$ADMIN" ] || die "the admin login failed ($VDC_KIT/state/cloud/admin-password)"
}
api() { curl -s -m 60 -H "Authorization: Bearer $ADMIN" "$@"; }      # as the provider
names() { python3 -c 'import sys, json
for r in json.load(sys.stdin): print(r[sys.argv[1]])' "$1"; }

for t in curl python3; do command -v $t >/dev/null || die "needs $t"; done
curl -fs -o /dev/null -m 10 $API/docs || die "the cloud API does not answer: sudo ./vdc.sh start"
admin_login

# ---- --delete
if [ "$MODE" = --delete ]; then
  [ -s $CURRENT ] || die "no tenant of new-tenant.sh to delete"
  read -r TENANT _ <$CURRENT
  LOGIN=provider/state/tenant-login-$TENANT
  [[ $TENANT =~ ^r5[0-9]{6}$ ]] || die "$TENANT was not made by new-tenant.sh: not deleted"
  if ! api $API/provider/tenants | names name | grep -qx "$TENANT"; then
    echo "$TENANT is already gone"; rm -f $LOGIN $CURRENT; exit 0
  fi
  [ -s $LOGIN ] || die "the login of $TENANT is missing ($LOGIN): delete it in the portal"
  { read -r VDC_USER; read -r VDC_PASS; } <$LOGIN; export VDC_USER VDC_PASS
  vdc_login
  echo "deleting tenant $TENANT"
  $P delete "$APP" >/dev/null 2>&1          # the app with its router and campus port, if there is one
  for c in $(vdc GET /addon/containers | names name); do echo "container $c"; del "$c" || die "could not delete $c: run this again"; done
  for n in $(vdc GET /addon/containers/hosts | names name); do
    echo "container host $n"; job "$(vdc DELETE "/addon/containers/hosts/$n")" || die "could not delete $n: run this again"
  done
  code=$(api -o /dev/null -w '%{http_code}' -X DELETE "$API/provider/tenants/$TENANT")
  [ "$code" = 204 ] || die "the API did not delete $TENANT (HTTP $code): does it still have a VM? (portal, VM instances)"
  rm -f $LOGIN $CURRENT
  echo; echo "OK: $TENANT is deleted. The evidence files stay."
  exit 0
fi

# ---- checks
echo "== checks"
command -v ab >/dev/null && ok "ab is installed" || bad "ab is missing (router 02): sudo apt install -y apache2-utils"
if [ "$(curl -s -m 10 http://127.0.0.1:8080/addon/addons | grep -c containers)" -gt 0 ]; then ok "portal and containers add-on answer"
else bad "the portal or the containers add-on does not answer: sudo ./vdc.sh start"; fi
max=$(api http://127.0.0.1:8080/addon/containers/config | field max_hosts)
[ "$max" = 2 ] && ok "at most 2 container hosts per tenant" || bad "--max-hosts is '${max:-unknown}', the tests expect 2 (vdc.sh, MAX_HOSTS)"
$K hubctl images | tr -d '\r' | awk '$1 == "alpine" {f=1} END {exit !f}' && ok "image alpine is there" ||
  bad "image alpine is missing: every container host needs it (portal, Images, or vdc-cluster/README.md)"
s=$($K sched list)
if echo "$s" | grep -qE '^mode +active' && echo "$s" | grep -qE '^default +spread'; then ok "scheduler: spread, active"
else bad "the scheduler is not spread and active: sudo $K sched mode active (and SCHED_DEFAULT=spread)"; fi
nodes=$($K hubctl nodes | tr -d '\r')
ready=$(echo "$nodes" | awk '$4 == "Ready" {n++} END {print n+0}')
down=$(echo "$nodes" | awk 'NR > 1 && $4 != "Ready" {printf " %s", $1}')
[ "$ready" -ge 2 ] && ok "$ready nodes Ready" || bad "only $ready node(s) Ready, the tests need 2"
[ -z "$down" ] || warn "not Ready:$down"
free=$(echo "$nodes" | awk '$4 == "Ready" {split($6, m, "/"); if (m[1] >= 1024) {printf " %s", $1}}')
if [ "$(echo $free | wc -w)" -ge 2 ]; then ok "room for a container host (1024 MB) on:$free"
else
  bad "room for a container host (1024 MB) on ${free:- no node}, the tests need 2 nodes: delete what is not used any more"
  echo "$nodes" | awk '{printf "          %-8s %-9s %s MB free/total\n", $1, $4, $6}' | sed 1d
fi
slots=$(echo "$nodes" | awk '$4 == "Ready" {split($6, m, "/"); n += int(m[1] / 1024)} END {print n+0}')
[ "$slots" -ge 3 ] || warn "no third place for a host: enough for D2 to D4, not for the laptop pull (router 05, capacity 04)"
left=$($OR 2>/dev/null | grep orphan\ \( ); [ -z "$left" ] || { warn "left-over guests that use RAM (see provider/capacity/orphans.sh):"; echo "$left"; }
[ "$BAD" = 0 ] || { echo; echo "NOT READY: fix the FAIL lines, then run this again. Nothing was changed."; exit 1; }
if [ "$MODE" = --check ]; then echo; echo "OK: the cluster is ready for the tests"; exit 0; fi

# ---- the tenant: a name that no tenant, user, guest or audit line has
if [ -s $CURRENT ]; then
  read -r old _ <$CURRENT
  ! api $API/provider/tenants | names name | grep -qx "$old" ||
    die "$old from an earlier run is still there and may hold RAM. Use it (just run the tests), or delete it first: sudo $0 --delete"
fi
used() {
  api $API/provider/tenants | names name | grep -qx "$1" || api $API/provider/users | names username | grep -qx "$1" ||
    $K hubctl vms | grep -qw -- "$1" || [ "$(api "$API/audit/events?tenant=$1&limit=1")" != "[]" ]
}
for i in 0 1 2 3 4 5 6 7 8 9; do
  TENANT=r5$(date -d "+$i minute" +%d%H%M)
  used "$TENANT" || break
  TENANT=""
done
[ -n "$TENANT" ] || die "no unused name found: wait a minute and run this again"
ports=$(api $API/provider/ports | names campus_port)
PORT=""
for p in $(seq 47100 47199); do grep -qx "$p" <<<"$ports" || { PORT=$p; break; }; done
[ -n "$PORT" ] || die "no free campus port in 47100-47199"

echo "== tenant $TENANT"
LOGIN=provider/state/tenant-login-$TENANT
export VDC_USER=$TENANT VDC_PASS=$TENANT$TENANT
make_tenant
mkdir -p provider/state
( umask 077; printf '%s\n%s\n' "$VDC_USER" "$VDC_PASS" >$LOGIN; echo "$TENANT $PORT" >$CURRENT )
need_cluster                       # logs in and prepares the nodes, as every test does
cat <<EOT

OK: tenant $TENANT is ready and empty (portal login: $VDC_USER / $VDC_PASS, campus port $PORT)
Now run the tests one by one; each must end with OK:
  sudo provider/tests/placement/04-active-after.sh
  sudo provider/tests/capacity/01-scale-up-second-host.sh
  sudo provider/tests/capacity/02-limit-max-hosts.sh        then screenshot D2-03
  sudo provider/tests/capacity/03-scale-down.sh
  sudo paas/router/tests/01-create-and-route.sh
  sudo paas/router/tests/02-rate-and-scale.sh
  sudo paas/router/tests/04-rolling-update.sh
  sudo paas/router/tests/03-autoscale.sh                    about 12 minutes
When all is done: sudo provider/tests/new-tenant.sh --delete
EOT
