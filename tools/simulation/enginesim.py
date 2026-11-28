"""Python mirror of the Swift focus engine, plus the simulation harness.

The engine classes (Params, Engine, Driver, Map) are written in a deliberately plain subset of
Python so they port line-for-line to Swift (FocusEngine.swift). The harness (scenarios, plant,
metrics) is simulation only and is not ported.

Units: x = 1 / distance in diopters (1/m). focus = lens focus value 0..1 (0 near, 1 far).
"""
import math
import random
from dataclasses import dataclass, field


def clamp(v, lo, hi):
    return lo if v < lo else hi if v > hi else v


# ----------------------------------------------------------------------------- focus map

class Map:
    """Marks (distance, focus) -> focus as a function of x = 1/d.

    interp: 'linear' (shipped) or 'pchip' (monotone cubic).
    extrap: 'linear' (shipped) or 'hold' (clamp to the end mark).
    """

    def __init__(self, marks, interp="pchip", extrap="hold", margin=0.25):
        self.margin = margin
        pts = sorted((1.0 / d, f) for d, f in marks)
        self.xs = [p[0] for p in pts]
        self.ys = [p[1] for p in pts]
        self.interp = interp
        self.extrap = extrap
        self.m = self._tangents() if len(pts) > 1 else [0.0]

    def _tangents(self):
        xs, ys, n = self.xs, self.ys, len(self.xs)
        h = [xs[i + 1] - xs[i] for i in range(n - 1)]
        d = [(ys[i + 1] - ys[i]) / h[i] for i in range(n - 1)]
        if n == 2:
            return [d[0], d[0]]
        m = [0.0] * n
        for k in range(1, n - 1):
            if d[k - 1] * d[k] <= 0:
                m[k] = 0.0
            else:
                w1 = 2 * h[k] + h[k - 1]
                w2 = h[k] + 2 * h[k - 1]
                m[k] = (w1 + w2) / (w1 / d[k - 1] + w2 / d[k])
        m[0] = d[0]
        m[-1] = d[-1]
        return m

    def in_range(self, x):
        return self.xs[0] <= x <= self.xs[-1]

    def focus(self, x):
        xs, ys, n = self.xs, self.ys, len(self.xs)
        if n == 1:
            return ys[0]
        if x <= xs[0] or x >= xs[-1]:
            if self.extrap == "hold":
                return ys[0] if x <= xs[0] else ys[-1]
            if self.extrap == "margin":
                # linear extrapolation, but only up to `margin` (fraction of distance) beyond the end marks
                x = max(xs[0] / (1.0 + self.margin), min(x, xs[-1] / (1.0 - self.margin)))
            i, j = (0, 1) if x <= xs[0] else (n - 2, n - 1)
            s = (ys[j] - ys[i]) / (xs[j] - xs[i])
            base = xs[i] if x <= xs[0] else xs[j]
            yb = ys[i] if x <= xs[0] else ys[j]
            return clamp(yb + s * (x - base), 0.0, 1.0)
        k = 0
        while k + 1 < n - 1 and xs[k + 1] < x:
            k += 1
        if self.interp == "linear":
            t = (x - xs[k]) / (xs[k + 1] - xs[k])
            return clamp(ys[k] + t * (ys[k + 1] - ys[k]), 0.0, 1.0)
        h = xs[k + 1] - xs[k]
        t = (x - xs[k]) / h
        h00 = 2 * t ** 3 - 3 * t ** 2 + 1
        h10 = t ** 3 - 2 * t ** 2 + t
        h01 = -2 * t ** 3 + 3 * t ** 2
        h11 = t ** 3 - t ** 2
        return clamp(h00 * ys[k] + h10 * h * self.m[k] + h01 * ys[k + 1] + h11 * h * self.m[k + 1], 0.0, 1.0)

    def slope(self, x):
        e = max(0.01, 0.03 * x)
        return abs(self.focus(x + e) - self.focus(max(x - e, 1e-3))) / (2 * e)


# ----------------------------------------------------------------------------- engine

