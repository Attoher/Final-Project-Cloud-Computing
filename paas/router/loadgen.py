#!/usr/bin/env python3
"""loadgen: send requests at a set rate, in phases, and log what was achieved.

    loadgen.py URL --phases 60:10,120:80,120:160,180:0 [--csv load.csv] [--workers 64]

Each phase is SECONDS:RATE (requests per second). Every second it writes the rate it reached,
the errors and the mean latency, so the load test graph has the offered load next to the
autoscaler's replicas (paasrouter.py autoscale --csv). For the final project's load test from a
campus PC, `hey` or `ab` work too; this one keeps a steady rate per phase, which they don't.
"""
import argparse, csv, queue, sys, threading, time, urllib.request
from datetime import datetime, timezone


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("url")
    ap.add_argument("--phases", required=True, help="SECONDS:RATE,...")
    ap.add_argument("--csv")
    ap.add_argument("--workers", type=int, default=64)
    a = ap.parse_args()
    phases = [tuple(map(float, p.split(":"))) for p in a.phases.split(",")]

    jobs, lock = queue.Queue(maxsize=a.workers * 4), threading.Lock()
    stats = {"ok": 0, "err": 0, "lat": 0.0}

    def worker():
        while True:
            jobs.get()
            t = time.time()
            try:
                with urllib.request.urlopen(a.url, timeout=10) as r:
                    r.read()
                ok = True
            except Exception:
                ok = False
            with lock:
                stats["ok" if ok else "err"] += 1
                stats["lat"] += time.time() - t

    for _ in range(a.workers):
        threading.Thread(target=worker, daemon=True).start()

    out = open(a.csv, "w", newline="") if a.csv else None
    w = csv.writer(out) if out else None
    if w:
        w.writerow(["time", "offered", "ok", "errors", "latency_ms"])
    print(f"{'time':8} {'offered':>7} {'ok/s':>6} {'err/s':>6} {'lat ms':>7}", flush=True)
    for secs, rate in phases:
        end = time.time() + secs
        while time.time() < end:
            sec_end = time.time() + 1
            n = int(rate)
            for i in range(n):                          # spread the second's requests evenly
                try:
                    jobs.put_nowait(1)
                except queue.Full:
                    pass                                # the app can't keep up: counted as not sent
                time.sleep(max(0.0, (sec_end - time.time()) / max(1, n - i)))
            time.sleep(max(0.0, sec_end - time.time()))
            with lock:
                ok, err, lat = stats["ok"], stats["err"], stats["lat"]
                stats.update(ok=0, err=0, lat=0.0)
            ms = lat / max(1, ok + err) * 1000
            now = datetime.now(timezone.utc)
            print(f"{now:%H:%M:%S} {rate:7.0f} {ok:6d} {err:6d} {ms:7.1f}", flush=True)
            if w:
                w.writerow([now.isoformat(timespec="seconds"), rate, ok, err, round(ms, 1)])
                out.flush()
    if out:
        out.close()


if __name__ == "__main__":
    sys.exit(main())
