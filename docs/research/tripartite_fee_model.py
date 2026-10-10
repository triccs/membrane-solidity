"""Transmuter fee-curve and peg-band model for
docs/research/2026-10-10-CDT-ENTRY-CIRCULATION-EXIT-VALUES.md.

Pure arithmetic, no chain reads. Run: python3 -I docs/research/tripartite_fee_model.py

Model of origin/master Transmuter.sol:2394-2405 (HP-13 curve) and :2011-2027 (LP floor):
  fee = base + (MAX_USAGE_FEE - base) * u^2,  u = S / D
  S = lifetime public USDC swapped in (Transmuter.sol:2135, only +=)
  D = lifetime LP USDC deposited     (Transmuter.sol:1569, only +=)
"""
# HP-13 curve on master: fee = base + (MAX - base) * u^2, u = S/D (lifetime, monotone)
MAX = 0.05
for base in (0.01, 0.003):
    row = []
    for u in (0, 0.25, 0.5, 0.75, 0.9, 0.99):
        row.append(f"u={u:.2f}:{(base + (MAX-base)*u*u)*100:.2f}%")
    print(f"base {base*100:.1f}%  " + "  ".join(row))

# Scenario: LP USDC deposits D0 at launch, steady public entry demand q/day, no new LP USDC.
# Lifetime ratchet: S grows by q*(1-fee); entry closes when S reaches D.
def ratchet(D0, q, base, days=400):
    S = 0.0
    for d in range(days):
        u = S / D0
        fee = base + (MAX - base) * u * u
        x = q * (1 - fee)
        if S + x > D0:
            return d, fee
        S += x
    return None, None
for base in (0.01, 0.003):
    for D0, q in ((10e6, 100e3), (10e6, 250e3), (50e6, 250e3)):
        d, fee = ratchet(D0, q, base)
        print(f"base {base*100:.1f}% D0=${D0/1e6:.0f}M demand=${q/1e3:.0f}k/day -> entry closes on day {d}, last fee {fee*100:.2f}%")

# Average fee paid over the lifetime (integral of base + (MAX-base) u^2 du from 0..1) = base + (MAX-base)/3
for base in (0.01, 0.003):
    print(f"base {base*100:.1f}%: lifetime volume-weighted avg fee = {(base + (MAX-base)/3)*100:.2f}%")

# Peg band from a two-sided Transmuter: [1 - f_out - g/size, 1 + f_in + g/size]
print("\nPeg band (no arbitrage zone) for a $10k arb, gas g in USD:")
for f_in, f_out in ((0.003, None), (0.003, 0.0005), (0.001, 0.0005), (0.0, 0.0)):
    for g in (0.05, 2.0, 10.0):
        size = 10_000
        hi = 1 + f_in + g/size
        lo = (1 - f_out - g/size) if f_out is not None else float('nan')
        print(f"f_in={f_in*1e4:.0f}bp f_out={'none' if f_out is None else f'{f_out*1e4:.0f}bp'} gas=${g}: band [{lo:.4f}, {hi:.4f}]")
