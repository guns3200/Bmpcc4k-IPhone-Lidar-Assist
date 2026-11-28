"""Python mirror of the Swift unit tests that exercise the engine maths. These CAN be run here (no Swift
compiler is available), so they check that the *logic* the Swift tests assert is true. They do not prove the
Swift compiles. Engine = enginesim.Engine (the reference the Swift is ported from)."""
import math, random
from enginesim import Engine, Params, Map, f_true

def eng(tau=0.15, lead=0.10):
    return Engine(Params(tau=tau, lead=lead, still_tau=max(0.5, tau), v0=0.025, noise_ref=0.0))
fails = []
def check(name, cond, info=""):
    print(("PASS " if cond else "FAIL ") + name, info); 
    if not cond: fails.append(name)

# stationary
e = eng(); t = 0
for _ in range(200): t += .05; e.update(t, .5, .9, .5)
check("stationary settles, no velocity", abs(e.x-.5) < 1e-3 and abs(e.v) < 1e-3, f"x={e.x:.4f} v={e.v:.5f}")

# adaptive smoothing really adapts (the bug the first simulation hid)
still, mov = eng(), eng(); t = 0
for i in range(120):
    t += .05; still.update(t, .5, .9, .5); mov.update(t, .4+.004*i, .9, .5)
ts, tm = still.trace[-1][0], mov.trace[-1][0]
check("adaptive tau: still > 0.45", ts > .45, f"{ts:.3f}")
check("adaptive tau: moving < still-0.1 and >= tau", tm < ts-.1 and tm >= .15-1e-9, f"{tm:.3f}")

# spike ignored, real jump reacquired
e = eng(); t = 0
for _ in range(40): t += .05; e.update(t, .5, .9, .5)
t += .05; e.update(t, 1.5, .9, .5); a = e.x
for _ in range(4): t += .05; e.update(t, 1.5, .9, .5)
check("one spike ignored", abs(a-.5) < .05, f"x={a:.3f}")
check("real jump reacquired", abs(e.x-1.5) < .2, f"x={e.x:.3f}")

# low confidence ignored
e = eng(); t = 0
for _ in range(40): t += .05; e.update(t, .5, .9, .5)
for _ in range(10): t += .05; e.update(t, .9, .1, .5)
check("low-confidence readings ignored", abs(e.x-.5) < .05 and e.state == "coasting", f"x={e.x:.3f} {e.state}")

# lost
e = eng(); t = 0
for i in range(60): t += .05; e.update(t, .4+.01*i, .9, .5)
for _ in range(50): t += .05; e.update(t, None, 0, .5)
o = e.output(t)
check("lost: reported, no prediction, velocity decayed", e.state == "lost" and abs(o[1]-o[0]) < 1e-9 and abs(e.v) < .05, f"v={e.v:.4f}")

# prediction capped / off
on, off = eng(lead=.10), eng(lead=0); t = 0
for i in range(80):
    t += .05; z = .4+.02*i; on.update(t, z, .95, .5); off.update(t, z, .95, .5)
a, b = on.output(t), off.output(t)
check("prediction anticipates approach, capped", a[1] > a[0] and a[1]-a[0] <= .15*a[0]+1e-9, f"lead dx={a[1]-a[0]:.4f}")
check("lead=0 disables prediction", abs(b[1]-b[0]) < 1e-12)

# irregular timestamps
e = eng(); t = 0; ok = True
gaps = [.03,.2,0,0,.4,.05,1.5,.02,.07]
for g in gaps*3:
    t += g; e.update(t, .5, .9, .5); ok &= math.isfinite(e.x) and math.isfinite(e.v)
check("irregular/duplicate timestamps stay finite and converge", ok and abs(e.x-.5) < .05, f"x={e.x:.3f}")

# non-finite input
e = eng(); e.update(0, .5, .9, .5)
for z in (float('nan'), float('inf'), -3):
    zz = None if (z != z or z in (float('inf'),) or z <= 0) else z   # the Swift guards finite and > 0 before the engine sees it
    e.update(.05, zz, .9, .5)
check("non-finite input ignored", math.isfinite(e.x) and abs(e.x-.5) < .05)

# ego feed-forward: static subject, rig walks forward 0.5 m/s
class E2(Engine):
    pass
def run_ego(use_ego):
    import enginesim
    e = eng(); t = 0; lag = 0
    for i in range(100):
        t += .05; d = 4.0 - .5*t; x = 1/d
        if use_ego:
            # same change as Swift: prediction includes ego rate. Emulate by shifting the predicted state.
            e.v_ego = .5*x*x
        e.update(t, x, .9, .5)
        if i > 40: lag += abs(e.x - x)
    return lag