@dataclass
class Params:
    tau: float = 0.15          # base smoothing time constant (the user's saved "smoothing")
    adapt: float = 0.0         # extra smoothing when still: tau_eff = tau * (1 + adapt * stillness)
    v0: float = 0.03           # focus-units per second that count as "moving" for stillness
    lead: float = 0.0          # seconds of anticipation (0 disables prediction)
    lead_cap: float = 0.15     # prediction never moves the target more than this fraction of x
    gate_rel: float = 0.35     # observations further than this fraction of x from the prediction are outliers
    reacquire: int = 3         # this many consecutive outliers means the subject really jumped
    coast_tau: float = 0.5     # velocity decay while there are no observations
    stale: float = 0.25        # prediction fades out as the last observation gets older than 0.1 s + this
    lost_after: float = 1.5    # seconds without observations before the subject counts as lost
    min_conf: float = 0.30     # observations below this confidence are ignored
    use_conf: bool = True
    use_gate: bool = True
    vel_cue_only: bool = True
    beta_scale: float = 1.0    # scales the velocity gain (lower = calmer velocity estimate)
    still_tau: float = 0.0     # when > 0: tau_eff = tau + max(still_tau - tau, 0) * stillness (seconds, absolute)
    noise_ref: float = 0.0     # when > 0: relative innovation level treated as normal noise; above it, motion cue and lead shrink


class Engine:
    def __init__(self, p):
        self.p = p
        self.ready = False
        self.x = 0.0
        self.v = 0.0
        self.t = 0.0
        self.last_obs = 0.0
        self.conf = 0.0
        self.outliers = 0
        self.nrel = 0.03
        self.state = "idle"
        self.trace = []   # (tau_eff, stillness) for every accepted observation (instrumentation)

    def update(self, time, z, confidence, slope):
        p = self.p
        if not self.ready:
            if z is None:
                return self.output(time)
            self.x, self.v, self.t, self.last_obs = z, 0.0, time, time
            self.conf = confidence
            self.ready = True
            self.state = "tracking"
            return self.output(time)

        dt = clamp(time - self.t, 1e-3, 0.5)
        self.t = time
        xp = self.x + self.v * dt
        usable = z is not None and (confidence >= p.min_conf or not p.use_conf)

        if not usable:
            self.v *= math.exp(-dt / p.coast_tau)
            self.x = max(xp, 0.02)
            self.conf = max(0.0, self.conf - dt / p.lost_after)
            self.state = "lost" if time - self.last_obs > p.lost_after else "coasting"
            return self.output(time)

        r = z - xp
        gap = time - self.last_obs
        gate = p.gate_rel * max(xp, 0.05) * (1.0 + 1.5 * min(gap, 1.0))
        if p.use_gate and abs(r) > gate:
            self.outliers += 1
            if self.outliers >= p.reacquire:
                self.x, self.v, self.outliers = z, 0.0, 0
                self.conf = confidence * 0.6
                self.last_obs = time
                self.state = "tracking"
            else:
                self.x = max(xp, 0.02)
                self.conf *= 0.9
                self.state = "coasting"
            return self.output(time)

        self.outliers = 0
        self.nrel = 0.9 * self.nrel + 0.1 * abs(r) / max(xp, 0.05)
        nf = max(1.0, self.nrel / p.noise_ref) if p.noise_ref > 0 else 1.0
        motion = abs(self.v) * slope / nf
        if not p.vel_cue_only:
            motion = max(motion, abs(r) * slope / 0.5)
        stillness = 1.0 / (1.0 + (motion / max(p.v0, 1e-6)) ** 2)
        if p.still_tau > 0:
            tau_eff = p.tau + max(p.still_tau - p.tau, 0.0) * stillness
        else:
            tau_eff = p.tau * (1.0 + p.adapt * stillness)
        w = (0.35 + 0.65 * confidence) if p.use_conf else 1.0
        a = (1.0 - math.exp(-dt / max(tau_eff, 1e-3))) * w
        b = p.beta_scale * a * a / (2.0 - a)
        self.x = max(xp + a * r, 0.02)
        self.v = clamp(self.v + b * r / dt, -2.0 * self.x - 0.5, 2.0 * self.x + 0.5)
        self.conf = 0.8 * self.conf + 0.2 * confidence
        self.last_obs = time
        self.state = "tracking"
        self.trace.append((tau_eff, stillness))
        return self.output(time)

    def output(self, time):
        """(x_smoothed, x_target_with_prediction, confidence)"""
        p = self.p
        if not self.ready:
            return None
        age = time - self.last_obs
        fresh = clamp(1.0 - (age - 0.1) / max(p.stale, 1e-3), 0.0, 1.0)
        cf = clamp((self.conf - 0.35) / 0.35, 0.0, 1.0)
        if self.outliers > 0 or self.state == "lost":
            cf = 0.0
        nf = max(1.0, self.nrel / p.noise_ref) if p.noise_ref > 0 else 1.0
        lead = p.lead * fresh * cf / nf
        dx = clamp(self.v * lead, -p.lead_cap * self.x, p.lead_cap * self.x)
        return self.x, max(self.x + dx, 0.02), self.conf


