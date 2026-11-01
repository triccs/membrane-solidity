#!/usr/bin/env python3
"""UX / user-fairness lens on the guard + co-pay design (stdlib, seeded; reuses guard_sim.py worlds).
Every market/behaviour input is an ASSUMPTION inherited from guard_sim.py.
Parts:
  1. 'Guard on, still liquidated' counts (sim pricing vs spec's oracle-priced in-kind delivery).
  2. Fire regret: price 24h / 7d after each fire vs at fire; fires with no counterfactual liquidation.
  3. Per-epoch co-pay: per-$-weight prize and coverage of guard cost by epoch (lottery / crash dilution).
  4. Opt-out sensitivity: headline depends on levered borrowers keeping the default.
  5. Fires per guarded position per year by type (alert fatigue) and forced-sale volume vs no guard.
"""
import os, types, statistics
from multiprocessing import Pool

HERE = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(HERE, "guard_sim.py")).read()
def rep(old, new, cnt=1):
    global src
    assert src.count(old) == cnt, (old, src.count(old))
    src = src.replace(old, new)
rep("guard_first = guard and g_trig <= L < 0.97 and u2 >= p_miss and (not imm or u1 >= p_lw)",
    "guard_first = guard and g_trig <= L < 0.97 and u2 >= p_miss and (not imm or u1 >= p_lw)"
    " and (not gp.get('oracle_priced') or (1 + gp['bonus']) * S / P * (1 - G_SLIP) >= 1.0)")
rep("t0=0.0, t0_liq=0.0, t0x=0.0, tc=0.0, tcg=0.0, t1=0.0, alive=1)",
    "t0=0.0, t0_liq=0.0, t0x=0.0, tc=0.0, tcg=0.0, t1=0.0, alive=1)\n    r['fl'] = []; r['lh'] = []")
rep('r["g_fires"] += 1',
    'r["g_fires"] += 1; r["fl"].append((h, L, V, x, S, (V * (min(L, M) - max(g_tgt, W)) if L > W else 0.0), x * c, x / D))')
rep('r["liq_ev"] += 1', 'r["liq_ev"] += 1; r["lh"].append(h)', 2)
gs = types.ModuleType("gs"); gs.__dict__["__name__"] = "gs"
exec(compile(src, "guard_sim_patched_ux", "exec"), gs.__dict__)
NH, HPE, BUCKET = gs.NH, gs.HPE, gs.BUCKET

OPT = {"careful": 0.5, "average": 0.5, "levered": 0.3, "passive": 0.0}
def default_on(b, opt=OPT):
    return b["optout_def"] >= opt[b["type"]]

def run(args):
    regime, seed = args
    p, twap = gs.gen_price(regime, seed)
    win = gs.vol_tracker(p)
    bors = gs.gen_borrowers(seed)
    off = [gs.sim_pos(b, twap, win, False, p) for b in bors]
    on = [gs.sim_pos(b, twap, win, True, p) for b in bors]
    onor = [gs.sim_pos(b, twap, win, True, p, dict(gs.GUARD_BASE, oracle_priced=True)) for b in bors]
    return regime, seed, p, bors, off, on, onor

def pct(a, b): return 100.0 * a / b if b else 0.0

