#!/usr/bin/env python3
"""Pre-committed protection ("guard") vs points designs -- stdlib only, seeded, deterministic.

Designer angle: principle-maximal alternative. Question: which borrower behaviour most directly
lowers protocol loss and liquidation churn, and which use of the 5K MBRN/epoch borrower bucket
buys it best?

Every market / behavioural input is an ASSUMPTION (block below). Protocol constants cite code
(CII = scratchpad/cii @ef15d946, MAIN = /home/user/membrane-solidity @6026d98e).

Model (hourly, 365 days, ETH-like collateral only -- the asset class that has a delay band on
both branches; MAIN launch stables are no-delay, MAIN Collateral.sol:424-432):
  * Price: GBM 70%/yr + compensated Merton jumps; "crash" regime adds a ~-39% 2-day crash with one
    -14% hour and 1.6x vol for 30 days (same shape as streak_sim.py). Antithetic seed pairs.
  * Oracle LTV uses a 1h TWAP proxy (mean of the last two hourly prints) -- Oracle.sol:181.
  * VolatilityTracker replica (abs arm >=2%, EWMA 1/8 vs 1/64 ratio >1.25, 1% save floor, 48h
    staleness; CII VolatilityTracker.sol:112-134, :383-397).
  * Liquidation: band (M, M*(1+ttd)], ttd 4% (CII Deploy :221), 8h delay (Deploy :207), timer armed
    only when a keeper calls liquidate (LE :1424-1456; TimerStarted pays nothing), 16h amnesty
    (LE :1379-1383). Partial repay D(L-B)/(L(1-B)) (LE :2422-2441), full at L>=1, $2k chunk floor
    (Deploy :452 / LE :2445-2458). Caller ramp min((L-T)/L,20%) above the immediate threshold, 0 at
    DelayExpired (LE :1553-1566), 1% protocol fee to the owner (Deploy :206/:734), LQ premium.
  * Borrower types (careful / average / levered / passive) with monitoring interval, cure trigger,
    act probability and re-lever band. Cures are repays (they fire the points hook, Cdp.sol:2041).
  * GUARD (opt-in periphery, no Cdp change): owner approves it as position operator
    (Cdp.sol:1408-1446) and grants a collateral allowance. When oracle LTV >= trigger, a keeper
    flash-sources CDT, calls the permissionless Cdp.repay (Cdp.sol:2026-2041), withdraws
    collateral as operator (Cdp.sol:1639-1651; payout goes to the owner), pulls it via allowance,
    sells it, keeps a bonus. Deleverages to a target LTV. Keeper misses an hour with P_MISS. If the
    position is already above the immediate threshold, liquidation keepers win the race with
    P_LIQ_WINS.
Points designs (MECHANICAL payout attribution in the no-response world; no elasticity assumed):
  T0   today's machine as coded: debt retired across a window, liquidation-driven reductions
       INCLUDED (MAIN PointsSystemV2.sol:338-380; liquidate never calls the hook, Cdp.sol:2185).
  T0x  same, liquidation-driven reductions EXCLUDED (the independent fix).
  TC   cure credit: voluntary (incl. guard) LTV reduction x collateral value, only the part above the
       watch line W, inside a vol window. Liquid, no tenure.
  T1   proposal streak: $-hours while oracle LTV <= W (= B - 5pp), paused above.
  Payout shares: to positions that never crossed W all year ("safe anyway"), to positions that
  crossed W but were never liquidated, to positions liquidated at least once.
"""
from __future__ import annotations

import math
import random
import sys
from multiprocessing import Pool

DAYS = 365
NH = DAYS * 24
HPE = 30 * 24                        # hours per 30-day epoch
EPY = 365 / 30

