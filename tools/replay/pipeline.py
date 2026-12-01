"""Line-for-line Python port of the CURRENT Swift focus pipeline, used to replay flight logs.

Ported from:
  FocusMap.swift        FocusMap.add / focus(forInverseDistance:) / slope(atInverse:) / outsideFraction /
                        anchoredNear (PCHIP in 1/distance, 25 % linear extrapolation then hold)
  FocusEngine.swift     EngineParams, FocusEngine.update / output, FocusDriver.step / jump
  FocusController.swift engineParams(...), safeFocusRange(...), and the wiring in ingestEngine (minus the UI)

Expressions keep the Swift evaluation order (for example 2 * t * t * t, never 2 * t ** 3) so the two agree to
rounding. The Swift unit test ReplayMirrorTests feeds the same inputs through the real Swift code and must reproduce
this port's commands to within 1e-6, so drift between the app and this file shows up in CI.

Units: x = 1 / distance (diopters, 1/m). Focus values 0 (near) ... 1 (far).
"""
import math

MARGIN = 0.25          # FocusMap.extrapolationMargin
SEND_STEP = 0.0015     # FocusController: a command is sent when it moved at least this much
SAFE_MARGIN = 0.10     # FocusController.safeMargin


def clamped(v, lo, hi):
    return lo if v < lo else (hi if v > hi else v)


# ----------------------------------------------------------------------------------------------- FocusMap

class FocusMap:
    def __init__(self, marks=()):
        self.points = []                    # [distance, focus], sorted by 1/distance ascending (far -> near)
        for d, f in marks:
            self.add(d, f)

    def copy(self):
        m = FocusMap()
        m.points = [list(p) for p in self.points]
        return m

    def add(self, distance, focus):
        if not (distance > 0.05 and math.isfinite(distance) and math.isfinite(focus)):
            return
        self.points = [p for p in self.points if not (abs(p[0] - distance) / distance < 0.03)]
        self.points.append([distance, min(max(focus, 0.0), 1.0)])
        self.points.sort(key=lambda p: 1.0 / p[0])

    def shift_focus(self, delta):
        if delta == 0 or not math.isfinite(delta):
            return
        for p in self.points:
            p[1] = min(max(p[1] + delta, 0.0), 1.0)

    @property
    def usable(self):
        return len(self.points) >= 2

    def _inv(self, i):
        return 1.0 / self.points[i][0]

    def anchored_near(self, closest):
        if not self.usable:
            return self
        nearest = self.points[-1][0]
        if not (closest > 0.05 and closest < nearest * 0.9):
            return self
        c = self.copy()
        c.add(closest, 0.0)
        return c

    def outside_fraction(self, x):
        if len(self.points) <= 1 or x <= 0:
            return 0.0
        fi, li = self._inv(0), self._inv(len(self.points) - 1)
        if x < fi:
            return fi / x - 1.0
        if x > li:
            return 1.0 - li / x
        return 0.0

    def focus(self, x_in):
        if not self.points:
            return None
        if len(self.points) <= 1 or not math.isfinite(x_in) or x_in <= 0:
            return self.points[0][1]
        n = len(self.points)
        x = x_in
        fi, li = self._inv(0), self._inv(n - 1)
        if x <= fi or x >= li:
            lo = fi / (1.0 + MARGIN)
            hi = li / (1.0 - MARGIN)
            x = min(max(x, lo), hi)
            a, b = (0, 1) if x <= fi else (n - 2, n - 1)
            slope = (self.points[b][1] - self.points[a][1]) / (self._inv(b) - self._inv(a))
            base = a if x <= fi else b
            return min(max(self.points[base][1] + slope * (x - self._inv(base)), 0.0), 1.0)
        k = 0
        while k + 1 < n - 1 and self._inv(k + 1) < x:
            k += 1
        f0, f1 = self.points[k][1], self.points[k + 1][1]
        i0, i1 = self._inv(k), self._inv(k + 1)
        h = i1 - i0
        t = (x - i0) / h
        m0, m1 = self._tangent(k), self._tangent(k + 1)
        h00 = 2 * t * t * t - 3 * t * t + 1
        h10 = t * t * t - 2 * t * t + t
        h01 = -2 * t * t * t + 3 * t * t
        h11 = t * t * t - t * t
        y = h00 * f0 + h10 * h * m0 + h01 * f1 + h11 * h * m1
        return min(max(y, 0.0), 1.0)

    def _tangent(self, i):
        n = len(self.points)

        def slope(j):
            return (self.points[j + 1][1] - self.points[j][1]) / (self._inv(j + 1) - self._inv(j))
        if i == 0:
            return slope(0)
        if i == n - 1:
            return slope(n - 2)
        d0, d1 = slope(i - 1), slope(i)
        if d0 * d1 <= 0:
            return 0.0
        h0 = self._inv(i) - self._inv(i - 1)
        h1 = self._inv(i + 1) - self._inv(i)
        w1, w2 = 2 * h1 + h0, h1 + 2 * h0
        return (w1 + w2) / (w1 / d0 + w2 / d1)

    def slope(self, x):
        e = max(0.01, 0.03 * x)
        a = self.focus(x + e)
        b = self.focus(max(x - e, 1e-3))
        if a is None or b is None:
            return 0.5
        return abs(a - b) / (2 * e)

    # Not in the Swift app: used only to score a replay (which distance is a focus value sharp at?).
    def inverse_focus(self, value):
        """1/distance at which this map gives `value`, inside the range the map covers (clamped to its ends)."""
        if not self.usable:
            return None
        lo = self._inv(0) / (1.0 + MARGIN)
        hi = self._inv(len(self.points) - 1) / (1.0 - MARGIN)
        flo, fhi = self.focus(lo), self.focus(hi)
        rising = fhi > flo
        if (rising and value <= flo) or (not rising and value >= flo):
            return lo
        if (rising and value >= fhi) or (not rising and value <= fhi):
            return hi
        a, b = lo, hi
        for _ in range(60):
            mid = 0.5 * (a + b)
            fm = self.focus(mid)
            if (fm < value) == rising:
                a = mid
            else:
                b = mid
        return 0.5 * (a + b)


