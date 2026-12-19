#!/usr/bin/env python3
"""Command metrics for vdc_meter.py: metering of the PaaS (paas/) and the SaaS (saas/) on it.

    paas_meter.py app-hours      --tenants T[,T]   running replicas per PaaS app        (gauge)
    paas_meter.py requests       --tenants T[,T]   HTTP requests per app, at its router (amount)
    paas_meter.py saas-requests  --tenants T[,T]   requests per SaaS customer           (amount)
    paas_meter.py saas-notes     --tenants T[,T]   notes kept per SaaS customer         (gauge)

Prints one line per value, as vdc_meter.py reads it: TENANT KEY VALUE, with KEY
  app:<app>                  for app-hours and requests
  saas:<app>:<customer>      for the SaaS metrics

vdc_meter.py runs it every round, from vdc-portal/, with VDC_TOKEN (its provider login).
VDC_CONTAINERS is the container service (default http://127.0.0.1:8091). It runs on the hub host,
which reaches the tenants' internal addresses, as paas/router/paasrouter.py does.

What is an app, in the PaaS tenant(s) only (--tenants; the PaaS runs in an ordinary tenant):
  paasrouter.py   replicas <app>-1, <app>-2, ... and a router <app>-router (env ROUTER_KEY)
  paas.py         replicas <app>, <app>-r2, <app>-r3, ...
  anything else   a container is an app of its own (e.g. a database, cloudnotes-db)
The routers are not app-hours: they are the platform's, not the app's.

Requests come from the router's nginx counter (/__router/status, with the router's key), so only
apps behind a paasrouter.py router have them. The counter also counts the status calls of
paasrouter.py autoscale (one per --interval) and this meter's own (subtracted).

The SaaS metrics read GET /metrics of every replica (the SaaS keeps its request counters in each
replica's memory, so one call through the router would see one replica only) and add them up.

Amounts are the difference with the last round, kept in state/paas_meter.json (in vdc-portal/).
A counter that went down (router or replica restarted) counts again from zero. A router or a
replica seen for the first time counts from zero: its requests since it started.
`vdc_meter.py --check` also moves these counters on, so the next round counts from there.
"""
import argparse
import json
import os
import re
import sys
import tempfile
import urllib.request
from collections import defaultdict

ADDON = os.environ.get("VDC_CONTAINERS", "http://127.0.0.1:8091").rstrip("/") + "/addon/containers"
STATE = os.environ.get("PAAS_METER_STATE", os.path.join(os.getcwd(), "state", "paas_meter.json"))
REPLICA = re.compile(r"^(?P<app>[a-z][a-z0-9-]*?)-r?(?P<n>\d+)$")
TIMEOUT = 4


def get(url, headers=None, timeout=TIMEOUT):
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode()


def containers(tenants):
    cs = json.loads(get(ADDON, {"Authorization": "Bearer " + os.environ["VDC_TOKEN"]}, timeout=60))
    return [c for c in cs if c.get("tenant") in tenants]


def is_router(c):
    return c["name"].endswith("-router") and "ROUTER_KEY" in (c.get("env") or {})


def app_of(c):
    if is_router(c):
        return (c.get("env") or {}).get("APP") or c["name"][: -len("-router")]
    m = REPLICA.match(c["name"])
    return m["app"] if m else c["name"]


def running(c):
    return c.get("status") == "running"


def endpoint(c):
    """address:host_port of the container's first port, as paasrouter.py reaches it; None if not placed"""
    ports = c.get("ports") or []
    if c.get("address") and ports and isinstance(ports[0], dict) and ports[0].get("host_port"):
        return f"{c['address']}:{ports[0]['host_port']}"
    return None


# ------------------------------------------------------------------------------- state for amounts
def load_state():
    try:
        with open(STATE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_state(state):
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(STATE), prefix=".paas_meter.")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(tmp, STATE)                      # the loop and a --check may run at the same time


def delta(state, seen, key, value):
    """value used since the last round, from a counter that only grows (until a restart)"""
    last = state.get(key)
    seen[key] = value
    if last is None or value < last:            # first sight, or the counter restarted
        return value
    return value - last


def keep(state, seen, prefix):
    """the new state: what was seen now, plus other metrics' keys; gone routers/replicas are dropped"""
    out = {k: v for k, v in state.items() if not k.startswith(prefix)}
    out.update(seen)
    return out


# ------------------------------------------------------------------------------- the metrics
def app_hours(cs):
    n = defaultdict(int)
    for c in cs:
        if running(c) and not is_router(c):
            n[(c["tenant"], app_of(c))] += 1
    return [(t, f"app:{a}", v) for (t, a), v in sorted(n.items())]


