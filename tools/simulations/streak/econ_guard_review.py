#!/usr/bin/env python3
"""Economics-lens review of the guard + co-pay design (stdlib, seeded; reuses guard_sim.py worlds).

Every market/behaviour input is an ASSUMPTION inherited from guard_sim.py unless stated.
Parts:
  1. Co-pay incidence by borrower type (default-on): who receives the 5K, vs guard value per type.
  2. Self-keeper "W-sitter": owner runs its own keeper with maxBonus=0 and in-kind delivery
     (design gaming #6) -> no bonus, no AMM leg. Weight per $ collateral per epoch, and how much
     capital takes the bucket when the cost per $ weight is gas only.
  3. Keeper participation under the SPEC's pricing (collateral delivered at ORACLE (TWAP) price
     minus bonus): a keeper fires only if (1+bonus)*spot/twap*(1-slip) >= 1. guard_sim fires
     regardless and charges the borrower at spot.
  4. Leverage response (moral hazard): guarded borrowers raise target LTV by +3pp (capped 0.77).
  5. Protocol ledger for O2 prong 2: d(owner liq fee) + d(interest) - d(bad debt) - MBRN out.
"""
import math
import os
import random
import sys
import types
from multiprocessing import Pool

HERE = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(HERE, "guard_sim.py")).read()
# Part 3 patch: keeper fires only if profitable at oracle-priced in-kind delivery.
old = "guard_first = guard and g_trig <= L < 0.97 and u2 >= p_miss and (not imm or u1 >= p_lw)"
assert src.count(old) == 1
new = ("guard_first = guard and g_trig <= L < 0.97 and u2 >= p_miss and (not imm or u1 >= p_lw)"
       " and (not gp.get('oracle_priced') or (1 + gp['bonus']) * S / P * (1 - G_SLIP) >= 1.0)")
src = src.replace(old, new)
gs = types.ModuleType("gs")
gs.__dict__["__name__"] = "gs"
exec(compile(src, "guard_sim_patched", "exec"), gs.__dict__)

N, NH, EPY, M, W, B = gs.N, gs.NH, gs.EPY, gs.M, gs.W, gs.B
BUCKET, DISCO = gs.BUCKET, gs.DISCO
SEEDS = gs.SEEDS


def default_on(b):
    return b["optout_def"] >= {"careful": 0.5, "average": 0.5, "levered": 0.3, "passive": 0.0}[b["type"]]


def w_sitter(p, twap, trig, eps=0.005, relever_band=0.01, cap_frac=None):
    """Self-keeper farmer: E=1 unit of collateral always in the position (re-deposits after each fire),
    debt reset to (W-eps) of value after every fire and on rallies below W-relever_band.
    Credit per fire = V*(min(L,M)-W) (design accrual; price attribution passes: snapshot at reset)."""
    E = 1.0
    D = (W - eps) * twap[0]
    weight = 0.0
    fires = resets = 0
    ep_w = 0.0
    ep_v = 0.0
    ep_h = 0
    liq = 0
    out_w = 0.0
    for h in range(1, NH + 1):
        P = twap[h]
        V = E * P
        L = D / V
        ep_v += V
        ep_h += 1
        if L >= 0.97 or L > M * 1.04:
            liq += 1                                  # gap past the band: count as liquidation exposure
            D = (W - eps) * V
            resets += 1
        elif L >= trig:
            w = V * (min(L, M) - W)
            if cap_frac is not None:
                capv = cap_frac * (ep_v / ep_h) - ep_w
                w = max(0.0, min(w, capv))
            ep_w += w
            weight += w
            fires += 1
            D = (W - eps) * V
            resets += 1
        elif L < W - relever_band:
            D = (W - eps) * V
            resets += 1
        if h % (30 * 24) == 0:
            out_w += ep_w
            ep_w = ep_v = 0.0
            ep_h = 0
    avgV = sum(twap) / len(twap)
    return dict(w_per_epoch_per_V=weight / EPY / avgV, fires=fires, resets=resets, liq=liq)