def main():
    jobs = [(rg, s) for rg in ("normal", "crash") for s in gs.SEEDS]
    with Pool(4) as pool:
        res = pool.map(run, jobs)
    print("UX/fairness lens on guard+co-pay | reuses guard_sim.py worlds; all inputs ASSUMPTIONS")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        print(f"\n===== {rg} (mean over {len(R)} seeds unless stated) =====")
        # 1. guard on, still liquidated
        for label, idx in (("sim pricing (spot)", 5), ("spec: oracle-priced in-kind", 6)):
            g = gl = gf = 0
            bytype = {}
            for (_, _, p, bors, off, on, onor) in R:
                rows = on if idx == 5 else onor
                for b, r in zip(bors, rows):
                    if not default_on(b):
                        continue
                    g += 1
                    t = bytype.setdefault(b["type"], [0, 0])
                    t[0] += 1
                    if r["liq_any"]:
                        gl += 1; t[1] += 1
                        if r["g_fires"] > 0:
                            gf += 1
            n = len(R)
            print(f"  [1] default-on, {label:28s}: guarded positions {g / n:6.1f}  guarded AND liquidated {gl / n:6.1f}"
                  f" ({pct(gl, g):4.1f}%)  of which guard had fired before/around {pct(gf, gl):4.1f}%  by type: "
                  + ", ".join(f"{k} {pct(v[1], v[0]):.0f}%" for k, v in sorted(bytype.items())))
        # 2. regret
        fires = up24 = up7 = noliq7 = noliq30 = 0
        sold = sold_noliq30 = 0.0
        pos_fired = pos_fired_never_liq = 0
        delev_share = []
        for (_, _, p, bors, off, on, onor) in R:
            for b, r0, r in zip(bors, off, on):
                if not default_on(b) or not r["fl"]:
                    continue
                pos_fired += 1
                if not r0["lh"]:
                    pos_fired_never_liq += 1
                for (h, L, V, x, S, w, cost, share) in r["fl"]:
                    fires += 1
                    sold += x
                    delev_share.append(share)
                    if h + 24 <= NH and p[h + 24] > S: up24 += 1
                    if h + 168 <= NH and p[h + 168] > S: up7 += 1
                    if not any(h <= lh <= h + 168 for lh in r0["lh"]): noliq7 += 1
                    if not any(h <= lh <= h + 720 for lh in r0["lh"]):
                        noliq30 += 1; sold_noliq30 += x
        print(f"  [2] fires {fires / len(R):.0f}/yr; price higher 24h later {pct(up24, fires):.0f}%, 7d later {pct(up7, fires):.0f}%;"
              f" no counterfactual liquidation within 7d {pct(noliq7, fires):.0f}%, within 30d {pct(noliq30, fires):.0f}%"
              f" (${sold_noliq30 / len(R) / 1e6:.2f}M/yr of ${sold / len(R) / 1e6:.2f}M debt-repaid by fires)")
        print(f"      fired positions {pos_fired / len(R):.0f}; never liquidated all year without the guard: "
              f"{pos_fired_never_liq / len(R):.0f} ({pct(pos_fired_never_liq, pos_fired):.0f}%);"
              f" median share of debt repaid per fire {statistics.median(delev_share):.1%}")
        # 3. per-epoch co-pay
        prizes, covs, perfire = [], [], []
        zero_ep = 0
        crash_cov = []
        for (_, seed, p, bors, off, on, onor) in R:
            ne = NH // HPE + 1
            W_ep = [0.0] * ne; C_ep = [0.0] * ne; F_ep = [[] for _ in range(ne)]
            for b, r in zip(bors, on):
                if not default_on(b):
                    continue
                for (h, L, V, x, S, w, cost, share) in r["fl"]:
                    e = (h - 1) // HPE
                    W_ep[e] += w; C_ep[e] += cost; F_ep[e].append((w, cost))
            # crash epoch = epoch with largest 48h drawdown
            worst_e, worst = 0, 0.0
            for h in range(48, NH + 1, 6):
                dd = p[h] / max(p[h - 48:h + 1]) - 1
                if dd < worst:
                    worst, worst_e = dd, (h - 1) // HPE
            for e in range(12):
                if W_ep[e] <= 0:
                    zero_ep += 1
                    continue
                prize = BUCKET * 1.0 / W_ep[e]          # $ of MBRN at $1 per $ weight
                prizes.append(prize)
                cov = BUCKET * 1.0 / C_ep[e] if C_ep[e] else 0.0
                covs.append(cov)
                for (w, cost) in F_ep[e]:
                    if cost > 0:
                        perfire.append(prize * w / cost)
                if e == worst_e:
                    crash_cov.append((cov, prize, len(F_ep[e])))
        qs = lambda a: (min(a), statistics.median(a), max(a)) if a else (0, 0, 0)
        pq, cq = qs(prizes), qs(covs)
        pf = sorted(perfire)
        print(f"  [3] co-pay at MBRN $1, 5K/epoch, default-on: per-$weight prize by epoch min {pq[0]:.2%} med {pq[1]:.2%} max {pq[2]:.2%};"
              f" bucket / that epoch's total guard cost min {cq[0]:.0%} med {cq[1]:.0%} max {cq[2]:.0%}; epochs with zero fires {zero_ep}")
        print(f"      per-fire co-pay / own fire cost: p10 {pf[len(pf) // 10]:.0%} median {pf[len(pf) // 2]:.0%} p90 {pf[9 * len(pf) // 10]:.0%} max {pf[-1]:.0f}x")
        if crash_cov:
            print("      sharpest-48h-drawdown epoch per seed: coverage " + ", ".join(f"{c:.0%}" for c, _, _ in crash_cov)
                  + " | fires " + ", ".join(str(n) for _, _, n in crash_cov))
        # 4. opt-out sensitivity
        for name, opt in (("sim default-on (levered keep 70%)", OPT),
                          ("levered keep 20%", dict(OPT, levered=0.8)),
                          ("levered keep 0%", dict(OPT, levered=1.01))):
            lp = net = 0.0
            for (_, _, p, bors, off, on, onor) in R:
                for b, r0, r in zip(bors, off, on):
                    rr = r if default_on(b, opt) else r0
                    lp += rr["liq_any"]; net += rr["liq_loss"] + rr["g_cost"]
            base_lp = sum(r0["liq_any"] for (_, _, p, bors, off, on, onor) in R for r0 in off)
            base_net = sum(r0["liq_loss"] for (_, _, p, bors, off, on, onor) in R for r0 in off)
            print(f"  [4] {name:34s}: liquidated positions {lp / len(R):6.1f} vs none {base_lp / len(R):6.1f};"
                  f" borrower liq loss+guard cost {100 * (net / base_net - 1):+.0f}%")
        # 5. fires per guarded position per year by type; forced-sale volume
        ft = {}
        for (_, _, p, bors, off, on, onor) in R:
            for b, r in zip(bors, on):
                if default_on(b):
                    t = ft.setdefault(b["type"], [0, 0])
                    t[0] += 1; t[1] += r["g_fires"]
        print("  [5] fires per guarded position-year: " + ", ".join(f"{k} {v[1] / v[0]:.1f}" for k, v in sorted(ft.items())))
        fv_none = sum(r0["liq_vol"] for (_, _, p, bors, off, on, onor) in R for r0 in off) / len(R)
        fv_on = sum((r["liq_vol"] + r["g_vol"]) if default_on(b) else r0["liq_vol"]
                    for (_, _, p, bors, off, on, onor) in R for b, r0, r in zip(bors, off, on)) / len(R)
        print(f"      forced debt repaid by liquidation+guard: none ${fv_none / 1e6:.2f}M vs default-on ${fv_on / 1e6:.2f}M/yr")

if __name__ == "__main__":
    main()
