#!/usr/bin/env python3
"""Self-test for the flight-log replay, on synthetic logs where the TRUE distance is known.

    python3 -I tools/replay/selftest.py            # run the checks
    python3 -I tools/replay/selftest.py --swift    # also regenerate BMPCCAutofocusTests/ReplayMirrorTests.swift

Checks:
  1. The port (pipeline.py) matches the reference model the app was ported from (tools/simulation/enginesim.py).
  2. A synthetic session written in the app's exact log format replays to the same commands (mirror check),
     even though the log rounds its numbers.
  3. The after-the-fact reference distance is close to the true distance (well inside the depth of field).
  4. Scores against the reference distance agree with scores against the true distance.
  5. Slower settings score worse while moving; a crippled setting is caught by the bench as a regression.
  6. Stuck focus (the 30 Nov kitchen pattern) is detected in a recorded session.
"""
import json, math, os, random, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "tools", "simulation"))
import pipeline as P                                   # noqa: E402
import replay as R                                     # noqa: E402
import enginesim as E                                  # noqa: E402

FAILS = []


def check(name, ok, info=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  ({info})" if info else ""))
    if not ok:
        FAILS.append(name)


# The logged setup: Sigma at 25 mm on the booster, Shallow on, the user's speed and smoothing.
MARKS = [(0.7, 0.464), (0.9, 0.528), (1.2, 0.583), (1.5, 0.617), (2.5, 0.670)]
SETUP = dict(smoothing=0.15, predictive=True, shallow={"enabled": True, "settle": 0.30, "prediction_ms": 150.0,
                                                        "fade": True},
             closest=0.28, anchor=False, max_speed=2.85, dead_zone=0.004)
ADAPTER, LENS_TAU = 0.030, 0.10


def header_lines(setup, marks, preset="25 mm Sigma", lens=".7x Sigma DC 18-35/1.7 HSM"):
    sh = setup["shallow"]
    shallow = ("on=%s settle=%.2f prediction=%.0fms fade=%s" % ("yes" if sh["enabled"] else "no", sh["settle"],
               sh["prediction_ms"], "yes" if sh["fade"] else "no")) if sh else "off"
    closest = ("%.2f m" % setup["closest"]) if setup["closest"] else "not set"
    lo, hi = P.safe_focus_range(P.FocusMap(marks), setup["anchor"])
    return [
        "BMPCC Autofocus flight log",
        "started: 2026-12-01T12:00:00Z",
        "app: synthetic (selftest)",
        "phone: iPhone14,7, LiDAR: false",
        f"preset: {preset}, focal: 25 mm, lens reported: {lens}",
        "mode: face, person: adult, width: 15.0 cm",
        "offset: 2.0 cm, smoothing: %.2f s, max speed: %.2f/s, dead zone: %.4f" % (
            setup["smoothing"], setup["max_speed"], setup["dead_zone"]),
        "predictive: %s, new engine: true, camera motion: false, auto-sync: false" % str(setup["predictive"]).lower(),
        "shallow: " + shallow,
        "closest focus: %s, anchor: %s" % (closest, str(setup["anchor"]).lower()),
        "safe focus range: %.3f-%.3f" % (lo, hi),
        "marks (face): " + "; ".join("%.3f m -> %.4f" % (d, f) for d, f in sorted(marks)),
        "columns: times in ms on the frame clock; raw_m includes the offset; focus values 0-1",
    ]


def fmt(v, d):
    return "" if v is None else ("%." + str(d) + "f") % v


def synth(name, T, dist, seed, occl=(), lowconf=(), held=(), af_on=0.8, noise=1.0, outlier_p=0.025,
          setup=SETUP, marks=MARKS):
    """Simulate the app on a known path and write its flight log. Returns (csv path, {t: true 1/d})."""
    rng = random.Random(seed)
    pipe = P.Pipeline(marks, setup["smoothing"], setup["predictive"], setup["shallow"], setup["closest"],
                      setup["anchor"], setup["max_speed"], setup["dead_zone"])
    fmap = P.FocusMap(marks)
    lens = fmap.focus(1.0 / dist(0.0))
    pending, target = [], lens
    lines = ["# " + h for h in header_lines(setup, marks)]
    lines.append("t_s,kind,detect_ms,handoff_ms,raw_m,conf,via_body,lost,engine,smoothed_m,target_m,speed_mps,"
                 "tau_s,map_focus,commanded,sent,af,lens_focus,lens_dist_m,bt_ms,status")
    truth, t, sim_t, held_value = {}, 0.0, 0.0, None
    lines.append('0.0000,event,,,,,0,0,,,,,,,,0,0,,,,"recording started"')
    while t <= T:
        while sim_t < t:                                  # lens plant up to now
            while pending and pending[0][0] <= sim_t:
                target = pending.pop(0)[1]
            lens += (target - lens) * (1.0 - math.exp(-R.H / LENS_TAU))
            sim_t += R.H
        d = dist(t)
        truth[round(t, 4)] = 1.0 / d
        raw, conf = None, 0.0
        if not any(a <= t <= b for a, b in occl):
            z, conf = E.measure(rng, d, noise, outlier_p)
            raw = 1.0 / z
            if any(a <= t <= b for a, b in lowconf):
                conf = 0.33
        af = t >= af_on
        det, hand, bt = max(20.0, rng.gauss(62, 8)), max(1.0, rng.gauss(4.5, 1.0)), max(30.0, rng.gauss(55, 6))
        pipe.set_af(af)
        sent = pipe.reading(t, raw, conf, False, lens)
        hold = any(a <= t <= b for a, b in held)          # the old app's stuck focus, for check 6
        if hold:
            if held_value is None:
                held_value = pipe.commanded
            sent, commanded = None, held_value
        else:
            held_value, commanded = None, pipe.commanded
        if sent is not None:
            pending.append((t + (det + hand) / 1000.0 + bt / 2000.0 + ADAPTER, sent))
        lines.append(",".join([fmt(t, 4), "reading", fmt(det, 1), fmt(hand, 1), fmt(raw, 4), fmt(conf, 3), "0", "0",
                               "tracking", "", "", "", "", "", fmt(commanded, 5), "1" if sent is not None else "0",
                               "1" if af else "0", fmt(lens, 5), "", fmt(bt, 1), '"Following face"']))
        step = 0.05 if rng.random() > 0.08 else 0.10      # detection sometimes skips a beat (hot phone)
        t = round(t + step, 4)
    path = os.path.join(TMP, name + ".csv")
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")
    return path, truth


def ramp(d0, d1, t0, t1):
    return lambda t: d0 if t <= t0 else d1 if t >= t1 else d0 + (d1 - d0) * (t - t0) / (t1 - t0)


def scenes():
    return {
        "walk_in_stop": dict(T=9.0, dist=ramp(2.4, 1.1, 1.5, 3.1), seed=1),
        "walk_out": dict(T=9.0, dist=ramp(0.9, 2.5, 1.5, 3.5), seed=2),
        "still_1.5": dict(T=9.0, dist=lambda t: 1.5, seed=3),
        "occluded_walk": dict(T=9.0, dist=ramp(2.4, 1.0, 1.5, 4.5), seed=4, occl=((2.6, 3.3),)),
        "turned_face": dict(T=9.0, dist=ramp(1.2, 1.8, 2.0, 5.0), seed=5, lowconf=((2.0, 5.0),)),
    }


# --------------------------------------------------------------------------------------------------- checks

def check_port():
    rng = random.Random(7)
    for tau in (0.15, 0.25):
        a = P.FocusEngine(P.EngineParams(tau=tau, stillTau=max(0.5, tau), lead=0.10))
        b = E.Engine(E.Params(tau=tau, still_tau=max(0.5, tau), v0=0.025, lead=0.10, noise_ref=0.0))
        worst, t = 0.0, 0.0
        for i in range(600):
            t += rng.uniform(0.03, 0.09)
            z = None if rng.random() < 0.1 else 1.0 / (1.5 + 0.8 * math.sin(t) + rng.gauss(0, 0.05))
            c = rng.uniform(0.2, 1.0)
            oa, ob = a.update(t, z, c, 0.4), b.update(t, z, c, 0.4)
            if oa and ob:
                worst = max(worst, abs(oa.smoothed - ob[0]), abs(oa.target - ob[1]))
        check(f"port engine = reference model (tau {tau})", worst < 1e-12, f"max diff {worst:.1e}")
    da, db = P.FocusDriver(0.5), E.Driver(0.5, accel_time=0.0)
    worst = 0.0
    for i in range(500):
        tgt = 0.5 + 0.3 * math.sin(i * 0.05) + rng.gauss(0, 0.002)
        worst = max(worst, abs(da.step(tgt, 0.05, 1.2, 0.004) - db.step(tgt, 0.05, 1.2, 0.004)))
    check("port driver = reference model", worst < 1e-12, f"max diff {worst:.1e}")
    pm, em = P.FocusMap(MARKS), E.Map(MARKS, "pchip", "margin", 0.25)
    worst = max(abs(pm.focus(x) - em.focus(x)) for x in [0.2 + 0.01 * i for i in range(200)])
    check("port focus curve = reference model", worst < 1e-9, f"max diff {worst:.1e}")
    inv = max(abs(pm.inverse_focus(pm.focus(x)) - x) for x in [0.45 + 0.01 * i for i in range(95)])
    check("inverse of the focus curve round-trips", inv < 1e-6, f"max diff {inv:.1e}")


def check_scenes():
    hd = R.half_dof(2.0, 25.0, 0.71)
    results = {}
    for name, sc in scenes().items():
        path, truth = synth(name, **sc)
        log = R.Log(path)
        res, mirror = R.analyse(log, [("slower", {"settle": "0.5", "prediction_ms": "0"}, {})], ADAPTER * 1000,
                                LENS_TAU, None, None, None, quiet=True)
        check(f"{name}: log parses with no warnings", not log.warnings, "; ".join(log.warnings))
        check(f"{name}: mirror check (replay reproduces the app)", mirror and mirror["p95"] <= 0.002,
              f"median {mirror['median']:.5f}, 95% {mirror['p95']:.5f}, max {mirror['max']:.5f}" if mirror else "none")
        ref = R.reference_truth(log.readings)
        errs = [abs(ref[t] - truth[round(t, 4)]) for t in ref if round(t, 4) in truth]
        rms = math.sqrt(sum(e * e for e in errs) / len(errs))
        check(f"{name}: reference distance close to the truth", rms < 0.25 * hd,
              f"rms {rms:.4f} D = {rms / hd:.0%} of half DOF; known for {len(ref)}/{len(log.readings)} readings")
        reads = log.readings
        t0 = reads[0]["t"]
        fmap = P.FocusMap(MARKS)
        rec_lens = res[0][2]
        # Same instants for both: the replay can only score where the phone saw the subject (gaps are reported
        # separately as "not scored"), so compare like with like.
        true_truth = {t: truth[round(t, 4)] for t in ref if round(t, 4) in truth}
        m_ref = R.score(log, rec_lens, t0, ref, fmap, hd)
        m_true = R.score(log, rec_lens, t0, true_truth, fmap, hd)
        d = abs(m_ref["in_dof"] - m_true["in_dof"])
        check(f"{name}: score vs reference agrees with score vs truth", d <= 0.04,
              f"{m_ref['in_dof']:.1%} vs {m_true['in_dof']:.1%}")
        results[name] = (res, path)
    return results


def check_variants(results):
    res = results["walk_in_stop"][0]
    same, slow = res[1][1], res[2][1]
    check("slower settings lag more behind a walking subject",
          (slow["lag_s"] or 0) > (same["lag_s"] or 0) + 0.1,
          f"lag {same['lag_s'] * 1000:.0f} ms vs slower {slow['lag_s'] * 1000:.0f} ms")
    check("slower settings are further off overall (walk in)", slow["median_err_dof"] > same["median_err_dof"],
          f"median error {same['median_err_dof']:.2f} vs {slow['median_err_dof']:.2f} of the depth of field")
    still = results["still_1.5"][0][1][1]
    check("still subject: in focus nearly all the time", still["in_dof"] > 0.95, f"{still['in_dof']:.1%}")


def check_stuck():
    path, _ = synth("stuck_kitchen", T=9.0, dist=ramp(1.0, 1.6, 2.0, 6.0), seed=9, held=((2.0, 6.5),))
    res, _ = R.analyse(R.Log(path), [], ADAPTER * 1000, LENS_TAU, None, None, None, quiet=True)
    rec, rep = res[0][1], res[1][1]
    check("stuck focus detected in the recorded session", rec["stuck_s"] >= 1.0,
          f"recorded {rec['stuck_s']:.1f} s stuck, replay {rep['stuck_s']:.1f} s")
    check("replay of the same readings is not stuck", rep["stuck_s"] < rec["stuck_s"])


def check_bench(results):
    folder = os.path.join(TMP, "bench")
    os.makedirs(folder, exist_ok=True)
    scenes_ = []
    for i, name in enumerate(("walk_in_stop", "walk_out", "occluded_walk")):
        shutil.copy(results[name][1], os.path.join(folder, name + ".csv"))
        scenes_.append({"file": name + ".csv", "name": name, "holdout": i == 2, "fnum": 2.0, "focal": 25,
                        "booster": 0.71})
    man = os.path.join(folder, "manifest.json")
    json.dump({"scenes": scenes_}, open(man, "w"))
    tool = os.path.join(HERE, "replay.py")
    run = lambda *a: subprocess.run([sys.executable, "-I", tool, "bench", man, *a], capture_output=True, text=True)
    r1 = run("--update-baseline")
    r2 = run()
    r3 = run("--try", "max_speed=0.15")
    check("bench: baseline written", r1.returncode == 0 and os.path.exists(os.path.join(folder, "baseline.json")),
          r1.stderr.strip()[-200:])
    check("bench: unchanged engine passes", r2.returncode == 0 and "no regressions" in r2.stdout,
          r2.stdout.strip().splitlines()[-1] if r2.stdout.strip() else r2.stderr[-200:])
    check("bench: crippled setting flagged as a regression", r3.returncode == 1 and "REGRESSIONS" in r3.stdout,
          r3.stdout.strip().splitlines()[-1] if r3.stdout.strip() else r3.stderr[-200:])


# ------------------------------------------------------------------------------------------- Swift fixture

FIX_MARKS = [(0.7, 0.40), (0.9, 0.53), (1.2, 0.60), (1.5, 0.64), (2.5, 0.68)]
FIX_CONFIGS = {
    "shallowNoAnchor": dict(smoothing=0.15, predictive=True,
                            shallow={"enabled": True, "settle": 0.30, "prediction_ms": 150.0, "fade": True},
                            closest=0.28, anchor=False, max_speed=2.85, dead_zone=0.004),
    "standardAnchor": dict(smoothing=0.25, predictive=True, shallow=None, closest=0.28, anchor=True,
                           max_speed=0.8, dead_zone=0.004),
}


def fixture_rows():
    """A 16 s session that exercises every branch of the wiring (rounded the way the log rounds)."""
    rng = random.Random(42)

    def dist(t):
        if t < 1.0: return 2.4
        if t < 3.0: return 2.4 - 0.7 * (t - 1.0)
        if t < 4.8: return 1.0
        if t < 7.0: return 1.0 - 0.25 * (t - 4.8)
        if t < 8.0: return 0.45
        if t < 10.0: return 0.45 + 0.775 * (t - 8.0)
        return 1.6
    rows, t = [], 0.0
    while t <= 16.0:
        d = dist(t)
        occluded = 4.0 <= t <= 4.8 or 10.0 <= t < 12.5
        raw, conf = None, 0.0
        if not occluded:
            z, conf = E.measure(rng, d, 1.0, 0.04)
            raw = round(1.0 / z, 4)
            conf = round(0.25 if 7.0 <= t < 8.0 else conf, 3)
        lost = abs(t - 12.5) < 1e-9
        af = 1.0 <= t < 14.0 or t >= 15.0
        lens = 0.45 if t < 1.0 else None
        rows.append((round(t, 4), raw, conf, lost, af, lens))
        t = round(t + 0.05, 4)
    return rows


def expected(rows, cfg):
    pipe = P.Pipeline(FIX_MARKS, cfg["smoothing"], cfg["predictive"], cfg["shallow"], cfg["closest"],
                      cfg["anchor"], cfg["max_speed"], cfg["dead_zone"])
    out = []
    for t, raw, conf, lost, af, lens in rows:
        pipe.set_af(af)
        sent = pipe.reading(t, raw, conf, lost, lens if lens is not None else 0.45)
        out.append((pipe.commanded, sent is not None))
    return out


def write_swift(path):
    rows = fixture_rows()
    exp = {k: expected(rows, c) for k, c in FIX_CONFIGS.items()}
    sends = {k: sum(s for _, s in v) for k, v in exp.items()}
    lines = []
    for i, (t, raw, conf, lost, af, lens) in enumerate(rows):
        a, b = exp["shallowNoAnchor"][i], exp["standardAnchor"][i]
        lines.append("%s,%s,%s,%d,%d,%.17g,%d,%.17g,%d" % (
            repr(t), "" if raw is None else repr(raw), repr(conf), lost, af, a[0], a[1], b[0], b[1]))
    marks = ", ".join("(%r, %r)" % m for m in FIX_MARKS)
    swift = f'''import XCTest
@testable import BMPCCAutofocus

// GENERATED by tools/replay/selftest.py --swift. Do not edit by hand: change the generator and regenerate.
//
// The flight-log replay tool (tools/replay) scores real sessions with a Python port of the focus pipeline.
// This test feeds a 16 s session through the REAL Swift engine, driver and calibration curve, wired exactly as
// FocusController.ingestEngine wires them, and checks that every focus command matches the Python port to within
// 1e-6. If it fails, the app and the replay tool have drifted apart: fix pipeline.py (or the wiring here, if
// ingestEngine changed), then regenerate this file. The session covers: AF off then on (snap), walking in,
// standing, a gap with no readings, coming nearer than the nearest mark (prediction off, safe-range clamp),
// low-confidence readings, a long gap (lost), the tracker's lost flag (engine reset), AF off and on again.

final class ReplayMirrorTests: XCTestCase {{
    private static let marks: [(Double, Double)] = [{marks}]

    /// t, raw distance incl. offset (blank = none), confidence, lost, AF on,
    /// then expected (commanded, sent) for "shallowNoAnchor" and for "standardAnchor".
    private static let fixture = """
{chr(10).join(lines)}
"""

    private struct Row {{
        let t: Double; let raw: Double?; let conf: Double; let lost: Bool; let af: Bool
        let expA: Double; let sentA: Bool; let expB: Double; let sentB: Bool
    }}

    private static func rows() -> [Row] {{
        fixture.split(separator: "\\n").map {{ line -> Row in
            let c = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            return Row(t: Double(c[0])!, raw: Double(c[1]), conf: Double(c[2])!, lost: c[3] == "1", af: c[4] == "1",
                       expA: Double(c[5])!, sentA: c[6] == "1", expB: Double(c[7])!, sentB: c[8] == "1")
        }}
    }}

    /// FocusController.ingestEngine without the UI (keep in step with it and with tools/replay/pipeline.py).
    private struct MirrorPipeline {{
        var marks = FocusMap()
        let smoothing: Double, predictive: Bool, shallow: ShallowFocusSettings?, closest: Double?, anchor: Bool
        let maxSpeed: Double, deadZone: Double
        var engine = FocusEngine(params: EngineParams())
        var driver = FocusDriver(start: 0.5)
        var commanded = 0.5, lastSent = -1.0
        var lastT: Double?
        var af = false, snap = false

        init(smoothing: Double, predictive: Bool, shallow: ShallowFocusSettings?, closest: Double?, anchor: Bool,
             maxSpeed: Double, deadZone: Double) {{
            self.smoothing = smoothing; self.predictive = predictive; self.shallow = shallow
            self.closest = closest; self.anchor = anchor; self.maxSpeed = maxSpeed; self.deadZone = deadZone
            for (d, f) in ReplayMirrorTests.marks {{ marks.add(distance: d, focus: f) }}
            engine = FocusEngine(params: params)
        }}

        var params: EngineParams {{
            FocusController.engineParams(smoothing: smoothing, predictive: predictive, shallow: shallow,
                                         closest: anchor ? closest : nil)
        }}

        var focusingMap: FocusMap {{
            guard anchor, let c = closest else {{ return marks }}
            return marks.anchoredNear(at: c)
        }}

        mutating func setAF(_ on: Bool) {{
            if on && !af {{ snap = true }}
            af = on
        }}

        mutating func reading(t: Double, raw: Double?, conf: Double, lost: Bool, lens: Double) -> Bool {{
            if lost {{ engine.reset() }}
            let dt = min(max(t - (lastT ?? t), 0.001), 0.25)
            lastT = t
            let z: Double? = raw.map {{ 1.0 / max(0.15, $0) }}
            engine.params = params
            let map = focusingMap
            let slope = engine.ready ? map.slope(atInverse: engine.x) : 0.5
            guard let out = engine.update(time: t, z: z, confidence: conf, slope: slope, egoRate: 0) else {{ return false }}
            let outside = map.isUsable ? map.outsideFraction(forInverse: out.smoothed) : 0
            engine.predictionEnabled = outside == 0
            guard af, let mapTarget = map.focus(forInverseDistance: out.target) else {{ return false }}
            let range = FocusController.safeFocusRange(marks: marks, anchorOn: anchor)
            let target = min(max(mapTarget, range.lowerBound), range.upperBound)
            if snap {{
                snap = false
                driver.jump(to: lens)
                commanded = driver.command
            }}
            if out.state == .lost {{ return false }}
            commanded = driver.step(target: target, dt: dt, maxSpeed: maxSpeed, deadZone: deadZone)
            if abs(commanded - lastSent) >= 0.0015 {{
                lastSent = commanded
                return true
            }}
            return false
        }}
    }}

    private func run(_ p: MirrorPipeline, expected: (Row) -> (Double, Bool), label: String) {{
        var p = p
        var worst = 0.0, sends = 0
        for (i, r) in Self.rows().enumerated() {{
            p.setAF(r.af)
            let sent = p.reading(t: r.t, raw: r.raw, conf: r.conf, lost: r.lost, lens: 0.45)
            let (want, wantSent) = expected(r)
            worst = max(worst, abs(p.commanded - want))
            if sent {{ sends += 1 }}
            if abs(p.commanded - want) > 1e-6 || sent != wantSent {{
                XCTFail("\\(label): row \\(i) (t = \\(r.t) s): Swift \\(p.commanded) sent=\\(sent), replay port \\(want) sent=\\(wantSent)")
                return
            }}
        }}
        XCTAssertGreaterThan(sends, 10, "\\(label): the fixture should make the lens move")
        XCTAssertLessThan(worst, 1e-6)
    }}

    func testShallowModeMatchesReplayPort() {{
        var s = ShallowFocusSettings()
        s.enabled = true; s.settle = 0.30; s.predictionMs = 150; s.fadePredictionWhenSlowing = true
        run(MirrorPipeline(smoothing: 0.15, predictive: true, shallow: s, closest: 0.28, anchor: false,
                           maxSpeed: 2.85, deadZone: 0.004), expected: {{ ($0.expA, $0.sentA) }}, label: "shallowNoAnchor")
    }}

    func testStandardModeWithAnchorMatchesReplayPort() {{
        run(MirrorPipeline(smoothing: 0.25, predictive: true, shallow: nil, closest: 0.28, anchor: true,
                           maxSpeed: 0.8, deadZone: 0.004), expected: {{ ($0.expB, $0.sentB) }}, label: "standardAnchor")
    }}
}}
'''
    with open(path, "w") as f:
        f.write(swift)
    print(f"wrote {os.path.relpath(path, ROOT)}: {len(rows)} rows, sends {sends}")
    return rows, exp


def check_fixture():
    rows = fixture_rows()
    exp = {k: expected(rows, c) for k, c in FIX_CONFIGS.items()}
    for k, v in exp.items():
        n = sum(s for _, s in v)
        check(f"fixture '{k}' moves the lens", n > 10, f"{n} commands")
    # The near approach must hit the safe-range clamp in the no-anchor config.
    lo, _ = P.safe_focus_range(P.FocusMap(FIX_MARKS), False)
    near = [c for (c, _), r in zip(exp["shallowNoAnchor"], rows) if 6.0 <= r[0] <= 8.0]
    check("fixture reaches the safe-range clamp", min(near) <= lo + 1e-9, f"min {min(near):.4f}, clamp {lo:.4f}")


if __name__ == "__main__":
    TMP = tempfile.mkdtemp(prefix="replay-selftest-", dir=os.environ.get("SELFTEST_TMP"))
    check_port()
    res = check_scenes()
    check_variants(res)
    check_stuck()
    check_bench(res)
    check_fixture()
    if "--swift" in sys.argv:
        write_swift(os.path.join(ROOT, "BMPCCAutofocusTests", "ReplayMirrorTests.swift"))
    shutil.rmtree(TMP, ignore_errors=True)
    print(f"\n{len(FAILS)} failure(s)" + (": " + ", ".join(FAILS) if FAILS else ""))
    sys.exit(1 if FAILS else 0)
