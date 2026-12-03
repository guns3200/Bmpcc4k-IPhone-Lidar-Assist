#!/usr/bin/env python3
"""Replay BMPCC Autofocus flight logs through the current focus pipeline, and score how well focus followed.

    python3 -I tools/replay/replay.py LOG.csv                      # score the session as it was recorded
    python3 -I tools/replay/replay.py LOG.csv --try settle=0.25,prediction_ms=180 --try max_speed=3
    python3 -I tools/replay/replay.py LOG.csv --plot out.png       # distance vs where the lens was sharp
    python3 -I tools/replay/replay.py bench tools/replay/bench/manifest.json [--try ...] [--update-baseline]

How it works
  1. The log's raw readings (what the phone measured) are fed, in order and with their real timestamps, through
     pipeline.py, a line-for-line port of the app's engine, driver and calibration curve.
  2. Mirror check: replayed with the settings in the log's header, the port must reproduce the focus commands the
     app actually sent. If it does not, the comparison numbers are flagged as unreliable.
  3. Reference distance: a two-sided smoother over the raw readings (it may look at FUTURE readings, which the
     live app cannot), with outliers rejected. It is the best after-the-fact estimate of where the subject was.
  4. Lens model: each command reaches the lens after the logged detection + hand-off delay, half the logged
     Bluetooth round trip, and an assumed adapter delay (--adapter-ms), then the lens follows with a first-order
     lag (--lens-tau). The adapter and motor numbers are ASSUMPTIONS until the step test measures them.
  5. Score: the lens is "in focus" when the distance it is sharp at (from the calibration curve) is within the
     depth of field of the reference distance (half DOF in diopters = N_eff * c / f_eff^2, c = 0.015 mm).

What it can and cannot tell you
  It measures TRACKING: lag, overshoot, hunting, stuck focus, recovery. It cannot see calibration errors or a
  biased distance estimate (for example a child's face read as an adult's): if the phone reads 10 % too far,
  the reference reads 10 % too far too. Camera footage remains the judge of real sharpness.
"""
import argparse, csv, json, math, os, re, statistics as st, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pipeline as P                                    # noqa: E402

C_MM = 0.015
H = 0.01                                                # lens simulation and scoring step, seconds


# ------------------------------------------------------------------------------------------------- parsing

def _num(v):
    if v is None or v == "":
        return None
    try:
        x = float(v)
    except ValueError:
        return None
    return x if math.isfinite(x) else None


