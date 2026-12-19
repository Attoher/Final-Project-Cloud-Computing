#!/usr/bin/env python3
"""Usage report at three levels for one tenant (D4): VM-hours, container-hours, app requests,
and whether they add up. All from vdc_meter.py's database (vdc-portal/state/meter.db).

    python3 provider/billing/three_levels.py --tenant tenant-a [--since 2026-12-01] [--until ...]

Levels and metrics (vdc-portal/metrics.json):
  1 IaaS   vm-hours                     each VM, container hosts (ctr-<tenant>-N) included
  2 CaaS   container-hours              each container          (vdc-containers)
    PaaS   paas-app-hours               running replicas per app (routers not included)
  3 PaaS   paas-requests                requests per app, counted at its router
    SaaS   saas-requests, saas-notes    requests and notes per SaaS customer

Checks: app-hours <= container-hours of the app's containers (the rest is routers and other
containers); a host's containers run inside the host's VM-hours; SaaS customer requests <=
the app's router requests (the rest: anonymous pages, sign-up, health checks, status calls).
"""
import argparse
import os
import re
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
PORTAL = os.path.join(HERE, "..", "..", "vdc-portal")
sys.path.insert(0, PORTAL)
import vdc_meter  # noqa: E402

REPLICA = re.compile(r"^(?P<app>[a-z][a-z0-9-]*?)-r?(?P<n>\d+)$")


def app_of(name):
    if name.endswith("-router"):
        return None                              # the platform's, not an app's
    m = REPLICA.match(name)
    return m["app"] if m else name


ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
ap.add_argument("--tenant", required=True)
ap.add_argument("--since"), ap.add_argument("--until")
ap.add_argument("--config", default=os.path.join(PORTAL, "metrics.json"))
a = ap.parse_args()

rep = vdc_meter.report(vdc_meter.load_config(a.config), a.since, a.until, a.tenant)
by = defaultdict(dict)                           # metric -> key -> (quantity, cost)
for ln in rep["lines"]:
    by[ln["metric"]][ln["vm"]] = (ln["quantity"], ln["cost"])
cost = {m["metric"]: m["cost"] for m in rep["metrics"]}
q = lambda metric: sum(v[0] for v in by[metric].values())
if not rep["lines"]:
    sys.exit(f"three_levels: no samples for {a.tenant} between {rep['since']} and {rep['until']} (is vdc-meter running?)")

print(f"# Usage at three levels: {a.tenant}, {rep['since']} to {rep['until']}\n")
print("Source: vdc_meter.py (vdc-portal/state/meter.db). Prices: vdc-portal/metrics.json; VM-hours are charged")
print("by the kit meter at the flavor price, see Billing -> Invoices for the full invoice.\n")

print("## Level 1: IaaS, VM-hours\n\n| VM | VM-hours |\n|---|---:|")
for vm, (h, _) in sorted(by["vm-hours"].items()):
    print(f"| {vm} | {h:.2f} |")
print(f"| **total** | **{q('vm-hours'):.2f}** |\n")

ctr = by["container-hours"]
apps_ctr = defaultdict(float)
for k, (h, _) in ctr.items():
    apps_ctr[app_of(k.split(":", 1)[1])] += h
print("## Level 2: CaaS and PaaS, container-hours and app-hours\n")
print("| Container | App | Container-hours |\n|---|---|---:|")
for k, (h, _) in sorted(ctr.items()):
    name = k.split(":", 1)[1]
    print(f"| {name} | {app_of(name) or '(router)'} | {h:.2f} |")
print(f"| **total** | | **{q('container-hours'):.2f}** |\n")
print("| App | App-hours (replicas) | Container-hours of its containers | Cost |\n|---|---:|---:|---:|")
for k, (h, c) in sorted(by["paas-app-hours"].items()):
    app = k.split(":", 1)[1]
    print(f"| {app} | {h:.2f} | {apps_ctr.get(app, 0):.2f} | {c:.4f} |")
print(f"| **total** | **{q('paas-app-hours'):.2f}** | | **{cost.get('paas-app-hours', 0):.4f}** |\n")

print("## Level 3: PaaS and SaaS, requests\n\n| App | Requests at the router | Cost |\n|---|---:|---:|")
for k, (n, c) in sorted(by["paas-requests"].items()):
    print(f"| {k.split(':', 1)[1]} | {n:.0f} | {c:.4f} |")
print(f"| **total** | **{q('paas-requests'):.0f}** | **{cost.get('paas-requests', 0):.4f}** |\n")
saas = defaultdict(dict)
for metric in ("saas-requests", "saas-notes"):
    for k, (v, _) in by[metric].items():
        _, app, cu = k.split(":", 2)
        saas[(app, cu)][metric] = v
print("| SaaS app | Customer | Requests | Notes (note-months) |\n|---|---|---:|---:|")
for (app, cu), v in sorted(saas.items()):
    print(f"| {app} | {cu} | {v.get('saas-requests', 0):.0f} | {v.get('saas-notes', 0):.4f} |")
print()

print("## Do they add up?\n")
ok = True
for k, (h, _) in sorted(by["paas-app-hours"].items()):
    app, c = k.split(":", 1)[1], apps_ctr.get(k.split(":", 1)[1], 0)
    good = h <= c + 0.09                          # a round apart: the two metrics sample separately
    ok &= good
    print(f"- {'OK ' if good else 'NO '} {app}: app-hours {h:.2f} <= container-hours of its containers {c:.2f}")
hosts = q("vm-hours")
cth = q("container-hours")
print(f"- {'OK ' if hosts > 0 or cth == 0 else 'NO '} containers ran inside VMs: {cth:.2f} container-hours in {hosts:.2f} "
      f"VM-hours ({cth / hosts if hosts else 0:.1f} containers per VM on average)")
ok &= hosts > 0 or cth == 0
per_app = defaultdict(float)
for (app, _), v in saas.items():
    per_app[app] += v.get("saas-requests", 0)
for app, n in sorted(per_app.items()):
    rt = by["paas-requests"].get(f"app:{app}", (None,))[0]
    if rt is None:
        print(f"-  -  {app}: {n:.0f} customer requests; no router counter for it (not behind paasrouter.py)")
        continue
    good = n <= rt
    ok &= good
    print(f"- {'OK ' if good else 'NO '} {app}: customer requests {n:.0f} <= router requests {rt:.0f} "
          f"({rt - n:.0f} without a logged-in customer)")
print(f"\n{'All levels add up.' if ok else 'Something does not add up: see the NO lines.'}")
