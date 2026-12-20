# common.sh: shared by the test scripts in provider/tests/ and paas/router/tests/ (not run on its
# own). Every test is one script that writes the evidence of the same name:
#   provider/tests/capacity/01-x.sh  ->  evidence/capacity/01-x.txt
# The script sets GROUP (placement, capacity or router) and sources this file.

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT" || exit 1
[ "$(id -u)" = 0 ] || { echo "run as root: sudo $0" >&2; exit 1; }
NAME=$(basename "$0" .sh)
D=evidence/$GROUP
OUT=$D/$NAME.txt
export VDC_KIT=${VDC_KIT:-$ROOT/vdc-cluster}     # the kit that runs the hub, if it is in another folder
K=$VDC_KIT/cluster.sh
[ -x "$K" ] || { echo "no kit at $VDC_KIT (set VDC_KIT)" >&2; exit 1; }
SD=provider/capacity/scale-down.sh
OR=provider/capacity/orphans.sh
P=paas/router/paasrouter.py
API=http://127.0.0.1:36100
LOGIN=provider/state/tenant-login      # tenant user and password, root only, not in git (state/)
APP=${APP:-demo}
mkdir -p "$D"
. provider/capacity/vdcapi.sh

own() { [ -z "${SUDO_USER:-}" ] || chown -R "$SUDO_USER:" evidence/"$GROUP"; }   # not root's files
trap own EXIT
die() { echo "error: $*" >&2; exit 1; }
h() { echo; echo "### $(date +%H:%M:%S) $*"; }
check() {   # REGEX...: the evidence must show each of them
  local r
  for r in "$@"; do
    grep -qE -- "$r" "$OUT" || { echo; echo "FAILED: $OUT does not show: $r"; exit 1; }
  done
  echo; echo "OK: $OUT"
}

# ---- the cluster and the tenant login
token() { python3 -c 'import sys, json; print(json.load(sys.stdin)["access_token"])' 2>/dev/null; }
try_login() {   # USER, password on stdin: prints a token, or nothing
  tr -d '\n' | curl -s --data-urlencode "username=$1" --data-urlencode password@- $API/auth/token | token
}
ask_pass() {   # sets VDC_PASS; typed twice, and no spaces, so a pasted command is not taken for it
  local again
  while :; do
    read -rsp "TYPE the password of tenant user $VDC_USER (8 or more characters, no spaces): " VDC_PASS || die "no password"; echo
    case $VDC_PASS in *[[:space:]]*) echo "  that has spaces (a pasted command?): try again"; continue ;; esac
    [ ${#VDC_PASS} -ge 8 ] || { echo "  too short: try again"; continue; }
    read -rsp "again: " again || die "no password"; echo
    [ "$VDC_PASS" = "$again" ] && return 0
    echo "  the two differ: try again"
  done
}
need_cluster() {   # the cluster answers, tenant-a exists, VDC_USER / VDC_PASS / TOKEN are set
  curl -fs -o /dev/null -m 10 http://127.0.0.1:8080/ && curl -fs -o /dev/null -m 10 $API/docs ||
    die "the portal or the cloud API does not answer: sudo ./vdc.sh start"
  if [ -z "${VDC_PASS:-}" ] && [ -s $LOGIN ]; then { read -r VDC_USER; read -r VDC_PASS; } <$LOGIN; fi
  VDC_USER=${VDC_USER:-alice}
  if [ -z "${VDC_PASS:-}" ]; then
    ask_pass
  fi
  [ ${#VDC_PASS} -ge 8 ] || die "the password needs 8 characters or more"
  export VDC_USER VDC_PASS
  if [ -z "$(printf '%s' "$VDC_PASS" | try_login "$VDC_USER")" ]; then make_tenant; fi
  mkdir -p provider/state; ( umask 077; printf '%s\n%s\n' "$VDC_USER" "$VDC_PASS" >$LOGIN )
  vdc_login
  provider/fix-tunnel-offload.sh || die "could not prepare the nodes"
}
make_tenant() {   # first run: tenant-a with VDC_USER as its admin
  local admin code
  admin=$(try_login admin <"$VDC_KIT/state/cloud/admin-password")
  [ -n "$admin" ] || die "the admin login failed ($VDC_KIT/state/cloud/admin-password)"
  code=$(python3 -c 'import json, os; print(json.dumps(dict(name="tenant-a", vni=199, subnet="10.199.20.0/24",
      admin_username=os.environ["VDC_USER"], admin_password=os.environ["VDC_PASS"])))' |
    curl -s -o /dev/null -w '%{http_code}' -X POST $API/provider/tenants -H "Authorization: Bearer $admin" \
      -H 'Content-Type: application/json' --data-binary @-)
  case $code in
    201) echo "tenant-a created, with user $VDC_USER" ;;
    409) rm -f $LOGIN
         die "tenant-a or $VDC_USER exists and this password is wrong. A new one: sudo vdc-portal/vdc-passwd.sh -k $VDC_KIT $VDC_USER" ;;
    *)   die "creating tenant-a failed (HTTP $code)" ;;
  esac
}
node_state() { $K hubctl nodes | awk -v n="$1" '$1==n {print $4}'; }
on_this_pc() { [ -f "$VDC_KIT/state/vms/$1.env" ]; }
ask_enter() { read -rp "$1" _ </dev/tty || { echo "no terminal to ask on"; exit 1; }; }
pull_spoke() {   # NODE: powered off if it is a VM of this PC; else someone unplugs its laptop
  if on_this_pc "$1"; then $K stop "$1" 2>&1 | tail -1
  else
    echo "$1 is on another laptop: unplug its network cable"
    ask_enter ">>> UNPLUG the cable of the laptop with $1, and press Enter at that moment: "
    echo "  $1  cable unplugged"
  fi
}
return_spoke() {   # NODE
  if on_this_pc "$1"; then $K start "$1" 2>&1 | tail -1
  else
    ask_enter ">>> PLUG the cable of the laptop with $1 back in, then press Enter: "
    echo "  $1  cable plugged in again"
  fi
}
need_spokes() {   # N: at least N spokes Ready
  local n; n=$($K hubctl nodes | awk '$1 ~ /^hv/ && $4 == "Ready"' | wc -l)
  [ "$n" -ge "$1" ] || die "$n spoke(s) Ready, this test needs $1: sudo $K start hv101 (and hv102)"
}

