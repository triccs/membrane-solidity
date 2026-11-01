"""Critic check: debt and LTV outstanding at the crash hour, NONE vs T1/T2/T4 (med, $1, 5K)."""
import os, sys, inspect
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import streak_sim as S
from multiprocessing import Pool
VB = {'T1': 0.003846386016888153, 'T2': 0.003841687463920021, 'T4': 0.007017605556882728}
src = inspect.getsource(S.sim_pos).replace("return dict(w0=w0,", "return dict(Dend=D if alive else 0.0, Cend=C, w0=w0,")
src = src.replace("def sim_pos(", "def sim_pos_x(")
exec(src, S.__dict__)

def run(args):
    sd, treat = args
    W = S.world("crash", sd)
    tc = W["h0"] // S.STEP_H          # first step containing the crash
    full = S.NSTEP
    D = {}
    for tr in ("NONE", treat):
        tot_d = 0.0; tot_w = 0.0; bad = 0.0; lev_d = 0.0
        for b in W["bors"]:
            beh = S.respond(b, tr, 0.3, 1.0, S.BUCKET, VB)
            S.NSTEP = tc
            r = S.sim_pos_x(b, beh, W[b["asset"]])
            S.NSTEP = full
            r2 = S.sim_pos_x(b, beh, W[b["asset"]])
            tot_d += r["Dend"]; bad += r2["bad"]
            if r["Dend"] > 0:
                cv = r["Cend"] * W[b["asset"]]["close"][tc - 1]
                tot_w += r["Dend"] * (r["Dend"] / cv)
                if b["type"] == "levered": lev_d += r["Dend"]
        D[tr] = (tot_d, tot_w / tot_d if tot_d else 0, bad, lev_d)
    return sd, treat, D

if __name__ == "__main__":
    p = Pool(4)
    res = p.map(run, [(sd, t) for t in ("T1", "T2", "T4") for sd in S.SEEDS])
    for t in ("T1", "T2", "T4"):
        rows = [r for r in res if r[1] == t]
        n = len(rows)
        d0 = sum(r[2]["NONE"][0] for r in rows) / n; d1 = sum(r[2][t][0] for r in rows) / n
        l0 = sum(r[2]["NONE"][1] for r in rows) / n; l1 = sum(r[2][t][1] for r in rows) / n
        b0 = sum(r[2]["NONE"][2] for r in rows) / n; b1 = sum(r[2][t][2] for r in rows) / n
        v0 = sum(r[2]["NONE"][3] for r in rows) / n; v1 = sum(r[2][t][3] for r in rows) / n
        print(f"{t}: debt at crash NONE ${d0/1e6:.2f}M -> {t} ${d1/1e6:.2f}M ({d1/d0-1:+.1%}); levered debt ${v0/1e6:.2f}M -> ${v1/1e6:.2f}M ({v1/v0-1:+.1%}); "
              f"debt-wtd LTV {l0:.3f} -> {l1:.3f}; bad ${b0/1e3:.1f}K -> ${b1/1e3:.1f}K; bad per $ debt-at-crash {b0/d0*1e4:.1f}bp -> {b1/d1*1e4:.1f}bp")
        for sd, tr, D in rows:
            print(f"   seed {sd}: debt {D['NONE'][0]/1e6:.2f}->{D[t][0]/1e6:.2f}M  bad {D['NONE'][2]/1e3:.1f}->{D[t][2]/1e3:.1f}K")
