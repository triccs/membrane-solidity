"""Share of guard-sim positions whose guard fire x falls below 50 x gas stipend (LE :390-397, :2445-2458:
stipend = $20 * basefee/5gwei; CHUNK_GAS_MULT 50). x = (D - tgt*V)/(1 - tgt*(1+c)) at trigger 0.78 -> 0.72.
Positions from guard_sim.gen_borrowers (ASSUMED lognormal sizes, $20M/400)."""
import sys
sys.path.insert(0, ".")
import guard_sim as gs
trig, tgt, c = 0.78, 0.72, gs.G_BONUS + gs.G_SLIP
xf = (trig - tgt) / (1 - tgt * (1 + c)) / trig   # x as fraction of debt at the trigger
print(f"x per $ debt at fire: {xf:.3f}")
for gwei in (5, 30, 100, 200):
    floor = 20.0 * gwei / 5 * 50
    n = dsum = nb = db = 0
    for s in gs.SEEDS:
        for b in gs.gen_borrowers(s):
            n += 1; dsum += b["D0"]
            if b["D0"] * xf < floor:
                nb += 1; db += b["D0"]
    print(f"  basefee {gwei:3d} gwei: min fire ${floor:>7,.0f} -> positions below {nb/n:5.1%} of count, {db/dsum:5.1%} of debt; "
          f"min debt to be guardable ${floor/xf:,.0f}")
    # keeper bonus vs stipend at mean position
print("  bonus 0.5% covers one stipend only if x >= stipend/0.005 = 200 x stipend (4x the 50x floor)")
