from enginesim import *
# Real velocity noise on stationary subjects (replaces the placeholder line in validate.py, which printed a made-up 0)
for d in (1.0, 2.0, 3.2):
    scn = Scenario("s", 12.0, (lambda d: lambda t: d)(d))
    vs = []
    for sd in range(8):
        case = make_case(scn, sd)
        fm = Map(case.marks)
        eng = Engine(Params(tau=0.15))
        for t, z, c in case.obs:
            eng.update(t, z, c, fm.slope(eng.x if eng.ready else 0.5))
            if t > 2 and eng.ready:
                vs.append(abs(eng.v) * fm.slope(eng.x))
    vs.sort()
    print(f"still at {d} m: |v|*slope focus-units/s  median {vs[len(vs)//2]:.4f}  p90 {vs[int(len(vs)*0.9)]:.4f}  max {vs[-1]:.4f}")
# For comparison, true motion cue for walking 0.8 m/s
fm = Map([(0.8, 0.26), (1.8, 0.47), (3.5, 0.60)])
for d in (1.0, 2.0, 3.2):
    x = 1/d
    print(f"walking 0.8 m/s at {d} m: true focus speed {0.8/d**2*fm.slope(x):.3f} focus-units/s")
