#!/usr/bin/env python3
"""Analysis for test/GhostPassRuleSim.t.sol (research/inverted-ghost.md §10).

Usage:
  FOUNDRY_PROFILE=sims forge test --match-path test/GhostPassRuleSim.t.sol -vv > run.log
  python3 scripts/ghost-pass-rule-analyze.py run.log R     # the CONTACT grind (test_seed*)
  python3 scripts/ghost-pass-rule-analyze.py run.log NC    # the NO-CONTACT grind (test_nc_seed*, live rule)

Prints, per ghost: race-win %, duels/race, the bud's duel-win %, passes of 200
(5 seeds x 40 attempts) with and without the bar for k = 4..8, best-of-40 per
seed at the current k, race-win conditioned on the duel outcome; then the
alternative-N bootstrap and the k window over bar-eligible bud/ghost pairs.
"""
import sys, random
PREFIX = (sys.argv[2] if len(sys.argv) > 2 else "R") + "|"

from collections import defaultdict

log=open(sys.argv[1]).read().splitlines()
G=["B0 brain-untrained","B1 brain-mid","B2 brain-strong","B3 brain-oracle","B4 brain-strong-eps0","S0 script-optimal","S1 script-mediocre","S2 script-opt+advDuel"]
ARMS=["BLIND","MEMORIZER","INTENDED","ORACLE"]
R=defaultdict(dict); SOLO=defaultdict(dict)
for l in log:
    l=l.strip()
    if l.startswith(PREFIX):
        _,a,s,g,h=l.split("|"); b=bytes.fromhex(h[2:])
        R[(a,int(g))][int(s)]=[(b[i]&0x7f, b[i]>>7, b[i+1], b[i+2]) for i in range(0,len(b),3)]
    elif l.startswith("SOLO|"):
        _,a,s,h=l.split("|"); SOLO[a][int(s)]=list(bytes.fromhex(h[2:]))
    elif "GHOST" in l or "INTENDED raised" in l: print(l)
BAR=650
def mean10(sc): return sum(sc)*10//len(sc)
def attempts(races,N=8):
    return [races[i:i+N] for i in range(0,len(races)-N+1,N)]
print("\n== SOLO trial grind (no ghost): per arm meanX10 best/worst, passes of 40 at bar 650 per seed")
for a in ARMS:
    ms=[]; ps=[]
    for s in sorted(SOLO[a]):
        m=[mean10(x) for x in attempts(SOLO[a][s])]; ms+=m; ps.append(sum(v<=BAR for v in m))
    if ms: print(f"{a:10s} best {min(ms)} worst {max(ms)} median {sorted(ms)[len(ms)//2]} passes/40 per seed {ps}")
seeds=sorted({s for k in R for s in R[k]})
print("seeds",seeds)
for g in range(8):
    print(f"\n== GHOST {g} {G[g]}")
    print("arm        raceWin% duels/race budDuelWin% | pass/200 with bar k=4..8 | pass/200 no bar k=4..8 | bestOf40 (bar,k=6) per seed | solo-mean-in-h2h med")
    for a in ARMS:
        d=R.get((a,g),{})
        if not d: continue
        allr=[r for s in seeds for r in d.get(s,[])]
        wins=sum(r[1] for r in allr); du=sum(r[2] for r in allr); bw=sum(r[3] for r in allr)
        wb=[];nb=[]
        for k in range(4,9):
            wb.append(sum(1 for s in seeds for at in attempts(d[s]) if sum(r[1] for r in at)>=k and mean10([r[0] for r in at])<=BAR))
            nb.append(sum(1 for s in seeds for at in attempts(d[s]) if sum(r[1] for r in at)>=k))
        per=[sum(1 for at in attempts(d[s]) if sum(r[1] for r in at)>=6 and mean10([r[0] for r in at])<=BAR) for s in seeds]
        ms=sorted(mean10([r[0] for r in at]) for s in seeds for at in attempts(d[s]))
        print(f"{a:10s} {100*wins/len(allr):6.1f} {du/len(allr):6.2f} {100*bw/max(du,1):6.1f} | {wb} | {nb} | {per} | {ms[len(ms)//2]}")
    # duel conditioning for INTENDED
    for a in ["INTENDED","ORACLE"]:
        d=R.get((a,g),{})
        allr=[r for s in seeds for r in d.get(s,[])]
        won=[r for r in allr if r[2]>0 and r[3]*2>r[2]]; lost=[r for r in allr if r[2]>0 and r[3]*2<r[2]]; none=[r for r in allr if r[2]==0]
        f=lambda L: f"{100*sum(r[1] for r in L)/len(L):.0f}% (n={len(L)})" if L else "-"
        print(f"   {a}: race-win | bud won most duels {f(won)} | lost most {f(lost)} | no duel {f(none)}")
