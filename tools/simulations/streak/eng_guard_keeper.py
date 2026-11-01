#!/usr/bin/env python3
"""ENGINEERING lens check on guard_sim.py (stdlib, seeded; reuses guard_sim's worlds unchanged).

Question: guard_sim fires the guard whenever oracle LTV >= trigger (minus a random P_MISS), and charges
the owner x*(1+bonus+slip) of collateral at SPOT (guard_sim.py: Q -= x*(1+c)/S). The DESIGN's contract
surface instead pays the keeper "x*(1+bonus) at oracle price" (TWAP, Oracle.sol:181 MIN_TWAP_SECS=3600),
in kind, capped at the owner's maxBonus. A rational keeper fires only if

    (1 + b) * S / P  >=  1 + slip + gas_usd / x + margin           (P = TWAP, S = spot)

i.e. it needs b_req = (1 + slip + gas/x + margin) * P/S - 1 <= maxBonus. In a falling market P > S, so the
TWAP lag is a cost the keeper must be paid for. Gas: guard fire ~= repay + operator withdraw + 2x
positionCollateral + in-kind price read (+ attribution read) ~= 12 oracle median evaluations per
single-asset fire (CII Cdp.sol withdraw :1655-1770, repay :2026-2160, positionCollateral :4385-4428).
GAS_UNITS is an ASSUMPTION (not compiled). Basefee model is an ASSUMPTION.

Gate applied identically to the guard path only; liquidation keepers unchanged (they are paid the
ramp + stipend + LQ premium, LE :1553-1566, Deploy :211).
"""
import inspect
import math
import os, sys
from multiprocessing import Pool

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import guard_sim as gs  # noqa: E402

ETH0 = 2500.0          # ASSUMPTION: $ per unit at p=1
MARGIN = 0.001         # ASSUMPTION: keeper's minimum margin over costs
BASE_GWEI = 10.0       # ASSUMPTION: calm basefee
GAS_UNITS = 900_000    # ASSUMPTION: guard fire gas (sens 0.5M / 1.5M); unmeasured, no compile

SPOT = None


def basefee(h):
    if h <= 0:
        return BASE_GWEI
    r = abs(SPOT[h] / SPOT[h - 1] - 1)
    return min(300.0, BASE_GWEI * math.exp(25.0 * r))   # 1% -> 13, 3% -> 21, 14% -> 331 (cap 300)


STATS = {}


def keeper_ok(D, V, L, P, S, h, gp):
    """Return True iff a rational keeper fires at this hour under oracle-priced in-kind delivery."""
    mode = gp.get("econ")
    if not mode:
        return True
    tgt = gp["tgt"]
    x = (D - tgt * V) / max(1e-9, 1 - tgt * (1 + gs.G_SLIP))
    if x <= 0:
        return True
    gas_usd = 0.0
    if mode in ("lag+gas",):
        gas_usd = gp.get("gas_units", GAS_UNITS) * basefee(h) * 1e-9 * ETH0 * SPOT[h]
    elif mode == "lag+flatgas":
        gas_usd = gp.get("gas_units", GAS_UNITS) * gp.get("flat_gwei", 20.0) * 1e-9 * ETH0 * SPOT[h]
    b_req = (1 + gs.G_SLIP + gas_usd / x + MARGIN) * P / S - 1
    ok = b_req <= gp["maxbonus"]
    k = (gp["label"], "ok" if ok else "no")
    STATS[k] = STATS.get(k, 0) + 1
    return ok


src = inspect.getsource(gs.sim_pos)
old = "guard_first = guard and g_trig <= L < 0.97 and u2 >= p_miss and (not imm or u1 >= p_lw)"
assert old in src
src = src.replace(old, old + " and keeper_ok(D, V, L, P, S, h, gp)")
ns = dict(vars(gs))
ns["keeper_ok"] = keeper_ok
exec(src, ns)
sim_pos = ns["sim_pos"]

