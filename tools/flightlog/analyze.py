#!/usr/bin/env python3
"""Summarise a BMPCC Autofocus flight log (CSV from the app's Flight log).

Usage: python3 -I tools/flightlog/analyze.py flight-YYYYMMDD-HHMMSS.csv

Prints the setup header, timing medians (detection, hand-off, Bluetooth), readings per second, how much of the
time tracking was confident / via body / lost, every event and mark, and stretches where focus was held while
the subject's distance kept changing (the "stuck focus" pattern from the 30 Nov kitchen test), and the lens
feedback: commands queued vs packets written, acknowledgement times, which focus range gives each lens-distance
report and how long after a command the report changes.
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
    lens_feedback(reads)


def lens_feedback(reads):
    """Commanded focus, what went over Bluetooth and what the lens reported, kept apart (review of Test 03).

    Logs from before that review have no tx_* columns: the commanded value is used instead, timed when the app
    issued it (frame time + detection + hand-off), so latencies from old logs include the Bluetooth trip."""
    print("\ncommand, transmission and lens feedback:")
    queued = sum(r["sent"] == "1" for r in reads)
    has_tx = any(num(r.get("tx_t_s", "")) is not None for r in reads)
    if has_tx:
        packets = {}
        for r in reads:
            t = num(r.get("tx_t_s", ""))
            if t is None:
                continue
            ack = num(r.get("tx_ack_ms", ""))
            prev = packets.get(t)
            packets[t] = (num(r["tx_focus"]), ack if ack is not None else (prev[1] if prev else None))
        acks = [a for _, a in packets.values() if a is not None]
        print(f"  queued on {queued} rows; at least {len(packets)} packets written "
              f"(a queued value is replaced when a newer one comes before the camera answers)")
        if acks:
            print(f"  acknowledgement: median {st.median(acks):.0f} ms, 90th pct {sorted(acks)[int(0.9*(len(acks)-1))]:.0f} ms")
    else:
        print(f"  queued on {queued} rows; no tx_* columns (log from an app before the review update)")
    lf = [r for r in reads if num(r["lens_focus"]) is not None]
    print(f"  lens focus report: {'on %d%% of rows' % (100*len(lf)/len(reads)) if lf else 'never sent (column empty)'}")

    # The lens distance report: one value per step of the lens. Which focus range gives which report, and how long
    # after the command crosses a step the report changes.
    def report(r):
        raw = (r.get("lens_dist_raw") or "").strip('"')
        return raw or r["lens_dist_m"]
    def issued(r):   # (time the value left the app, focus value)
        if has_tx:
            return num(r.get("tx_t_s", "")), num(r.get("tx_focus", ""))
        t = num(r["t_s"]); d = (num(r["detect_ms"]) or 0) + (num(r["handoff_ms"]) or 0)
        return (t + d / 1000 if t is not None else None), num(r["commanded"])
    rows = [r for r in reads if report(r)]
    if not rows:
        print("  lens distance report: never sent")
        return
    changes = sum(1 for a, b in zip(rows, rows[1:]) if report(a) != report(b))
    print(f"  lens distance report: on {100*len(rows)/len(reads):.0f}% of rows, {changes} changes, "
          f"{len(set(map(report, rows)))} different values")
    steady = {}
    for i, r in enumerate(rows):
        t, f = issued(r)
        if t is None or f is None:
            continue
        recent = [issued(x) for x in rows[max(0, i - 15):i + 1] if issued(x)[0] is not None and t - issued(x)[0] <= 0.6]
        if recent and max(abs(f - v) for _, v in recent if v is not None) < 0.002:
            steady.setdefault(report(r), []).append(f)
    table = sorted(((st.median(v), min(v), max(v), k, len(v)) for k, v in steady.items()), key=lambda x: x[0])
    print("  focus that gives each report (command steady for 0.6 s):")
    for med, lo, hi, k, n in table:
        print(f"    {k:>10}: focus {lo:.3f}-{hi:.3f}  ({n} rows)")
    dists = [num(k) for _, _, _, k, _ in table]
    if all(d is not None for d in dists) and any(b < a for a, b in zip(dists, dists[1:])):
        print("    WARNING: the reported distance does not grow with focus (0 = near, 1 = far)")
    # Lag: time from the command crossing the edge between two neighbouring steps to the report changing.
    edges = {}
    for (m1, lo1, hi1, k1, _), (m2, lo2, hi2, k2, _) in zip(table, table[1:]):
        if hi1 < lo2:
            edges[(k1, k2)] = edges[(k2, k1)] = (hi1 + lo2) / 2
    lags = []
    for a, b in zip(rows, rows[1:]):
        if report(a) == report(b) or (report(a), report(b)) not in edges:
            continue
        edge = edges[(report(a), report(b))]
        tc = num(b.get("lens_dist_t_s", "")) if has_tx else None
        tc = tc if tc is not None else num(b["t_s"])
        before = [issued(x) for x in reads if issued(x)[0] is not None and issued(x)[1] is not None
                  and tc - 1.5 <= issued(x)[0] <= tc]
        cross = None
        for (t1, f1), (t2, f2) in zip(before, before[1:]):
            if (f1 - edge) * (f2 - edge) <= 0 and f1 != f2:
                cross = t2
        if cross is not None:
            lags.append(tc - cross)
    if lags:
        print(f"  report changes {st.median(lags)*1000:.0f} ms (median of {len(lags)}) after the command crosses a step"
              + ("" if has_tx else " (old log: includes the Bluetooth trip and up to one row of logging delay)"))


if __name__ == "__main__":
    main(sys.argv[1])
