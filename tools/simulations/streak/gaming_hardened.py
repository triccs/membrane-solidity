# Adversarial gaming checks on the HARDENED Safety Streak design (stdlib, seeded).
# All market inputs are ASSUMPTIONS. Read-only w.r.t. repos.
import math, random

H = 7/365.0
SQH = math.sqrt(H)
def S(d): return max(0.0, min(1.0, (d-1)/2))
def dist(ltv, maxltv, sig): return (1 - ltv/maxltv)/(sig*SQH)

# ---------- Part 1: optional-sampling bias in permissionless pokeSigma ----------
# GBM hourly, true sigma. Poke allowed >=24h after last poke. EWMA of squared
# returns (time-normalised to daily), 30-day half-life in TIME.
def sigma_est(sig, seed, mode, years=2, maxwait=96, q=0.5):
    rnd = random.Random(seed)
    sh = sig/math.sqrt(365*24)
    logp = 0.0; last = 0.0; tlast = 0
    lam_day = math.log(2)/30.0
    var = (sig**2)/365.0  # start at truth
    hours = int(years*365*24)
    sd_day = sig/math.sqrt(365)
    for t in range(1, hours+1):
        logp += rnd.gauss(0, sh)
        dt = t - tlast
        if dt < 24: continue
        r = logp - last
        dtd = dt/24.0
        z = abs(r)/math.sqrt(dtd)   # daily-normalised move
        poke = False
        if mode == 'honest':
            poke = (dt == 24)
        elif mode == 'down':   # attacker pokes when move is small, else waits (cap maxwait)
            poke = (z <= q*sd_day) or dt >= maxwait
        elif mode == 'up':     # attacker pokes when move is large, else waits
            poke = (z >= 1.5*sd_day) or dt >= maxwait
        if poke:
            w = 1 - math.exp(-lam_day*dtd)
            var = (1-w)*var + w*(r*r/dtd)
            last = logp; tlast = t
    return math.sqrt(var*365)

print("== Part 1: pokeSigma optional-sampling bias (true sigma 70%/yr, 2y, 8 seeds; poke >=24h apart, attacker cap 96h) ==")
for mode in ('honest', 'down', 'up'):
    ests = [sigma_est(0.70, s, mode) for s in range(1, 9)]
    print(f"  {mode:6s}: mean est sigma {sum(ests)/len(ests):.3f}  range {min(ests):.3f}-{max(ests):.3f}")
# translate to sigma_used and WETH lines (maxLTV 0.80, sigma_stress 0.90, floor 0.50)
def used(ewma, stress=0.90, floor=0.50): return max(floor, 0.75*ewma + 0.25*stress)
for mode in ('honest', 'down', 'up'):
    e = sum(sigma_est(0.70, s, mode) for s in range(1, 9))/8
    su = used(e)
    full = 0.80*(1 - 3*su*SQH); zero = 0.80*(1 - 1*su*SQH)
    print(f"  {mode:6s}: sigma_used {su:.3f}  full-credit LTV <= {full:.3f}  S>0 LTV < {zero:.3f}")

# ---------- Part 2: min-endpoint rule = griefer's path-minimum for passive borrowers ----------
# Passive borrower, fixed collateral/debt, WETH sigma 70%, sigma_used 0.75, maxLTV 0.80.
# Fair credit = time-average S(d_t). Self-checkpoint only at day 30 (claim).
# Griefer checkpoints ONCE per 30-day interval at the hour of minimum d (hindsight upper bound)
# or with a simple online rule (first hour d drops 15% below start).
def grief(ltv0, seed, n=200):
    rnd = random.Random(seed); sh = 0.70/math.sqrt(365*24); su = 0.75
    fair = endp = gr = 0.0
    for _ in range(n):
        lp = 0.0; ds = []
        for h in range(30*24):
            lp += rnd.gauss(0, sh)
            ltv = ltv0/math.exp(lp)
            ds.append(dist(ltv, 0.80, su))
        fair += sum(S(x) for x in ds)/len(ds)
        endp += S(min(dist(ltv0, 0.80, su), ds[-1]))
        gr += S(min(ds))  # both sub-intervals scored at the dip
    return fair/n, endp/n, gr/n
print("\n== Part 2: min-endpoint rule under griefing (WETH, sigma_used 0.75, 30-day self-checkpoint, 200 paths x 4 seeds) ==")
print("  LTV0   d0    fair(time-avg S)  endpoints-only  griefer-at-dip   loss vs fair")
for ltv0 in (0.40, 0.50, 0.55, 0.60):
    a = [grief(ltv0, s) for s in range(1, 5)]
    f = sum(x[0] for x in a)/4; e = sum(x[1] for x in a)/4; g = sum(x[2] for x in a)/4
    print(f"  {ltv0:.2f}  {dist(ltv0,0.80,0.75):4.2f}   {f:6.3f}            {e:6.3f}          {g:6.3f}          {100*(1-g/f):5.1f}%")
# Flash-dressed position at the line: true d ~0.1, own checkpoints dressed -> S=1 each.
print("  Flash-dresser at LTV 0.79 (true d %.2f): credit 1.000 at every self-checkpoint; zero only if a third party checkpoints between two of its own." % dist(0.79,0.80,0.75))

# ---------- Part 3: Leg B covered-debt cycling farm ----------
# Leg B 3K MBRN/epoch over seasoned retirement. Farm debt F sits in a canonical CuratorVault
# (covered -> zero interest, Cdp.sol:5975-5996), retired once per epoch via 2 alternating positions
# (per-position per-epoch netting), re-borrowed next epoch (bank restores age, or 30d covered wait).
print("\n== Part 3: Leg B covered-debt cycling farm (3K MBRN/epoch; credit = F per epoch; carry 0) ==")
print("  organic seasoned retirement/epoch   farm F    farm share   MBRN/epoch   $/yr @ $1   gas/yr (L1, ~1.5M gas/cycle @20gwei, ETH $3k)")
gas_cost = 1.5e6*20e-9*3000*12.17
for O in (1e6, 5e6):
    for F in (1e6, 5e6, 20e6):
        sh = F/(F+O)
        print(f"  ${O/1e6:4.1f}M                              ${F/1e6:4.0f}M     {100*sh:5.1f}%       {3000*sh:7.0f}      ${3000*sh*12.17:8,.0f}    ${gas_cost:,.0f}")

# ---------- Part 4: Leg A sybil lender-loop break-even ----------
# A borrows (uncovered, pays r), sybil B deposits the CDT as a lender. Disco takes 20% of revenue (R19);
# lenders get <=80%. Recapture rho = B's lender yield / r. Leg A marginal rebate per $ interest at
# launch scale = p * 24.3K MBRN / $454K safe interest = 0.0535 p (design's own numbers).
print("\n== Part 4: sybil lend-back loop vs Leg A (launch scale: $454K/yr safe interest, 24.3K MBRN/yr) ==")
for rho in (0.6, 0.7, 0.8):
    be = (1-rho)/0.0535
    print(f"  recapture {rho:.0%} of interest (Disco 20% + spread {0.8-rho:.0%}): loop breaks even at MBRN ${be:.2f}; +lender points lowers it further")
for p in (5, 10):
    W = max(0.0, p*24.3e3/0.2 - 454e3)
    print(f"  equilibrium at rho=80%, MBRN ${p}: wash interest ${W/1e3:.0f}K/yr -> {100*W/(W+454e3):.0f}% of Leg A to the loop")