# ------------------------------------------------------------------ protocol constants (cited)
M = 0.80                             # WETH maxLTV placeholder (CII Deploy :219)
GAP = 0.03                           # BORROW_LTV_GAP (Constants.sol:30)
B = M - GAP                          # borrow LTV = partial-liquidation restore target (LE :2435-2441)
TTD = 0.04                           # WETH threshold-to-delay (CII Deploy :221)
TIMM = M * (1 + TTD)                 # immediate threshold (LE :2286-2289)
DELAY_H = 8                          # LIQUIDATION_DELAY_S (Deploy :207)
CHUNK_MIN = 2000.0                   # setLiqDebtMinimum(2000e18) (CII Deploy :452)
LIQ_FEE = 0.01                       # LIQ_FEE (Deploy :206), to owner (Deploy :734)
RAMP_CAP = 0.20                      # caller-fee ramp cap (LE :1553-1566)
DISCO = 0.20                         # R19 / LOCKDROP D16
BUCKET = 5000.0                      # BUDGET_BORROWER (MAIN PointsSystemV2.sol:67)
W = B - 0.05                         # watch line == proposal's fixed buffer (B - 5pp) = 0.72

# ------------------------------------------------------------------ assumptions
BOOK = 20e6
N = 400
SEEDS = (1, 2, 3, 4, 5, 6)
SIGMA = 0.70
PREM = 0.04                          # mean LQ premium paid at liquidation (bids up to 30%, Deploy :211)
GAS = 0.002                          # gas stipend as share of chunk
RATE = 0.04                          # interest on undeployed debt
DEP = 0.2                            # deployed (zero-rate) share of debt, CS-1
P_ARM = 0.30                         # P(keeper arms an in-band position) per hour
P_EXEC = 0.90                        # P(expired in-band position is liquidated) per hour
P_POKE = 0.10                        # P(someone clears a recovered timer) per hour
G_TRIG = M - 0.02                    # guard trigger 0.78 (between B and M)
G_TGT = M - 0.08                     # guard target 0.72 (= W)
G_BONUS = 0.005                      # keeper bonus, share of repaid value
G_SLIP = 0.003                       # swap slippage, share of repaid value
P_MISS = 0.10                        # guard keeper absent in a given hour
P_LIQ_WINS = 0.5                     # above the immediate threshold, liquidation wins the race
GUARD_BASE = dict(trig=G_TRIG, tgt=G_TGT, bonus=G_BONUS, miss=P_MISS, liqwins=P_LIQ_WINS)
GUARD_SENS = (
    ("base: trig 0.78 tgt 0.72 bonus 0.5% miss 10%", GUARD_BASE),
    ("flaky keepers: miss 50%/h, liq wins 90%", dict(GUARD_BASE, miss=0.5, liqwins=0.9)),
    ("trigger at maxLTV (in band) 0.80", dict(GUARD_BASE, trig=M)),
    ("shallow: trig 0.79 tgt 0.765 (~B)", dict(GUARD_BASE, trig=0.79, tgt=0.765)),
    ("bonus 2%", dict(GUARD_BASE, bonus=0.02)),
)

TYPES = (  # name, share, target f-range of M, monitor every k h, trigger add, re-lever band, P(act)
    ("careful", 0.25, (0.45, 0.70), 8, 0.10, 0.15, 0.95),
    ("average", 0.35, (0.65, 0.85), 24, 0.07, 0.08, 0.80),
    ("levered", 0.25, (0.85, 0.95), 48, None, 0.05, 0.60),
    ("passive", 0.15, (0.40, 0.80), 0, None, 0.0, 0.0),
)


# ------------------------------------------------------------------ world
def gen_price(regime, seed):
    base = (seed + 1) // 2
    sgn = 1.0 if seed % 2 else -1.0
    rng = random.Random(10_000 + base)
    dt = 1 / 8760
    sq = math.sqrt(dt)
    JC, JE = (4.0, -0.05, 0.04), (3.0, -0.03, 0.04)

    def kc(lam, mu, sd):
        return lam * (math.exp(mu + sd * sd / 2) - 1)

    comp = kc(*JC) + kc(*JE)
    h0 = random.Random(20_000 + base).randint(90 * 24, 270 * 24)
    shocks = {}
    if regime == "crash":
        for k in range(6):
            shocks[h0 + k] = -0.03
        shocks[h0 + 6] = -0.14
        for k in range(36):
            shocks[h0 + 7 + k] = -0.005
    x = 0.0
    p = [1.0]
    for h in range(1, NH + 1):
        z = sgn * rng.gauss(0, 1)
        u1, u2 = rng.random(), rng.random()
        j1, j2 = rng.gauss(JC[1], JC[2]), rng.gauss(JE[1], JE[2])
        vm = 1.6 if (regime == "crash" and h0 <= h < h0 + 30 * 24) else 1.0
        j = (j1 if u1 < JC[0] * dt else 0.0) + (j2 if u2 < JE[0] * dt else 0.0)
        x += (-0.5 * (SIGMA * vm) ** 2 - comp) * dt + SIGMA * vm * sq * z + j + shocks.get(h, 0.0)
        p.append(math.exp(x))
    twap = [p[0]] + [(p[h - 1] + p[h]) / 2 for h in range(1, NH + 1)]
    return p, twap


