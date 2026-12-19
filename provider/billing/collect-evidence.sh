#!/usr/bin/env bash
# Collect Role 4 (metering, billing, audit log) evidence into evidence/billing/ (run as root on the
# main PC, after `sudo ./vdc.sh start` and at least two meter rounds, i.e. 10 minutes).
#   sudo provider/billing/collect-evidence.sh [TENANT] [SINCE]
#   TENANT defaults to tenant-a, SINCE (UTC date) to the first day of this month.
# Read only: it changes nothing in the cluster, so it needs no team-log line. (10-auditor-read-only
# sends two write requests as the auditor on purpose; the API refuses them, nothing changes.)
set -uo pipefail

ROOT=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
PORTAL=$ROOT/vdc-portal
OUT=$ROOT/evidence/billing
API=http://127.0.0.1:36100
TENANT=${1:-tenant-a}
SINCE=${2:-$(date -u +%Y-%m-01)}
SINCE_TS=${SINCE}T00:00:00Z
METER_USER=${VDC_METER_USER:-meter}
METER_PW=$PORTAL/state/meter-password
AUDITOR_USER=${VDC_AUDITOR_USER:-auditor}
AUDITOR_PW=$PORTAL/state/auditor-password

[ "$(id -u)" = 0 ] || { echo "run as root (sudo $0 $*)"; exit 1; }
for f in "$METER_PW" "$AUDITOR_PW"; do
  [ -s "$f" ] || { echo "no $f: run 'sudo ./vdc.sh start' first"; exit 1; }
done
mkdir -p "$OUT"
stamp() { echo "# $(date -u +%FT%TZ)  $*"; echo; }
login() {   # USER PWFILE -> token
  local pw; pw=$(tr -d '\n' <"$2")
  curl -fs "$API/auth/token" --data-urlencode "username=$1" --data-urlencode "password=$pw" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])'
}
token=$(login "$METER_USER" "$METER_PW") || { echo "login as $METER_USER refused, or the API at $API does not answer"; exit 1; }
atoken=$(login "$AUDITOR_USER" "$AUDITOR_PW") || { echo "login as $AUDITOR_USER refused"; exit 1; }
get() { curl -fs -H "Authorization: Bearer $1" "$API$2"; }          # TOKEN PATH -> raw JSON
api() { get "$token" "$1" | python3 -m json.tool; }
aud() { get "$atoken" "$1" | python3 -m json.tool; }
meter() { (cd "$PORTAL" && python3 vdc_meter.py "$@"); }

# ------------------------------------------------------------------ the meter and the charges
{ stamp "systemctl status vdc-meter; journalctl -u vdc-meter -n 30"
  systemctl --no-pager status vdc-meter 2>&1 | head -12; echo
  journalctl --no-pager -u vdc-meter -n 30 2>&1
} >"$OUT/01-meter-running.txt"

{ stamp "vdc_meter.py --check  (one round, not saved: what each metric charges now)"
  meter --check --user "$METER_USER" --password-file "$METER_PW" 2>&1
} >"$OUT/02-meter-check.txt"

{ stamp "GET /provider/usage?since=$SINCE  (kit meter: VM-hours at the flavor price, every tenant)"
  api "/provider/usage?since=$SINCE_TS"
} >"$OUT/03-vm-hours-all.txt"

{ stamp "GET /provider/usage?tenant=$TENANT&since=$SINCE  (VM-hours of one tenant)"
  api "/provider/usage?tenant=$TENANT&since=$SINCE_TS"
  echo; stamp "vdc_meter.py --report --tenant $TENANT --since $SINCE  (extra metrics of the same tenant)"
  meter --report --tenant "$TENANT" --since "$SINCE"
} >"$OUT/04-tenant-$TENANT.txt"

