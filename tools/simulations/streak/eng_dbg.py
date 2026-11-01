import sys
sys.path.insert(0, ".")
import eng_guard_keeper as ek
import guard_sim as gs
rec = []
orig = ek.keeper_ok
def dbg(D, V, L, P, S, h, gp):
    tgt = gp["tgt"]
    x = (D - tgt * V) / max(1e-9, 1 - tgt * (1 + gs.G_SLIP))
    gas = 900_000 * 20 * 1e-9 * ek.ETH0 * ek.SPOT[h]
    rec.append((x, gas / x if x > 0 else 0, P / S - 1, L, D))
    return orig(D, V, L, P, S, h, gp)
ek.keeper_ok = dbg
import inspect
src = inspect.getsource(gs.sim_pos)
old = "guard_first = guard and g_trig <= L < 0.97 and u2 >= p_miss and (not imm or u1 >= p_lw)"
src = src.replace(old, old + " and keeper_ok(D, V, L, P, S, h, gp)")
ns = dict(vars(gs)); ns["keeper_ok"] = dbg
exec(src, ns)
p, tw = gs.gen_price("normal", 1); ek.SPOT = p
win = gs.vol_tracker(p); bors = gs.gen_borrowers(1)
gp = dict(gs.GUARD_BASE, econ="lag+flatgas", maxbonus=0.05, label="x")
for b in bors:
    ns["sim_pos"](b, tw, win, True, p, gp)
rec.sort()
n = len(rec)
print("checks", n)
for q in (0.05, 0.25, 0.5, 0.75, 0.95):
    r = rec[int(q * (n - 1))]
    print(f"q{q:.2f} x ${r[0]:,.0f} gas/x {r[1]:.2%}")
lag = sorted(r[2] for r in rec)
print("lag quantiles", [f"{lag[int(q*(n-1))]:.2%}" for q in (0.05, .25, .5, .75, .95)])
print("D quantiles", sorted(r[4] for r in rec)[n//2], "p range", min(p), max(p))
neg = sum(1 for r in rec if r[0] <= 0); print("x<=0", neg)