def vol_tracker(p):
    out = [False] * len(p)
    stored, last, count, latest, ewS, ewL = p[0], 0, 0, 0.0, 0.0, 0.0
    for h in range(1, len(p)):
        raw = abs(p[h] - stored) / stored
        if raw >= 0.01:
            if count == 0:
                ewS = ewL = raw
            else:
                ewS += (raw - ewS) / 8.0
                ewL += (raw - ewL) / 64.0
            count = min(count + 1, 48)
            latest, stored, last = raw, p[h], h
        if count == 0 or h - last > 48:
            out[h] = False
        elif latest >= 0.02:
            out[h] = True
        else:
            out[h] = count >= 8 and ewS * 4 > ewL * 5
    return out


def gen_borrowers(seed):
    rng = random.Random(30_000 + seed)
    bors = []
    for i in range(N):
        u, acc = rng.random(), 0.0
        for ty in TYPES:
            acc += ty[1]
            if u <= acc:
                break
        name, _, (flo, fhi), iv, tadd, rlv, pact = ty
        tgt = rng.uniform(flo, fhi) * M
        trig = M if tadd is None else min(tgt + tadd, M - 0.005)
        trig = max(trig, tgt + 0.005)
        D0 = math.exp(rng.gauss(math.log(15_000), 1.2))
        bors.append(dict(i=i, type=name, tgt=tgt, trig=trig, iv=iv, off=(rng.randrange(iv) if iv else 0),
                         rlv=rlv, pact=pact, D0=D0, rseed=50_000 * seed + i,
                         optout_def=rng.random()))
    scale = BOOK / sum(b["D0"] for b in bors)
    for b in bors:
        b["D0"] *= scale
    return bors


