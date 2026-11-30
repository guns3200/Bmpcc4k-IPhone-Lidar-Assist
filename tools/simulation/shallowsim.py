"""Shallow Focus Mode study (SIMULATION ONLY).

HARDWARE (corrected 29 Nov 2026):
  Profile 1  Panasonic Lumix 7-14mm f/4, native MFT, no Speed Booster. Max aperture f/4. Standard mode.
  Profile 2  Sigma 18-35mm f/1.8 Art (EF) + Metabones 0.71x Speed Booster. Physical max f/1.8.
             Shallow Focus Mode primary target f/2.0. Stress test: f/1.8 (wide open); f/1.4 is not physically
             possible on this lens. Field test focal length: 25 mm.

Question: at f/2.0 on the Sigma, which engine settings keep the subject inside the depth of field most of the
time while they walk toward and away from the camera, without making a still subject hunt?

Depth of field is measured in diopters (1/m), where it is nearly constant with distance:
    half DOF ~= N_eff * c / f_eff^2  (c = 0.015 mm circle of confusion for this sensor)
    With the 0.71x booster: f_eff = 0.71 f and N_eff = 0.71 N, so half DOF = N * c / (0.71 * f^2).
    Sigma 25 mm, lens f/2.0  -> +/- 0.068 D (about +/- 15 cm at 1.5 m)
    Sigma 25 mm, lens f/1.8  -> +/- 0.061 D
    Panasonic 14 mm, f/4     -> +/- 0.306 D (very deep)
"f/2.0" can mean the lens setting or the boosted value the camera may display (lens ~f/2.8); both are run.
The lens is "in focus" when the distance it is focused at is within that band of the subject's true distance.
"""
import math, random, sys
import enginesim as E
from enginesim import Engine, Params, Map, Driver, clamp, f_true, Scenario, ramp, stop_at

C = 0.015e-3
def half_dof(n_lens, focal_mm=25.0, booster=0.71):
    """Half depth of field in diopters for the LENS f-number n_lens."""
    f_eff, n_eff = focal_mm * 1e-3 * booster, n_lens * booster
    return n_eff * C / f_eff ** 2

class ShallowEngine(Engine):
    """The frozen engine plus one option: prediction fades as the subject slows (lead * (1 - stillness)),
    so a sudden stop does not carry focus past the subject."""
    def __init__(self, p, gate_lead_by_motion=False):
        super().__init__(p); self.gate = gate_lead_by_motion; self.still = 1.0
    def update(self, time, z, confidence, slope):
        n = len(self.trace)
        out = super().update(time, z, confidence, slope)
        if len(self.trace) > n: self.still = self.trace[-1][1]
        return self.output(time) if self.gate else out
    def output(self, time):
        r = super().output(time)
        if r is None or not self.gate: return r
        x, tgt, c = r
        return x, x + (tgt - x) * (1.0 - self.still), c

class Ctl:
    def __init__(self, fmap, start, p, vmax, dead, gate):
        self.map, self.eng, self.drv = fmap, ShallowEngine(p, gate), Driver(start, 0.0)
        self.vmax, self.dead, self.last_x, self.pt = vmax, dead, None, None
    def tick(self, t, z, conf):
        slope = self.map.slope(self.last_x) if self.last_x else 0.5
        out = self.eng.update(t, z, conf, slope)
        if out is None: return self.drv.cmd
        self.last_x = out[0]
        dt = clamp(t - (self.pt if self.pt is not None else t), 0.001, 0.25); self.pt = t
        if self.eng.state == "lost": return self.drv.cmd
        return self.drv.step(self.map.focus(out[1]), dt, self.vmax, self.dead)

def scenarios():
    S = []
    S.append(Scenario("still_0.9m", 10.0, lambda t: 0.9, stationary=((2.0, 10.0),), kind="still"))
    S.append(Scenario("still_1.5m", 10.0, lambda t: 1.5, stationary=((2.0, 10.0),), kind="still"))
    S.append(Scenario("slow_toward_1.5-0.9", 9.0, ramp(1.5, 0.9, 1.5, 4.5), stationary=((6.0, 9.0),), kind="move"))
    S.append(Scenario("walk_toward_2.6-0.9", 8.0, ramp(2.6, 0.9, 1.5, 3.2), stationary=((5.0, 8.0),), kind="move"))
    S.append(Scenario("walk_away_0.9-2.6", 8.0, ramp(0.9, 2.6, 1.5, 3.2), stationary=((5.0, 8.0),), kind="move"))
    S.append(Scenario("sudden_stop_at_1.1", 8.0, stop_at(2.4, -0.8, 1.5, 3.1), events=(3.1,), overshoot_events=(3.1,),
                      stationary=((5.0, 8.0),), kind="event"))
    S.append(Scenario("face_blocked", 9.0, ramp(2.4, 1.0, 1.5, 4.5), occlusions=((2.6, 3.2),), events=(3.2,),
                      stationary=((6.0, 9.0),), kind="event"))
    return S

PLAN = (0.9, 1.2, 1.5, 2.0, 2.6)