class Log:
    def __init__(self, path):
        self.path = path
        self.header = []
        self.rows = []
        self.setup = {}
        self.warnings = []
        self._read()

    def _read(self):
        with open(self.path, newline="", encoding="utf-8") as f:
            lines = f.read().splitlines()
        body = []
        for line in lines:
            (self.header if line.startswith("#") else body).append(line[2:] if line.startswith("# ") else line)
        for r in csv.DictReader(body):
            row = {"t": _num(r.get("t_s")), "kind": r.get("kind", ""), "status": r.get("status", "")}
            for k_csv, k in (("detect_ms", "detect_ms"), ("handoff_ms", "handoff_ms"), ("raw_m", "raw_m"),
                             ("conf", "conf"), ("smoothed_m", "smoothed_m"), ("target_m", "target_m"),
                             ("speed_mps", "speed"), ("tau_s", "tau"), ("map_focus", "map_focus"),
                             ("commanded", "commanded"), ("lens_focus", "lens_focus"),
                             ("lens_dist_m", "lens_dist_m"), ("bt_ms", "bt_ms"),
                             # raw measurements, logs from 1 Dec 2026 on (absent in older logs: None)
                             ("face_px", "face_px"), ("yaw", "yaw"), ("faces", "faces"), ("body_m", "body_m"),
                             # what really went over Bluetooth and when the lens reports changed (log clock),
                             # logs after the review of Test 03 (absent in older logs: None)
                             ("tx_focus", "tx_focus"), ("tx_t_s", "tx_t"), ("tx_ack_ms", "tx_ack_ms"),
                             ("lens_focus_t_s", "lens_focus_t"), ("lens_dist_t_s", "lens_dist_t"),
                             ("pitch", "pitch"), ("who_d", "who_d"), ("who_next", "who_next")):
                row[k] = _num(r.get(k_csv))
            row["check"] = r.get("check", "") or ""
            row["lens_dist_raw"] = r.get("lens_dist_raw", "") or ""
            for k in ("via_body", "lost", "sent", "af"):
                row[k] = r.get(k) == "1"
            row["engine"] = r.get("engine", "")
            if row["t"] is not None:
                self.rows.append(row)
        self.rows.sort(key=lambda r: r["t"])
        self._parse_header()

    def _parse_header(self):
        s = {"marks": [], "shallow": None, "closest": None, "anchor": False, "auto_sync": False,
             "camera_motion": False, "new_engine": True, "predictive": True}
        for h in self.header:
            m = re.match(r"preset: (.*), focal: (.*) mm, lens reported: (.*)$", h)
            if m:
                s["preset"], s["lens"] = m.group(1), m.group(3)
                s["focal_mm"] = _num(m.group(2))
            m = re.match(r"mode: (\w+), person: (\w+), width: ([\d.]+) cm", h)
            if m:
                s["mode"], s["person"], s["width_cm"] = m.group(1), m.group(2), float(m.group(3))
            m = re.match(r"offset: ([-\d.]+) cm, smoothing: ([\d.]+) s, max speed: ([\d.]+)/s, dead zone: ([\d.]+)", h)
            if m:
                s["offset_cm"], s["smoothing"], s["max_speed"], s["dead_zone"] = map(float, m.groups())
            m = re.match(r"predictive: (\w+), new engine: (\w+), camera motion: (\w+), auto-sync: (\w+)", h)
            if m:
                s["predictive"], s["new_engine"], s["camera_motion"], s["auto_sync"] = (g == "true" for g in m.groups())
            m = re.match(r"shallow: on=(\w+) settle=([\d.]+) prediction=([\d.]+)ms fade=(\w+)", h)
            if m:
                s["shallow"] = {"enabled": m.group(1) == "yes", "settle": float(m.group(2)),
                                "prediction_ms": float(m.group(3)), "fade": m.group(4) == "yes"}
            m = re.match(r"closest focus: (?:([\d.]+) m|not set), anchor: (\w+)", h)
            if m:
                s["closest"] = _num(m.group(1))
                s["anchor"] = m.group(2) == "true"
            m = re.match(r"marks \((\w+)\): (.*)$", h)
            if m and m.group(2) != "none":
                for part in m.group(2).split("; "):
                    mm = re.match(r"([\d.]+) m -> ([\d.]+)", part)
                    if mm:
                        s["marks"].append((float(mm.group(1)), float(mm.group(2))))
            m = re.match(r"app: (.*)$", h)
            if m:
                s["app"] = m.group(1)
        self.setup = s
        for need in ("smoothing", "max_speed", "dead_zone"):
            if need not in s:
                self.warnings.append(f"header has no '{need}': is this a flight log from the app?")
        if len(s["marks"]) < 2:
            self.warnings.append("fewer than 2 marks in the header: cannot map focus to distance")
        if s.get("auto_sync"):
            self.warnings.append("auto-sync was on: the replay does not model its focus offset")
        if s.get("camera_motion"):
            self.warnings.append("phone-motion input was on: the replay does not have that signal")
        if not s.get("new_engine", True) or any(r["engine"] == "classic" for r in self.readings):
            self.warnings.append("the classic engine was used: only the recorded session can be scored")

    @property
    def readings(self):
        return [r for r in self.rows if r["kind"] == "reading"]

    @property
    def events(self):
        return [r for r in self.rows if r["kind"] != "reading"]


def lens_params(log, fnum=None, focal=None, booster=None):
    """Depth-of-field inputs: from the command line, else guessed from the lens name (and printed)."""
    s = log.setup
    name = (s.get("lens", "") + " " + s.get("preset", "")).lower()
    adapted = ".7x" in name or "18-35" in name or "sigma" in name or "metabones" in name
    f = focal or s.get("focal_mm") or (25.0 if adapted else 14.0)
    b = booster if booster is not None else (0.71 if adapted else 1.0)
    n = fnum or (2.0 if adapted else 4.0)
    return n, f, b


def half_dof(fnum, focal_mm, booster):
    f_eff = focal_mm * 1e-3 * booster
    return fnum * booster * C_MM * 1e-3 / (f_eff * f_eff)