# the python reference Engine has no ego term; emulate by passing the Swift form (xp += ego*dt) through a subclass
class EgoEngine(Engine):
    def __init__(s, p): super().__init__(p); s.ego = 0.0
    def update(s, time, z, confidence, slope):
        if s.ready: s.x += s.ego * max(min(time - s.t, .5), 1e-3)   # xp = x + (v+ego)*dt  (x part; v part is in base)
        return super().update(time, z, confidence, slope)
def lag_for(ego_on):
    e = EgoEngine(Params(tau=.15, lead=.1, still_tau=.5, v0=.025)); t = 0; lag = 0
    for i in range(100):
        t += .05; d = 4.0 - .5*t; x = 1/d
        e.ego = (.5*x*x) if ego_on else 0.0
        e.update(t, x, .9, .5)
        if i > 40: lag += abs(e.x - x)
    return lag
lp, le = lag_for(False), lag_for(True)
check("ego feed-forward reduces lag on a moving rig", le <= lp, f"plain={lp:.3f} ego={le:.3f}")

# PCHIP monotone + margin policy (Swift FocusMap logic)
m = Map([(.8,.2),(1.8,.55),(3.5,.70)], "pchip", "margin", .25)
prev = 9; mono = True; x = 1/3.5
while x <= 1/.8: f = m.focus(x); mono &= f <= prev+1e-12; prev = f; x += .01
check("PCHIP monotone between marks", mono)
check("margin: held beyond 25%", abs(m.focus(1/(3.5*3)) - m.focus(1/(3.5*1.25))) < 1e-9)
check("margin: still extrapolating inside 25%", m.focus(1/(3.5*1.2)) > m.focus(1/3.5))

# stability gate (mirror of the Swift StabilityMonitor; the design lives in gate.py)
from gate import assess, gen
from enginesim import rel_sigma
rng = random.Random(3)
def noisy(truth_fn, mult=1.0):
    return lambda t: truth_fn(t) * (1 + rng.gauss(0, rel_sigma(1.8, 1.0) * mult) + (rng.choice([-1, 1]) * .4 if rng.random() < .025 else 0))
N = 300
ok = sum(assess(*gen(noisy(lambda t: 1/1.8)))[0] == "ok" for _ in range(N))
check("still subject passes the gate (>=95%) at sim noise x1 incl. outliers", ok/N >= .95, f"{ok/N:.0%}")
ok2 = sum(assess(*gen(noisy(lambda t: 1/1.8, 2.0)))[0] == "ok" for _ in range(N))
check("still subject still passes at 2x the assumed noise (>=85%)", ok2/N >= .85, f"{ok2/N:.0%}")
for speed in (.3, .5):
    rej = sum(assess(*gen(noisy(lambda t: 1/(1.8+speed*t))))[0] != "ok" for _ in range(N))
    check(f"walking at {speed} m/s is rejected (>=95%)", rej/N >= .95, f"{rej/N:.0%}")
# the jumpy case from the Swift test, and low confidence, stale, collecting
jumpy = [(i/20, (1/1.4 if i % 2 else 1/2.2), .9) for i in range(40)]
check("jumpy -> unstable", assess(jumpy, 2.0)[0] == "unstable")
lowc, end = gen(lambda t: 1/1.8, conf=.3)
check("low confidence -> lowConfidence", assess(lowc, end)[0] == "lowConfidence")
st, end = gen(lambda t: 1/1.8)
check("stale -> noSubject", assess(st, end + 1.0)[0] == "noSubject")
check("empty -> noSubject", assess([], 10)[0] == "noSubject")
check("4 samples -> collecting", assess([(i*.05, .5, .9) for i in range(4)], .2)[0] == "collecting")
# accuracy: gate-recorded distance vs a single frame
errs = []
for _ in range(300):
    v, d = assess(*gen(noisy(lambda t: 1/1.8)))
    if v == "ok": errs.append(abs(d-1.8)/1.8)
single = [abs(1/((1/1.8)*(1+rng.gauss(0, rel_sigma(1.8,1.0))))-1.8)/1.8 for _ in range(2000)]
check("recorded distance is more accurate than a single frame", sum(errs)/len(errs) < sum(single)/len(single), f"gate {sum(errs)/len(errs):.2%} vs single frame {sum(single)/len(single):.2%}")
# deterministic Swift-test inputs
def lcg():
    seed = 7.0
    out = []
    for i in range(40):
        seed = (seed*9301+49297) % 233280
        out.append((i/20, (1/1.8)*(1+0.01*(seed/233280-.5)), .9))
    return out
v, d = assess(lcg(), 2.0)
check("Swift testSteady inputs: ok and 1.8 +/- 0.03", v == "ok" and abs(d-1.8) < .03, f"{v} {d:.3f}")
v, d = assess([(i/20, 1/(1.5+.4*i/20), .9) for i in range(40)], 2.0)
check("Swift testWalking inputs: not ok", v != "ok", v)
print("\nFAILED:", fails if fails else "none")