def run(args):
    regime, seed = args
    p, twap = gs.gen_price(regime, seed)
    win = gs.vol_tracker(p)
    bors = gs.gen_borrowers(seed)
    off = [gs.sim_pos(b, twap, win, False, p) for b in bors]
    on = [gs.sim_pos(b, twap, win, True, p) for b in bors]
    gp_or = dict(gs.GUARD_BASE, oracle_priced=True)
    on_or = [gs.sim_pos(b, twap, win, True, p, gp_or) for b in bors]
    mh = []
    for b in bors:
        b2 = dict(b)
        b2["tgt"] = min(b["tgt"] + 0.03, 0.77)
        b2["trig"] = max(b["trig"], b2["tgt"] + 0.005)
        mh.append(gs.sim_pos(b2, twap, win, True, p))
    ws = {}
    for trig in (0.76, 0.78, 0.79):
        ws[trig] = w_sitter(p, twap, trig)
        ws[(trig, "cap")] = w_sitter(p, twap, trig, cap_frac=0.10)
    return regime, seed, bors, off, on, on_or, mh, ws


def tot(rows, key):
    return sum(r[key] for r in rows)


def compose(bors, a, b, ch):
    return [b[i] if ch(x) else a[i] for i, x in enumerate(bors)]


def money(x):
    s = "-" if x < 0 else ""
    a = abs(x)
    return f"{s}${a / 1e6:.2f}M" if a >= 1e6 else (f"{s}${a / 1e3:.1f}K" if a >= 1e3 else f"{s}${a:.0f}")