# ------------------------------------------------------------------ one position
def sim_pos(b, twap, win, guard, spot=None, gp=None):
    gp = gp or GUARD_BASE
    g_trig, g_tgt, g_c, p_miss, p_lw = gp['trig'], gp['tgt'], gp['bonus'] + G_SLIP, gp['miss'], gp['liqwins']
    rr = random.Random(b["rseed"])
    U = [rr.random() for _ in range(3 * (NH + 1))]  # common random numbers across guard on/off
    tgt, trig, iv, off, rlv, pact = b["tgt"], b["trig"], b["iv"], b["off"], b["rlv"], b["pact"]
    D = b["D0"]
    Q = D / (tgt * twap[0])          # collateral units
    acc = 1 + RATE * (1 - DEP) / 8760
    r = dict(liq_ev=0, liq_vol=0.0, liq_loss=0.0, liq_fee=0.0, bad=0.0, full=0, liq_any=0,
             g_fires=0, g_vol=0.0, g_cost=0.0, interest=0.0, debt_h=0.0, crossedW=0,
             t0=0.0, t0_liq=0.0, t0x=0.0, tc=0.0, tcg=0.0, t1=0.0, alive=1)
    armed, armed_at = False, 0
    snap, snap_D, snap_liq = False, 0.0, 0.0
    for h in range(1, NH + 1):
        if D <= 0:
            break
        P = twap[h]
        S = spot[h] if spot is not None else P
        u0, u1, u2 = U[3 * h], U[3 * h + 1], U[3 * h + 2]
        D_prev = D
        D *= acc
        r["interest"] += D - D_prev
        r["debt_h"] += D
        V = Q * P
        L = D / V
        if L > W:
            r["crossedW"] = 1
        else:
            r["t1"] += D                                  # streak $-hours in buffer
        w = win[h]
        # --- points window bookkeeping (settle at window close; hooks are borrow/repay only)
        if snap and not w:
            ret = snap_D - D
            if ret > 0:
                r["t0"] += ret
                r["t0_liq"] += min(ret, snap_liq)
                r["t0x"] += max(0.0, ret - snap_liq)
            snap = False
        # --- liquidation layer (keepers, every hour)
        liq_done = False
        imm = L > TIMM
        guard_first = guard and g_trig <= L < 0.97 and u2 >= p_miss and (not imm or u1 >= p_lw)
        if not guard_first:
            if armed and h - armed_at >= 2 * DELAY_H:
                armed = False                             # stale amnesty (LE :1379-1383)
            if L >= 1.0:
                bad = max(0.0, D - Q * S * (1 - PREM))
                r["bad"] += bad
                r["liq_loss"] += max(0.0, V - D)
                r["liq_vol"] += D
                r["liq_fee"] += min(D, V) * LIQ_FEE
                r["liq_ev"] += 1
                r["full"] = 1
                r["liq_any"] = 1
                if snap:
                    snap_liq += D
                D = 0.0
                Q = 0.0
                r["alive"] = 0
                if snap:                                  # full close: asset list empties, settle passes
                    r["t0"] += snap_D
                    r["t0_liq"] += snap_D
                    snap = False
                break
            fire = False
            fee_ramp = 0.0
            if imm:
                fire = True
                fee_ramp = min((L - TIMM) / L, RAMP_CAP)
                armed = False
            elif L > M:
                if not armed:
                    if u0 < P_ARM:
                        armed, armed_at = True, h
                elif h - armed_at >= DELAY_H and u0 < P_EXEC:
                    fire = True
                    armed = False
            elif armed and u0 < P_POKE:
                armed = False                             # SavedByDelay recorded
            if fire:
                R = D * (L - B) / (L * (1 - B))
                if R < CHUNK_MIN:
                    R = D if (D < CHUNK_MIN or D - CHUNK_MIN < CHUNK_MIN) else CHUNK_MIN
                R = min(R, D)
                loss = R * (PREM + LIQ_FEE + fee_ramp + GAS)
                seize = min(V, (R + loss) * P / S)
                r["liq_loss"] += loss
                r["liq_fee"] += R * LIQ_FEE
                r["liq_vol"] += R
                r["liq_ev"] += 1
                r["liq_any"] = 1
                if snap:
                    snap_liq += R
                D -= R
                Q -= seize / P
                liq_done = True
                if D < 1e-6:
                    D = 0.0
                    r["alive"] = 0
                    r["full"] = 1
                    if snap:                              # closed by the chunk floor: settle passes
                        r["t0"] += snap_D
                        r["t0_liq"] += snap_D
                        snap = False
                    break
                V = Q * P
                if V <= 1e-9:                             # collateral exhausted: residual is bad debt
                    r["bad"] += D
                    D = 0.0
                    r["alive"] = 0
                    r["full"] = 1
                    if snap:
                        r["t0"] += snap_D
                        r["t0_liq"] += snap_D
                        snap = False
                    break
                L = D / V
        else:
            # guard fire: repay x, sell x(1+c) of collateral, land at G_TGT
            c = g_c
            den = 1 - g_tgt * (1 + c) * P / S
            x = (D - g_tgt * V) / den if den > 0.05 else D
            x = max(0.0, min(x, D))
            if x > 0:
                if w:
                    r["tc"] += V * (min(L, M) - max(g_tgt, W)) if L > W else 0.0
                    if not snap:
                        snap, snap_D, snap_liq = True, D, 0.0
                r["g_fires"] += 1
                r["g_vol"] += x
                r["g_cost"] += x * c
                D -= x
                Q -= x * (1 + c) / S
                if L > W:
                    r["tcg"] += V * (min(L, M) - max(g_tgt, W))   # guard-gated cure credit (no window test)
                armed = False if D / (Q * P) <= M else armed
                V = Q * P
                L = D / V
        # --- owner behaviour at monitoring times
        if iv and (h + off) % iv == 0 and not liq_done:
            if L >= trig and u1 < pact:
                newD = tgt * V
                if newD < D:
                    if w:
                        if L > W:
                            r["tc"] += V * (min(L, M) - max(tgt, W))
                        if not snap:
                            snap, snap_D, snap_liq = True, D, 0.0
                    D = newD
                    if L > M and armed:
                        armed = False
            elif rlv and L < tgt - rlv:
                if w and not snap:
                    snap, snap_D, snap_liq = True, D, 0.0
                D = tgt * V                               # re-lever (borrow fires the hook too)
    return r


