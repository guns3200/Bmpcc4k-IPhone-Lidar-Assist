"""Per-test table (A-G) for STANDARD vs the chosen SHALLOW default, plus a perfect-measurement ceiling."""
import enginesim as E
from shallowsim import run, make, half_dof
import shallowsim as S

def table(label, res):
    print(f"  {label}")
    for n, m in res.items():
        print(f"    {n:24s} in DOF {m['in_dof']:6.1%}   moving {m['in_dof_moving']:6.1%}   hunt {m['hunt']:.4f}   overshoot {m['overshoot_cm']:5.1f} cm")

STD = make(0.50, 0.025, 0.10, False)
SHL = make(0.30, 0.025, 0.15, True)
print("=== Sigma 25 mm + 0.71x booster, lens f/2.0 (PRIMARY), 120 ms delay ===")
table("STANDARD", run(STD, 2.0))
table("SHALLOW default (settle 0.30 s, prediction 150 ms, prediction fades as the subject slows)", run(SHL, 2.0))

# Ceiling: same controller fed PERFECT distances (no detector noise). Shows what lag alone costs.
orig = E.measure
def perfect(rng, d, noise, *a):
    z, c = orig(rng, d, 0.0, *a) if a else orig(rng, d, 0.0)
    return 1.0 / d, 0.95
E.measure = perfect
print("\n=== ceiling: perfect distance readings, Sigma lens f/2.0, 120 ms delay ===")
for lbl, mk in (("STANDARD", STD), ("SHALLOW", SHL)):
    s = S.summary(run(mk, 2.0, seeds=range(3)))
    print(f"  {lbl:10s} in DOF {s['in_dof']:.1%}  moving {s['moving']:.1%}  hunt {s['still_hunt']:.4f}")
E.measure = orig
