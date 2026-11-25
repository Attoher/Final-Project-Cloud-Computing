#!/usr/bin/env python3
"""template.py - start of your own placement policy for vdc-cluster, in Python 3 (stdlib only)

Copy it (cp template.py mypolicy.py) and change only the part between the EDIT lines:
  WEIGHTS              the parts of the score and how much each counts
  node_filter(req, n)  return None to keep node n, or a short reason to skip it
  node_score(req, n)   return {part: 0..100} for every part in WEIGHTS

req and n are dicts of the input line (README.md lists every key). num(n, "key", default)
gives a number, or default when the value is unknown ("-"). Try it:
    python3 mypolicy.py < examples/basic.txt
    ./test-plugin.sh ./mypolicy.py
On the hub this needs python3 (apk add python3); simulate.py runs it on any PC.
"""
import sys

# ==== EDIT from here ===================================================================
WEIGHTS = {"mem": 2, "cpu": 1}


def node_filter(req, n):
    # example: skip nodes whose measured free RAM is too small (unknown counts as enough)
    if num(n, "mem_avail", 99999) - 128 < num(req, "mem"):
        return "not enough measured RAM"
    # TODO: your own rules, e.g. steal, pressure, vCPU overcommit, disk, kvm == "no"
    return None


def node_score(req, n):
    total = num(n, "mem_total", 1)
    return {
        # RAM left after this guest, as a share of the node's RAM
        "mem": 100 * (num(n, "mem_avail", total / 2) - num(req, "mem")) / total,
        # idle CPU (unknown: the middle)
        "cpu": 100 - num(n, "cpu_busy", 50),
        # TODO: more parts (add them to WEIGHTS)
    }
# ==== EDIT up to here ==================================================================


def num(d, key, default=0.0):
    """a number from a parsed line; default when missing or unknown ("-")"""
    x = d.get(key, "-")
    if x in ("-", ""):
        return default
    try:
        return float(x)
    except ValueError:
        return default


def parse(lines):
    req, nodes = {}, []
    for line in lines:
        f = line.split()
        if not f or f[0].startswith("#"):
            continue
        kv = dict(t.split("=", 1) for t in f[1:] if "=" in t)
        if f[0] == "REQUEST":
            req = kv
        elif f[0] == "NODE":
            nodes.append(kv)
    return req, nodes


def decide(req, nodes, node_filter, node_score, weights):
    """-> (choice or None, [(name, score, parts)], [(name, reason)]); best first,
    ties: fewer guests, then name (so the explanation always matches the choice)"""
    ranked, skipped = [], []
    for n in nodes:
        if n.get("safe") != "1":
            skipped.append((n.get("name"), "kit: " + n.get("why", "-")))
            continue
        why = node_filter(req, n)
        if why:
            skipped.append((n.get("name"), why))
            continue
        parts = {k: max(0.0, min(100.0, float(v))) for k, v in node_score(req, n).items()}
        wsum = sum(weights.get(k, 0) for k in parts) or 1
        score = sum(weights.get(k, 0) * v for k, v in parts.items()) / wsum
        ranked.append((n.get("name"), score, parts, num(n, "guests")))
    ranked.sort(key=lambda r: (-r[1], r[3], r[0]))
    choice = ranked[0][0] if ranked else None
    return choice, [r[:3] for r in ranked], skipped


def main(node_filter, node_score, weights):
    req, nodes = parse(sys.stdin)
    choice, ranked, skipped = decide(req, nodes, node_filter, node_score, weights)
    out = []
    if choice:
        out.append(f"CHOICE {choice}")
    else:
        out.append(f"NONE no node fits {req.get('name', '?')} ({req.get('mem', '?')} MB, {req.get('vcpus', '?')} vCPU)")
    for name, score, parts in ranked:
        out.append(f"RANK {name} {score:.1f} " + " ".join(f"{k}={int(v)}" for k, v in parts.items()))
    out += [f"SKIP {name} {why}" for name, why in skipped]
    print("\n".join(out))
    return 0 if choice else 2


if __name__ == "__main__":
    sys.exit(main(node_filter, node_score, WEIGHTS))
