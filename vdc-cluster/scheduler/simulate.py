#!/usr/bin/env python3
"""simulate.py - replay a list of VM requests against a set of nodes with one or more
placement plug-ins, and compare where the guests end up.

    ./simulate.py --nodes examples/basic.txt --requests examples/requests.txt \
                  ./spread.sh ./binpack.py ./firstfit.sh
    ./simulate.py ... --trace ./spread.sh        every decision with the plug-in's ranking

For each request it does what hubctl will do: mark each node safe or not by the kit's own
rule (booked RAM must fit), hand the plug-in its input, check the answer, and book the guest
on the chosen node. Then it changes the node's telemetry by a simple model, so the next
request sees the effect (see MODEL below: change it to make the nodes behave differently).
Python 3 stdlib only; any plug-in language works, they are run as programs.
"""
import argparse
import copy
import statistics
import subprocess
import sys
import time

# what one booked guest does to its node's telemetry in the simulation
MODEL = {
    "mem_used_share": 0.8,     # a guest uses 80 % of its RAM: mem_avail drops by that
    "cpu_busy_per_vcpu": 12,   # percentage points of the node's CPU per guest vCPU / node CPUs
    "steal_per_vcpu": 1.5,     # steal rises a little with each vCPU (the PC gets busier)
    "psi_cpu_per_vcpu": 1.0,
    "disk_share": 0.3,         # a linked clone starts small: 30 % of the guest's disk
}
KEYS = ["name", "host", "link", "safe", "why", "age", "cpus", "mem_total", "reserve",
        "booked_mem", "booked_vcpus", "guests", "running", "tenant_guests",
        "host_tenant_guests", "mem_avail", "cpu_busy", "steal", "load1", "psi_cpu",
        "psi_mem", "psi_io", "disk_free", "kvm"]


def parse(path, kind):
    out = []
    with open(path) as f:
        for line in f:
            p = line.split()
            if p and p[0] == kind:
                out.append(dict(t.split("=", 1) for t in p[1:] if "=" in t))
    return out


def num(d, k, default=0.0):
    x = d.get(k, "-")
    try:
        return float(x) if x not in ("-", "") else default
    except ValueError:
        return default


def fmt(x):
    if isinstance(x, float):
        return str(int(x)) if x == int(x) else f"{x:.1f}"
    return str(x)


def plugin_input(req, nodes, placed):
    lines = ["# vdc-sched 1", "REQUEST " + " ".join(f"{k}={v}" for k, v in req.items())]
    t = req.get("tenant", "-")
    for n in nodes:
        n = dict(n)
        free = num(n, "mem_total") - num(n, "reserve", 512) - num(n, "booked_mem")
        if free >= num(req, "mem"):
            n["safe"], n["why"] = "1", "-"
        else:
            n["safe"], n["why"] = "0", f"booked_ram_{int(free)}<{int(num(req, 'mem'))}"
        n["tenant_guests"] = sum(1 for g in placed if g[1] == t and g[2] == n["name"])
        n["host_tenant_guests"] = sum(1 for g in placed if g[1] == t and g[3] == n.get("host"))
        lines.append("NODE " + " ".join(f"{k}={fmt(n[k])}" for k in KEYS if k in n))
    return "\n".join(lines) + "\n"


def book(node, req):
    vc = num(req, "vcpus", 1)
    cpus = num(node, "cpus", 1)
    node["booked_mem"] = num(node, "booked_mem") + num(req, "mem")
    node["booked_vcpus"] = num(node, "booked_vcpus") + vc
    node["guests"] = num(node, "guests") + 1
    node["running"] = num(node, "running") + 1
    if node.get("mem_avail", "-") != "-":
        node["mem_avail"] = num(node, "mem_avail") - MODEL["mem_used_share"] * num(req, "mem")
    if node.get("cpu_busy", "-") != "-":
        node["cpu_busy"] = min(99.0, num(node, "cpu_busy") + MODEL["cpu_busy_per_vcpu"] * vc / cpus)
    if node.get("steal", "-") != "-":
        node["steal"] = num(node, "steal") + MODEL["steal_per_vcpu"] * vc / cpus
    if node.get("psi_cpu", "-") != "-":
        node["psi_cpu"] = num(node, "psi_cpu") + MODEL["psi_cpu_per_vcpu"] * vc / cpus
    if node.get("disk_free", "-") != "-":
        node["disk_free"] = num(node, "disk_free") - MODEL["disk_share"] * num(req, "disk")


