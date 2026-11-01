#!/usr/bin/env python3
"""Add-on to ux_guard_lens.py: per-epoch co-pay timing (default-on, sim pricing, MBRN $1, 5K/epoch).
ASSUMPTIONS inherited from guard_sim.py. Wash floor 2.92%/$weight is the design's own figure."""
import os, sys, statistics
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from multiprocessing import Pool
import ux_guard_lens as U

FLOOR = 0.0292
def main():
    jobs = [(rg, s) for rg in ("normal", "crash") for s in U.gs.SEEDS]
    with Pool(4) as pool:
        res = pool.map(U.run, jobs)
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        wo, under_cost, tot_cost, windfall, entr = [], 0.0, 0.0, 0.0, []
        for (_, seed, p, bors, off, on, onor) in R:
            W_ep = [0.0] * 13; C_ep = [0.0] * 13
            for b, r in zip(bors, on):
                if not U.default_on(b):
                    continue
                for (h, L, V, x, S, w, cost, share) in r["fl"]:
                    e = (h - 1) // U.HPE
                    W_ep[e] += w; C_ep[e] += cost
            for e in range(12):
                wo.append(W_ep[e])
                tot_cost += C_ep[e]
                if C_ep[e] and U.BUCKET / C_ep[e] < 0.5:
                    under_cost += C_ep[e]
                windfall += max(0.0, U.BUCKET - C_ep[e])
                eq = U.BUCKET / FLOOR
                entr.append(max(0.0, 1 - W_ep[e] / eq))
        n_ep = len(wo)
        print(f"{rg}: organic co-pay weight/epoch min ${min(wo)/1e3:.1f}K p25 ${sorted(wo)[n_ep//4]/1e3:.1f}K "
              f"median ${statistics.median(wo)/1e3:.1f}K p75 ${sorted(wo)[3*n_ep//4]/1e3:.1f}K max ${max(wo)/1e3:.1f}K "
              f"(design quotes the mean)")
        print(f"   share of annual guard cost incurred in epochs where the bucket covers <50% of cost: {100*under_cost/tot_cost:.0f}%")
        print(f"   share of bucket paid ABOVE the epoch's total guard cost (windfall): {100*windfall/(n_ep*U.BUCKET):.0f}%")
        print(f"   wash entrant share at the design's 2.92% floor, MBRN $1: median epoch {100*statistics.median(entr):.0f}%, "
              f"epochs with entrant share >0: {100*sum(1 for x in entr if x>0)/n_ep:.0f}%")

if __name__ == "__main__":
    main()
