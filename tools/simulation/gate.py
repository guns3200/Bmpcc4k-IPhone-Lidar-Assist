import random, math
from enginesim import rel_sigma
def med(v):
    v=sorted(v); n=len(v); return v[n//2] if n%2 else .5*(v[n//2-1]+v[n//2])
W=dict(window=1.5, min_n=10, max_age=.4, jumpy=.15, max_se=.03, drift_floor=.025, drift_k=3.0, min_conf=.55)
def assess(samples, now, **o):
    P=dict(W); P.update(o)
    rec=[s for s in samples if now-s[0]<=P['window']][::-1]          # newest first
    if not rec or now-rec[0][0]>P['max_age']: return "noSubject",None
    ts=[s[0] for s in rec]; xs=[s[1] for s in rec]; cs=[s[2] for s in rec]
    n=len(xs)
    if n<P['min_n']: return "collecting",None
    mx=med(xs)
    # Theil-Sen slope (robust to the occasional wild reading)
    slopes=[(xs[j]-xs[i])/(ts[j]-ts[i]) for i in range(n) for j in range(i+1,n) if ts[j]!=ts[i]]
    b=med(slopes); a=med([x-b*t for x,t in zip(xs,ts)])
    sig=1.4826*med([abs(x-(a+b*t)) for x,t in zip(xs,ts)])/mx          # scatter AFTER removing any trend
    tm=sum(ts)/n; sxx=sum((t-tm)**2 for t in ts); span=max(ts)-min(ts)
    se_med=1.2533*sig/math.sqrt(n)
    se_drift=1.2*sig/math.sqrt(sxx)*span                                 # std error of the fitted change over the window
    drift=abs(b)*span/mx
    if sig>P['jumpy'] or se_med>P['max_se']: return "unstable",1/mx
    if drift>max(P['drift_floor'],P['drift_k']*se_drift): return "drifting",1/mx
    if med(cs)<P['min_conf']: return "lowConfidence",1/mx
    return "ok",1/(a+b*(max(ts)))                                        # estimate at the newest reading, after removing drift
def gen(fn,secs=2.0,hz=20,conf=.9):
    n=int(secs*hz); return [(i/hz,fn(i/hz),conf) for i in range(n)], n/hz
if __name__=="__main__":
    for noise_mult in (.5,1,2,3):
        rng=random.Random(5); line=[]
        for label,speed in (("still",0),("0.1",.1),("0.2",.2),("0.3",.3),("0.5",.5)):
            ok=0; N=300; errs=[]
            for k in range(N):
                s,end=gen(lambda t:(1/(1.8+speed*t))*(1+rng.gauss(0,rel_sigma(1.8,1.0)*noise_mult)+ (rng.choice([-1,1])*.4 if rng.random()<.025 else 0)))
                v,d=assess(s,end)
                ok+= v=="ok"
                if v=="ok": errs.append(abs(d-(1.8+speed*max(t for t,_,_ in s)))/1.8)
            line.append(f"{label}m/s: pass {ok/N:.0%} err {(sum(errs)/len(errs) if errs else float('nan')):.1%}")
        print(f"noise x{noise_mult}: "+"  ".join(line))
