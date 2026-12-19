#!/usr/bin/env python3
"""Contribution ledger (report section 6): for each laptop owner, the VM-hours their laptop hosted
versus the VM-hours their own work (tenants) used. Data: the node-hours metric of vdc_meter.py.

    python3 provider/billing/ledger.py [--since 2026-12-01] [--until ...] [--owners provider/billing/owners.json]

Prints a Markdown table for the report. Reads vdc-portal/state/meter.db; no API call.
"""
import argparse
import json
import os
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
PORTAL = os.path.join(HERE, "..", "..", "vdc-portal")
sys.path.insert(0, PORTAL)
import vdc_meter  # noqa: E402

ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
ap.add_argument("--since"), ap.add_argument("--until")
ap.add_argument("--config", default=os.path.join(PORTAL, "metrics.json"))
ap.add_argument("--owners", default=os.path.join(HERE, "owners.json"))
ap.add_argument("--metric", default="node-hours")
a = ap.parse_args()

owners = json.load(open(a.owners)) if os.path.exists(a.owners) else {}
node_owner, tenant_owner = owners.get("nodes", {}), owners.get("tenants", {})
rep = vdc_meter.report(vdc_meter.load_config(a.config), a.since, a.until)
lines = [ln for ln in rep["lines"] if ln["metric"] == a.metric]
if not lines:
    sys.exit(f"ledger: no {a.metric} samples between {rep['since']} and {rep['until']} "
             f"(is the metric enabled and vdc-meter running?)")

hosted, used, cell = defaultdict(float), defaultdict(float), defaultdict(float)
for ln in lines:                                    # tenant, vm = node, quantity = VM-hours
    hosted[ln["vm"]] += ln["quantity"]
    used[ln["tenant"]] += ln["quantity"]
    cell[(ln["tenant"], ln["vm"])] += ln["quantity"]
total = sum(hosted.values())

print(f"Contribution ledger, {rep['since']} to {rep['until']} (VM-hours, from vdc_meter.py metric {a.metric})\n")
print("| Node (laptop) | Owner | VM-hours hosted | Share |\n|---|---|---:|---:|")
for node, h in sorted(hosted.items()):
    print(f"| {node} | {node_owner.get(node, '?')} | {h:.2f} | {h / total:.0%} |")
print("\n| Tenant | Owner | VM-hours used | Share |\n|---|---|---:|---:|")
for t, u in sorted(used.items()):
    print(f"| {t} | {tenant_owner.get(t, '?')} | {u:.2f} | {u / total:.0%} |")

per_owner = defaultdict(lambda: [0.0, 0.0])
for node, h in hosted.items():
    per_owner[node_owner.get(node, f"? ({node})")][0] += h
for t, u in used.items():
    per_owner[tenant_owner.get(t, f"? ({t})")][1] += u
print("\n| Owner | Hosted | Used | Hosted − used |\n|---|---:|---:|---:|")
for o, (h, u) in sorted(per_owner.items()):
    print(f"| {o} | {h:.2f} | {u:.2f} | {h - u:+.2f} |")

nodes = sorted(hosted)
print("\n| Tenant \\ node | " + " | ".join(nodes) + " |\n|---|" + "---:|" * len(nodes))
for t in sorted(used):
    print(f"| {t} | " + " | ".join(f"{cell[(t, n)]:.2f}" for n in nodes) + " |")
print(f"\nTotal: {total:.2f} VM-hours. Positive hosted − used: the owner's laptop gave more than their work took.")
