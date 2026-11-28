from compare import *

class Oracle:
    def __init__(self, c, inner): self.c, self.inner = c, inner
    def tick(self, t, z, conf):
        return self.inner.tick(t, None if z is None else 1.0 / self.c.scn.dist(t), 1.0)

def show(name, res):
    print("\n--", name)
    print(f"{'scenario':16s}" + "".join(f"{k:>10s}" for k in AGG))
    for sn, r in res.items():
        print(f"{sn:16s}" + "".join((f"{r[k]:10.4f}" if k in r else f"{'':>10s}") for k in AGG))

s = USER
FROZEN = dict(still_tau=0.50, v0=0.025, lead=0.10, noise_ref=0.0)     # what FocusEngine.swift uses
show("shipped (user settings)", evaluate(f_shipped(s)))
show("FROZEN engine, user's saved dead zone", evaluate(f_new(s, accel=0.0, **FROZEN)))
show("FROZEN engine, dead zone 0.008 (suggested optional)", evaluate(f_new(dict(s, dead=0.008), accel=0.0, **FROZEN)))
mk = f_new(s, accel=0.0, **FROZEN)
show("ORACLE: perfect distance, same map and controller (the floor from the map + lens plant alone)",
     evaluate(lambda c: Oracle(c, mk(c))))
