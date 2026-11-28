from scoring import *

CANDS0 = {
 "A still.45 v0.02 lead.12 nref0   dead.010": (dict(still_tau=0.45, v0=0.02, lead=0.12, noise_ref=0.0), 0.010),
 "B still.45 v0.03 lead.10 nref.05 dead.008": (dict(still_tau=0.45, v0=0.03, lead=0.10, noise_ref=0.05), 0.008),
 "C still.60 v0.025 lead.10 nref0  dead.008": (dict(still_tau=0.60, v0=0.025, lead=0.10, noise_ref=0.0), 0.008),
 "D still.60 v0.025 lead.10 nref.05 dead.008": (dict(still_tau=0.60, v0=0.025, lead=0.10, noise_ref=0.05), 0.008),
}
CASES = [
 ("baseline", {}), ("noise x0.5", dict(noise_mult=0.5)), ("noise x2", dict(noise_mult=2.0)), ("noise x3", dict(noise_mult=3.0)),
 ("body plan 1.5/3/5", dict(plan=(1.5, 3.0, 5.0))), ("object plan 1/2.5/5", dict(plan=(1.0, 2.5, 5.0))),
 ("vmax 0.5", dict(vmax=0.5)), ("tau.25 vmax.8", dict(vmax=0.8, tau=0.25)), ("tau .4", dict(tau=0.4)),
]
def go(kw, params, dead):
    noise_mult = kw.get("noise_mult", 1.0); plan = kw.get("plan", (0.8, 1.8, 3.5))
    s = dict(tau=kw.get("tau", 0.15), vmax=kw.get("vmax", 0.20), dead=dead)
    scns = scenarios()
    for sc in scns: sc.noise *= noise_mult
    ship = aggregate(evaluate(f_shipped(dict(s, dead=0.004)), seeds=range(10), plan=plan, scns=scns))
    new = aggregate(evaluate(f_new(s, accel=0.0, **params), seeds=range(10), plan=plan, scns=scns))
    return ship, new


FINAL = {"F still.50 v0.025 lead.10 nref0 dead.008": (dict(still_tau=0.50, v0=0.025, lead=0.10, noise_ref=0.0), 0.008)}
for name,(params,dead) in FINAL.items():
    print("###",name); worst=0
    print(f"{'case':22s}{'score':>7s}{'rms':>7s}{'max':>7s}{'wobExc':>8s}{'wobP2P':>8s}{'lat':>7s}{'recov':>7s}{'inTol':>7s}{'inTol_s':>8s}")
    for cname,kw in CASES:
        ship,new=go(kw,params,dead); c,_=composite(new,ship); worst=max(worst,c)
        print(f"{cname:22s}{c:7.3f}{new['rms']/ship['rms']:7.2f}{new['max']/ship['max']:7.2f}{new['wobble']/ship['wobble']:8.2f}{new['wobble_p2p']/ship['wobble_p2p']:8.2f}{new['latency']/ship['latency']:7.2f}{new['recovery']/ship['recovery']:7.2f}{new['in_tol']:7.2f}{ship['in_tol']:8.2f}")
    print("worst",round(worst,3))
