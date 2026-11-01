"""Critic item 8 follow-up: borrower liquidation loss + guard cost under SPEC pricing (keeper paid
x*(1+b) in kind at the ORACLE/TWAP price, b = the competitive bonus the keeper needs, capped at maxBonus),
with and without L1 gas. Reuses guard_sim worlds and eng_guard_keeper's keeper gate unchanged; only the
fire's cost/collateral lines are swapped from spot pricing (x*(1+c)/S) to oracle pricing (x*(1+b)/P).
Owner cost of a fire, valued at spot = x*((1+b)*S/P - 1). Stdlib, read-only on the existing sims."""
import inspect
import os, sys
from multiprocessing import Pool

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import guard_sim as gs  # noqa: E402
import eng_guard_keeper as ek  # noqa: E402

BPAID = [0.0]


def keeper_ok2(D, V, L, P, S, h, gp):
    mode = gp.get("econ")
    if not mode:
        return True
    tgt = gp["tgt"]
    x = (D - tgt * V) / max(1e-9, 1 - tgt * (1 + gs.G_SLIP))
    if x <= 0:
        BPAID[0] = 0.0
        return True
    gas_usd = 0.0
    if mode == "lag+gas":
        gas_usd = gp.get("gas_units", ek.GAS_UNITS) * ek.basefee(h) * 1e-9 * ek.ETH0 * ek.SPOT[h]
    b_req = (1 + gs.G_SLIP + gas_usd / x + ek.MARGIN) * P / S - 1
    if b_req <= gp["maxbonus"]:
        BPAID[0] = max(0.0, b_req)
        return True
    return False


src = inspect.getsource(gs.sim_pos)
old_gate = "guard_first = guard and g_trig <= L < 0.97 and u2 >= p_miss and (not imm or u1 >= p_lw)"
assert old_gate in src
src = src.replace(old_gate, old_gate + " and keeper_ok2(D, V, L, P, S, h, gp)")
old_fire = """            c = g_c
            den = 1 - g_tgt * (1 + c) * P / S"""
new_fire = """            c = g_c
            spec = bool(gp.get("econ"))
            bk = BPAID[0] if spec else c
            den = (1 - g_tgt * (1 + bk)) if spec else (1 - g_tgt * (1 + c) * P / S)"""
assert old_fire in src
src = src.replace(old_fire, new_fire)
old_cost = """                r["g_cost"] += x * c
                D -= x
                Q -= x * (1 + c) / S"""
new_cost = """                r["g_cost"] += (x * ((1 + bk) * S / P - 1)) if spec else x * c
                D -= x
                Q -= (x * (1 + bk) / P) if spec else (x * (1 + c) / S)"""
assert old_cost in src
src = src.replace(old_cost, new_cost)
ns = dict(vars(gs))
ns["keeper_ok2"] = keeper_ok2
ns["BPAID"] = BPAID
exec(src, ns)
sim_pos = ns["sim_pos"]

VARIANTS = [
    ("published (spot, keeper always fires), 0.5%", dict(gs.GUARD_BASE)),
    ("spec, lag only (L2-like), max 0.5%", dict(gs.GUARD_BASE, econ="lag", maxbonus=0.005)),
    ("spec, lag only (L2-like), max 2%", dict(gs.GUARD_BASE, econ="lag", maxbonus=0.02)),
    ("spec, lag+L1 gas, max 0.5%", dict(gs.GUARD_BASE, econ="lag+gas", maxbonus=0.005)),
    ("spec, lag+L1 gas, max 2%", dict(gs.GUARD_BASE, econ="lag+gas", maxbonus=0.02)),
    ("spec, lag+L1 gas, max 5%", dict(gs.GUARD_BASE, econ="lag+gas", maxbonus=0.05)),
]
OPT = {"careful": 0.5, "average": 0.5, "levered": 0.3, "passive": 0.0}


def run(args):
    regime, seed = args
    p, twap = gs.gen_price(regime, seed)
    ek.SPOT = p
    win = gs.vol_tracker(p)
    bors = gs.gen_borrowers(seed)
    off = [sim_pos(b, twap, win, False, p) for b in bors]
    ons = [[sim_pos(b, twap, win, True, p, gp) for b in bors] for _, gp in VARIANTS]
    return regime, seed, bors, off, ons


def main():
    jobs = [(rg, s) for rg in ("normal", "crash") for s in gs.SEEDS]
    with Pool(4) as pool:
        res = pool.map(run, jobs)
    print("Borrower liq loss + guard cost (owner cost valued at spot), mean of seeds; change vs no guard")
    for adopt, ch in (("100%", lambda b: True), ("default-on", lambda b: b["optout_def"] >= OPT[b["type"]])):
        print(f"== adoption {adopt} ==")
        for rg in ("normal", "crash"):
            R = [x for x in res if x[0] == rg]
            n = len(R)
            types = ("careful", "average", "levered", "passive")

            def net(rows_of, ty=None):
                t = 0.0
                for x in R:
                    for i, b in enumerate(x[2]):
                        if ty and b["type"] != ty:
                            continue
                        r = rows_of(x, i, b)
                        t += r["liq_loss"] + r["g_cost"]
                return t / n
            base_all = net(lambda x, i, b: x[3][i])
            base_ty = {ty: net(lambda x, i, b: x[3][i], ty) for ty in types}
            print(f"  {rg:6s} no guard: ${base_all/1e3:7.1f}K  by type " +
                  " ".join(f"{ty} ${base_ty[ty]/1e3:.1f}K" for ty in types))
            for vi, (name, _) in enumerate(VARIANTS):
                f = (lambda x, i, b, vi=vi: x[4][vi][i] if ch(b) else x[3][i])
                tot = net(f)
                cells = []
                for ty in types:
                    v = net(f, ty)
                    d = (v - base_ty[ty]) / base_ty[ty] if base_ty[ty] else 0.0
                    cells.append(f"{ty} {d:+.0%}")
                print(f"  {rg:6s} {name:44s} ${tot/1e3:7.1f}K ({(tot-base_all)/base_all:+.0%})  | " + "  ".join(cells))
        print()


if __name__ == "__main__":
    main()
