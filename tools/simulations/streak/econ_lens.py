"""Economics + principle-fit lens on SS-L. stdlib only. Inputs: S1 scenarios (MAIN
tools/simulations/points_value_flow.py:76-78), streak_sim_out.txt section K (MC), bucket 5K
(MAIN PointsSystemV2.sol:67). Every behavioural number is an ASSUMPTION carried from those files."""
EPY = 365 / 30
B_YR = 5000 * EPY
# S1: (name, cdp_debt, undeployed_frac, rate) ; asis_build used in-buffer 'uncovered' 14M/140M/700M
S1 = [("launch", 20e6, 0.6, 0.03, 1.0), ("growth", 200e6, 0.4, 0.04, 4.0), ("mature", 1e9, 0.3, 0.045, 8.0)]
ASIS = {"launch": 14e6, "growth": 140e6, "mature": 700e6}
print("== 1. Denominator check: asis_build 'in-buffer uncovered' vs S1 uncovered ==")
for n, d, uf, r, p in S1:
    unc = d * uf
    print(f" {n}: S1 uncovered ${unc/1e6:.0f}M ; asis in-buffer 'uncovered' ${ASIS[n]/1e6:.0f}M "
          f"({ASIS[n]/unc:.2f}x the S1 TOTAL uncovered)")
    for share in (0.5, 1.0):
        for inb in (0.7, 1.0):
            apr = share * B_YR * p / (inb * unc)
            asis = share * B_YR * p / ASIS[n]
            print(f"   share {share:.0%} in-buffer {inb:.0%} of uncovered: APR {100*apr:.2f}% (asis {100*asis:.2f}%; "
                  f"x{apr/asis:.2f}) = {100*apr/r:.0f}% of the {100*r:.1f}% rate ; V90 forfeit stock "
                  f"{100*apr*(30+45)/365:.3f}% ; deferred-claim stock (open epoch only) {100*apr*15/365:.3f}%")
print("\n== 2. Disco exchange rate at 20% (R19): extra interest needed per $1 of extra bad debt ==")
ds = 0.20
print(f" Disco is first loss after reserve; it gets {ds:.0%} of interest -> needs ${1/ds:.0f} of new interest per $1 bad debt")
# MC section K (med/$1/5K): (dInt, dBad, points$/yr)
K = {"T0": ((-47.0e3, 142), (-52.9e3, -375), 60.8e3), "T1": ((64.2e3, 172), (15.4e3, 57.7e3), 58.4e3),
     "T2": ((102.7e3, 109), (34.1e3, 63.5e3), 59.9e3), "T4": ((36.5e3, 541), (40.3e3, 29.3e3), 53.1e3)}
print("\n== 3. MC section K: Disco net (0.2*dInt - dBad) by regime; break-even crash-year frequency; per $ points ==")
for t, ((ni, nb), (ci, cb), pts) in K.items():
    dn = ds * ni - nb; dc = ds * ci - cb
    if dn > 0 and dc < 0:
        f = dn / (dn - dc)
        be = f"Disco-negative if crash regime > {100*f:.0f}% of years"
    elif dn > 0 and dc >= 0:
        be = "Disco-positive both regimes"
    else:
        be = "Disco-negative in normal regime already"
    for q in (0.1, 0.25):
        ev = (1 - q) * dn + q * dc
        be += f" | E[Disco] @{q:.0%} crash yrs ${ev/1e3:+.1f}K vs ${pts/1e3:.0f}K points (ratio {ev/pts:+.2f})"
    print(f" {t}: normal {dn/1e3:+.1f}K crash {dc/1e3:+.1f}K ; {be}")
print("\n== 4. Envelope check on 'no reason to lever up' ==")
for n, d, uf, r, p in S1:
    apr = 1.0 * B_YR * p / (0.7 * d * uf)
    print(f" {n}: rebate {100*apr:.2f}% on a {100*r:.1f}% rate = {100*apr/r:.0f}% price cut on in-buffer uncovered debt; "
          f"any borrower whose marginal $ of debt is worth ~rate (the optimum) re-optimises upward to the line")