def run(make, n_lens, seeds=range(10), delay=0.12, focal_mm=25.0, booster=0.71):
    E.PLANT_DELAY = delay
    hd = half_dof(n_lens, focal_mm, booster)
    res = {}
    for scn in scenarios():
        acc = {"in_dof": [], "in_dof_moving": [], "hunt": [], "overshoot_cm": []}
        for sd in seeds:
            case = E.make_case(scn, sd, PLAN)
            rec = E.run_case(case, make)
            def focused_x(L): return 0.45 / max(L, 1e-3) - 0.5
            act = [(t, L, F) for t, L, F in rec if t >= 1.0]
            ok = [abs(focused_x(L) - focused_x(F)) <= hd for t, L, F in act]
            acc["in_dof"].append(sum(ok) / len(ok))
            mv = [o for (t, L, F), o in zip(act, ok) if scn.kind != "still" and 1.5 <= t <= 4.6]
            if mv: acc["in_dof_moving"].append(sum(mv) / len(mv))
            for a, b in scn.stationary[:1]:
                w = [L for t, L, F in rec if a <= t <= b]
                path = sum(abs(w[i + 1] - w[i]) for i in range(len(w) - 1)) - abs(w[-1] - w[0])
                acc["hunt"].append(path)
            for ev in scn.overshoot_events:
                d_true = scn.dist(ev + 1.0)
                after = [focused_x(L) for t, L, F in rec if ev <= t <= ev + 2.0]
                # nearest distance the focus went to past the stop point (approach -> overshoot nearer)
                d_min = 1.0 / max(after) if after else d_true
                acc["overshoot_cm"].append(max(0.0, (d_true - d_min) * 100))
        res[scn.name] = {k: (sum(v) / len(v) if v else float("nan")) for k, v in acc.items()}
    return res

USER = dict(tau=0.15, vmax=2.0, dead=0.004)   # the user's saved smoothing and max speed (current values)

def make(still_tau, v0, lead, gate, lead_cap=0.15):
    p = Params(tau=USER["tau"], still_tau=still_tau, v0=v0, lead=lead, lead_cap=lead_cap)
    return lambda c: Ctl(Map(c.marks, "pchip", "margin", 0.25), f_true(1.0 / c.scn.dist(0.0)), p, USER["vmax"], USER["dead"], gate)

CANDS = {
    "STANDARD (shipped)":            (0.50, 0.025, 0.10, False),
    "fast settle (stillTau .30)":    (0.30, 0.025, 0.10, False),
    "fast settle .20":               (0.20, 0.025, 0.10, False),
    "lead .15":                      (0.50, 0.025, 0.15, False),
    "lead .20":                      (0.50, 0.025, 0.20, False),
    "settle .30 + lead .15":         (0.30, 0.025, 0.15, False),
    "settle .30 + lead .15 + gate":  (0.30, 0.025, 0.15, True),
    "settle .25 + lead .18 + gate":  (0.25, 0.025, 0.18, True),
    "settle .30 + lead .20 + gate":  (0.30, 0.025, 0.20, True),
    "settle .25 + lead .15 + gate v0 .015": (0.25, 0.015, 0.15, True),
}

def summary(res):
    names = list(res)
    def mean(k, filt=lambda n: True):
        v = [res[n][k] for n in names if filt(n) and res[n][k] == res[n][k]]
        return sum(v) / len(v) if v else float("nan")
    return dict(in_dof=mean("in_dof"), moving=mean("in_dof_moving"),
                still_hunt=mean("hunt", lambda n: n.startswith("still")),
                overshoot=mean("overshoot_cm"))

if __name__ == "__main__":
    for n_lens, label in ((2.0, "Sigma 25 mm, lens f/2.0 PRIMARY"),
                          (1.8, "Sigma 25 mm, lens f/1.8 wide open (stress test)"),
                          (2.8, "Sigma 25 mm, lens f/2.8 (= camera may display f/2.0 with the booster)")):
        for delay in (0.12, 0.20):
            print(f"\n=== {label}, command+adapter delay {int(delay*1000)} ms (lens lag 100 ms) ===")
            print(f"{'candidate':40s}{'in DOF':>8s}{'moving':>8s}{'hunt(still)':>12s}{'stop overshoot':>15s}")
            for name, (st, v0, lead, gate) in CANDS.items():
                s = summary(run(make(st, v0, lead, gate), n_lens, delay=delay))
                print(f"{name:40s}{s['in_dof']:8.1%}{s['moving']:8.1%}{s['still_hunt']:12.4f}{s['overshoot']:12.1f} cm")

    print("\n=== Panasonic 7-14mm @ 14 mm, f/4, native (no booster), standard mode ===")
    for delay in (0.12,):
        st = summary(run(make(0.50, 0.025, 0.10, False), 4.0, delay=delay, focal_mm=14.0, booster=1.0))
        print(f"{'STANDARD':40s}{st['in_dof']:8.1%}{st['moving']:8.1%}{st['still_hunt']:12.4f}{st['overshoot']:12.1f} cm")