# ---- containers
job() {   # ANSWER of the add-on: follow its job to the end
  local url st
  url=$(printf '%s' "$1" | python3 -c 'import sys, json; print(json.load(sys.stdin).get("status_url", ""))' 2>/dev/null)
  [ -n "$url" ] || { echo "  no job: $1"; return 1; }
  st=$(vdc_wait_job "$url" 900); echo "  job ended: $st"
  [ "$st" = finished ] && return 0
  vdc GET "$url" | python3 -c 'import sys, json; print("  error:", json.load(sys.stdin).get("error"))'
  return 1
}
has() { vdc GET "/addon/containers/$1" | N=$1 python3 -c 'import sys, os, json
sys.exit(json.load(sys.stdin).get("name") != os.environ["N"])' 2>/dev/null; }
add() {   # NAME MB: an nginx container
  job "$(vdc POST /addon/containers "{\"name\": \"$1\", \"image\": \"nginx:alpine\", \"mem_mb\": $2, \"expose\": \"internal\"}")"
}
del() { job "$(vdc DELETE "/addon/containers/$1")"; }
need_web() {   # container web (256 MB): the base load. It gives the tenant its first container
               # host, and leaves too little room there for big (600 MB)
  has web || { echo "container web is missing: creating it (a first container host takes a minute or two)"
               add web 256 || die "could not create web"; }
}
need_big() {   # container big (600 MB): fills a second container host
  has big || { echo "container big is missing: creating it"; add big 600 || die "could not create big"; }
}
field() { python3 -c 'import sys, json; print(json.load(sys.stdin).get(sys.argv[1]) or "")' "$1" 2>/dev/null; }
no_big() {   # back to the start: no big, no extra, no failed or empty hosts
  local c i st n
  for c in big extra; do
    for ((i = 0; i < 190; i++)); do       # an earlier run may still be creating it (the add-on gives up after 15 min)
      st=$(vdc GET "/addon/containers/$c" | field status)
      [ "$st" = creating ] || [ "$st" = deleting ] || break
      [ "$i" -gt 0 ] || echo "container $c is still $st from an earlier run: waiting for it to end (15 minutes at most)"
      sleep 5
    done
    if has $c; then del $c || die "could not delete $c"; fi
  done
  for n in $(vdc GET /addon/containers/hosts | python3 -c 'import sys, json
print(" ".join(h["name"] for h in json.load(sys.stdin) if h["status"] == "error" and not h["containers"] + h["stacks"]))'); do
    echo "host $n failed in an earlier run: deleting it"
    job "$(vdc DELETE "/addon/containers/hosts/$n")" || die "could not delete $n"
  done
  $SD --apply
  $OR --apply || die "an orphan could not be removed"      # else a new host of that name fails there
}

# ---- the PaaS app
router_addr() { $P status "$APP" 2>/dev/null | awk '$1=="router" {print $5}'; }
need_hosts() {   # start the tenant's container hosts that are shut off (after a restart of the hub host)
  local n ip i
  while read -r n ip; do
    [ -n "$n" ] || continue
    echo "container host $n is off: starting it"
    vdc POST "/tenant/vms/$n/start" >/dev/null
    for ((i = 0; i < 40; i++)); do
      timeout 2 bash -c "</dev/tcp/$ip/22" 2>/dev/null && break
      sleep 3
    done
    [ "$i" -lt 40 ] || die "$n does not answer: is its node Ready? (provider/runbook-capacity.md)"
    sleep 15        # its containers come back by their restart policy
  done < <(vdc GET "/tenant/vms?state=true" | python3 -c 'import sys, json
for v in json.load(sys.stdin):
    if v["name"].startswith("ctr-") and v.get("state") != "running": print(v["name"], v.get("ip"))')
}
need_app() {   # the app behind its router; sets RA, the router's address
  need_hosts
  RA=$(router_addr)
  if [ -z "$RA" ]; then
    echo "app $APP is missing or has no router: creating it"
    $P delete "$APP" >/dev/null 2>&1        # what a failed run left of it
    $P create "$APP" traefik/whoami --port 80 --replicas 2 --allow-new-hosts --campus-port "${PORT:-47100}" || die "could not create $APP"
    RA=$(router_addr)
  fi
  [ -n "$RA" ] || die "no router for $APP"
}
per_10s() {   # LOAD.CSV: requests per 10 s, and the total
  awk -F, 'NR>1 {b=substr($1,12,7); o[b]+=$2; k[b]+=$3; e[b]+=$4; if(!(b in s)){s[b]=1; n[++m]=b}}
           END {for(i=1;i<=m;i++) printf "  %s0  offered %4d  ok %4d  errors %d\n", n[i], o[n[i]], k[n[i]], e[n[i]]}' "$1"
  awk -F, 'NR>1 {k+=$3; e+=$4} END {if (k+e) printf "  total: ok %d, errors %d (%.2f%%)\n", k, e, 100*e/(k+e)}' "$1"
}
