"""Stdlib back-of-envelope for the Safety Streak proposal. Every input is an ASSUMPTION.
A: what the whole 5K borrower bucket is worth per $ of debt (APR-equivalent) vs liquidation cost.
B: passive (no top-up) survival of a 365-day streak (first curator-shape tenure step) vs entry LTV.
C: who captures a $-day-weighted bucket when zero-rate deployed low-LTV debt is in the book.
"""
import math, random
random.seed(7)

BUCKET = 5_000 * 12           # MBRN / yr (PointsSystemV2.BUDGET_BORROWER x 12 epochs)
print("== A: whole borrower bucket as APR on debt (MBRN price x book size) ==")
prices = [0.5, 2.0, 8.0]
books = [("launch", 20e6), ("growth", 200e6), ("mature", 1e9)]   # S1 scenario debt
print("price  " + "  ".join(f"{n:>8}" for n, _ in books))
for p in prices:
    print(f"${p:<5}" + "  ".join(f"{100*BUCKET*p/d:7.3f}%" for _, d in books))
print("liquidation: direct fees 5-10% of liquidated value; 10-30% incl. missed recovery (BoC via Cointelegraph)")

print("\n== B: P(passive position never leaves buffer for 365d), GBM, daily ==")
MAX_LTV = 0.80; BORROW_LTV = MAX_LTV - 0.03   # Constants.BORROW_LTV_GAP = 3e16
def survive(l0, buf, vol, n=4000, days=365):
    s = 0
    sig = vol / math.sqrt(365)
    for _ in range(n):
        ltv = l0; ok = True
        for _ in range(days):
            ltv *= math.exp(-(sig * random.gauss(0, 1) - 0.5 * sig * sig))  # LTV ~ 1/price
            if ltv > buf: ok = False; break
        s += ok
    return s / n
for margin in (0.05, 0.10):
    buf = BORROW_LTV - margin
    for vol in (0.6, 0.8):
        row = []
        for l0 in (0.30, 0.45, 0.55, 0.65):
            row.append(f"L0={l0:.2f}:{survive(l0, buf, vol):.2f}" if l0 < buf else f"L0={l0:.2f}: n/a")
        print(f"margin {margin:.2f} (buffer {buf:.2f}) vol {vol:.0%}: " + "  ".join(row))

print("\n== C: bucket capture, $-day weight, fixed bucket ==")
organic = 20e6 * 0.7   # organic launch debt in buffer
for farm in (0, 5e6, 20e6):   # low-LTV, deployed (CS-1 zero-rate carry) debt
    share = farm / (organic + farm)
    print(f"farm ${farm/1e6:.0f}M at ~0 carry cost: captures {share:.0%} of streak bucket")
