"""UX/fairness lens on the hardened Leg A (stdlib, seeded). ALL INPUTS ARE ASSUMPTIONS.
Leg A as specified: credit per interval = dI * S(min(d_prev, d_now)), S=clip((d-1)/2,0,1),
d=(1-LTV/maxLTV)/(sig_used*sqrt(7/365)). Debt, rate, collateral fixed (passive borrower), so
dI is proportional to elapsed time. Price = hourly GBM (~1h TWAP). One 30-day epoch.
Regimes: P = owner only claims (checkpoint at epoch start/end); D = owner checkpoints daily;
H = owner checkpoints hourly (bot); PG = P plus a greedy peer who checkpoints whenever S(now) < S(last ckpt)-0.02;
fair = time-average of S(d_t).  Reports credit as share of the epoch's interest."""
import math, random
random.seed(11)
MAXLTV=0.80; SIG_TRUE=0.70; SIG_USED=0.75; H=720
s7=SIG_USED*math.sqrt(7/365)
def S(d): return min(1.0,max(0.0,(d-1)/2))
def dval(ltv): return (1-ltv/MAXLTV)/s7
def path(sig, drift=0.0):
    sh=sig/math.sqrt(365*24); p=[1.0]
    for _ in range(H): p.append(p[-1]*math.exp(drift/H-0.5*sh*sh+sh*random.gauss(0,1)))
    return p
def credit(Ss, ck):
    ck=sorted(set(ck)); c=0.0
    for a,b in zip(ck,ck[1:]): c+=(b-a)*S_min(Ss[a],Ss[b])
    return c/H
def S_min(a,b): return min(a,b)
def greedy(Ss):
    ck=[0]; last=Ss[0]
    for t in range(1,H):
        if Ss[t] < last-0.02: ck.append(t); last=Ss[t]
    ck.append(H); return ck
def q(v,f): v=sorted(v); return v[int(f*(len(v)-1))]
def run(L0, sig, drift, N=1500):
    out={k:[] for k in ('fair','P','D','H','PG')}
    for _ in range(N):
        p=path(sig,drift); Ss=[S(dval(L0/x)) for x in p]
        out['fair'].append(sum(Ss[1:])/H)
        out['P'].append(credit(Ss,[0,H]))
        out['D'].append(credit(Ss,list(range(0,H+1,24))))
        out['H'].append(credit(Ss,list(range(0,H+1))))
        out['PG'].append(credit(Ss,greedy(Ss)))
    return out
for reg,sig,drift in (('normal',SIG_TRUE,0.0),('crash-month',1.0,-0.30)):
    print(f"== {reg}: true sigma {sig:.0%}, 30d drift {drift:+.0%}, sigma_used {SIG_USED:.0%} locked ==")
    print(" LTV0   d0    S0  | mean credit share: fair   P(claim only)  D(daily)  H(hourly bot)  PG(passive+griefer) | P: p10/p90  P(zero)  | PG P(zero)")
    for L0 in (0.45,0.55,0.60,0.65,0.70):
        o=run(L0,sig,drift); m=lambda k: sum(o[k])/len(o[k])
        z=lambda k: sum(1 for x in o[k] if x<=1e-9)/len(o[k])
        print(f" {L0:.2f}  {dval(L0):4.2f}  {S(dval(L0)):4.2f} |        {m('fair'):.3f}   {m('P'):.3f}          {m('D'):.3f}     {m('H'):.3f}          {m('PG'):.3f}              | {q(o['P'],.1):.2f}/{q(o['P'],.9):.2f}  {z('P'):5.1%}   | {z('PG'):5.1%}")
# post-liquidation state
B=MAXLTV-0.03
print(f"\nPost partial-liquidation (restore to B={B:.2f}): d={dval(B):.2f} S={S(dval(B)):.2f}")
for tgt,name in ((MAXLTV*(1-s7),'S>0'),(MAXLTV*(1-3*s7),'S=1')):
    print(f"  to reach {name} (LTV<={tgt:.3f}): repay {1-tgt/B:.1%} of remaining debt, or add {B/tgt-1:.1%} collateral")
# epoch-boundary sigma roll: daily EWMA (30d half-life) of true 70% sigma, epoch-to-epoch change in S at fixed LTV
lam=0.5**(1/30); random.seed(5); v=(SIG_TRUE**2)/365; rolls=[]
sig_ep=[]
for day in range(1,365*4+1):
    r=random.gauss(0,SIG_TRUE/math.sqrt(365)); v=lam*v+(1-lam)*r*r
    if day%30==0 and day>180: sig_ep.append(max(0.5,math.sqrt(v*365)))
for L0 in (0.55,0.60,0.65):
    ds=[]
    for a,b in zip(sig_ep,sig_ep[1:]):
        ka=a*math.sqrt(7/365); kb=b*math.sqrt(7/365)
        Sa=S((1-L0/MAXLTV)/ka); Sb=S((1-L0/MAXLTV)/kb); ds.append(abs(Sb-Sa))
    print(f"Epoch roll of EWMA sigma (no stress leg), LTV {L0}: median |dS| {q(ds,.5):.3f}  p90 {q(ds,.9):.3f}  max {max(ds):.3f}")
print("sigma_used epochs range:", f"{min(sig_ep):.2f}-{max(sig_ep):.2f}")