def run(plugin, nodes0, reqs, trace=False, timeout=5):
    nodes = copy.deepcopy(nodes0)
    placed, failed, problems, secs = [], [], [], []
    for req in reqs:
        inp = plugin_input(req, nodes, placed)
        t0 = time.time()
        try:
            p = subprocess.run([plugin], input=inp, capture_output=True, text=True, timeout=timeout)
            out, rc = p.stdout, p.returncode
        except subprocess.TimeoutExpired:
            out, rc = "", 124
        secs.append(time.time() - t0)
        choice = next((ln.split()[1] for ln in out.splitlines() if ln.startswith("CHOICE ") and len(ln.split()) > 1), None)
        if trace:
            print(f"--- {req.get('name')} ({req.get('tenant')}, {req.get('mem')} MB, {req.get('vcpus')} vCPU)")
            print("".join(f"    {ln}\n" for ln in out.splitlines()) or "    (no output)", end="")
        node = next((n for n in nodes if n["name"] == choice), None)
        safe = choice and any(ln.startswith("NODE ") and f" name={choice} " in ln + " " and " safe=1 " in ln + " "
                              for ln in inp.splitlines())
        if choice is None:
            failed.append(req.get("name"))
            if rc not in (2, 0):
                problems.append(f"{req.get('name')}: exit status {rc}")
        elif node is None or not safe:
            problems.append(f"{req.get('name')}: chose {choice}, not allowed (hubctl would refuse it)")
            failed.append(req.get("name"))
        else:
            book(node, req)
            placed.append((req.get("name"), req.get("tenant"), node["name"], node.get("host")))
    return nodes, placed, failed, problems, secs


def report(plugin, nodes, placed, failed, problems, secs):
    print(f"\n== {plugin}: {len(placed)} placed, {len(failed)} not placed"
          + (f" ({', '.join(failed)})" if failed else ""))
    print(f"  {'NODE':<8} {'GUESTS':>6} {'RAM BOOKED':>14} {'vCPU':>8} {'CPU%':>5} {'STEAL':>5}  PLACED HERE")
    for n in nodes:
        usable = num(n, "mem_total") - num(n, "reserve", 512)
        names = ",".join(g[0] for g in placed if g[2] == n["name"]) or "-"
        print(f"  {n['name']:<8} {int(num(n, 'guests')):>6} {int(num(n, 'booked_mem')):>6}/{int(usable):<5}MB "
              f"{int(num(n, 'booked_vcpus')):>3}/{int(num(n, 'cpus')):<3} {fmt(num(n, 'cpu_busy', 0)):>5} "
              f"{fmt(num(n, 'steal', 0)):>5}  {names}")
    for p in problems:
        print(f"  problem: {p}")


def summary(results):
    print("\n== comparison")
    print(f"  {'PLUG-IN':<16} {'PLACED':>6} {'NODES USED':>10} {'RAM SPREAD':>10} {'MAX STEAL':>9} {'MS/DECISION':>11}")
    for plugin, (nodes, placed, failed, problems, secs) in results.items():
        used = len({g[2] for g in placed})
        shares = [100 * num(n, "booked_mem") / max(1, num(n, "mem_total") - num(n, "reserve", 512)) for n in nodes]
        spread = statistics.pstdev(shares) if len(shares) > 1 else 0
        steal = max(num(n, "steal", 0) for n in nodes)
        ms = 1000 * statistics.mean(secs) if secs else 0
        print(f"  {plugin:<16} {len(placed):>6} {used:>10} {spread:>9.1f}% {steal:>8.1f}% {ms:>11.0f}"
              + ("   (problems!)" if problems else ""))
    print("  RAM SPREAD: standard deviation of booked RAM % across nodes (low = even, high = packed)")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--nodes", required=True, help="file with NODE lines (an examples/*.txt file)")
    ap.add_argument("--requests", required=True, help="file with REQUEST lines, placed in order")
    ap.add_argument("--trace", action="store_true", help="print every decision")
    ap.add_argument("--timeout", type=float, default=5)
    ap.add_argument("plugins", nargs="+")
    a = ap.parse_args()
    nodes0, reqs = parse(a.nodes, "NODE"), parse(a.requests, "REQUEST")
    if not nodes0 or not reqs:
        sys.exit("no NODE lines or no REQUEST lines found")
    results = {}
    for plugin in a.plugins:
        results[plugin] = run(plugin, nodes0, reqs, a.trace, a.timeout)
        report(plugin, *results[plugin])
    if len(results) > 1:
        summary(results)


if __name__ == "__main__":
    main()
