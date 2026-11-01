# pokeSigma timing bias: EWMA per-SAMPLE weight vs per-TIME weight; attacker is the only poker.
import math, random
def est(sig, seed, mode, weight, maxwait, q=0.5, years=2):
    rnd = random.Random(seed); sh = sig/math.sqrt(365*24)
    logp=last=0.0; tlast=0; sd_day=sig/math.sqrt(365); var=sig*sig/365
    lam=math.log(2)/30; a_s=1-0.5**(1/30)
    for t in range(1,int(years*365*24)+1):
        logp += rnd.gauss(0, sh); dt=t-tlast
        if dt<24: continue
        r=logp-last; dtd=dt/24; z=abs(r)/math.sqrt(dtd)
        if mode=='honest': poke = dt==24
        elif mode=='down': poke = (z<=q*sd_day) or dt>=maxwait
        else: poke = (z>=1.5*sd_day) or dt>=maxwait
        if poke:
            w = (1-math.exp(-lam*dtd)) if weight=='time' else a_s
            var=(1-w)*var+w*(r*r/dtd); last=logp; tlast=t
    return math.sqrt(var*365)
print("true sigma 0.70; mean over 8 seeds of final EWMA (2y); attacker is the only poker")
for weight in ('sample','time'):
    for mode,mw in (('honest',0),('down',96),('down',10**9),('up',96),('up',10**9)):
        e=[est(0.7,s,mode,weight,mw) for s in range(1,9)]
        print(f"  weight={weight:6s} mode={mode:6s} maxwait={'inf' if mw>1e6 else mw:>4}: {sum(e)/8:.3f} ({min(e):.3f}-{max(e):.3f})")
