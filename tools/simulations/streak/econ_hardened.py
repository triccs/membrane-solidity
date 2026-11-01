"""Economics + principle-fit lens on the HARDENED Safety Streak (Leg A safe-interest, Leg B de-risk).
stdlib only, deterministic. ALL market/behaviour inputs are ASSUMPTIONS.
Sources: S1 scenarios (MAIN tools/simulations/points_value_flow.py:74-78), bucket 5K (MAIN
PointsSystemV2.sol:67), Leg split 3K/2K (design), harness section K (streak_sim_out.txt), WETH
maxLTV 0.80 / ttd 4% (CII Deploy), partial-liq fraction D(L-B)/(L(1-B)) (LE :2422-2441)."""
import math
EPY = 365 / 30
LEGA = 2000 * EPY; LEGB = 3000 * EPY
Phi = lambda x: 0.5 * (1 + math.erf(x / math.sqrt(2)))

print("== 1. Leg A rebate on SAFE UNCOVERED interest (S1 books; covered debt books 0 interest, Cdp.sol:5975-5996) ==")
S1 = [("launch", 20e6, 0.6, 0.03, (0.25, 1, 5)), ("growth", 200e6, 0.4, 0.04, (1, 4, 8)), ("mature", 1e9, 0.3, 0.045, (2, 8, 20))]
for n, D, uf, r, prices in S1:
    for safe in (0.8, 0.95):
        I = D * uf * r * safe
        pstar = 0.2 * I / LEGA
        row = "  ".join(f"${p}: rho {100*LEGA*p/I:5.2f}% = APR {100*LEGA*p/I*r:.3f}%" for p in prices)
        print(f" {n:6s} safe {safe:.0%}: safe interest ${I/1e3:,.0f}K | {row} | Leg A > Disco 20% of same interest above MBRN ${pstar:.2f}")
print("  (design used harness $567K x 80% -> $3.7 threshold; on S1 launch the threshold is ~$2.0-2.4)")

print("\n== 2. Private gradient vs Leg A gradient (WETH, maxLTV 0.80, passive borrower, collateral C=1) ==")
M = 0.80; B = M - 0.03; r = 0.04
def d_of(L, sig): return (1 - L / M) / (sig * math.sqrt(7 / 365))
def S(d): return min(1.0, max(0.0, (d - 1) / 2))
def p_hit(L, sig, T): a = math.log(M / L); return 2 * Phi(-a / (sig * math.sqrt(T)))
def lgd_frac():  # borrower loss per liquidation event as share of debt: partial repay ~19-32% x 5-10% (BoC)
    return 0.25 * 0.075
for sig in (0.70, 0.80):
    print(f" sigma_used {sig:.0%}")
    for L in (0.50, 0.567, 0.60, 0.65, 0.70, 0.722):
        E = L * p_hit(L, sig, 1.0) * lgd_frac()
        print(f"  LTV {L:.3f}: d {d_of(L,sig):4.2f} S {S(d_of(L,sig)):.2f} | P(touch line) 30d {p_hit(L,sig,30/365):5.1%} 1y {p_hit(L,sig,1):5.1%}"
              f" | E[liq loss]/yr {100*E:.3f}% of C (1 event, LGD 1.9% of debt)")
    for rho in (0.054, 0.084, 0.27):
        L1, L2 = 0.70, 0.60
        dR = rho * r * (L2 * S(d_of(L2, sig)) - L1 * S(d_of(L1, sig)))
        dE = L1 * p_hit(L1, sig, 1) * lgd_frac() - L2 * p_hit(L2, sig, 1) * lgd_frac()
        print(f"  rho {rho:.1%}: moving 0.70 -> 0.60 earns Leg A {100*dR:+.3f}% of C/yr vs liquidation-cost saving {100*dE:+.3f}%/yr (lower bound, 1 event)"
              f" -> points add {dR/dE:.0%} to the private incentive")

print("\n== 3. Disco P&L from harness K (Disco 20% of dInterest - dBadDebt; MBRN cost at $1) ==")
K = {  # (normal dInt, dBad), (crash dInt, dBad), points $/yr  -- streak_sim_out.txt section K, med/$1/5K
    "T2  sigma line (down only)": ((102.7e3, 109), (34.1e3, 63.5e3), 59.9e3),
    "T2u sigma line + lever-up (design #9 accepts)": ((112.2e3, 109), (37.8e3, 67.9e3), 59.9e3),
    "T4  LTV-gated action credit (~Leg B WITH a gate)": ((36.5e3, 541), (40.3e3, 29.3e3), 53.1e3),
    "T0  today's machine": ((-47.0e3, 142), (-52.9e3, -375), 60.8e3),
}
for t, ((ni, nb), (ci, cb), pts) in K.items():
    dn = 0.2 * ni - nb; dc = 0.2 * ci - cb
    be = dn / (dn - dc) if dn > 0 > dc else float('nan')
    ev = 0.8 * dn + 0.2 * dc
    print(f" {t:48s} normal {dn/1e3:+6.1f}K crash {dc/1e3:+6.1f}K | breakeven crash share {be:5.0%} | E@20% crash ${ev/1e3:+5.1f}K vs MBRN out ${pts/1e3:.0f}K"
          f" | extra interest per $1 extra crash bad debt {ci/cb if cb>0 else float('inf'):.2f} (Disco needs 5.00)")

print("\n== 4. Leg B farm: COVERED debt (0% carry, Cdp.sol:5975-5996; CARRY-SPINE §4) cycled cross-epoch ==")
print("  Leg B as specified: no LTV gate, no coverage exclusion; netting is within-epoch, so alternate 2 positions/wallets")
for org in (76e3, 134e3, 500e3, 2e6):     # organic seasoned in-window retirement per epoch (harness T0 no-response: $76K/$134K)
    out = []
    for F in (0.25e6, 1e6, 5e6):
        sh = F / (F + org)
        y1 = sh * LEGB * 1.0 / F
        out.append(f"F ${F/1e6:.2f}M: share {sh:4.0%} yield {100*y1:5.2f}%@$1 {500*y1:5.1f}%@$5")
    print(f"  organic ${org/1e3:>6,.0f}K/epoch | " + " | ".join(out))
print("  Design's cycle-cost claim '30 days of interest, 0.33% at 4%' is 0 for covered debt; the farm's only cost is gas + venue in/out.")

print("\n== 5. Checkpoint economics (Leg A needs full checkpoints; min-endpoint rule) ==")
for gas_usd, label in ((0.05, "L2 ~$0.05"), (2.0, "L1 5 gwei ~$2"), (8.0, "L1 20 gwei ~$8")):
    for debt in (5e3, 50e3, 500e3):
        rew = debt * r * 0.054  # rho at $1, design's launch figure
        weekly = 52 * gas_usd
        print(f"  {label:15s} debt ${debt/1e3:>4,.0f}K: Leg A ${rew:7.1f}/yr at $1 vs weekly checkpoints ${weekly:6.1f}/yr -> net {rew-weekly:+8.1f}")
