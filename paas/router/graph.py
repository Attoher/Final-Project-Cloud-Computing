#!/usr/bin/env python3
"""graph: the load-test graph (final project D4) as one SVG, from the autoscaler's and the load
generator's CSV files. No libraries needed.

    graph.py autoscale.csv [load.csv] -o scaling.svg [--title "..."]

Top panel: requests per second (offered by the load generator, measured at the router).
Bottom panel: replicas and container hosts over time.
"""
import argparse, csv, sys
from datetime import datetime

W, H, ML, MR, MT, GAP, PH = 960, 560, 64, 150, 48, 56, 190


def rows(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def t(s):
    return datetime.fromisoformat(s).timestamp()


def num(s):
    try:
        return float(s)
    except (TypeError, ValueError):
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("autoscale"); ap.add_argument("load", nargs="?")
    ap.add_argument("-o", "--out", default="scaling.svg")
    ap.add_argument("--title", default="Autoscaling under a stepped load")
    a = ap.parse_args()
    sc = rows(a.autoscale)
    ld = rows(a.load) if a.load else []
    if not sc:
        sys.exit("graph: no rows in " + a.autoscale)
    t0 = min([t(r["time"]) for r in sc] + [t(r["time"]) for r in ld])
    t1 = max([t(r["time"]) for r in sc] + [t(r["time"]) for r in ld])
    span = max(1.0, t1 - t0)
    pw = W - ML - MR

    def x(ts):
        return ML + (t(ts) - t0) / span * pw

    measured = [(x(r["time"]), num(r["rps"])) for r in sc if num(r["rps"]) is not None]
    offered = [(x(r["time"]), num(r["offered"])) for r in ld]
    ok = [(x(r["time"]), num(r["ok"])) for r in ld]
    reps = [(x(r["time"]), num(r["replicas"])) for r in sc if num(r["replicas"]) is not None]
    hosts = [(x(r["time"]), num(r["hosts"])) for r in sc if num(r["hosts"]) is not None]
    rmax = max([v for _, v in measured + offered + ok] + [1]) * 1.1
    nmax = max([v for _, v in reps + hosts] + [1]) + 1

    top0, bot0 = MT, MT + PH + GAP
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
           f'font-family="system-ui, sans-serif" font-size="12">',
           f'<rect width="{W}" height="{H}" fill="#fff"/>',
           f'<text x="{ML}" y="26" font-size="16" font-weight="600" fill="#111">{a.title}</text>']

    def panel(y0, vmax, label, ticks):
        out.append(f'<text x="{ML}" y="{y0 - 8}" fill="#444">{label}</text>')
        for v in ticks:
            yy = y0 + PH - v / vmax * PH
            out.append(f'<line x1="{ML}" x2="{ML + pw}" y1="{yy:.1f}" y2="{yy:.1f}" stroke="#e5e5e5"/>')
            out.append(f'<text x="{ML - 8}" y="{yy + 4:.1f}" text-anchor="end" fill="#666">{v:g}</text>')
        out.append(f'<line x1="{ML}" x2="{ML + pw}" y1="{y0 + PH}" y2="{y0 + PH}" stroke="#999"/>')

    def nice(vmax, n=4):
        step = max(1, round(vmax / n / 10) * 10) if vmax > 20 else max(1, round(vmax / n))
        return [i * step for i in range(int(vmax // step) + 1)]

    def line(pts, y0, vmax, color, width=2, step=False, dash=""):
        if not pts:
            return
        d, prev = [], None
        for px, v in pts:
            py = y0 + PH - v / vmax * PH
            if step and prev is not None:
                d.append(f"L{px:.1f},{prev:.1f}")
            d.append(("M" if not d else "L") + f"{px:.1f},{py:.1f}")
            prev = py
        out.append(f'<path d="{" ".join(d)}" fill="none" stroke="{color}" stroke-width="{width}"'
                   f'{f" stroke-dasharray={chr(34)}{dash}{chr(34)}" if dash else ""}/>')

    def legend(y, items):
        for i, (color, text, dash) in enumerate(items):
            yy = y + i * 20
            out.append(f'<line x1="{ML + pw + 16}" x2="{ML + pw + 40}" y1="{yy}" y2="{yy}" stroke="{color}" '
                       f'stroke-width="2.5"{f" stroke-dasharray={chr(34)}{dash}{chr(34)}" if dash else ""}/>')
            out.append(f'<text x="{ML + pw + 46}" y="{yy + 4}" fill="#333">{text}</text>')

    panel(top0, rmax, "requests per second", nice(rmax))
    line(offered, top0, rmax, "#9aa4b2", 2, step=True, dash="5 4")
    line(ok, top0, rmax, "#2a78d6", 1.5)
    line(measured, top0, rmax, "#111", 2.5)
    legend(top0 + 10, [("#9aa4b2", "offered (load)", "5 4"), ("#2a78d6", "answered (load)", ""),
                       ("#111", "measured at router", "")])

    panel(bot0, nmax, "replicas and container hosts", list(range(0, int(nmax) + 1, max(1, int(nmax) // 5))))
    line(reps, bot0, nmax, "#d4572a", 2.5, step=True)
    line(hosts, bot0, nmax, "#1f9e6e", 2.5, step=True)
    legend(bot0 + 10, [("#d4572a", "replicas", ""), ("#1f9e6e", "container hosts", "")])

    for i in range(0, int(span) + 1, max(60, int(span // 8 // 60) * 60)):
        xx = ML + i / span * pw
        out.append(f'<text x="{xx:.1f}" y="{bot0 + PH + 18}" text-anchor="middle" fill="#666">{i // 60}:{i % 60:02d}</text>')
    out.append(f'<text x="{ML + pw / 2}" y="{bot0 + PH + 38}" text-anchor="middle" fill="#444">minutes into the test</text>')
    out.append("</svg>")
    with open(a.out, "w") as f:
        f.write("\n".join(out))
    print(f"graph: {a.out} ({len(sc)} autoscaler rounds, {len(ld)} load seconds, {span / 60:.1f} min)")


if __name__ == "__main__":
    main()
