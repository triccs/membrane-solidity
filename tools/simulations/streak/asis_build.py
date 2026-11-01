"""Safety Streak 'as written, made buildable' -- stdlib back-of-envelope. EVERY input is an ASSUMPTION
unless it cites code. Sections:
 A  streak APR per in-buffer $ and the forfeit-at-risk vs the existing liquidation penalty, by vest length
 B  curator-shape tenure multiplier (CuratorTenure.sol:31-36) inside a FIXED bucket (R9): zero-sum effect
 C  sampled observation: endpoint dressing break-even vs honest checkpoint break-even (gas)
 D  fixed LTV margin expressed as daily-sigma distance per asset class
"""
import math

EPOCHS_PER_YR = 365 / 30
BUCKET_YR = 5_000 * EPOCHS_PER_YR          # PointsSystemV2.BUDGET_BORROWER (MAIN :63) x epochs/yr

print("== A: streak APR per in-buffer uncovered $ and forfeit-at-risk ==")
scen = [  # (name, in-buffer uncovered debt $, MBRN price $)  -- assumptions, S1-like scale
    ("launch", 14e6, 1.0),
    ("growth", 140e6, 4.0),
    ("mature", 700e6, 8.0),
]
for share in (0.5, 1.0):                   # fraction of the 5K bucket carved out for the streak
    for name, d, p in scen:
        apr = share * BUCKET_YR * p / d
        cells = []
        for vest_d in (30, 90, 365, 1460):
            # steady state: unclaimed current-epoch weight (avg 0.5 epoch + 0.5 epoch claim lag ~ 1 epoch)
            # + linear-vest stock (V/2)
            at_risk = apr * (30 + vest_d / 2) / 365
            cells.append(f"V={vest_d:>4}d:{100*at_risk:6.3f}%")
        print(f"streak share {share:.0%} {name:7s} APR {100*apr:5.2f}%/yr | forfeit at risk (% of debt): " + " ".join(cells))
# existing liquidation penalty on the SEIZED slice, per position debt
for asset, frac_lo, frac_hi in (("WETH", 0.19, 0.32), ("sUSDS", 0.26, 0.47)):   # LE :2422-2441 restore math (code brief)
    for fee in (0.05, 0.10):                                                     # BoC: 5-10% direct fees
        print(f"  existing penalty {asset} partial liq ({frac_lo:.0%}-{frac_hi:.0%} of debt seized) at {fee:.0%} fee: "
              f"{100*fee*frac_lo:.2f}%-{100*fee*frac_hi:.2f}% of position debt")

print("\n== B: curator tenure shape inside a fixed bucket (zero-sum) ==")
def w(y):  # CuratorTenure.weightWad: 1.2 + 0.8*min(y,3)/3, whole years
    return 1.2 + 0.8 * min(int(y), 3) / 3
print("year-1 book (every streak < 365d): all weights 1.2 -> share identical to unweighted. Effect = 0.")
for q in (0.1, 0.3, 0.6):                  # fraction of in-buffer $-days that carry a >=1y streak
    for yrs in (1, 3):
        hi = w(yrs); norm = q * hi + (1 - q) * 1.2
        print(f"  q={q:.0%} old streaks at w={hi:.2f}: old earn x{hi/norm:.3f}, new earn x{1.2/norm:.3f} of unweighted")
for name, d, p in scen[1:]:
    apr = 0.5 * BUCKET_YR * p / d
    q = 0.3; hi = w(1); norm = q * hi + (1 - q) * 1.2
    print(f"  {name}: year-2 tenure step is worth +{100*apr*(hi/norm-1):.3f}%/yr of debt to an old streak (50% share)")

print("\n== C: sampled observation economics (gas) ==")
ETH = 3000.0
GAS_CHECKPOINT = 200_000     # ASSUMPTION: positionCollateral() (oracle TWAP reads per asset) + engine views + SSTOREs
GAS_DRESS = 550_000          # ASSUMPTION: flash-borrow collateral + deposit + checkpoint + withdraw (+ flash fee ~0)
for gwei in (3, 10, 30):
    c_chk = GAS_CHECKPOINT * gwei * 1e-9 * ETH
    c_dress = GAS_DRESS * gwei * 1e-9 * ETH
    for name, d, p in scen[:2]:
        apr = 0.5 * BUCKET_YR * p / d
        for cap_d in (7, 30):
            honest_be = c_chk / (apr * cap_d / 365)
            # dresser needs one dressed endpoint per interval (start endpoint = previous end endpoint)
            dress_be = c_dress / (apr * cap_d / 365)
            print(f"  {gwei:>2} gwei {name:6s} APR {100*apr:.2f}% cap {cap_d:>2}d: checkpoint ${c_chk:5.2f} -> honest "
                  f"break-even debt ${honest_be/1e3:7.0f}k ; dress ${c_dress:5.2f} -> dresser break-even ${dress_be/1e3:7.0f}k")
# policing: peer zeroes a dresser's interval; policer keeps only its own pro-rata share of the freed weight
for policer_share in (0.01, 0.05, 0.2):
    dresser_frac = 1e6 / 14e6
    freed = 0.5 * 5_000 * dresser_frac * 1.0   # MBRN of one epoch at launch price $1
    print(f"  policing a $1M dresser at launch: frees ~{freed:.0f} MBRN/epoch; policer with {policer_share:.0%} share "
          f"keeps ~${freed*policer_share:.1f} vs ~${GAS_CHECKPOINT*10e-9*ETH:.0f} gas at 10 gwei")

print("\n== D: fixed margin m below borrow LTV (B = maxLTV - 3pp, Constants.sol:30) as sigma distance ==")
assets = [  # (name, maxLTV, annual vol)  vol = ASSUMPTION
    ("WETH", 0.80, 0.65),
    ("sUSDS (bootstrap)", 0.88, 0.03),
    ("stable @96% cap", 0.96, 0.03),
    ("Disco-onboarded alt", 0.60, 1.00),
]
for m in (0.05, 0.10):
    for name, L, vol in assets:
        edge = L - 0.03 - m
        drop_to_liq = 1 - edge / L               # price drop from buffer edge to max LTV
        sig_d = vol / math.sqrt(365)
        print(f"  m={m:.2f} {name:20s} edge LTV {edge:.2f}: {100*drop_to_liq:5.1f}% drop to liq line = "
              f"{drop_to_liq/sig_d:6.1f} daily sigma")