def main():
    jobs = [(rg, s) for rg in ("normal", "crash") for s in SEEDS]
    with Pool(4) as pool:
        res = pool.map(run, jobs)

    print("== 1. Co-pay incidence (default-on; co-pay = guard-fire weight 'tcg'; MBRN $1, 5K/epoch) ==")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        totw = sum(sum(x[4][i]["tcg"] for i, b in enumerate(x[2]) if default_on(b)) for x in R) / len(R)
        print(f"  {rg}: organic co-pay weight/yr {money(totw)}")
        for ty in ("careful", "average", "levered", "passive"):
            w = dh = val = gcost = 0.0
            n_on = 0
            for x in R:
                bors, off, on = x[2], x[3], x[4]
                for i, b in enumerate(bors):
                    if b["type"] != ty or not default_on(b):
                        continue
                    n_on += 1
                    w += on[i]["tcg"]
                    dh += on[i]["debt_h"] / NH
                    gcost += on[i]["g_cost"]
                    val += off[i]["liq_loss"] - (on[i]["liq_loss"] + on[i]["g_cost"])
            share = w / len(R) / totw if totw else 0
            copay = share * BUCKET * EPY * 1.0
            print(f"    {ty:8s} guarded {n_on / len(R):5.0f} | share of co-pay {share:6.1%} | co-pay/debt-yr "
                  f"{copay / (dh / len(R)) if dh else 0:6.2%} | guard net value/debt-yr {val / dh if dh else 0:+7.2%}"
                  f" | co-pay / own guard cost {copay / (gcost / len(R)) if gcost else 0:6.0%}")
    print()

    print("== 2. Self-keeper W-sitter (maxBonus=0, in-kind -> direct cost = gas only) ==")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        organic = sum(sum(x[4][i]["tcg"] for i, b in enumerate(x[2]) if default_on(b)) for x in R) / len(R) / EPY
        for key in (0.76, 0.78, 0.79, (0.76, "cap"), (0.79, "cap")):
            wpe = sum(x[7][key]["w_per_epoch_per_V"] for x in R) / len(R)
            fires = sum(x[7][key]["fires"] for x in R) / len(R)
            liq = sum(x[7][key]["liq"] for x in R) / len(R)
            line = f"  {rg:6s} trig {str(key):12s} weight/epoch per $1 collateral {wpe:6.2%}  fires/yr {fires:5.0f}  gap-past-band {liq:3.0f}"
            for price in (0.25, 1.0):
                # capital (collateral $) to take share s of the bucket; yield per $ collateral at that share
                parts = []
                for s in (0.5, 0.9):
                    Fw = organic * s / (1 - s)
                    cap = Fw / wpe if wpe else float("inf")
                    yld = BUCKET * price * s * EPY / cap
                    parts.append(f"s{s:.0%}: {money(cap)} @ {yld:.2%}/yr")
                line += f" | MBRN ${price}: " + ", ".join(parts)
            print(line)
        print(f"  {rg:6s} organic default-on co-pay weight/epoch {money(organic)}")
    print()

    print("== 3. Keeper participation under oracle-priced in-kind delivery (spec) vs guard_sim (spot) ==")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        for name, pick in (("none", lambda x: x[3]),
                           ("default-on, sim pricing", lambda x: compose(x[2], x[3], x[4], default_on)),
                           ("default-on, oracle-priced", lambda x: compose(x[2], x[3], x[5], default_on)),
                           ("100%, sim pricing", lambda x: x[4]),
                           ("100%, oracle-priced", lambda x: x[5])):
            rows = [pick(x) for x in R]
            f = lambda k: sum(tot(r, k) for r in rows) / len(R)
            b0 = [x[3] for x in R]
            g0 = lambda k: sum(tot(r, k) for r in b0) / len(R)
            dI, dB, dF = f('interest') - g0('interest'), f('bad') - g0('bad'), f('liq_fee') - g0('liq_fee')
            print(f"  {rg:6s} {name:28s} liq pos {f('liq_any'):6.1f}  bad {money(f('bad')):>7s}  borrower loss+guard "
                  f"{money(f('liq_loss') + f('g_cost')):>8s}  owner fee {money(f('liq_fee')):>7s}  fires {f('g_fires'):5.0f}"
                  f"  | Disco d(20% int - bad) {money(DISCO * dI - dB):>7s}  if liq fee in revenue {money(DISCO * (dI + dF) - dB):>7s}"
                  f"  protocol d(fee+int-bad) {money(dF + dI - dB):>8s}")
    print()

    print("== 4. Leverage response: guarded borrowers run +3pp hotter (cap 0.77), default-on ==")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        for name, pick in (("none", lambda x: x[3]),
                           ("default-on, fixed leverage", lambda x: compose(x[2], x[3], x[4], default_on)),
                           ("default-on, +3pp guarded", lambda x: compose(x[2], x[3], x[6], default_on)),
                           ("100%, +3pp", lambda x: x[6])):
            rows = [pick(x) for x in R]
            f = lambda k: sum(tot(r, k) for r in rows) / len(R)
            print(f"  {rg:6s} {name:28s} liq pos {f('liq_any'):6.1f}  bad {money(f('bad')):>7s}  borrower loss+guard "
                  f"{money(f('liq_loss') + f('g_cost')):>8s}  owner fee {money(f('liq_fee')):>7s}  interest {money(f('interest')):>7s}"
                  f"  co-pay wt {money(f('tcg')):>7s}")
    print()

    print("== 5. Protocol ledger vs no guard (O2 prong 2), per year, $20M book; MBRN out 5K x 12.17 at $1 = $60.8K ==")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        base = [x[3] for x in R]
        fb = lambda k: sum(tot(r, k) for r in base) / len(R)
        for name, pick in (("default-on", lambda x: compose(x[2], x[3], x[4], default_on)),
                           ("100%", lambda x: x[4]),
                           ("default-on +3pp", lambda x: compose(x[2], x[3], x[6], default_on))):
            rows = [pick(x) for x in R]
            f = lambda k: sum(tot(r, k) for r in rows) / len(R)
            dfee = f("liq_fee") - fb("liq_fee")
            dint = f("interest") - fb("interest")
            dbad = f("bad") - fb("bad")
            net = dfee + dint - dbad
            disco = DISCO * dint - dbad
            print(f"  {rg:6s} {name:16s} d(owner liq fee) {money(dfee):>8s}  d(interest) {money(dint):>8s}  "
                  f"-d(bad) {money(-dbad):>8s}  => protocol {money(net):>8s} (Disco {money(disco):>7s}); "
                  f"with co-pay at $1: {money(net - BUCKET * EPY):>8s}")


if __name__ == "__main__":
    main()