{ stamp "$TENANT: the invoice total, and the two meters' VM-hours side by side"
  get "$token" "/provider/usage?tenant=$TENANT&since=$SINCE_TS" >"$OUT/.kit.json"
  meter --report --tenant "$TENANT" --since "$SINCE" >"$OUT/.addon.json"
  python3 - "$OUT/.kit.json" "$OUT/.addon.json" <<'EOF'
import json, sys
from collections import defaultdict
kit, add = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
print("Invoice total (what Billing -> Invoices shows)")
for m in add["metrics"]:
    print(f"  {m['label'][:40]:40} {m['quantity']:12.4f} {m['unit']:16} {m['cost']:10.4f}")
print(f"  {'VM-hours at the flavor price (kit meter)':40} {sum(l['vm_hours'] for l in kit['lines']):12.4f} {'VM-hour':16} {kit['total_cost']:10.4f}")
print(f"  {'TOTAL':40} {'':12} {'':16} {kit['total_cost'] + add['total_cost']:10.4f}\n")
print("Cross-check: VM-hours per VM, kit meter vs vdc_meter.py metric vm-hours (two independent samplers;")
print("a difference of a round or two, 0.08-0.17 h, comes from their different start times)")
mine = defaultdict(float)
for l in add["lines"]:
    if l["metric"] == "vm-hours":
        mine[l["vm"]] += l["quantity"]
print(f"  {'VM':24} {'kit':>8} {'meter':>8} {'diff':>8}")
for vm in sorted({l["vm"] for l in kit["lines"]} | set(mine)):
    k = sum(l["vm_hours"] for l in kit["lines"] if l["vm"] == vm)
    print(f"  {vm:24} {k:8.2f} {mine[vm]:8.2f} {mine[vm] - k:+8.2f}")
EOF
  rm -f "$OUT/.kit.json" "$OUT/.addon.json"
} >"$OUT/05-tenant-$TENANT-total.txt"

{ stamp "prices: GET /provider/flavors and the enabled metrics of metrics.json"
  api /provider/flavors; echo
  python3 -c 'import json,sys
for m in json.load(open(sys.argv[1]))["metrics"]:
    if m.get("enabled", True): print("%-16s %8s per %s" % (m["name"], m["price"], m.get("unit", "")))' "$PORTAL/metrics.json"
} >"$OUT/06-prices.txt"

# ---------------------------------------------------------------------------------- audit log
{ stamp "GET /audit/events?tenant=$TENANT&since=$SINCE  (as $AUDITOR_USER: who did what in $TENANT)"
  get "$atoken" "/audit/events?tenant=$TENANT&since=$SINCE_TS&limit=5000" | python3 -c 'import json,sys
from collections import Counter
ev = json.load(sys.stdin)
print(f"{len(ev)} events; by action and result:")
for k, n in Counter(e["action"] + ":" + e["result"] for e in ev).most_common():
    print(f"  {n:5}  {k}")
print("\nnewest 40:")
for e in ev[:40]:
    print("  " + "  ".join(str(e.get(k, "")) for k in ("ts", "username", "action", "target", "result")))'
  echo; stamp "GET /audit/events?result=denied  (refused requests, every tenant)"
  aud "/audit/events?result=denied&since=$SINCE_TS&limit=30"
} >"$OUT/07-audit-events.txt" 2>&1

{ stamp "GET /audit/reports/$TENANT  (as $AUDITOR_USER: contract, quota, usage, VMs, activity, cost)"
  aud "/audit/reports/$TENANT?since=$SINCE_TS"
} >"$OUT/08-audit-report-$TENANT.txt"

{ stamp "GET /audit/metering?since=$SINCE  (as $AUDITOR_USER: the kit meter, every tenant)"
  aud "/audit/metering?since=$SINCE_TS"
} >"$OUT/09-audit-metering.txt"

{ stamp "the auditor reads, but cannot change anything"
  probe() {   # METHOD PATH [BODY]
    local args=(-s -o /dev/null -w '%{http_code}' -X "$1" -H "Authorization: Bearer $atoken")
    [ $# -ge 3 ] && args+=(-H 'Content-Type: application/json' --data "$3")
    printf '  %-6s %-36s -> HTTP %s\n' "$1" "$2" "$(curl "${args[@]}" "$API$2")"
  }
  probe GET /audit/events?limit=1
  probe GET /provider/tenants
  probe POST /provider/users '{"username":"x-audit-test","password":"x-audit-test","role":"auditor"}'
  probe DELETE /provider/vms/does-not-matter
  echo; echo "expected: 200 for /audit, 403 for /provider (read and write)"
} >"$OUT/10-auditor-read-only.txt"

# ------------------------------------------------------------------------ contribution ledger
{ stamp "provider/billing/ledger.py --since $SINCE  (report section 6)"
  python3 "$ROOT/provider/billing/ledger.py" --since "$SINCE" 2>&1
} >"$OUT/11-contribution-ledger.md"

# ------------------------------------------------------------- three levels (D4, Part 2 metering)
{ stamp "provider/billing/three_levels.py --tenant $TENANT --since $SINCE  (VM-hours, container/app-hours, requests)"
  python3 "$ROOT/provider/billing/three_levels.py" --tenant "$TENANT" --since "$SINCE" 2>&1
} >"$OUT/13-three-levels-$TENANT.md"

echo "evidence written to $OUT:"; ls -1 "$OUT"
echo "add by hand: Billing -> Invoices for $TENANT, printed to PDF, as 12-invoice-$TENANT.pdf"
