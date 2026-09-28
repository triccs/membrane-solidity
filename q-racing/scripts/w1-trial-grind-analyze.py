#!/usr/bin/env python3
"""Analysis for test/W1TrialGrindSim.t.sol (research/inverted-ghost.md §11).

Usage: FOUNDRY_PROFILE=sims forge test --match-path test/W1TrialGrindSim.t.sol --match-test test_tab_seed -vv > run.log
       python3 scripts/w1-trial-grind-analyze.py run.log [more.log ...]
Prints, per kind x candidate trial x arm: best/median/worst attempt mean, DNF%,
passes of 40 per seed at bars 550/600/650/700, and whether any bar separates the
INTENDED worst from the luck arms' best."""
import sys
from collections import defaultdict
D=defaultdict(dict)  # (kind,cand,arm) -> seed -> races
OPT={}
for f in sys.argv[1:]:
    for l in open(f):
        l=l.strip()
        if l.startswith("G|"):
            _,k,arm,s,c,h=l.split("|"); D[(k,c,arm)][int(s)]=list(bytes.fromhex(h[2:]))
        elif l.startswith("OPT|"):
            p=l.split("|"); OPT[p[1]]=int(p[2])
        elif l.startswith("INTENDED|"): print(l)
def att(r): return [r[i:i+8] for i in range(0,len(r),8)]
def mean(a): return sum(a)*10//8
kinds=sorted({k for k,_,_ in D}); cands=sorted({c for _,c,_ in D})
BARS=[450,500,550,600,650,700,750]
for k in kinds:
  for c in cands:
    print(f"\n=== {k} {c} opt {OPT.get(c)}")
    arms=sorted({a for kk,cc,a in D if kk==k and cc==c}, key=lambda a:(a!='INTENDED',a))
    sep_int=0; sep_mem=10**9
    for a in arms:
        d=D[(k,c,a)]; ms=[mean(x) for s in d for x in att(d[s])]
        allr=[r for s in d for r in d[s]]; dnf=100*sum(r>=100 for r in allr)/len(allr)
        per={b:[sum(mean(x)<=b for x in att(d[s])) for s in sorted(d)] for b in BARS}
        print(f"{a:9s} seeds {len(d)} mean best/med/worst {min(ms)}/{sorted(ms)[len(ms)//2]}/{max(ms)} DNF% {dnf:5.1f} | "+" ".join(f"{b}:{per[b]}" for b in (550,600,650,700)))
        if a=='INTENDED': sep_int=max(ms)
        elif a!='INTENDED': sep_mem=min(sep_mem,min(ms))
    print(f"  WINDOW: intended worst {sep_int} vs luck-arm best {sep_mem} -> {'SEPARATES' if sep_int<sep_mem else 'overlap'}")
