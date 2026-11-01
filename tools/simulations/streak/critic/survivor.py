"""Critic check: is the T1/T2 crash bad-debt rise a survivorship artifact (fully liquidated borrowers never re-enter)?"""
import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import streak_sim as S
from multiprocessing import Pool
VB = {'T1': 0.003846386016888153, 'T2': 0.003841687463920021, 'T4': 0.007017605556882728}

def debt_at(b, beh, A, tstop):
    """Re-run sim_pos on a truncated path to read debt outstanding just before the crash."""
    A2 = dict(close=A["close"][:tstop], low=A["low"][:tstop], win=A["win"][:tstop])
    old = S.NSTEP
    return A2

def detail(args):
    sd, treat = args
    W = S.world("crash", sd)
    tc = W["h0"] // S.STEP_H
    ce = tc // S.EPOCH_STEPS
    rows = []
    for b in W["bors"]:
        beh0 = S.respond(b, "NONE", 0, 0, 0, VB)
        beh1 = S.respond(b, treat, 0.3, 1.0, S.BUCKET, VB)
        r0 = S.sim_pos(b, beh0, W[b["asset"]])
        r1 = S.sim_pos(b, beh1, W[b["asset"]])
        dead0 = any(f and e < ce for (e, _, f, _) in r0["events"])
        dead1 = any(f and e < ce for (e, _, f, _) in r1["events"])
        rows.append((dead0, dead1, r0["bad"], r1["bad"], r0["interest"], r1["interest"]))
    return sd, treat, rows

if __name__ == "__main__":
    p = Pool(4)
    res = p.map(detail, [(sd, t) for t in ("T1", "T2", "T4") for sd in S.SEEDS])
    for t in ("T1", "T2", "T4"):
        cats = {}
        for sd, tr, rows in res:
            if tr != t: continue
            for d0, d1, b0, b1, i0, i1 in rows:
                k = ("dead-pre-crash in NONE" if d0 else "alive in NONE") + " / " + ("dead in T" if d1 else "alive in T")
                c = cats.setdefault(k, [0, 0.0, 0.0])
                c[0] += 1; c[1] += b1 - b0; c[2] += i1 - i0
        print(f"== {t} crash med/$1: dBad and dInterest per seed by pre-crash survival (epoch granularity) ==")
        for k, c in sorted(cats.items()):
            print(f"  {k:45s} n/seed={c[0]/8:6.1f}  dBad/seed={c[1]/8:9.0f}  dInt/seed={c[2]/8:8.0f}")
