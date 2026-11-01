"""Split guard_net_spec's borrower net into liquidation loss, guard cost, liq volume, liq positions (default-on)."""
import os, sys
sys.path.insert(0, "tools/simulations/streak/critic")
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from multiprocessing import Pool
import guard_net_spec as G
import guard_sim as gs

def main():
    jobs = [(rg, s) for rg in ("normal", "crash") for s in gs.SEEDS]
    with Pool(4) as pool:
        res = pool.map(G.run, jobs)
    ch = lambda b: b["optout_def"] >= G.OPT[b["type"]]
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]; n = len(R)
        def agg(f):
            t = dict(liq_loss=0.0, g_cost=0.0, liq_vol=0.0, liq_any=0.0, g_fires=0.0)
            for x in R:
                for i, b in enumerate(x[2]):
                    r = f(x, i, b)
                    for k in t: t[k] += r[k] / n
            return t
        b0 = agg(lambda x, i, b: x[3][i])
        print(rg, "NONE", {k: round(v) for k, v in b0.items()})
        for vi, (name, _) in enumerate(G.VARIANTS):
            t = agg(lambda x, i, b, vi=vi: x[4][vi][i] if ch(b) else x[3][i])
            print(rg, name, {k: round(v) for k, v in t.items()})

if __name__ == "__main__":
    main()