def router_requests(c):
    """nginx stub_status: 'Active connections: 1 \\n server accepts handled requests\\n 5 5 9 \\n ...'"""
    body = get(f"http://{endpoint(c)}/__router/status", {"X-Router-Key": c["env"]["ROUTER_KEY"]})
    nums = body.splitlines()[2].split()
    return int(nums[2])


def requests(cs, state):
    seen, out, err = {}, defaultdict(float), []
    for c in cs:
        if not (is_router(c) and running(c) and endpoint(c)):
            continue
        key = f"rt|{c['tenant']}|{c['name']}|{c['env']['ROUTER_KEY'][:12]}"   # a new router has a new key
        try:
            total = router_requests(c)
        except Exception as e:                  # this router does not answer: the others still count
            err.append(f"{c['name']}: {e}")
            if key in state:
                seen[key] = state[key]          # keep its last count for when it answers again
            continue
        used = delta(state, seen, key, total) - 1       # minus this meter's own status request
        out[(c["tenant"], app_of(c))] += max(0, used)
    return [(t, f"app:{a}", v) for (t, a), v in sorted(out.items())], keep(state, seen, "rt|"), err


def saas_metrics(cs, apps):
    """[(container, /metrics JSON)] of every running replica that answers like the SaaS does"""
    out, err = [], []
    for c in cs:
        if is_router(c) or not running(c) or not endpoint(c) or (apps and app_of(c) not in apps):
            continue
        try:
            m = json.loads(get(f"http://{endpoint(c)}/metrics"))
        except Exception as e:                  # not an HTTP app, or no /metrics: not a SaaS replica
            if apps:
                err.append(f"{c['name']}: {e}")
            continue
        if isinstance(m, dict) and isinstance(m.get("customers"), list):
            out.append((c, m))
    return out, err


def customer(name):
    return re.sub(r"\s+", "_", str(name)) or "-"


def saas_requests(cs, apps, state):
    seen, out = {}, defaultdict(float)
    found, err = saas_metrics(cs, apps)
    for c, m in found:
        replica = m.get("replica") or c["name"]
        for cu in m["customers"]:
            key = f"saas|{c['tenant']}|{c['name']}|{replica}|{customer(cu.get('username'))}"
            out[(c["tenant"], app_of(c), customer(cu.get("username")))] += delta(state, seen, key, int(cu.get("requests", 0)))
    lines = [(t, f"saas:{a}:{u}", v) for (t, a, u), v in sorted(out.items())]
    return lines, keep(state, seen, "saas|"), err


def saas_notes(cs, apps):
    """notes per customer: the database is shared, so every replica answers the same; take one per app"""
    found, err = saas_metrics(cs, apps)
    per_app = {}
    for c, m in found:
        per_app.setdefault((c["tenant"], app_of(c)), m)
    lines = []
    for (t, a), m in sorted(per_app.items()):
        for cu in m["customers"]:
            lines.append((t, f"saas:{a}:{customer(cu.get('username'))}", int(cu.get("notes_count", 0))))
    return lines, err


def main():
    ap = argparse.ArgumentParser(description="PaaS and SaaS metrics for vdc_meter.py")
    ap.add_argument("metric", choices=["app-hours", "requests", "saas-requests", "saas-notes"])
    ap.add_argument("--tenants", required=True, help="the PaaS tenant(s), comma-separated")
    ap.add_argument("--apps", default="", help="only these apps (comma-separated); SaaS metrics: default every app with a SaaS /metrics")
    a = ap.parse_args()
    tenants = {t.strip() for t in a.tenants.split(",") if t.strip()}
    apps = {x.strip() for x in a.apps.split(",") if x.strip()}
    cs = containers(tenants)
    if apps and a.metric in ("app-hours", "requests"):
        cs = [c for c in cs if app_of(c) in apps]
    err = []
    if a.metric == "app-hours":
        lines = app_hours(cs)
    elif a.metric == "saas-notes":
        lines, err = saas_notes(cs, apps)
    else:
        state = load_state()
        fn = requests if a.metric == "requests" else (lambda cs, st: saas_requests(cs, apps, st))
        lines, state, err = fn(cs, state)
        save_state(state)
    for msg in err:                             # vdc_meter.py logs stderr only when the command fails
        print(f"paas_meter {a.metric}: {msg}", file=sys.stderr)
    for t, k, v in lines:
        print(t, k, round(v, 6))


if __name__ == "__main__":
    main()
