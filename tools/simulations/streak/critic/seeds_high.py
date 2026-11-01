"""Critic check: per-seed crash dBadDebt at high/$5 for K=3 ramp proxy, and per-seed T4 med/$1 and high/$5."""
import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from multiprocessing import Pool
import streak_sim as S
import hardened_t2k3 as H

def main():
    pool = Pool(4)
    for name, K, floor in H.VARIANTS:
        base = pool.map(H.job, [(K, floor, ("crash", sd, "NONE", "-", 0, 0, 0, None, None)) for sd in S.SEEDS])
        baseN = pool.map(H.job, [(K, floor, ("normal", sd, "NONE", "-", 0, 0, 0, None, None)) for sd in S.SEEDS])
        BY = S.BUCKET * S.EPY
        Vb = {"T2": S.mean(BY / o["w2"] for o in base + baseN), "T4": S.mean(BY / o["w4"] * o["w4_turn"] for o in base + baseN)}
        for lab, k, p in (("high/$5/5K", 1.0, 5.0),):
            tasks = [(K, floor, ("crash", o["seed"], "T2", lab, k, p, 5000.0, Vb,
                                 dict(liq=o["liq_flags"], q0=o["q0"], q4=o["q4"]))) for o in base]
            res = pool.map(H.job, tasks)
            d = [(r["seed"], round(r["bad"] - b["bad"]), r["liq_pos"] - b["liq_pos"], round(r["interest"] - b["interest"])) for r, b in zip(res, base)]
            print(name, lab, "| per-seed (seed, dBad, dLiqPos, dInt):", d)
            print("   mean dBad", round(sum(x[1] for x in d) / len(d)), " seeds with dBad>0:", sum(1 for x in d if x[1] > 0))
        if K == 2.0:
            for lab, k, p in (("med/$1/5K", 0.3, 1.0), ("high/$5/5K", 1.0, 5.0)):
                tasks = [(K, floor, ("crash", o["seed"], "T4", lab, k, p, 5000.0, Vb,
                                     dict(liq=o["liq_flags"], q0=o["q0"], q4=o["q4"]))) for o in base]
                res = pool.map(H.job, tasks)
                d = [(r["seed"], round(r["bad"] - b["bad"])) for r, b in zip(res, base)]
                print("T4", lab, "| per-seed (seed, dBad):", d, " seeds dBad>0:", sum(1 for x in d if x[1] > 0))

if __name__ == "__main__":
    main()
