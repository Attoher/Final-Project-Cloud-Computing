#!/usr/bin/env bash
# scale-down.sh: find empty container hosts and delete them, through the containers add-on's API.
#
#   VDC_USER=alice VDC_PASS=... ./scale-down.sh              list what would be deleted (dry run)
#   VDC_USER=alice VDC_PASS=... ./scale-down.sh --apply      delete it
#   options: --keep N   keep N empty hosts warm (default 0), so the next container starts at once
#            --tenant T only this tenant's hosts (for a provider login, which sees every tenant)
#
# A host counts as empty when it is `ready` and runs no container and no stack. Hosts that are
# still being created, being deleted or in `error` are left alone (an `error` host is listed, to
# be looked at by hand). A host whose containers all report `unknown` is shown as LOST: the add-on
# can't reach it, usually because its laptop is gone; the runbook says what to do. The add-on itself refuses to delete a host that still runs something, so a
# container placed on a host between the listing and the delete makes that delete fail with 409,
# not lose the container. Each host is a VM of its tenant, so deleting it ends its VM-hours.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/vdcapi.sh"

APPLY=0 KEEP=0 TENANT=""
while [ $# -gt 0 ]; do
  case $1 in
    --apply) APPLY=1 ;;
    --keep) KEEP=$2; shift ;;
    --tenant) TENANT=$2; shift ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1 (--help)" >&2; exit 1 ;;
  esac
  shift
done
[[ $KEEP =~ ^[0-9]+$ ]] || { echo "--keep takes a number" >&2; exit 1; }

vdc_login
q=""; [ -n "$TENANT" ] && q="?tenant=$TENANT"
hosts=$(vdc GET "/addon/containers/hosts$q") || { echo "cannot list the container hosts" >&2; exit 1; }
# live state of each container (the add-on asks the hosts over SSH): a host whose containers are all
# "unknown" does not answer, e.g. its laptop is gone. The add-on still lists such a host as ready.
live=$(vdc GET "/addon/containers?state=true${TENANT:+&tenant=$TENANT}") || live="[]"

# one line per host: NAME TENANT STATUS FREE_MB/MEM_MB WHAT-RUNS-ON-IT, then the empty ones to delete
plan=$(python3 -c '
import json, sys
hosts, keep, live = json.loads(sys.argv[1]), int(sys.argv[2]), json.loads(sys.argv[3])
if isinstance(hosts, dict):
    sys.exit("error from the add-on: " + json.dumps(hosts))
states = {}
for c in live if isinstance(live, list) else []:
    states.setdefault(c.get("host"), []).append(c.get("state"))
empty = {}
for h in hosts:
    runs = h["containers"] + h["stacks"]
    st = states.get(h["name"], [])
    status = "LOST" if h["status"] == "ready" and st and all(s == "unknown" for s in st) else h["status"]
    print("HOST", h["name"], h["tenant"], status, str(h["free_mb"]) + "/" + str(h["mem_mb"]) + "MB", ",".join(runs) or "-")
    if h["status"] == "ready" and not runs:
        empty.setdefault(h["tenant"], []).append(h["name"])
for tenant, names in empty.items():
    for n in sorted(names)[keep:]:          # keep the lowest-numbered ones warm
        print("DELETE", n, tenant)
' "$hosts" "$KEEP" "$live") || { echo "$plan" >&2; exit 1; }

echo "container hosts$( [ -n "$TENANT" ] && echo " of $TENANT"):"
printf '%s\n' "$plan" | awk '$1=="HOST"{printf "  %-16s %-12s %-9s %-12s %s\n", $2, $3, $4, $5, $6}'
del=$(printf '%s\n' "$plan" | awk '$1=="DELETE"{print $2}')
errs=$(printf '%s\n' "$plan" | awk '$1=="HOST" && $4=="error"{print $2}')
[ -n "$errs" ] && echo "in error (not deleted here; look at their job log, then delete by hand): $errs"
lost=$(printf '%s\n' "$plan" | awk '$1=="HOST" && $4=="LOST"{print $2}')
[ -n "$lost" ] && echo "LOST, not answering (its laptop gone?): $lost  -> provider/runbook-capacity.md, recover after a laptop is lost"

if [ -z "$del" ]; then echo "nothing to delete (keep $KEEP empty per tenant)"; exit 0; fi
echo "empty, to delete: $del"
[ "$APPLY" = 1 ] || { echo "dry run: add --apply to delete"; exit 0; }

rc=0
for h in $del; do
  r=$(vdc DELETE "/addon/containers/hosts/$h")
  url=$(printf '%s' "$r" | python3 -c 'import sys, json; print(json.load(sys.stdin).get("status_url", ""))' 2>/dev/null)
  if [ -z "$url" ]; then echo "  $h  refused: $r"; rc=1; continue; fi
  echo "  $h  deleting ($url)"
  st=$(vdc_wait_job "$url" 600)
  echo "  $h  $st"
  [ "$st" = finished ] || rc=1
done
exit $rc
