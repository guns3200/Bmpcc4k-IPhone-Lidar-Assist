import sys, time
from enginesim import *

USER = dict(tau=0.15, vmax=0.20, dead=0.004)
DFLT = dict(tau=0.25, vmax=0.80, dead=0.004)

def start_of(case): return f_true(1.0 / case.scn.dist(0.0))

def f_shipped(s, interp="linear", extrap="linear"):
    return lambda c: Shipped(Map(c.marks, interp, extrap), start_of(c), s["tau"], s["vmax"], s["dead"])

def f_new(s, accel=0.25, **kw):
    return lambda c: New(Map(c.marks, "pchip", "hold"), start_of(c), Params(tau=s["tau"], **kw), s["vmax"], s["dead"], accel)

AGG = ["rms", "max", "in_tol", "wobble", "wobble_p2p", "latency", "overshoot", "recovery"]
def aggregate(res):
    out = {}
    for k in AGG:
        v = [r[k] for r in res.values() if k in r]
        out[k] = sum(v) / len(v) if v else float("nan")
    return out

def table(rows):
    print(f"{'controller':34s}" + "".join(f"{k:>10s}" for k in AGG))
    for name, res in rows:
        a = aggregate(res)
        print(f"{name:34s}" + "".join(f"{a[k]:10.4f}" for k in AGG))

if __name__ == "__main__":
    t0 = time.time()
    for label, s in (("USER settings tau=0.15 vmax=0.20", USER), ("DEFAULT settings tau=0.25 vmax=0.80", DFLT)):
        print("\n=====", label)
        rows = [
            ("shipped (linear map)", evaluate(f_shipped(s))),
            ("shipped + pchip/hold map", evaluate(f_shipped(s, "pchip", "hold"))),
            ("engine: no lead/adapt, rate-limit", evaluate(f_new(s, accel=0.0))),
            ("engine: + accel profile 0.25 s", evaluate(f_new(s))),
            ("engine: + lead 0.10", evaluate(f_new(s, lead=0.10))),
            ("engine: + adapt 1.5", evaluate(f_new(s, adapt=1.5))),
            ("engine: lead 0.10 + adapt 1.5", evaluate(f_new(s, lead=0.10, adapt=1.5))),
        ]
        table(rows)
    print("elapsed %.1f s" % (time.time() - t0))
