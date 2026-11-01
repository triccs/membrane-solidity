# Quantify: v1/V2 borrower bucket credit to LIQUIDATED debt, and deploy-param band geometry.
BUCKET = 5_000.0  # MBRN/epoch, PointsSystemV2.BUDGET_BORROWER

def share(R, L, armed):
    """R = voluntary debt retired in-window ($), L = liquidated debt ($),
    armed = fraction of liquidated positions whose window snapshot was armed
    by a prior borrow/repay touch in the same window."""
    liq_w = L * armed
    tot = R + liq_w
    return (liq_w / tot if tot else 0.0), BUCKET * liq_w / tot if tot else 0.0

print("== bucket share to liquidated borrowers ==")
for R, L in [(10e6, 30e6), (2e6, 30e6), (10e6, 5e6), (0.5e6, 2e6)]:
    for a in (0.1, 0.5, 1.0):
        s, m = share(R, L, a)
        print(f"R=${R/1e6:.1f}M L=${L/1e6:.1f}M armed={a:.0%}: liquidated share={s:.1%} ({m:,.0f} MBRN)")

print("\n== MBRN per $ retired vs liquidation penalty ==")
for tot in (1e6, 10e6, 40e6):
    for px in (0.1, 1.0, 10.0):
        per = BUCKET * px / tot
        print(f"weight=${tot/1e6:.0f}M MBRN=${px}: reward = {per*100:.4f}% of $ retired (vs >=1% protocol fee + LQ premium)")

print("\n== partial-liquidation repay fraction (restore-to-B), D2 formula ==")
GAP = 0.03
for name, mx, ttd in [("WETH(sim)", 0.80, 0.04), ("sUSDS", 0.88, 0.04), ("scrvUSD", 0.86, 0.04), ("Disco-onboarded 0.70", 0.70, 0.95)]:
    B = mx - GAP
    T = mx * (1 + ttd)
    print(f"{name}: maxLTV={mx:.2f} B={B:.2f} immediateT={T:.4f} band price-drop={(1-1/(1+ttd))*100:.2f}%")
    for L in (mx + 0.005, (mx + min(T, 0.999)) / 2, min(T, 0.999)):
        frac = min(1.0, (L - B) / (L * (1 - B)))
        print(f"   L={L:.4f}: repay {frac:.1%} of debt")

print("\n== buffer: price drop from borrow-LTV-minus-margin to band entry ==")
for mx in (0.80, 0.88):
    for m in (0.0, 0.05, 0.10):
        ltv0 = mx - GAP - m
        print(f"maxLTV={mx}: start LTV={ltv0:.2f} -> drop to maxLTV {1-ltv0/mx:.1%}")