KEYS = ("liq_ev", "liq_vol", "liq_loss", "liq_fee", "bad", "full", "liq_any", "g_fires", "g_vol",
        "g_cost", "interest", "debt_h", "tcg")


def run_world(args):
    regime, seed = args
    p, twap = gen_price(regime, seed)
    win = vol_tracker(p)
    bors = gen_borrowers(seed)
    off = [sim_pos(b, twap, win, False, p) for b in bors]
    on = [sim_pos(b, twap, win, True, p) for b in bors]
    sens = [[sim_pos(b, twap, win, True, p, gp) for b in bors] for _, gp in GUARD_SENS[1:]]
    wstats = dict(open_frac=sum(win) / len(win), ret=p[-1] - 1, mdd=min(p) - 1,
                  windows=sum(1 for h in range(1, len(win)) if win[h] and not win[h - 1]))
    return regime, seed, bors, off, on, wstats, sens


def agg(rows, sel=None):
    out = {k: 0.0 for k in KEYS}
    for i, r in enumerate(rows):
        for k in KEYS:
            out[k] += r[k]
    return out


def compose(bors, off, on, chooser):
    rows = [on[i] if chooser(b) else off[i] for i, b in enumerate(bors)]
    return rows


def fmt_money(x):
    a = abs(x)
    s = "-" if x < 0 else ""
    if a >= 1e6:
        return f"{s}${a / 1e6:.2f}M"
    if a >= 1e3:
        return f"{s}${a / 1e3:.1f}K"
    return f"{s}${a:.0f}"


