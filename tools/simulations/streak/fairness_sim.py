"""User-fairness sim for SS-L (literal build). stdlib only, seeded.
ALL INPUTS ARE ASSUMPTIONS. Price = hourly GBM (TWAP smoothing ignored).
Low-price log assumed fully policed (someone records every hour).
SS-L rule modelled: interval (t_{k-1}, t_k] is SAFE iff debt/(coll*min_price_in_interval) <= edge;
SAFE intervals earn D*dt (dt capped at 30d); otherwise 0. Passive = no action ever.
'dayBucket' variant: for days before the current day the log only has DAILY minima,
so the start-day of an interval is judged on that whole calendar day's min (pre-interval prices included).
Active = deleverages back to L0 the hour after hourly LTV >= trigger (each action = an observation)."""
import math, random, statistics as st
random.seed(7)
H = 24; DAYS = 365; N = 600
SIG = 0.65; MAXLTV = 0.80; EDGE = MAXLTV - 0.03 - 0.05  # 0.72
TTD = 0.04
def path():
    s = SIG/math.sqrt(365*H); p=[1.0]
    for _ in range(DAYS*H):
        p.append(p[-1]*math.exp(-0.5*s*s + s*random.gauss(0,1)))
    return p
paths=[path() for _ in range(N)]
def run(p, L0, cad_h, daybucket=False, active=None, cap_h=30*H):
    # collateral normalised so coll*p0 = 1, debt = L0
    coll = 1.0; debt = L0; last = 0; earned = 0.0; held = 0.0
    obs = set(range(0, DAYS*H+1, cad_h)); obs.add(DAYS*H)
    band_h = 0; liq = False; acts = 0
    pend_act = None
    for t in range(1, DAYS*H+1):
        ltv = debt/(coll*p[t])
        held += debt
        if ltv > MAXLTV: band_h += 1
        else: band_h = 0
        if ltv > MAXLTV*(1+TTD) or band_h >= 8:  # crude liquidation trigger
            liq = True; break
        is_obs = t in obs
        if active and pend_act is not None and t >= pend_act:
            is_obs = True
        if is_obs:
            lo = t-1  # interval hours (last, t]
            start = last+1
            if daybucket:
                start = (last//H)*H  # whole start calendar day bucket
                start = max(start, 1)
            pmin = min(p[start:t+1])
            dt = min(t-last, cap_h)
            stress = debt/(coll*pmin)
            if stress <= EDGE: earned += debt*dt
            last = t
            if active and pend_act is not None and t >= pend_act:
                # deleverage to L0 by repaying debt
                debt = L0*coll*p[t]; pend_act=None; acts += 1
        if active and pend_act is None and ltv >= active:
            pend_act = t+1
    return earned/held if held else 0.0, liq, acts
def summ(xs):
    xs=sorted(xs); n=len(xs)
    return f"mean {st.mean(xs):.2f} p10 {xs[n//10]:.2f} p50 {xs[n//2]:.2f} p90 {xs[9*n//10]:.2f}"
print(f"WETH sigma={SIG}, maxLTV={MAXLTV}, buffer edge={EDGE:.2f}, {N} paths x {DAYS}d hourly, fully policed log")
for L0 in (0.50, 0.60, 0.65):
    print(f"\nStart LTV {L0} (passive): share of held dollar-days credited")
    res={}
    for name,cad,db in (("daily ckpt",24,False),("weekly ckpt",168,False),("30d ckpt",720,False),("daily ckpt, day-bucket log",24,True)):
        r=[run(p,L0,cad,db) for p in paths]
        fr=[x[0] for x in r]; res[name]=fr
        print(f"  {name:28s} {summ(fr)}  liquidated {sum(x[1] for x in r)/N:.0%}")
    ratio=[ (m/d if d>0 else float('nan')) for m,d in zip(res['30d ckpt'],res['daily ckpt']) if d>0]
    print(f"  same path, 30d vs daily checkpointer: mean ratio {st.mean(ratio):.2f}, p10 {sorted(ratio)[len(ratio)//10]:.2f}")
print("\nActive borrower (deleverage to start LTV one hour after hourly LTV >= 0.70), 30d ckpt otherwise:")
for L0 in (0.60, 0.65):
    r=[run(p,L0,720,False,active=0.70) for p in paths]
    print(f"  L0={L0}: {summ([x[0] for x in r])}  liquidated {sum(x[1] for x in r)/N:.0%}  mean actions/yr {st.mean(x[2] for x in r):.1f}")
# gas-indexed chunk floor -> full-liquidation (s=1) threshold
print("\nChunk floor => positions fully liquidated on first chunk (s=1) below debt of:")
for gw in (5,20,50,100):
    stip=20*gw/5; floor=max(2000, stip*50)
    print(f"  basefee {gw:>3} gwei: chunk floor ${floor:,.0f} -> s=1 below ${2*floor:,.0f} debt (restore-to-B partial otherwise ~19-47%)")