class Driver:
    """Turns a target focus into a safe, smooth command."""

    def __init__(self, start, accel_time=0.25):
        self.cmd = start
        self.vel = 0.0
        self.moving = False
        self.accel_time = accel_time

    def step(self, target, dt, vmax, dead):
        if target is None or target != target:
            return self.cmd
        e = target - self.cmd
        if self.moving or abs(e) > dead:
            self.moving = abs(e) > dead * 0.4 or abs(self.vel) > 0.05 * vmax
            if self.accel_time <= 0:
                step = vmax * dt
                self.cmd = clamp(self.cmd + clamp(e, -step, step), 0.0, 1.0)
                self.vel = clamp(e, -step, step) / dt
            else:
                accel = vmax / self.accel_time
                desired = math.copysign(min(vmax, math.sqrt(2.0 * accel * abs(e))), e)
                dv = accel * dt
                self.vel += clamp(desired - self.vel, -dv, dv)
                self.cmd = clamp(self.cmd + self.vel * dt, 0.0, 1.0)
            if abs(e) < dead * 0.4 and abs(self.vel) < 0.05 * vmax:
                self.vel = 0.0
                self.moving = False
        else:
            self.vel = 0.0
        return self.cmd


# ----------------------------------------------------------------------------- shipped replica

class Shipped:
    """The controller in the version the user is running (FocusController.ingest), reproduced."""

    def __init__(self, fmap, start, tau, vmax, dead):
        self.map, self.cmd, self.tau, self.vmax, self.dead = fmap, start, tau, vmax, dead
        self.recent, self.filt, self.moving, self.last_t = [], None, False, None

    def tick(self, t, z):
        dt = clamp(t - (self.last_t if self.last_t is not None else t), 0.001, 0.25)
        self.last_t = t
        if z is None:
            return self.cmd
        self.recent.append(z)
        self.recent = self.recent[-5:]
        x = sorted(self.recent)[len(self.recent) // 2]
        if self.filt is None:
            self.filt = x
        else:
            a = 1.0 - math.exp(-dt / max(self.tau, 0.01))
            self.filt += a * (x - self.filt)
        target = self.map.focus(self.filt)
        e = target - self.cmd
        if self.moving or abs(e) > self.dead:
            self.moving = abs(e) > self.dead * 0.4
            step = self.vmax * dt
            self.cmd += clamp(e, -step, step)
        return self.cmd


class New:
    """Engine + Driver, wired as the Swift FocusController will wire them."""

    def __init__(self, fmap, start, params, vmax, dead, accel_time=0.25):
        self.map, self.eng = fmap, Engine(params)
        self.drv, self.vmax, self.dead = Driver(start, accel_time), vmax, dead
        self.last_x = None

    def tick(self, t, z, conf):
        slope = self.map.slope(self.last_x) if self.last_x else 0.5
        out = self.eng.update(t, z, conf, slope)
        if out is None:
            return self.drv.cmd
        self.last_x = out[0]
        dt = clamp(t - getattr(self, "pt", t), 0.001, 0.25)
        self.pt = t
        if self.eng.state == "lost":
            return self.drv.cmd           # hold
        return self.drv.step(self.map.focus(out[1]), dt, self.vmax, self.dead)


# ----------------------------------------------------------------------------- simulation harness

def f_true(x):
    """The lens's real focus curve (unknown to the controller): 0 = near, 1 = far."""
    return 0.45 / (x + 0.5)


def rel_sigma(d, scale):
    return (0.015 + 0.018 * d) * scale


def measure(rng, d, scale=1.0, outlier_p=0.025):
    """One size-based distance observation -> (z = 1/measured distance, confidence)."""
    dm = d * (1.0 + rel_sigma(d, scale) * rng.gauss(0, 1))
    conf = clamp(0.85 + 0.05 * rng.gauss(0, 1), 0.5, 1.0)
    if rng.random() < outlier_p:
        dm *= rng.choice([1.55, 0.65])
        conf = 0.45 if rng.random() < 0.5 else conf
    return 1.0 / max(dm, 0.1), conf


@dataclass
class Scenario:
    name: str
    T: float
    dist: object                      # t -> distance in metres
    noise: float = 1.0
    drop: float = 0.0                 # probability a frame has no observation
    jitter: bool = False
    occlusions: tuple = ()            # ((t0, t1), ...) no observations
    events: tuple = ()                # event times for recovery
    overshoot_events: tuple = ()      # event times where overshoot is meaningful (stop, reversal)
    stationary: tuple = ()            # windows where the subject is still
    const_vel: tuple = ()             # windows of constant velocity
    kind: str = "motion"


def ramp(d0, d1, t0, t1):
    def f(t):
        if t <= t0:
            return d0
        if t >= t1:
            return d1
        return d0 + (d1 - d0) * (t - t0) / (t1 - t0)
    return f


def speed_ramp(d0, v, t0, hold_until=None, dmin=0.9, dmax=3.4):
    """Constant speed v (m/s, negative = approaching) from t0, clamped to [dmin, dmax]."""
    def f(t):
        return clamp(d0 + v * max(t - t0, 0.0), dmin, dmax)
    return f


def cosine_profile(d0, d1, t0, t1):
    def f(t):
        if t <= t0:
            return d0
        if t >= t1:
            return d1
        u = (t - t0) / (t1 - t0)
        return d0 + (d1 - d0) * 0.5 * (1 - math.cos(math.pi * u))
    return f


def stop_at(d0, v, t0, t_stop):
    def f(t):
        return d0 + v * (min(t, t_stop) - t0) if t > t0 else d0
    return f


def reverse_at(d0, v, t0, t_rev):
    def f(t):
        if t <= t0:
            return d0
        if t <= t_rev:
            return clamp(d0 + v * (t - t0), 0.9, 3.4)
        return clamp(d0 + v * (t_rev - t0) - v * (t - t_rev), 0.9, 3.4)
    return f


def scenarios():
    S = []
    for name, d in (("still_near", 1.0), ("still_mid", 2.0), ("still_far", 3.2)):
        S.append(Scenario(name, 12.0, (lambda d: lambda t: d)(d), stationary=((2.0, 12.0),), kind="still"))
    S.append(Scenario("slow_approach", 12.0, ramp(3.0, 1.5, 1.0, 11.0), const_vel=((3.0, 10.0),), kind="move"))
    S.append(Scenario("slow_retreat", 12.0, ramp(1.5, 3.0, 1.0, 11.0), const_vel=((3.0, 10.0),), kind="move"))
    S.append(Scenario("walk_approach", 9.0, ramp(3.3, 1.3, 1.5, 4.0), const_vel=((2.3, 3.8),),
                      stationary=((6.0, 9.0),), kind="move"))
    S.append(Scenario("walk_retreat", 9.0, ramp(1.3, 3.3, 1.5, 4.0), const_vel=((2.3, 3.8),),
                      stationary=((6.0, 9.0),), kind="move"))
    S.append(Scenario("fast_approach", 8.0, ramp(3.4, 1.2, 1.5, 2.7), const_vel=((1.9, 2.6),),
                      stationary=((5.0, 8.0),), kind="move"))
    S.append(Scenario("accel_decel", 10.0, cosine_profile(3.2, 1.2, 1.5, 5.5), stationary=((7.5, 10.0),), kind="move"))
    S.append(Scenario("sudden_stop", 9.0, stop_at(3.2, -0.8, 1.5, 3.9), events=(3.9,), overshoot_events=(3.9,),
                      stationary=((6.0, 9.0),), kind="event"))
    S.append(Scenario("reversal", 10.0, reverse_at(2.8, -0.8, 1.5, 3.4), events=(3.4,), overshoot_events=(3.4,),
                      stationary=((7.0, 10.0),), kind="event"))
    S.append(Scenario("noisy_walk", 9.0, ramp(3.3, 1.3, 1.5, 4.0), noise=2.5,
                      stationary=((6.0, 9.0),), kind="move"))
    S.append(Scenario("occlusion", 10.0, ramp(3.3, 1.3, 1.5, 5.0), occlusions=((2.8, 3.6),), events=(3.6,),
                      stationary=((7.0, 10.0),), kind="event"))
    S.append(Scenario("dropped_frames", 9.0, ramp(3.3, 1.3, 1.5, 4.0), drop=0.4,
                      stationary=((6.0, 9.0),), kind="move"))
    S.append(Scenario("irregular_time", 9.0, ramp(3.3, 1.3, 1.5, 4.0), jitter=True, drop=0.15,
                      stationary=((6.0, 9.0),), kind="move"))
    return S


@dataclass
class Case:
    scn: Scenario
    seed: int
    obs: list = field(default_factory=list)       # (t, z or None, conf)
    marks: list = field(default_factory=list)     # (measured distance, focus)


MARK_PLANS = {"face": (0.8, 1.8, 3.5)}


def make_case(scn, seed, plan=(0.8, 1.8, 3.5)):
    rng = random.Random(seed * 1000 + hash(scn.name) % 997)
    obs, t = [], 0.0
    while t <= scn.T:
        dropped = rng.random() < scn.drop or any(a <= t <= b for a, b in scn.occlusions)
        if dropped:
            obs.append((t, None, 0.0))
        else:
            z, c = measure(rng, scn.dist(t), scn.noise)
            obs.append((t, z, c))
        t += rng.uniform(0.03, 0.09) if scn.jitter else 0.05
    mrng = random.Random(seed + 77)
    marks = []
    for dc in plan:
        zs = sorted(measure(mrng, dc, 1.0, 0.0)[0] for _ in range(11))
        marks.append((1.0 / zs[5], f_true(1.0 / dc) + mrng.gauss(0, 0.006)))
    return Case(scn, seed, obs, marks)


PLANT_DELAY = 0.12     # Bluetooth + lens command latency, seconds
PLANT_LAG = 0.10       # lens motor time constant, seconds


def run_case(case, make_ctrl, h=0.01):
    scn = case.scn
    ctrl = make_ctrl(case)
    start = f_true(1.0 / scn.dist(0.0))
    lens, pend, target = start, [], start
    rec = []
    oi = 0
    t = 0.0
    n = int(scn.T / h) + 1
    for i in range(n):
        t = i * h
        while oi < len(case.obs) and case.obs[oi][0] <= t:
            ot, z, c = case.obs[oi]
            cmd = ctrl.tick(ot, z) if isinstance(ctrl, Shipped) else ctrl.tick(ot, z, c)
            pend.append((ot + PLANT_DELAY, cmd))
            oi += 1
        while pend and pend[0][0] <= t:
            target = pend.pop(0)[1]
        lens += (target - lens) * (1.0 - math.exp(-h / PLANT_LAG))
        rec.append((t, lens, f_true(1.0 / scn.dist(t))))
    return rec


def metrics(case, rec):
    scn = case.scn
    tol = 0.02
    m = {}
    act = [(t, L, F) for t, L, F in rec if t >= 1.0]
    errs = [L - F for _, L, F in act]
    m["rms"] = math.sqrt(sum(e * e for e in errs) / len(errs))
    m["max"] = max(abs(e) for e in errs)
    m["in_tol"] = sum(1 for e in errs if abs(e) < tol) / len(errs)
    for a, b in scn.stationary[:1]:
        w = [L for t, L, F in rec if a <= t <= b]
        m["wobble_p2p"] = max(w) - min(w)
        path = sum(abs(w[i + 1] - w[i]) for i in range(len(w) - 1))
        m["wobble"] = path - abs(w[-1] - w[0])      # back-and-forth travel only; one-way settling does not count
        m["still_err"] = sum(abs(L - F) for t, L, F in rec if a <= t <= b) / len(w)
    if scn.const_vel:
        a, b = scn.const_vel[0]
        seg = [(t, L, F) for t, L, F in rec if a <= t <= b]
        best, best_lag = 1e9, 0.0
        step = max(1, int(0.02 / 0.01))
        for lag_i in range(0, 80, 2):
            s = 0.0
            cnt = 0
            for k, (t, L, F) in enumerate(seg):
                j = int(round((t - lag_i * 0.01) / 0.01))
                if 0 <= j < len(rec):
                    s += (L - rec[j][2]) ** 2
                    cnt += 1
            r = s / max(cnt, 1)
            if r < best:
                best, best_lag = r, lag_i * 0.01
        m["latency"] = best_lag
    for ev in scn.events:
        after = [(t, L, F) for t, L, F in rec if ev <= t <= ev + 3.0]
        before = [(t, L, F) for t, L, F in rec if ev - 0.5 <= t < ev]
        f_ev = after[0][2]
        direction = 1.0 if before and (before[-1][2] - before[0][2]) >= 0 else -1.0
        if ev in scn.overshoot_events:
            m["overshoot"] = max(0.0, max((L - f_ev) * direction for _, L, _ in after))
        last_bad = ev
        for t, L, F in after:
            if abs(L - F) > tol:
                last_bad = t
        m["recovery"] = last_bad - ev
    return m


def evaluate(make_ctrl_factory, seeds=range(12), plan=(0.8, 1.8, 3.5), scns=None):
    """Average metrics per scenario for a controller factory(case) -> controller."""
    out = {}
    for scn in (scns or scenarios()):
        acc = {}
        for sd in seeds:
            case = make_case(scn, sd, plan)
            m = metrics(case, run_case(case, make_ctrl_factory))
            for k, v in m.items():
                acc.setdefault(k, []).append(v)
        out[scn.name] = {k: sum(v) / len(v) for k, v in acc.items()}
    return out