# --------------------------------------------------------------------------------------- engine and driver

class EngineParams:
    def __init__(self, **kw):
        self.tau = 0.25
        self.stillTau = 0.50
        self.v0 = 0.025
        self.lead = 0.10
        self.leadCap = 0.15
        self.gateRel = 0.35
        self.reacquire = 3
        self.coastTau = 0.5
        self.stale = 0.25
        self.lostAfter = 1.5
        self.minConfidence = 0.30
        self.fadeLeadWithMotion = False
        self.maxTargetInverse = None
        for k, v in kw.items():
            if not hasattr(self, k):
                raise KeyError(k)
            setattr(self, k, v)

    def __repr__(self):
        return ("EngineParams(tau=%.3f stillTau=%.3f lead=%.3f fade=%s maxTargetInverse=%s)"
                % (self.tau, self.stillTau, self.lead, self.fadeLeadWithMotion, self.maxTargetInverse))


class Output:
    __slots__ = ("smoothed", "target", "confidence", "state")

    def __init__(self, smoothed, target, confidence, state):
        self.smoothed, self.target, self.confidence, self.state = smoothed, target, confidence, state


class FocusEngine:
    def __init__(self, params):
        self.params = params
        self.prediction_enabled = True
        self.reset()

    def reset(self):
        self.ready = False
        self.x = 0.0
        self.v = 0.0
        self.confidence = 0.0
        self.state = "idle"
        self.outliers = 0
        self.last_tau = 0.0
        self.last_stillness = 0.0
        if not hasattr(self, "t"):
            self.t = 0.0
            self.last_observation = 0.0

    def update(self, time, z, conf, slope, ego=0.0):
        p = self.params
        z_valid = z if (z is not None and math.isfinite(z) and z > 0) else None
        if not self.ready:
            if z_valid is None:
                return self.output(time)
            self.x, self.v, self.t, self.last_observation = z_valid, 0.0, time, time
            self.confidence = clamped(conf, 0.0, 1.0)
            self.ready = True
            self.state = "tracking"
            return self.output(time)

        dt = clamped(time - self.t, 1e-3, 0.5)
        self.t = time
        xp = self.x + (self.v + ego) * dt
        usable = z_valid is not None and conf >= p.minConfidence
        if not usable:
            self.v *= math.exp(-dt / p.coastTau)
            self.x = max(xp, 0.02)
            self.confidence = max(0.0, self.confidence - dt / p.lostAfter)
            self.state = "lost" if time - self.last_observation > p.lostAfter else "coasting"
            return self.output(time)

        r = z_valid - xp
        gap = time - self.last_observation
        gate = p.gateRel * max(xp, 0.05) * (1.0 + 1.5 * min(gap, 1.0))
        if abs(r) > gate:
            self.outliers += 1
            if self.outliers >= p.reacquire:
                self.x, self.v, self.outliers = z_valid, 0.0, 0
                self.confidence = clamped(conf, 0.0, 1.0) * 0.6
                self.last_observation = time
                self.state = "tracking"
            else:
                self.x = max(xp, 0.02)
                self.confidence *= 0.9
                self.state = "coasting"
            return self.output(time)
        self.outliers = 0

        motion = abs(self.v) * slope
        q = motion / max(p.v0, 1e-6)
        stillness = 1.0 / (1.0 + q * q)
        tau_eff = p.tau + max(p.stillTau - p.tau, 0.0) * stillness
        w = 0.35 + 0.65 * clamped(conf, 0.0, 1.0)
        a = (1.0 - math.exp(-dt / max(tau_eff, 1e-3))) * w
        b = a * a / (2.0 - a)
        self.x = max(xp + a * r, 0.02)
        self.v = clamped(self.v + b * r / dt, -2.0 * self.x - 0.5, 2.0 * self.x + 0.5)
        self.confidence = 0.8 * self.confidence + 0.2 * clamped(conf, 0.0, 1.0)
        self.last_observation = time
        self.state = "tracking"
        self.last_tau = tau_eff
        self.last_stillness = stillness
        return self.output(time)

    def output(self, time):
        if not self.ready:
            return None
        p = self.params
        age = time - self.last_observation
        fresh = clamped(1.0 - (age - 0.1) / max(p.stale, 1e-3), 0.0, 1.0)
        cf = clamped((self.confidence - 0.35) / 0.35, 0.0, 1.0)
        if self.outliers > 0 or self.state == "lost" or not self.prediction_enabled:
            cf = 0.0
        lead = p.lead * fresh * cf
        if p.fadeLeadWithMotion:
            lead *= (1.0 - self.last_stillness)
        dx = clamped(self.v * lead, -p.leadCap * self.x, p.leadCap * self.x)
        target = max(self.x + dx, 0.02)
        if p.maxTargetInverse is not None and p.maxTargetInverse > 0:
            target = min(target, max(p.maxTargetInverse, self.x))
        return Output(self.x, target, self.confidence, self.state)

    @property
    def radial_speed(self):
        return -self.v / (self.x * self.x) if self.x else 0.0


