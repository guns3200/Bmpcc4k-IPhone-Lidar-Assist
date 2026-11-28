import math
from enginesim import *

print("== A. Why adapt 0/1/2/3 gave identical results in the last session ==")
# Text of the controller line as it stood in sim3.py (after the beta_scale edit in sim2.py)
sim3_line = "a=1-math.exp(-DT/smoothing); b=beta_scale*a*a/(2-a)"
# The replacement I ran for sim4.py searched for this older text instead:
searched_for = "a=1-math.exp(-DT/smoothing); b=a*a/(2-a)"
print("pattern found in the line it was meant to change:", searched_for in sim3_line)
print("-> str.replace() does nothing when the pattern is missing, so the adaptive term was never")
print("   inserted and the 'adapt' argument was never read. The identical numbers were a no-op, not a result.")

print("\n== B. Instrumentation: is the adaptive smoothing executing now? ==")
def run(adapt, scn_name, tau=0.15, vmax=0.2, v0=0.03):
    scn = [s for s in scenarios() if s.name == scn_name][0]
    taus, stills = [], []
    for sd in range(6):
        case = make_case(scn, sd)
        fm = Map(case.marks)
        holder = {}
        def mk(c, fm=fm):
            n = New(fm, f_true(1.0 / scn.dist(0.0)), Params(tau=tau, adapt=adapt, v0=v0), vmax, 0.004)
            holder["n"] = n
            return n
        run_case(case, mk)
        tr = holder["n"].eng.trace
        taus += [a for a, _ in tr]; stills += [b for _, b in tr]
    return min(taus), sum(taus) / len(taus), max(taus), sum(stills) / len(stills)
for scn_name in ("still_mid", "walk_approach"):
    print(scn_name)
    for ad in (0, 1, 2, 3):
        lo, mean, hi, st = run(ad, scn_name)
        print(f"  adapt={ad}: tau_eff min {lo:.3f}  mean {mean:.3f}  max {hi:.3f}   mean stillness {st:.2f}")

print("\n== C. Velocity units: feed a known ramp in diopters, read the estimate back ==")
e = Engine(Params(tau=0.15))
slope_true = -0.10     # diopters per second (subject approaching)
for i in range(120):
    t = i * 0.05
    e.update(t, 0.5 - slope_true * t * -1 if False else 0.5 + slope_true * -t, 0.9, 0.5)
# x = 0.5 + 0.10 t  (subject approaching => x rises); estimate velocity should be +0.10 /s
print("true velocity +0.100 diopters/s ->  engine v = %.4f" % e.v)
fm = Map([(0.8, 0.26), (1.8, 0.47), (3.5, 0.60)])
x = 0.5
print("focus slope at x=0.5: %.3f focus-units per diopter" % fm.slope(x))
print("so v * slope = %.4f focus-units/s  (this is the quantity compared with v0)" % (e.v * fm.slope(x)))
print("a walk at 0.8 m/s at 2 m is dx/dt = 0.8/4 = %.2f diopters/s -> %.3f focus-units/s" % (0.8/4, 0.8/4*fm.slope(0.5)))
