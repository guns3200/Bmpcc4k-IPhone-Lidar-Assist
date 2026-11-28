import random
from compare import *
from enginesim import f_true

print("== Map study 1: interpolation error vs the lens's true curve (inside the marked range) ==")
for plan in ((0.8, 1.8, 3.5), (0.8, 1.2, 1.8, 2.6, 3.5), (1.5, 3.0, 5.0), (1.0, 2.5, 5.0)):
    res = {"linear": [], "pchip": []}
    for sd in range(40):
        rng = random.Random(sd)
        marks = [(d, f_true(1/d) + rng.gauss(0, 0.006)) for d in plan]
        for interp in res:
            m = Map(marks, interp, "hold")
            ds = [plan[0] + (plan[-1]-plan[0]) * i/200 for i in range(201)]
            errs = [abs(m.focus(1/d) - f_true(1/d)) for d in ds]
            res[interp].append((sum(errs)/len(errs), max(errs)))
    for k, v in res.items():
        print(f"  marks {plan}  {k:6s} mean err {sum(a for a,_ in v)/len(v):.4f}   max err {sum(b for _,b in v)/len(v):.4f}")

print("\n== Map study 2: beyond the end marks (subject 15% nearer than nearest mark, and 25% / 40% nearer; far side likewise) ==")
plan = (1.5, 3.0, 5.0)
for frac in (0.15, 0.25, 0.40):
    for side, d in (("near", plan[0]*(1-frac)), ("far", plan[-1]*(1+frac))):
        out = {}
        for ex in ("hold", "linear", "margin"):
            e = []
            for sd in range(60):
                rng = random.Random(sd)
                marks = [(dd, f_true(1/dd) + rng.gauss(0, 0.006)) for dd in plan]
                e.append(abs(Map(marks, "pchip", ex, 0.25).focus(1/d) - f_true(1/d)))
            out[ex] = sum(e)/len(e)
        print(f"  {frac:.0%} {side} of range (d={d:.2f} m): hold {out['hold']:.4f}  linear {out['linear']:.4f}  margin25% {out['margin']:.4f}")