class FocusDriver:
    def __init__(self, start):
        self.command = clamped(start if math.isfinite(start) else 0.5, 0.0, 1.0)
        self.moving = False
        self.velocity = 0.0

    def jump(self, value):
        self.command = clamped(value if math.isfinite(value) else self.command, 0.0, 1.0)
        self.moving = False
        self.velocity = 0.0

    def step(self, target, dt, max_speed, dead_zone):
        if not (math.isfinite(target) and dt > 0 and max_speed > 0):
            return self.command
        e = target - self.command
        if self.moving or abs(e) > dead_zone:
            self.moving = abs(e) > dead_zone * 0.4 or abs(self.velocity) > 0.05 * max_speed
            step = max_speed * dt
            d = clamped(e, -step, step)
            self.command = clamped(self.command + d, 0.0, 1.0)
            self.velocity = d / dt
            if abs(e) < dead_zone * 0.4 and abs(self.velocity) < 0.05 * max_speed:
                self.velocity = 0.0
                self.moving = False
        else:
            self.velocity = 0.0
        return self.command


# ----------------------------------------------------------------------------------- controller helpers

def engine_params(smoothing, predictive, shallow, closest):
    """FocusController.engineParams. `shallow`: None or dict(enabled, settle, prediction_ms, fade)."""
    p = EngineParams()
    p.tau = max(smoothing, 0.01)
    if shallow and shallow.get("enabled"):
        p.stillTau = max(shallow["settle"], smoothing)
        p.lead = shallow["prediction_ms"] / 1000.0 if predictive else 0.0
        p.fadeLeadWithMotion = bool(shallow.get("fade", True))
        p.maxTargetInverse = (1.0 / closest) if (closest is not None and closest > 0.05) else None
    else:
        p.stillTau = max(0.50, smoothing)
        p.lead = 0.10 if predictive else 0.0
    return p