VARIANTS = [
    ("sim as published (no keeper econ)", dict(gs.GUARD_BASE, label="pub")),
    ("lag only, maxBonus 0.5%", dict(gs.GUARD_BASE, econ="lag", maxbonus=0.005, label="lag0.5")),
    ("lag+gas, maxBonus 0.5%", dict(gs.GUARD_BASE, econ="lag+gas", maxbonus=0.005, label="lg0.5")),
    ("lag+gas, maxBonus 2%", dict(gs.GUARD_BASE, econ="lag+gas", maxbonus=0.02, label="lg2")),
    ("lag+gas, maxBonus 5%", dict(gs.GUARD_BASE, econ="lag+gas", maxbonus=0.05, label="lg5")),
    ("lag only, maxBonus 2%", dict(gs.GUARD_BASE, econ="lag", maxbonus=0.02, label="lag2")),
    ("lag only, maxBonus 5%", dict(gs.GUARD_BASE, econ="lag", maxbonus=0.05, label="lag5")),
    ("lag+flat 20gwei, maxBonus 2%", dict(gs.GUARD_BASE, econ="lag+flatgas", maxbonus=0.02, label="lf2")),
    ("lag+flat 20gwei, maxBonus 5%", dict(gs.GUARD_BASE, econ="lag+flatgas", maxbonus=0.05, label="lf5")),
    ("lag+gas 1.5M gas, maxBonus 2%", dict(gs.GUARD_BASE, econ="lag+gas", maxbonus=0.02, gas_units=1_500_000,
                                           label="lg2h")),
]


def run(args):
    global SPOT
    regime, seed = args
    p, twap = gs.gen_price(regime, seed)
    SPOT = p
    STATS.clear()
    win = gs.vol_tracker(p)
    bors = gs.gen_borrowers(seed)
    off = [sim_pos(b, twap, win, False, p) for b in bors]
    ons = [[sim_pos(b, twap, win, True, p, gp) for b in bors] for _, gp in VARIANTS]
    return regime, seed, bors, off, ons, dict(STATS)


def main():
    jobs = [(rg, s) for rg in ("normal", "crash") for s in gs.SEEDS]
    with Pool(4) as pool:
        res = pool.map(run, jobs)
    print("ENGINEERING CHECK: keeper economics under oracle(TWAP)-priced in-kind delivery + gas")
    print(f"ASSUMPTIONS: ETH ${ETH0:.0f}, basefee {BASE_GWEI} gwei*exp(25*|hourly move|) cap 300, gas/fire "
          f"{GAS_UNITS:,} (sens 1.5M), keeper margin {MARGIN:.1%}, slip {gs.G_SLIP:.1%}; worlds = guard_sim seeds")
    print()
    for adopt, ch in (("100%", lambda b: True),
                      ("default-on", lambda b: b["optout_def"] >= {"careful": 0.5, "average": 0.5,
                                                                   "levered": 0.3, "passive": 0.0}[b["type"]])):
        print(f"== adoption {adopt} (mean of {len(gs.SEEDS)} seeds) ==")
        for rg in ("normal", "crash"):
            R = [x for x in res if x[0] == rg]
            n = len(R)

            def tot(rows_fn):
                t = dict(liq_any=0.0, bad=0.0, liq_loss=0.0, g_cost=0.0, g_fires=0.0, liq_fee=0.0)
                for x in R:
                    rows = rows_fn(x)
                    for k in t:
                        t[k] += sum(r[k] for r in rows) / n
                return t
            base = tot(lambda x: x[3])
            print(f"  {rg:6s} NONE                               liq pos {base['liq_any']:6.1f}  bad {gs.fmt_money(base['bad']):>7s}"
                  f"  borrower loss {gs.fmt_money(base['liq_loss']):>7s}")
            for vi, (name, _) in enumerate(VARIANTS):
                t = tot(lambda x, vi=vi: [x[4][vi][i] if ch(b) else x[3][i] for i, b in enumerate(x[2])])
                d_liq = (t['liq_any'] - base['liq_any']) / base['liq_any'] if base['liq_any'] else 0
                d_bad = (t['bad'] - base['bad']) / base['bad'] if base['bad'] else 0
                print(f"  {rg:6s} {name:34s} liq pos {t['liq_any']:6.1f} ({d_liq:+5.0%})  bad {gs.fmt_money(t['bad']):>7s}"
                      f" ({d_bad:+5.0%})  guard fires {t['g_fires']:6.0f}")
        print()
    agg = {}
    for x in res:
        for k, v in x[5].items():
            key = (x[0],) + k
            agg[key] = agg.get(key, 0) + v
    print("== keeper decision counts at trigger hours (summed over seeds, 100% adoption run; includes repeats) ==")
    for rg in ("normal", "crash"):
        for _, gp in VARIANTS[1:]:
            ok = agg.get((rg, gp["label"], "ok"), 0)
            no = agg.get((rg, gp["label"], "no"), 0)
            print(f"  {rg:6s} {gp['label']:7s} keeper fires {ok:7d}  declines {no:7d}  decline share {no / max(1, ok + no):5.1%}")


if __name__ == "__main__":
    main()