# ------------------------------------------------------------------------------------------ reference truth

def reference_truth(readings, sigma=0.15, window=0.45, min_conf=0.30):
    """Two-sided robust estimate of the subject's 1/distance at each reading time (None where unknown)."""
    pts = [(r["t"], 1.0 / r["raw_m"]) for r in readings
           if r["raw_m"] and r["raw_m"] > 0 and (r["conf"] or 0) >= min_conf and not r["lost"]]
    if len(pts) < 5:
        return {}
    ts = [p[0] for p in pts]
    zs = [p[1] for p in pts]
    n = len(pts)
    keep = [True] * n
    j0 = 0
    for i in range(n):                                   # Hampel filter, +/- 0.25 s
        while ts[j0] < ts[i] - 0.25:
            j0 += 1
        j = j0
        nb = []
        while j < n and ts[j] <= ts[i] + 0.25:
            nb.append(zs[j])
            j += 1
        med = st.median(nb)
        mad = st.median([abs(v - med) for v in nb]) * 1.4826
        if abs(zs[i] - med) > max(3.0 * mad, 0.06 * med):
            keep[i] = False
    ts = [t for t, k in zip(ts, keep) if k]
    zs = [z for z, k in zip(zs, keep) if k]
    out = {}
    n = len(ts)
    j0 = 0
    for r in readings:                                   # local linear regression, Gaussian weights
        t = r["t"]
        while j0 < n and ts[j0] < t - window:
            j0 += 1
        sw = swt = swz = swtt = swtz = 0.0
        before = after = near = 0
        j = j0
        while j < n and ts[j] <= t + window:
            dt = ts[j] - t
            w = math.exp(-0.5 * (dt / sigma) ** 2)
            sw += w; swt += w * dt; swz += w * zs[j]; swtt += w * dt * dt; swtz += w * dt * zs[j]
            if abs(dt) <= 0.3:
                near += 1
                before += dt <= 0
                after += dt >= 0
            j += 1
        if near < 5 or before < 2 or after < 2:
            continue                                     # a gap: the subject's position is unknown here
        det = sw * swtt - swt * swt
        out[t] = (swz * swtt - swt * swtz) / det if det > 1e-12 else swz / sw
    return out


# ------------------------------------------------------------------------------------------------- replay

def _median(vals, default):
    v = [x for x in vals if x is not None]
    return st.median(v) if v else default


def replay(log, overrides=None, engine_overrides=None):
    """Feed the log's readings through the pipeline port. Returns (commands, per-row commanded, notes)."""
    s = dict(log.setup)
    shallow = dict(s["shallow"]) if s.get("shallow") else None
    for k, v in (overrides or {}).items():
        if k in ("smoothing", "max_speed", "dead_zone"):
            s[k] = float(v)
        elif k in ("predictive", "anchor"):
            s[k] = bool(int(v))
        elif k == "closest":
            s["closest"] = float(v)
        elif k == "shallow":
            if int(v):
                shallow = shallow or {"settle": 0.30, "prediction_ms": 150.0, "fade": True}
                shallow["enabled"] = True
            elif shallow:
                shallow["enabled"] = False
        elif k in ("settle", "prediction_ms", "fade"):
            shallow = shallow or {"enabled": False, "settle": 0.30, "prediction_ms": 150.0, "fade": True}
            shallow[k] = bool(int(v)) if k == "fade" else float(v)
        else:
            raise SystemExit(f"unknown setting '{k}' (engine parameters go as engine.NAME=value)")
    reads = log.readings
    first = reads[0] if reads else None
    start = (first["commanded"] if first and first["commanded"] is not None else 0.5)
    pipe = P.Pipeline(s["marks"], s.get("smoothing", 0.25), s.get("predictive", True), shallow,
                      s.get("closest"), s.get("anchor", False), s.get("max_speed", 0.8), s.get("dead_zone", 0.004),
                      start_command=start, start_last_sent=start, start_af=bool(first and first["af"]))
    if engine_overrides:
        base = pipe.params

        def params():
            p = base()
            for k, v in engine_overrides.items():
                setattr(p, k, v)
            return p
        pipe.params = params
    det = _median([r["detect_ms"] for r in reads], 62.0)
    hand = _median([r["handoff_ms"] for r in reads], 5.0)
    commands, commanded, notes = [], [], []
    events = log.events
    ei = 0
    for r in reads:
        while ei < len(events) and events[ei]["t"] <= r["t"]:
            e = events[ei]["status"]
            m = re.match(r"re-sync at ([\d.]+) m: ([-+][\d.]+)", e)
            if m:
                pipe.marks.shift_focus(float(m.group(2)))
                notes.append(f"{events[ei]['t']:.1f} s: followed {e}")
            m = re.match(r"mark saved: ([\d.]+) m -> ([\d.]+)", e)
            if m:
                pipe.marks.add(float(m.group(1)), float(m.group(2)))
                notes.append(f"{events[ei]['t']:.1f} s: followed {e}")
            if e.startswith("preset: "):
                notes.append(f"{events[ei]['t']:.1f} s: {e}: the replay keeps the first preset's marks after this")
            ei += 1
        pipe.set_af(r["af"])
        sent = pipe.reading(r["t"], r["raw_m"], r["conf"] or 0.0, r["lost"], r["lens_focus"])
        issue = r["t"] + ((r["detect_ms"] if r["detect_ms"] is not None else det)
                          + (r["handoff_ms"] if r["handoff_ms"] is not None else hand)) / 1000.0
        if sent is not None:
            commands.append((issue, sent))
        commanded.append(pipe.commanded)
    return commands, commanded, notes