def safe_focus_range(marks, anchor_on, margin=SAFE_MARGIN):
    """FocusController.safeFocusRange: the marks' focus range plus a margin, to 0 only with the anchor on."""
    f = [p[1] for p in marks.points]
    if not marks.usable or not f:
        return 0.0, 1.0
    lo, hi = min(f), max(f)
    low = 0.0 if anchor_on else max(lo - margin, 0.0)
    high = min(hi + margin, 1.0)
    return low, max(high, low)


class Pipeline:
    """FocusController.ingestEngine without the UI. Call `reading` once per reading, in order. Returns the value
    sent to the camera on this reading, or None when nothing was sent. `commanded` mirrors commandedFocus."""

    def __init__(self, marks, smoothing, predictive, shallow, closest, anchor, max_speed, dead_zone,
                 start_command=0.5, start_last_sent=-1.0, start_af=False):
        self.marks = FocusMap(marks)
        self.smoothing, self.predictive, self.shallow = smoothing, predictive, shallow
        self.closest, self.anchor = closest, anchor
        self.max_speed, self.dead_zone = max_speed, dead_zone
        self.engine = FocusEngine(self.params())
        self.driver = FocusDriver(start_command)
        self.commanded = start_command
        self.last_sent = start_last_sent
        self.last_t = None
        self.af = start_af
        self.snap = False

    def params(self):
        return engine_params(self.smoothing, self.predictive, self.shallow,
                             self.closest if self.anchor else None)

    def focusing_map(self):
        if self.anchor and self.closest is not None:
            return self.marks.anchored_near(self.closest)
        return self.marks

    def set_af(self, on):
        if on and not self.af:
            self.snap = True                 # autofocusOn.didSet
        self.af = on

    def reading(self, t, raw_m, conf, lost, lens_focus=None):
        if lost:
            self.engine.reset()              # FocusController.ingest
        last = self.last_t if self.last_t is not None else t
        dt = min(max(t - last, 0.001), 0.25)
        self.last_t = t
        z = None
        if raw_m is not None and math.isfinite(raw_m):
            z = 1.0 / max(0.15, raw_m)       # the log's raw_m already includes the offset
        self.engine.params = self.params()
        fmap = self.focusing_map()
        slope = fmap.slope(self.engine.x) if self.engine.ready else 0.5
        out = self.engine.update(t, z, conf, slope, 0.0)
        if out is None:
            return None
        outside = fmap.outside_fraction(out.smoothed) if fmap.usable else 0.0
        self.engine.prediction_enabled = outside == 0
        if not self.af:
            return None
        map_target = fmap.focus(out.target)
        if map_target is None:
            return None
        lo, hi = safe_focus_range(self.marks, self.anchor)
        target = min(max(map_target, lo), hi)
        if self.snap:
            self.snap = False
            self.driver.jump(lens_focus if lens_focus is not None else target)
            self.commanded = self.driver.command
        if out.state == "lost":
            return None
        self.commanded = self.driver.step(target, dt, self.max_speed, self.dead_zone)
        if abs(self.commanded - self.last_sent) >= SEND_STEP:
            self.last_sent = self.commanded
            return self.commanded
        return None
