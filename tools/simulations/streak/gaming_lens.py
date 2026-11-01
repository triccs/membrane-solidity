"""Adversarial-gaming quantification for SS-L (stdlib only; every input is an ASSUMPTION
unless tagged CODE). Read-only analysis; no repo touched."""
import math

def Phi(x): return 0.5*(1+math.erf(x/math.sqrt(2)))
def p_hit(drop_frac, sigma_ann, days):
    """P(driftless GBM log-price min falls by >= drop_frac within `days`) (reflection approx)."""
    s = sigma_ann*math.sqrt(days/365.0)
    return min(1.0, 2*Phi(math.log(1-drop_frac)/s))

GAP=0.03; M=0.05                       # CODE: BORROW_LTV_GAP Constants.sol:30 ; design m
assets = {                             # maxLTV (CODE CII deploy :218,:243 ; MAIN cap 96%)
  "WETH(0.80)": 0.80, "sUSDS CII(0.88)": 0.88, "stable@96% cap": 0.96}

print("== 1. UNCOVERED-DEBT L* HOLE: min coverage c so a position at total LTV L reads SAFE ==")
for name, A in assets.items():
    E = A-GAP-M
    for L in (A-0.01, A-0.005):
        c = max(0.0, 1-E/L)
        print(f"  {name:16s} E={E:.2f} total LTV {L:.3f} ({(1-L/A)*100:4.2f}% price drop to line): "
              f"coverage >= {c*100:4.1f}% of debt -> SAFE; earning (uncovered) debt = {(1-c)*100:4.1f}% of debt")

print("\n== 2. SYBIL SPLIT: fraction of debt that earns when an out-of-buffer book is split ==")
A,E = 0.80, 0.72
for L in (0.73, 0.745, 0.76):
    for LB in (0.77, 0.79):
        f = E*(LB-L)/(L*(LB-E))
        print(f"  WETH aggregate {L:.3f}: safe leg @E, risk leg @{LB:.2f} -> {f*100:4.1f}% of debt earns; "
              f"risk leg forfeitable stock = 0")
sig=0.65
print("  first-hit P(liq line) WETH sigma=65%:  1d / 30d")
for lab,L in (("unsplit 0.745",0.745),("risk leg 0.77",0.77),("risk leg 0.79",0.79),("safe leg 0.72",0.72)):
    d = 1-L/A
    print(f"    {lab:14s} drop {d*100:4.2f}%  {p_hit(d,sig,1):.3f} / {p_hit(d,sig,30):.3f}")

print("\n== 3. TENURE FARM (dust position aged, then scaled) ==")
debt_min=20; rate=0.03; years=3                       # CODE DEBT_MINIMUM 20e18, BASE_INTEREST_RATE 3e16
gas=650_000; gwei=10; eth=3000                         # ASSUMED clone+deposit+borrow
cost = debt_min*rate*years + gas*gwei*1e-9*eth
print(f"  cost to age one position 3y: ~${cost:,.0f} (interest ${debt_min*rate*years:.2f} + setup gas); yield-bearing collateral => ~0 opportunity cost")
for lbl,rs,wbar,w in (("year2 growth",0.0017,1.28,1.47),("year4 mature",0.0007,1.45,2.0)):
    g = rs*(w/wbar-1)
    print(f"  {lbl}: unweighted streak {rs*100:.2f}%/yr, farmer w={w} vs mean {wbar} -> +{g*100:.3f}%/yr on ALL scaled debt;"
          f" on $10M = ${g*1e7:,.0f}/yr (zero-sum, taken from new borrowers)")

print("\n== 4. CLAIM DEFERRAL vs forfeit (V4 = 48-epoch linear vest, monthly claims) ==")
for T in (6,12,24,48):
    stock = sum(max(0.0,1-j/48) for j in range(T))     # epochs-of-earnings still unvested
    print(f"  position age {T:2d} epochs: forfeitable if claimed monthly = {stock:5.1f} epochs of accrual; "
          f"if all claims deferred = <=1.0 (open epoch only) -> stick shrinks {stock:4.1f}x")

print("\n== 5. INTERVAL-VOID: one recorded dip voids the whole open interval ==")
for cad in (30,7,1):
    print(f"  checkpoint every {cad:2d}d: expected days voided per dip = {cad/2:5.1f}; time leverage of a 1h TWAP dip = {cad*24/2:6.0f}x")
gas_ck=313_000
for cad in (30,7,1):
    usd = 365/cad*gas_ck*gwei*1e-9*eth
    print(f"    gas for that cadence: ${usd:,.0f}/yr per single-asset position (10 gwei, $3k ETH, 313k gas/checkpoint ASSUMED)")

print("\n== 6. STABLE CARRY LOOPERS: does the streak move their leverage? ==")
for name, A_, Lmax in (("sUSDS CII 0.88", 0.88, 0.85), ("stable 96% cap", 0.96, 0.93)):
    E = A_-GAP-M
    kE, kM = E/(1-E), Lmax/(1-Lmax)
    for rs in (0.0043, 0.0017, 0.0007):
        thr = rs*kE/(kM-kE)
        print(f"  {name}: E={E:.2f} ({kE:.1f}x debt/equity) vs run at {Lmax} ({kM:.1f}x); streak {rs*100:.2f}%/yr "
              f"changes choice only if carry spread y-a <= {thr*100:.2f}%")
print("  => if y-a above threshold: loopers ignore streak (buys no safety); if y-a ~ 0: loopers park at E and take the bucket (buys no safety)")
