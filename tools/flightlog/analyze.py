#!/usr/bin/env python3
"""Summarise a BMPCC Autofocus flight log (CSV from the app's Flight log).

Usage: python3 -I tools/flightlog/analyze.py flight-YYYYMMDD-HHMMSS.csv

Prints the setup header, timing medians (detection, hand-off, Bluetooth), readings per second, how much of the
time tracking was confident / via body / lost, every event and mark, and stretches where focus was held while
the subject's distance kept changing (the "stuck focus" pattern from the 30 Nov kitchen test).
"""
import csv, statistics as st, sys

def num(v):
    try:
        return float(v) if v != "" else None
    except ValueError:
        return None

def main(path):
    header, rows = [], []
    with open(path, newline="") as f:
        lines = [l for l in f]
    body = []
    for l in lines:
        (header if l.startswith("#") else body).append(l)
    for r in csv.DictReader(body):
        rows.append(r)
    print("\n".join(h[2:].rstrip() for h in header))
    reads = [r for r in rows if r["kind"] == "reading"]
    if not reads:
        print("no readings"); return
    t = [num(r["t_s"]) for r in reads]
    dur = t[-1] - t[0] if len(t) > 1 else 0
    print(f"\n{len(reads)} readings over {dur:.1f} s ({len(reads)/dur:.1f}/s)" if dur else "")
    for key, label in [("detect_ms", "frame to detection"), ("handoff_ms", "detection to engine"), ("bt_ms", "Bluetooth round trip")]:
        v = [num(r[key]) for r in reads if num(r[key]) is not None]
        if v:
            print(f"{label}: median {st.median(v):.0f} ms, 90th pct {sorted(v)[int(0.9*(len(v)-1))]:.0f} ms")
    conf = [num(r["conf"]) or 0 for r in reads]
    print(f"confidence >= 0.55: {100*sum(c >= 0.55 for c in conf)/len(conf):.0f}%  |  "
          f"via body: {100*sum(r['via_body']=='1' for r in reads)/len(reads):.0f}%  |  "
          f"no distance: {100*sum(num(r['raw_m']) is None for r in reads)/len(reads):.0f}%  |  "
          f"commands sent: {sum(r['sent']=='1' for r in reads)}")
    print("\nevents and marks:")
    for r in rows:
        if r["kind"] != "reading":
            print(f"  {num(r['t_s']):8.2f} s  {r['kind']:5}  {r['status']}")
    # Stuck focus: >= 2 s with no command sent while AF is on and the raw distance moved > 15 %.
    print("\nheld focus while the distance changed (AF on, >= 2 s, > 15 %):")
    start = None; found = False
    for i, r in enumerate(reads):
        idle = r["af"] == "1" and r["sent"] == "0"
        if idle and start is None: start = i
        if (not idle or i == len(reads) - 1) and start is not None:
            seg = reads[start:i + 1]; start = None
            d = [num(x["raw_m"]) for x in seg if num(x["raw_m"])]
            if num(seg[-1]["t_s"]) - num(seg[0]["t_s"]) >= 2 and len(d) > 2 and (max(d) - min(d)) / min(d) > 0.15:
                found = True
                print(f"  {num(seg[0]['t_s']):.1f}-{num(seg[-1]['t_s']):.1f} s: distance {min(d):.2f}-{max(d):.2f} m, "
                      f"focus held at {seg[-1]['commanded']}, status: {seg[-1]['status']}")
    if not found:
        print("  none")

if __name__ == "__main__":
    main(sys.argv[1])
