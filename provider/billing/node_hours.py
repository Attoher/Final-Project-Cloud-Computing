#!/usr/bin/env python3
# A custom metric for vdc_meter.py: which laptop (node) hosts each tenant's running VMs.
# Prints one line per tenant and node: TENANT NODE VMS (the VM field holds the node name).
# As a gauge per hour it adds up to VM-hours per (tenant, node): the data of the contribution
# ledger (report section 6, provider/billing/ledger.py). Priced at 0: the kit meter already
# charges VM-hours. vdc_meter.py runs it with VDC_API and VDC_TOKEN (its provider login).
import json, os, urllib.request
from collections import Counter

req = urllib.request.Request(os.environ["VDC_API"].rstrip("/") + "/provider/vms?state=true",
                             headers={"Authorization": "Bearer " + os.environ["VDC_TOKEN"]})
n = Counter()
for v in json.load(urllib.request.urlopen(req, timeout=120)):
    if v.get("status") in ("active", "error") and v.get("state") == "running":
        n[(v["tenant"], v.get("node") or "unknown")] += 1
for (tenant, node), count in sorted(n.items()):
    print(tenant, node, count)
