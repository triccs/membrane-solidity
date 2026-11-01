#!/usr/bin/env python3
"""Per-seed crash bad-debt deltas for hardened_t2k3 variants (is the +bad-debt effect robust?)."""
from multiprocessing import Pool
import streak_sim as S
import hardened_t2k3 as H

def main():
    pool = Pool(4)
    for name, K, floor in H.VARIANTS:
        base = pool.map(H.job, [(K, floor, ("crash", sd, "NONE", "-", 0, 0, 0, None, None)) for sd in S.SEEDS])
        BY = S.BUCKET * S.EPY
        # Vb must match the both-regime mean used in hardened_t2k3; recompute with normal too
        baseN = pool.map(H.job, [(K, floor, ("normal", sd, "NONE", "-", 0, 0, 0, None, None)) for sd in S.SEEDS])
        Vb = {"T2": S.mean(BY / o["w2"] for o in base + baseN)}
        tasks = [(K, floor, ("crash", o["seed"], "T2", "med/$1/5K", 0.3, 1.0, 5000.0, Vb,
                             dict(liq=o["liq_flags"], q0=o["q0"], q4=o["q4"]))) for o in base]
        res = pool.map(H.job, tasks)
        d = [(r["seed"], round(r["bad"] - b["bad"]), r["liq_pos"] - b["liq_pos"]) for r, b in zip(res, base)]
        print(name, "| per-seed (seed, dBadDebt $, dLiqPos):", d)

if __name__ == "__main__":
    main()
