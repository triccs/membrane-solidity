#!/usr/bin/env python3
"""Driver over the sibling harness streak_sim.py (imported read-only, not edited).

Question: does moving the sigma attractor from 2 to 3 sigma_7d (the kink of the hardened ramp
S = clip((d-1)/2, 0, 1)) and flooring stable sigma at 15%/yr change the crash-regime result
that the T2 sigma-line streak adds bad debt and barely cuts liquidations?

PROXY, stated honestly: the harness models a NOTCH line with all-or-nothing movers, so
"K=3 + floor" approximates the ramp's attractor only; the ramp's partial credit in d in [1,3]
is not modelled (paid as zero here, which is stricter than the ramp).
"""
import sys
from multiprocessing import Pool

import streak_sim as S

VARIANTS = (("T2 as built: K=2, STB sigma 2%", 2.0, None),
            ("K=3 (ramp kink), STB floor 15%", 3.0, 0.15))
RESP = (("med/$1/5K", 0.3, 1.0, 5000.0), ("high/$5/5K", 1.0, 5.0, 5000.0))


def setup(K, floor):
    S.K_SIG = K
    orig = S.line_t2.__wrapped__ if hasattr(S.line_t2, "__wrapped__") else S.line_t2

    def lt2(M, sigma, _o=orig):
        return _o(M, max(sigma, floor) if floor else sigma)
    lt2.__wrapped__ = orig
    S.line_t2 = lt2
    S._WORLDS.clear()


def job(args):
    K, floor, task = args
    setup(K, floor)
    return S.run_case(task)


def main():
    pool = Pool(4)
    for name, K, floor in VARIANTS:
        base = pool.map(job, [(K, floor, (rg, sd, "NONE", "-", 0, 0, 0, None, None))
                              for rg in S.REGIMES for sd in S.SEEDS])
        none = {(o["regime"], o["seed"]): o for o in base}
        BY = S.BUCKET * S.EPY
        Vb = {"T2": S.mean(BY / o["w2"] for o in base)}
        tasks = []
        for rg in S.REGIMES:
            for sd in S.SEEDS:
                o = none[(rg, sd)]
                ni = dict(liq=o["liq_flags"], q0=o["q0"], q4=o["q4"])
                for (lab, k, p, bk) in RESP:
                    tasks.append((K, floor, (rg, sd, "T2", lab, k, p, bk, Vb, ni)))
        res = pool.map(job, tasks)
        print(f"== {name} | V(T2) = {Vb['T2']:.3%} per in-buffer $-yr at $1 ==")
        print(f"{'regime':<7} {'response':<11} {'base liqPos':>11} {'dLiqPos':>8} {'base bad':>9} "
              f"{'dBadDebt':>9} {'dInterest':>10} {'->inframarg':>11} {'->STB':>6} {'movers dn':>9}")
        for rg in S.REGIMES:
            bl = S.mean(none[(rg, sd)]["liq_pos"] for sd in S.SEEDS)
            bb = S.mean(none[(rg, sd)]["bad"] for sd in S.SEEDS)
            bi = S.mean(none[(rg, sd)]["interest"] for sd in S.SEEDS)
            for (lab, *_r) in RESP:
                os_ = [o for o in res if o["regime"] == rg and o["rlabel"] == lab]
                print(f"{rg:<7} {lab:<11} {bl:>11.1f} {S.mean(o['liq_pos'] for o in os_) - bl:>+8.1f} "
                      f"{S.fm(bb):>9} {S.fm(S.mean(o['bad'] for o in os_) - bb):>9} "
                      f"{S.fm(S.mean(o['interest'] for o in os_) - bi):>10} "
                      f"{S.mean(o['sh_infra'] for o in os_):>11.0%} {S.mean(o['sh_stb'] for o in os_):>6.0%} "
                      f"{S.mean(o['movers_down'] for o in os_):>9.0f}")
        print()


if __name__ == "__main__":
    sys.setrecursionlimit(10000)
    main()