def main():
    jobs = [(rg, s) for rg in ("normal", "crash") for s in SEEDS]
    with Pool(4) as pool:
        res = pool.map(run_world, jobs)
    print(f"Guard vs points | N={N} positions, ETH-like collateral, book {fmt_money(BOOK)}, hourly x 365d, "
          f"seeds={SEEDS}")
    print("All market/behaviour inputs are ASSUMPTIONS; constants cite code (header).")
    print(f"Guard: trigger {G_TRIG:.2f}, target {G_TGT:.2f}, keeper bonus {G_BONUS:.1%} + slippage {G_SLIP:.1%}, "
          f"keeper miss {P_MISS:.0%}/h; maxLTV {M}, B {B:.2f}, immediate {TIMM:.3f}, W {W:.2f}")
    print()
    print("== W. World (mean of seeds) ==")
    for rg in ("normal", "crash"):
        ws = [x[5] for x in res if x[0] == rg]
        print(f"  {rg:6s} vol-window open {sum(w['open_frac'] for w in ws) / len(ws):.1%}  windows/yr "
              f"{sum(w['windows'] for w in ws) / len(ws):.0f}  1y return {sum(w['ret'] for w in ws) / len(ws):+.0%}"
              f"  max drawdown {sum(w['mdd'] for w in ws) / len(ws):.0%}")
    print()

    choosers = (
        ("NONE (no guard)", lambda b: False),
        ("guard 25% random", lambda b: (b["i"] * 7919) % 100 < 25),
        ("guard 50% random", lambda b: (b["i"] * 7919) % 100 < 50),
        ("guard 100%", lambda b: True),
        ("guard: careful+average only", lambda b: b["type"] in ("careful", "average")),
        ("guard default-on, opt-outs", lambda b: b["optout_def"] >= {"careful": 0.5, "average": 0.5,
                                                                    "levered": 0.3, "passive": 0.0}[b["type"]]),
    )
    print("== A. Mechanical effect of an opt-in pre-committed guard (no points; mean of seeds) ==")
    hdr = ("regime", "adoption", "liq ev", "liq pos", "full", "liq vol", "borrower liq loss",
           "guard cost", "borrower net", "bad debt", "owner liq fee", "Disco 20%int-bad", "guard fires", "guard delev $")
    print("  " + " | ".join(hdr))
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        base = None
        for name, ch in choosers:
            tot = {k: 0.0 for k in KEYS}
            for (_, _, bors, off, on, _, _) in R:
                rows = compose(bors, off, on, ch)
                a = agg(rows)
                for k in KEYS:
                    tot[k] += a[k] / len(R)
            liq_pos = tot["liq_any"]
            full = tot["full"]
            net = tot["liq_loss"] + tot["g_cost"]
            disco = DISCO * tot["interest"] - tot["bad"]
            if base is None:
                base = dict(tot)
                base["net"] = net
            print(f"  {rg:6s} | {name:28s} | {tot['liq_ev']:6.0f} | {liq_pos:5.1f} | {full:5.1f} | "
                  f"{fmt_money(tot['liq_vol']):>7s} | {fmt_money(tot['liq_loss']):>8s} | "
                  f"{fmt_money(tot['g_cost']):>7s} | {fmt_money(net):>8s} ({(net / base['net'] - 1) if base['net'] else 0:+.0%}) | "
                  f"{fmt_money(tot['bad']):>7s} | {fmt_money(tot['liq_fee']):>7s} | {fmt_money(disco):>8s} | "
                  f"{tot['g_fires']:5.0f} | {fmt_money(tot['g_vol']):>7s}")
        print()

    # per-type value of the guard (borrower loss avoided per $ of debt-year)
    print("== B. Guard value by borrower type: (liq loss avoided - guard cost) per $ of avg debt, per year ==")
    print("  regime  type      positions  liq-pos off/on   value/debt-yr   vs 5K bucket at $1 (per $ debt-yr, whole book)")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        book_debt = sum(sum(o["debt_h"] for o in off) / NH for (_, _, _, off, _, _, _) in R) / len(R)
        bucket_rate = BUCKET * EPY / book_debt
        for ty in ("careful", "average", "levered", "passive"):
            n = lo = ln = val = dh = 0.0
            for (_, _, bors, off, on, _, _) in R:
                for i, b in enumerate(bors):
                    if b["type"] != ty:
                        continue
                    n += 1
                    lo += off[i]["liq_any"]
                    ln += on[i]["liq_any"]
                    val += off[i]["liq_loss"] - (on[i]["liq_loss"] + on[i]["g_cost"])
                    dh += off[i]["debt_h"] / NH
            print(f"  {rg:6s}  {ty:8s}  {n / len(R):9.0f}  {lo / len(R):5.1f} / {ln / len(R):4.1f}   "
                  f"{val / dh:+12.2%}   {bucket_rate:.2%}")
    print()

    # points payout attribution (no guard; then 100% guard for TC)
    print("== C. Who each points design pays (mechanical, no behavioural response; mean of seeds) ==")
    print("  shares of each design's weight going to positions that: never crossed W (safe anyway) /"
          " crossed W, never liquidated / liquidated at least once")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        for world_name, pick in (("no guard", 3), ("guard 100%", 4)):
            for des in ("t0", "t0x", "tc", "t1"):
                s_safe = s_cross = s_liq = tot = 0.0
                liqshare = 0.0
                for x in R:
                    rows = x[pick]
                    for r in rows:
                        v = r[des]
                        tot += v
                        if r["liq_any"]:
                            s_liq += v
                        elif r["crossedW"]:
                            s_cross += v
                        else:
                            s_safe += v
                        if des == "t0":
                            liqshare += r["t0_liq"]
                if tot <= 0:
                    print(f"  {rg:6s} {world_name:10s} {des:4s}  (no weight)")
                    continue
                extra = f"   liquidation-driven share of T0 weight {liqshare / tot:.1%}" if des == "t0" else ""
                print(f"  {rg:6s} {world_name:10s} {des:4s}  safe {s_safe / tot:5.1%} | crossed {s_cross / tot:5.1%}"
                      f" | liquidated {s_liq / tot:5.1%}{extra}")
        print()

    # cure-credit organic weight -> farm economics
    print("== D. Cure credit (TC) farm economics: organic weight, per-$ reward, farm break-even ==")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        for world_name, pick in (("no guard", 3), ("guard 100%", 4)):
            tc = sum(sum(r["tc"] for r in x[pick]) for x in R) / len(R)
            per_ep = tc / EPY
            for price in (0.25, 1.0, 5.0):
                rew = BUCKET * price / per_ep if per_ep else float("inf")
                print(f"  {rg:6s} {world_name:10s} organic TC weight/epoch {fmt_money(per_ep):>8s}  MBRN ${price:<4}"
                      f" reward per credited $ {rew:6.2%}  (guard-path farm cost {G_BONUS + G_SLIP:.1%}/$:"
                      f" {'PROFITABLE' if rew > G_BONUS + G_SLIP else 'uneconomic'})")
    print()

    print("== E. Guard sensitivity at 100% adoption (mean of seeds; NONE baseline in section A) ==")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        variants = [(GUARD_SENS[0][0], lambda x: x[4])] + [
            (GUARD_SENS[k + 1][0], (lambda k: (lambda x: x[6][k]))(k)) for k in range(len(GUARD_SENS) - 1)]
        for name, pick in variants:
            tot = {k: 0.0 for k in KEYS}
            for x in R:
                a = agg(pick(x))
                for k in KEYS:
                    tot[k] += a[k] / len(R)
            print(f"  {rg:6s} {name:44s} liq pos {tot['liq_any']:5.1f}  liq vol {fmt_money(tot['liq_vol']):>7s}  "
                  f"borrower liq loss+guard cost {fmt_money(tot['liq_loss'] + tot['g_cost']):>8s}  bad debt "
                  f"{fmt_money(tot['bad']):>6s}  owner liq fee {fmt_money(tot['liq_fee']):>7s}  guard delev "
                  f"{fmt_money(tot['g_vol']):>7s}")
    print()
    print("== F. Guard-gated cure credit (credit only on guard fires / guarded cures; no window test) ==")
    print("  weight = collateral value x (LTV before - max(target, W)), part above W only. 'W-sitter' = a")
    print("  farmer who parks at W with the guard and is paid on price-driven excursions to the trigger.")
    gp = GUARD_BASE
    x_frac = (gp["trig"] - gp["tgt"]) / (1 - gp["tgt"] * (1 + gp["bonus"] + G_SLIP))
    cost_per_w = x_frac * (gp["bonus"] + G_SLIP) / (gp["trig"] - W)
    print(f"  W-sitter direct cost per $ of weight: {cost_per_w:.2%} (bonus+slippage only; missed rebound not counted)")
    for rg in ("normal", "crash"):
        R = [x for x in res if x[0] == rg]
        for adopt, ch in (("100%", lambda b: True), ("default-on", lambda b: b["optout_def"] >= {"careful": 0.5,
                          "average": 0.5, "levered": 0.3, "passive": 0.0}[b["type"]])):
            w_ep = 0.0
            for (_, _, bors, off, on, _, _) in R:
                w_ep += sum(on[i]["tcg"] for i, b in enumerate(bors) if ch(b)) / EPY / len(R)
            for price in (0.25, 1.0, 5.0):
                prize = BUCKET * price / w_ep if w_ep else float("inf")
                farm = max(0.0, BUCKET * price / cost_per_w - w_ep) if prize > cost_per_w else 0.0
                share = farm / (farm + w_ep) if farm else 0.0
                print(f"  {rg:6s} adoption {adopt:10s} organic weight/epoch {fmt_money(w_ep):>8s}  MBRN ${price:<4} "
                      f"prize/$weight {prize:6.2%}  -> W-sitter entry until prize = cost: entrant share {share:4.0%}")
    print()


if __name__ == "__main__":
    main()
