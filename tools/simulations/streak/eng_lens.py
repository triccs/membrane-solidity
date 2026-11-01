# Engineering-lens arithmetic (stdlib). All inputs are ASSUMPTIONS unless noted.
import math
# --- 1. Hook gas tally under EIP-2929/2200/3529 opcode prices ---
COLD_SLOAD, WARM_SLOAD = 2100, 100
COLD_ACCT = 2600
SSTORE_NZ_NZ = 2900   # + cold surcharge 2100 if first touch in tx
SSTORE_Z_NZ = 20000
def hook(steady=True, sat_slots_read=10, ext_cold_accts=2, ext_cold_slots=2, writes=5):
    g = 0
    g += COLD_ACCT + 700                       # V2 -> satellite call (cold), overhead
    g += sat_slots_read * COLD_SLOAD           # per-position state (obs, counters, escrow, 4 lots, LegB)
    g += 1 * COLD_SLOAD + COLD_ACCT            # per-owner bank slot + per-epoch totals (1 acct is LE)
    g += ext_cold_slots * COLD_SLOAD + 3000    # LE counters (2 cold slots) + Cdp.position() warm reads/overhead
    per_write = (SSTORE_NZ_NZ) if steady else (SSTORE_Z_NZ)  # cold surcharge already paid by the SLOAD
    g += writes * per_write
    return g
print("1. satellite hook gas (excl. V2's existing observeMany oracle reads):")
for w in (4,5,6):
    print(f"   writes={w}: steady {hook(True,writes=w):,}  first-borrow {hook(False,writes=w):,}")
# --- 2. Checkpoint economics on L1 ---
print("2. weekly checkpoint break-even (Leg A = 24.3K MBRN/yr over ~$454K/yr safe interest; sibling harness)")
legA_mbrn_yr, safe_int = 24_333, 454_000
for mbrn in (1,5):
    rebate = legA_mbrn_yr*mbrn/safe_int
    for gas, gwei, eth in ((200_000,20,3000),(400_000,20,3000),(200_000,2,3000)):
        cost = gas*gwei*1e-9*eth
        be_int = 52*cost/rebate
        print(f"   MBRN ${mbrn}: rebate {rebate:.1%}; ckpt {gas//1000}k gas @{gwei}gwei=${cost:.2f}; break-even interest ${be_int:,.0f}/yr = debt ${be_int/0.04:,.0f} @4%")
# --- 3. Cached vs live line (MAIN refreshes at liquidate; positionCollateral reads the cache) ---
def d(L, M, sig): return (1-L/M)/(sig*math.sqrt(7/365))
S = lambda x: min(1,max(0,(x-1)/2))
print("3. WETH sigma_used 0.75, LTV 0.60; line glides 0.80 -> 0.70 (two 5pp windows, LTV_GLIDE_PERIOD_S=14d), position untouched")
for M in (0.80,0.75,0.70):
    print(f"   line {M:.2f}: d={d(0.60,M,0.75):.2f} S={S(d(0.60,M,0.75)):.2f}")
# --- 4. Forfeit denominator s = dLiq/(P_last+dI) with P_last = PRE-action debt of last hook ---
print("4. forfeit share s (design formula vs correct) for a position whose last hook was its opening borrow")
for b, dliq, dI in ((100_000,19_000,1_000),(100_000,5_000,1_000)):
    design = min(1, dliq/(0+dI)); correct = dliq/(b+dI)
    print(f"   borrow {b:,}, liquidated {dliq:,}, interest {dI:,}: design s={design:.2f}, correct s={correct:.3f}")