# alternative N via bootstrap from each bud-ghost pair's 320 races
print("\n== ALT N (bootstrap 1500 attempts; mean/max over seeds per bud-ghost pair, mean over seeds): P(pass) with bar")
random.seed(7)
def boot(races,k,N,bar=True,T=1500):
    c=0
    for _ in range(T):
        at=[random.choice(races) for _ in range(N)]
        if sum(r[1] for r in at)>=k and (not bar or mean10([r[0] for r in at])<=BAR): c+=1
    return c/T
for N,ks in [(8,[5,6,7,8]),(12,[8,9,10]),(16,[11,12,13])]:
    for g in range(8):
        row=[]
        for a in ARMS:
            d=R.get((a,g),{})
            vals={k:[boot(d[s],k,N) for s in seeds] for k in ks}
            row.append(a[:4]+":"+" ".join(f"{k}:{sum(v)/len(v):.3f}/{max(v):.3f}" for k,v in vals.items()))
        print(f"N={N} {G[g]:24s} "+" | ".join(row))
# ---- k window over bar-eligible pairs (solo passes >= 20/40)
random.seed(11)
R2={};SOLO2={}
for l in open(sys.argv[1]):
    l=l.strip()
    if l.startswith(PREFIX):
        _,a,s,g,h=l.split("|"); b=bytes.fromhex(h[2:])
        R2[(a,int(s),int(g))]=[(b[i]&0x7f,b[i]>>7) for i in range(0,len(b),3)]
    elif l.startswith("SOLO|"):
        _,a,s,h=l.split("|"); b=list(bytes.fromhex(h[2:]))
        SOLO2[(a,int(s))]=sum(1 for i in range(0,320,8) if sum(b[i:i+8])*10//8<=650)
pairs=[(k,r,sum(x[1] for x in r)/320) for k,r in R2.items() if SOLO2[(k[0],k[1])]>=20]
weak=[p for p in pairs if p[2]<0.5]; eq=[p for p in pairs if 0.5<=p[2]<0.75]; strong=[p for p in pairs if p[2]>=0.75]
print("bar-eligible pairs weak/eq/strong",len(weak),len(eq),len(strong))
def P(r,N,k,T=3000):
    c=0
    for _ in range(T):
        at=random.choices(r,k=N)
        if sum(x[1] for x in at)>=k and sum(x[0] for x in at)*10//N<=650: c+=1
    return c/T
print("N k | weak: max P/attempt, max P(any in 40) | eq: mean P | strong: min P, mean P, expected attempts(min)")
for N,ks in [(8,[6,7,8]),(12,[9,10,11,12]),(16,[12,13,14,15,16])]:
    for k in ks:
        w=[P(r,N,k) for _,r,_ in weak]; e=[P(r,N,k) for _,r,_ in eq]; s=[P(r,N,k) for _,r,_ in strong]
        mw=max(w); print(f"{N:2d} {k:2d} | {mw:.4f} {1-(1-mw)**40:.3f} | {sum(e)/max(len(e),1):.3f} | {min(s):.3f} {sum(s)/len(s):.3f} {1/max(min(s),1e-9):.1f}")