def recorded_commands(log):
    reads = log.readings
    det = _median([r["detect_ms"] for r in reads], 62.0)
    hand = _median([r["handoff_ms"] for r in reads], 5.0)
    out = []
    for r in reads:
        if r["sent"] and r["commanded"] is not None:
            issue = r["t"] + ((r["detect_ms"] if r["detect_ms"] is not None else det)
                              + (r["handoff_ms"] if r["handoff_ms"] is not None else hand)) / 1000.0
            out.append((issue, r["commanded"]))
    return out


def mirror_check(log, commanded):
    diffs = [abs(a - r["commanded"]) for a, r in zip(commanded, log.readings)
             if r["af"] and r["commanded"] is not None]
    if not diffs:
        return None
    diffs.sort()
    return {"rows": len(diffs), "median": diffs[len(diffs) // 2], "p95": diffs[int(0.95 * (len(diffs) - 1))],
            "max": diffs[-1], "within_0.002": sum(d <= 0.002 for d in diffs) / len(diffs)}


# --------------------------------------------------------------------------------------- lens and scoring

def lens_track(commands, t0, t1, start, bt_oneway, adapter, lens_tau):
    """Lens focus on a grid of H seconds: each command arrives after the delays, then a first-order lag."""
    arrive = [(t + bt_oneway + adapter, v) for t, v in commands]
    n = int((t1 - t0) / H) + 1
    out = []
    lens = target = start
    k = 0
    a = 1.0 - math.exp(-H / max(lens_tau, 1e-3))
    for i in range(n):
        t = t0 + i * H
        while k < len(arrive) and arrive[k][0] <= t:
            target = arrive[k][1]
            k += 1
        lens += (target - lens) * a
        out.append(lens)
    return out


def _interp(times, values, t):
    """Linear interpolation of a dict-like sample set; None in gaps over 0.25 s or outside."""
    import bisect
    i = bisect.bisect_right(times, t)
    if i == 0 or i == len(times):
        return None
    ta, tb = times[i - 1], times[i]
    if tb - ta > 0.25:
        return None
    u = (t - ta) / (tb - ta)
    return values[i - 1] + u * (values[i] - values[i - 1])


def score(log, lens, t0, truth, fmap, hd):
    """Metrics over the AF-on time where the reference distance is known."""
    reads = log.readings
    rt = [r["t"] for r in reads]
    tt = sorted(truth)
    tv = [truth[t] for t in tt]
    n = len(lens)
    grid = [t0 + i * H for i in range(n)]
    xt = [_interp(tt, tv, t) for t in grid]
    # AF mask: AF on at the nearest earlier reading, and not in the first 0.5 s after it was switched on.
    import bisect
    af, on_since = [], None
    for t in grid:
        i = bisect.bisect_right(rt, t) - 1
        a = i >= 0 and reads[i]["af"]
        if a and on_since is None:
            on_since = t
        if not a:
            on_since = None
        af.append(a and t - on_since >= 0.5)
    xl = [fmap.inverse_focus(L) for L in lens]
    speed = [None] * n                                   # reference speed, m/s (+ = away), over +/- 0.1 s
    k = int(0.1 / H)
    for i in range(k, n - k):
        if xt[i - k] and xt[i + k]:
            speed[i] = (1.0 / xt[i + k] - 1.0 / xt[i - k]) / (2 * k * H)
    use = [i for i in range(n) if af[i] and xt[i] and xl[i]]
    total_af = sum(af) * H
    m = {"scored_s": len(use) * H, "af_s": total_af, "half_dof_D": hd}
    if not use:
        return m
    err = {i: xl[i] - xt[i] for i in use}
    ok = {i: abs(err[i]) <= hd for i in use}
    mv = [i for i in use if speed[i] is not None and abs(speed[i]) > 0.15]
    sl = [i for i in use if speed[i] is not None and abs(speed[i]) < 0.05]
    m["in_dof"] = sum(ok.values()) / len(use)
    m["in_dof_moving"] = (sum(ok[i] for i in mv) / len(mv)) if mv else None
    m["in_dof_still"] = (sum(ok[i] for i in sl) / len(sl)) if sl else None
    m["median_err_dof"] = st.median(abs(err[i]) / hd for i in use)
    # Stuck: |error| over 2 DOF for at least 1 s in a row.
    stuck, run = [], []
    for i in use + [None]:
        if i is not None and abs(err[i]) > 2 * hd and (not run or i == run[-1] + 1):
            run.append(i)
            continue
        if run and (run[-1] - run[0] + 1) * H >= 1.0:
            stuck.append((grid[run[0]], grid[run[-1]]))
        run = [i] if (i is not None and abs(err[i]) > 2 * hd) else []
    m["stuck_s"] = sum(b - a + H for a, b in stuck)
    m["stuck"] = stuck
    # Hunting: back-and-forth lens travel while the reference is still (windows of at least 1 s), per 10 s.
    travel = net_time = 0.0
    run = []
    for i in sl + [None]:
        if i is not None and (not run or i == run[-1] + 1):
            run.append(i)
            continue
        if run and len(run) * H >= 1.0:
            seg = [lens[j] for j in run]
            travel += sum(abs(seg[j + 1] - seg[j]) for j in range(len(seg) - 1)) - abs(seg[-1] - seg[0])
            net_time += len(run) * H
        run = [i] if i is not None else []
    m["hunt_per_10s"] = travel / net_time * 10 if net_time > 0 else None
    # Lag while moving: the shift that best lines the lens up with the reference.
    if len(mv) > 20:
        best = None
        for s_i in range(0, 61):
            e = [abs(xl[i] - xt[i - s_i]) for i in mv if i - s_i >= 0 and xt[i - s_i]]
            if len(e) > 10:
                v = sum(e) / len(e)
                if best is None or v < best[0]:
                    best = (v, s_i * H)
        m["lag_s"] = best[1] if best else None
    m["commands_per_s"] = None
    return m


# ------------------------------------------------------------------------------------------------- report

def analyse(log, variants, adapter_ms, lens_tau, fnum, focal, booster, plot=None, quiet=False):
    reads = log.readings
    if len(reads) < 20:
        raise SystemExit("too few readings in the log")
    n_f, f_mm, b = lens_params(log, fnum, focal, booster)
    hd = half_dof(n_f, f_mm, b)
    s = log.setup
    fmap = P.FocusMap(s["marks"])
    if s.get("anchor") and s.get("closest"):
        fmap = fmap.anchored_near(s["closest"])
    truth = reference_truth(reads)
    bt = _median([r["bt_ms"] for r in reads], 55.0) / 2000.0
    adapter = adapter_ms / 1000.0
    t0, t1 = reads[0]["t"], reads[-1]["t"] + 0.5
    start = next((r["lens_focus"] for r in reads if r["lens_focus"] is not None), reads[0]["commanded"] or 0.5)
    results = []

    rec_lens = lens_track(recorded_commands(log), t0, t1, start, bt, adapter, lens_tau)
    m = score(log, rec_lens, t0, truth, fmap, hd)
    m["commands_per_s"] = len(recorded_commands(log)) / max(m["af_s"], 1e-6)
    results.append(("recorded (as it ran)", m, rec_lens))

    mirror = None
    replayable = s.get("new_engine", True) and not any(r["engine"] == "classic" for r in reads)
    notes = []
    if replayable and len(s["marks"]) >= 2:
        cmds, commanded, notes = replay(log)
        mirror = mirror_check(log, commanded)
        lens = lens_track(cmds, t0, t1, start, bt, adapter, lens_tau)
        m = score(log, lens, t0, truth, fmap, hd)
        m["commands_per_s"] = len(cmds) / max(m["af_s"], 1e-6)
        results.append(("replay, same settings", m, lens))
        for label, ov, eov in variants:
            cmds, _, _ = replay(log, ov, eov)
            lens = lens_track(cmds, t0, t1, start, bt, adapter, lens_tau)
            m = score(log, lens, t0, truth, fmap, hd)
            m["commands_per_s"] = len(cmds) / max(m["af_s"], 1e-6)
            results.append((label, m, lens))

    if not quiet:
        print(f"log: {os.path.basename(log.path)}  ({s.get('app', 'app ?')})")
        print(f"preset: {s.get('preset', '?')} | lens: {s.get('lens', '?')} | mode: {s.get('mode', '?')}, "
              f"person: {s.get('person', '?')}")
        print(f"settings: smoothing {s.get('smoothing')} s, max speed {s.get('max_speed')}/s, dead zone "
              f"{s.get('dead_zone')}, shallow {s.get('shallow')}, closest {s.get('closest')} (anchor {s.get('anchor')})")
        print(f"marks: " + ", ".join(f"{d:.2f} m -> {f:.3f}" for d, f in sorted(s['marks'])))
        print(f"depth of field: lens f/{n_f:g}, {f_mm:g} mm, booster {b:g}x -> +/- {hd:.3f} D "
              f"(+/- {hd * 1.5 ** 2 * 100:.0f} cm at 1.5 m, +/- {hd * 0.9 ** 2 * 100:.0f} cm at 0.9 m)")
        print(f"delays: detection {_median([r['detect_ms'] for r in reads], 0):.0f} ms + hand-off "
              f"{_median([r['handoff_ms'] for r in reads], 0):.0f} ms (logged), Bluetooth one-way {bt * 1000:.0f} ms "
              f"(half the logged round trip), adapter {adapter_ms:.0f} ms and lens lag {lens_tau * 1000:.0f} ms (ASSUMED)")
        dur = reads[-1]["t"] - reads[0]["t"]
        print(f"{len(reads)} readings over {dur:.1f} s ({len(reads) / max(dur, 1e-6):.1f}/s); reference distance "
              f"known for {100 * len(truth) / len(reads):.0f}% of readings")
        for w in log.warnings:
            print("WARNING:", w)
        for n_ in notes:
            print("note:", n_)
        if mirror:
            good = mirror["p95"] <= 0.01
            print(f"mirror check: replayed commands vs recorded, median {mirror['median']:.4f}, 95% {mirror['p95']:.4f}, "
                  f"max {mirror['max']:.4f} ({100 * mirror['within_0.002']:.0f}% within 0.002) -> "
                  + ("OK, the replay reproduces the app" if good else
                     "MISMATCH: the replay does not reproduce this session, so comparisons below are not reliable"))
        elif replayable:
            print("mirror check: no AF-on rows to compare")
        print()
        print(f"{'':28s}{'in DOF':>8s}{'moving':>8s}{'still':>8s}{'err/DOF':>9s}{'stuck':>8s}{'hunt/10s':>10s}"
              f"{'lag':>7s}{'cmd/s':>7s}")
        for label, m, _ in results:
            def pct(v):
                return f"{100 * v:7.0f}%" if v is not None else "      —"
            print(f"{label:28s}{pct(m.get('in_dof'))}{pct(m.get('in_dof_moving'))}{pct(m.get('in_dof_still'))}"
                  f"{m.get('median_err_dof', float('nan')):9.2f}{m.get('stuck_s', 0):7.1f}s"
                  f"{(m.get('hunt_per_10s') or 0):10.3f}"
                  f"{(m.get('lag_s') or 0) * 1000:5.0f}ms{m.get('commands_per_s') or 0:7.1f}")
        rec = results[0][1]
        if rec.get("stuck"):
            print("\nstuck focus (recorded): " + ", ".join(f"{a:.1f}-{b:.1f} s" for a, b in rec["stuck"]))
        print(f"\nscored {rec.get('scored_s', 0):.1f} s of {rec.get('af_s', 0):.1f} s with AF on. TRACKING only: "
              "calibration and distance-estimate bias are invisible here; check sharpness in the camera footage.")
    if plot:
        _plot(plot, log, results, truth, fmap, hd, t0)
    return results, mirror


def _plot(path, log, results, truth, fmap, hd, t0):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    tt = sorted(truth)
    fig, ax = plt.subplots(figsize=(12, 4.5))
    segs, cur = [], []                                   # break the reference at gaps (phone saw nothing)
    for t in tt:
        if cur and t - cur[-1] > 0.25:
            segs.append(cur)
            cur = []
        cur.append(t)
    if cur:
        segs.append(cur)
    for k, seg in enumerate(segs):
        xs = [truth[t] for t in seg]
        ax.fill_between(seg, [1 / (x + hd) for x in xs], [1 / max(x - hd, 1e-3) for x in xs], color="#cfe8cf",
                        label="depth of field around the reference" if k == 0 else None)
        ax.plot(seg, [1 / x for x in xs], color="#2a7a2a", lw=1.2, label="reference distance" if k == 0 else None)
    reads = log.readings
    ax.scatter([r["t"] for r in reads if r["raw_m"]], [r["raw_m"] for r in reads if r["raw_m"]], s=3,
               color="#999", label="phone readings")
    colors = ["#1f4e9e", "#c0392b", "#8e44ad", "#d35400"]
    for (label, _, lens), c in zip(results, colors):
        g = [t0 + i * H for i in range(len(lens))]
        d = [1 / fmap.inverse_focus(L) for L in lens]
        ax.plot(g, d, color=c, lw=1.0, label=f"lens sharp at ({label})")
    for e in log.events:
        if e["kind"] == "mark" or e["status"].startswith("AF"):
            ax.axvline(e["t"], color="#bbb", lw=0.6)
            ax.text(e["t"], 0.02, e["status"], rotation=90, fontsize=7,
                    transform=ax.get_xaxis_transform(), va="bottom")
    ax.set_xlabel("seconds")
    ax.set_ylabel("distance (m)")
    ax.legend(fontsize=7, loc="upper right")
    ax.set_title(os.path.basename(log.path))
    fig.tight_layout()
    fig.savefig(path, dpi=130)
    print(f"plot: {path}")


# -------------------------------------------------------------------------------------------------- bench

def bench(manifest_path, variants, update, adapter_ms, lens_tau):
    folder = os.path.dirname(os.path.abspath(manifest_path))
    man = json.load(open(manifest_path))
    tol = {"in_dof_points": 2.0, "moving_points": 3.0, "stuck_s": 0.5, "hunt_rel": 0.25}
    tol.update(man.get("tolerance", {}))
    base_path = os.path.join(folder, "baseline.json")
    baseline = json.load(open(base_path)) if os.path.exists(base_path) else {}
    label, ov, eov = variants[0] if variants else ("current engine, logged settings", {}, {})
    print(f"bench: {label}")
    print(f"{'scene':26s}{'set':>8s}{'in DOF':>16s}{'moving':>16s}{'stuck':>14s}{'hunt/10s':>18s}")
    new, regress, groups = {}, [], {"tuning": [], "holdout": []}
    for sc in man.get("scenes", []):
        log = Log(os.path.join(folder, sc["file"]))
        var = [(label, ov, eov)] if variants else []
        res, mirror = analyse(log, var, adapter_ms, lens_tau, sc.get("fnum"), sc.get("focal"), sc.get("booster"),
                              quiet=True)
        m = res[-1][1]
        name = sc.get("name", sc["file"])
        keep = {k: m.get(k) for k in ("in_dof", "in_dof_moving", "stuck_s", "hunt_per_10s")}
        new[name] = keep
        groups["holdout" if sc.get("holdout") else "tuning"].append(keep)
        b = baseline.get(name)
        flags = []
        if b:
            if keep["in_dof"] is not None and b.get("in_dof") is not None and \
                    100 * (b["in_dof"] - keep["in_dof"]) > tol["in_dof_points"]:
                flags.append("in DOF")
            if keep["in_dof_moving"] is not None and b.get("in_dof_moving") is not None and \
                    100 * (b["in_dof_moving"] - keep["in_dof_moving"]) > tol["moving_points"]:
                flags.append("moving")
            if (keep["stuck_s"] or 0) - (b.get("stuck_s") or 0) > tol["stuck_s"]:
                flags.append("stuck")
            if b.get("hunt_per_10s") and keep["hunt_per_10s"] and \
                    keep["hunt_per_10s"] > b["hunt_per_10s"] * (1 + tol["hunt_rel"]) + 1e-4:
                flags.append("hunting")
        if mirror and mirror["p95"] > 0.01:
            flags.append("mirror mismatch")
        if flags:
            regress.append((name, flags))

        def cell(k, scale=100, unit="%"):
            v, bv = keep.get(k), (b or {}).get(k)
            if v is None:
                return f"{'—':>16s}"
            s_ = f"{v * scale:.0f}{unit}" if unit == "%" else f"{v:.3f}"
            if bv is not None:
                s_ = (f"{bv * scale:.0f}->" if unit == "%" else f"{bv:.3f}->") + s_
            return f"{s_:>16s}"
        print(f"{name[:26]:26s}{('holdout' if sc.get('holdout') else 'tune'):>8s}{cell('in_dof')}"
              f"{cell('in_dof_moving')}{(keep['stuck_s'] or 0):12.1f} s{cell('hunt_per_10s', 1, '')}"
              + ("   <- " + ", ".join(flags) if flags else ""))
    for g, ms in groups.items():
        v = [m["in_dof"] for m in ms if m["in_dof"] is not None]
        if v:
            print(f"{g} average in DOF: {100 * sum(v) / len(v):.1f}% ({len(v)} scenes)")
    if update:
        json.dump(new, open(base_path, "w"), indent=1)
        print(f"baseline written: {base_path}")
        return 0
    if regress:
        print("REGRESSIONS: " + "; ".join(f"{n} ({', '.join(f)})" for n, f in regress))
        return 1
    print("no regressions" if baseline else "no baseline yet: run with --update-baseline to create one")
    return 0


# ---------------------------------------------------------------------------------------------------- cli

def parse_try(spec):
    ov, eov = {}, {}
    for part in spec.split(","):
        if not part.strip():
            continue
        k, v = part.split("=", 1)
        k = k.strip()
        if k.startswith("engine."):
            name = k[len("engine."):]
            eov[name] = (v.lower() in ("1", "true", "yes")) if name == "fadeLeadWithMotion" else float(v)
        else:
            ov[k] = v
    return (spec, ov, eov)


def main(argv):
    if argv and argv[0] == "bench":
        ap = argparse.ArgumentParser(prog="replay.py bench")
        ap.add_argument("manifest")
        ap.add_argument("--try", dest="tries", action="append", default=[])
        ap.add_argument("--update-baseline", action="store_true")
        ap.add_argument("--adapter-ms", type=float, default=30.0)
        ap.add_argument("--lens-tau", type=float, default=0.10)
        a = ap.parse_args(argv[1:])
        return bench(a.manifest, [parse_try(t) for t in a.tries][:1], a.update_baseline, a.adapter_ms, a.lens_tau)
    ap = argparse.ArgumentParser(prog="replay.py")
    ap.add_argument("log")
    ap.add_argument("--try", dest="tries", action="append", default=[],
                    help="settings to compare, e.g. settle=0.25,prediction_ms=180 or engine.v0=0.02")
    ap.add_argument("--fnum", type=float, help="LENS f-number (not the boosted value the camera shows)")
    ap.add_argument("--focal", type=float)
    ap.add_argument("--booster", type=float)
    ap.add_argument("--adapter-ms", type=float, default=30.0, help="assumed adapter delay (until measured)")
    ap.add_argument("--lens-tau", type=float, default=0.10, help="assumed lens motor time constant, s")
    ap.add_argument("--plot")
    a = ap.parse_args(argv)
    analyse(Log(a.log), [parse_try(t) for t in a.tries], a.adapter_ms, a.lens_tau, a.fnum, a.focal, a.booster,
            plot=a.plot)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
