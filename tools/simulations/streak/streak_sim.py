#!/usr/bin/env python3
"""Safety Streak Monte Carlo -- stdlib only, seeded, deterministic.

Every behavioural / market input is an ASSUMPTION (block below). Protocol constants cite code.
(The earlier back-of-envelope Sims A/B/C that briefs cite as "streak_sim.py" now live, unchanged,
in streak_sim_abc.py next to this file.)

Model
  * 365 days, 4h steps. Hourly price paths: correlated GBM + compensated Merton jumps for an
    ETH-like (70%/yr) and a BTC-like (55%/yr) asset, plus a mean-reverting yield-dollar (STB, ~2%).
    Regimes: normal; crash (same draws + a ~-39% ETH / ~-31% BTC 2-day crash with one -14% hour,
    a ~3% STB depeg, and 1.6x vol for 30 days). Common random numbers across treatments.
  * VolatilityTracker replica on the hourly path (CII contracts/VolatilityTracker.sol:112-134,
    :270-397): 1% save floor, hourly cadence, abs arm >=2%, EWMA 1/8 vs 1/64 ratio > 1.25 after 8
    samples, 48h staleness. Observation assumed every hour (upper bound on samples).
  * Liquidation: band (maxLTV, maxLTV*(1+ttd)], ttd=4% (CII Deploy :221), 8h delay (Deploy :207),
    timer armed only when a keeper calls liquidate (LE :1424-1456), 16h stale amnesty (LE :1379-1383).
    Partial repay = D(L-B)/(L(1-B)), full at L>=1 (LE :2400-2441), $2k CHUNK floor (Deploy :452,
    LE :2445-2458), caller ramp min((L-T)/L,20%) + stipend, 1% protocol fee (Deploy :206).
  * Borrowers: careful / average / levered / passive; per-borrower target LTV, monitoring interval,
    cure trigger, act probability, cure method (repay fires the points hook; deposit does not:
    CII Cdp.sol:1882, :2041), re-lever band, carry, deployed (zero-rate, CS-1) share.
Treatments
  T0  today's vol-window machine (MAIN PointsSystemV2.sol:338-380): snapshot PRE-action debt at the
      first borrow/repay inside a window, credit initialDebt - debt at settle. Liquidation never calls
      the hook, but an armed snapshot credits liquidated debt; full liquidation keeps p.owner
      (CII Cdp.sol:2432-2480, :4307-4321) and empties the asset list so settle passes at once.
  T1  streak, fixed margin: $-days while block-worst LTV <= maxLTV - 3pp - 5pp. Unvested (3 epochs)
      forfeited on liquidation (proportional for partial).
  T2  streak, sigma-scaled line: min(B, maxLTV*exp(-2*sigma*sqrt(7/365))), stressed sigma locked.
  T3  T2 + tenure multiplier 1.2 -> 2.0 linear over 365d of unbroken streak (curator RANGE compressed
      into one year; the literal CuratorTenure step shape is a flat 1.2 in year 1 == T2).
  T4  action reward: credit LTV reduction x collateral value for cures executed while LTV > T2 line,
      netted per epoch against re-borrows; liquidation never credited. Liquid.
Behavioural response (one-step expectation from the no-points run):
  x_i = kappa * V_T * price * (bucket/5K) / carry_i   (V_T = $ points per $ of "playing" debt-yr at $1)
  streak (T1-T3, down-only as tasked): borrowers above the line move to line-0.5pp iff x_i >= gap
  (notch -> bunching); engaged monitors within 3pp of the line defend it (cure trigger = line).
  T1u/T2u add a lever-up channel: borrowers already inside raise their target by 0.5*x_i (capped at
  line-0.5pp) because the weight is per $ of debt. T4: engagement s shortens monitoring, raises act prob,
  pulls the cure trigger toward the line (passive borrowers do not respond). T0: s>0 -> repay 25%*s
  of debt inside each window, re-borrow after it closes, and cure by repay (not deposit) inside a
  window (the retire-in/re-borrow-out cycle). Engagement s = min(1, x/10pp), attention effects halved.
"""
from __future__ import annotations

import math
import random
import sys
import time
from multiprocessing import Pool

# ----------------------------------------------------------------------------- calendar
STEP_H = 4
SPD = 24 // STEP_H                 # steps per day
DAYS = 365
NSTEP = DAYS * SPD
DT = STEP_H / 8760.0               # years per step
EPOCH_STEPS = 30 * SPD
NEPOCH = (NSTEP + EPOCH_STEPS - 1) // EPOCH_STEPS
EPOCH_FRAC = [min(EPOCH_STEPS, NSTEP - e * EPOCH_STEPS) / EPOCH_STEPS for e in range(NEPOCH)]
EP = [t // EPOCH_STEPS for t in range(NSTEP)]
EPY = 365 / 30

# ----------------------------------------------------------------------------- protocol constants
GAP = 0.03            # BORROW_LTV_GAP = 3e16 (CII contracts/lib/Constants.sol:30)
TTD = 0.04            # WETH_THRESHOLD_TO_DELAY = 4e16 (CII script/DeployFullSystem.s.sol:221)
DELAY = 2             # LIQUIDATION_DELAY_S = 8 hours (Deploy :207) in 4h steps
AMNESTY = 4           # 2x delay stale-timer amnesty (LE :1379-1383)
CHUNK_MIN = 2000.0    # setLiqDebtMinimum(2000e18) (CII Deploy :452) -- chunk floor, NOT debtMinimum
LIQ_FEE = 0.01        # LIQ_FEE = 1e16 (Deploy :206)
FEE_RAMP_CAP = 0.20   # caller ramp cap (LE :1553-1566)
DISCO_SHARE = 0.20    # owner ruling 2026-11-01 (R19 / LOCKDROP D16)
BUCKET = 5000.0       # PointsSystemV2 borrower bucket, MBRN / 30-day epoch (R13)

# ----------------------------------------------------------------------------- assumptions
BOOK = 20e6           # launch-scale book (S1 "launch" = $20M debt)
N_BORROWERS = 500
SEEDS = (1, 2, 3, 4, 5, 6, 7, 8)   # four antithetic pairs
REGIMES = ("normal", "crash")
RATE = 0.04           # interest on undeployed debt (base 3e16 + adaptive; assumption)
GAS_RATE = 0.002      # gas stipend as share of chunk
P_ARM = 0.5           # P(keeper arms an in-band position) per 4h step (TimerStarted pays nothing)
P_POKE = 0.25         # P(someone pokes clearRecoveredTimer) per 4h step after recovery
MARGIN_T1 = 0.05      # T1 fixed margin below borrow LTV
K_SIG, H_DAYS = 2.0, 7.0   # T2 line: 2 sigma over 7 days
DELTA = 0.005         # streak targets aim 0.5pp inside the line
VEST_EPOCHS = 3       # streak points unvested for 3 epochs after the epoch they are earned
X_FULL = 0.10         # T0/T4 engagement saturates when points justify a 10pp leverage change
UP_FRAC = 0.5         # lever-up variants (T1u/T2u): up-shift = 0.5 x the down-shift elasticity
KAPPAS = (("low", 0.1), ("med", 0.3), ("high", 1.0))   # LTV-pp shift per unit (points$/carry)
PRICES = (0.25, 1.0, 5.0)
BUCKET_SENS = (2500.0, 10000.0)

ASSETS = {  # sigma (stressed, locked), maxLTV, mean LQ premium paid at liquidation
    "ETH": dict(sigma=0.70, M=0.80, prem=0.04),   # WETH_MAX_LTV 80e16 placeholder (Deploy :219)
    "BTC": dict(sigma=0.55, M=0.80, prem=0.03),
    "STB": dict(sigma=0.02, M=0.88, prem=0.01),   # sUSDS-like 0.88 (CII bootstrap temp_ltv)
}
ANAMES = ("ETH", "BTC", "STB")

TYPES = (  # name, share, f-range (target as fraction of maxLTV), monitor every k steps, trigger add,
    #        re-lever band, P(act)
    ("careful", 0.25, (0.45, 0.70), 2, 0.10, 0.15, 0.95),
    ("average", 0.35, (0.65, 0.85), 6, 0.07, 0.08, 0.80),
    ("levered", 0.25, (0.85, 0.95), 12, None, 0.05, 0.60),
    ("passive", 0.15, (0.40, 0.80), 0, None, 0.0, 0.0),
)


def line_t1(M):
    return M - GAP - MARGIN_T1


def line_t2(M, sigma):
    return min(M - GAP, M * math.exp(-K_SIG * sigma * math.sqrt(H_DAYS / 365)))


# ----------------------------------------------------------------------------- world
def gen_world(regime, seed):
    """Hourly paths -> 4h close/low arrays + per-asset vol-window flags."""
    base = (seed + 1) // 2                     # seeds come in antithetic pairs (odd/even)
    sgn = 1.0 if seed % 2 else -1.0            # even seed = negated diffusion shocks of odd twin
    rng = random.Random(10_000 + base)
    H = DAYS * 24
    dt = 1 / 8760
    sq = math.sqrt(dt)
    sE, sB, sS = ASSETS["ETH"]["sigma"], ASSETS["BTC"]["sigma"], ASSETS["STB"]["sigma"]
    JC, JE, JB, JS = (4.0, -0.05, 0.04), (3.0, -0.03, 0.04), (2.0, -0.02, 0.03), (0.5, -0.01, 0.005)

    def kc(lam, mu, sd):
        return lam * (math.exp(mu + sd * sd / 2) - 1)

    compE = kc(*JC) + kc(*JE)
    compB = kc(JC[0], 0.8 * JC[1], 0.8 * JC[2]) + kc(*JB)
    crng = random.Random(20_000 + base)
    h0 = crng.randint(90 * 24, 270 * 24)
    shocks = {}
    if regime == "crash":
        for k in range(6):
            shocks[h0 + k] = (-0.03, -0.024, -0.005)
        shocks[h0 + 6] = (-0.14, -0.11, -0.0)
        for k in range(36):
            shocks[h0 + 7 + k] = (-0.005, -0.004, 0.0)
    xE = xB = xS = 0.0
    pE, pB, pS = [1.0], [1.0], [1.0]
    for h in range(1, H + 1):
        z1, z2, z3 = sgn * rng.gauss(0, 1), sgn * rng.gauss(0, 1), sgn * rng.gauss(0, 1)
        u = (rng.random(), rng.random(), rng.random(), rng.random())
        j = (rng.gauss(JC[1], JC[2]), rng.gauss(JE[1], JE[2]), rng.gauss(JB[1], JB[2]), rng.gauss(JS[1], JS[2]))
        vm = 1.6 if (regime == "crash" and h0 <= h < h0 + 30 * 24) else 1.0
        jc = j[0] if u[0] < JC[0] * dt else 0.0
        jE = jc + (j[1] if u[1] < JE[0] * dt else 0.0)
        jB = 0.8 * jc + (j[2] if u[2] < JB[0] * dt else 0.0)
        jS = j[3] if u[3] < JS[0] * dt else 0.0
        sh = shocks.get(h, (0.0, 0.0, 0.0))
        xE += (-0.5 * (sE * vm) ** 2 - compE) * dt + sE * vm * sq * z1 + jE + sh[0]
        xB += (-0.5 * (sB * vm) ** 2 - compB) * dt + sB * vm * sq * (0.8 * z1 + 0.6 * z2) + jB + sh[1]
        xS += -50.0 * xS * dt + sS * sq * z3 + jS + sh[2]
        pE.append(math.exp(xE))
        pB.append(math.exp(xB))
        pS.append(math.exp(xS))
    world = {"h0": h0, "regime": regime, "seed": seed}
    for name, p in (("ETH", pE), ("BTC", pB), ("STB", pS)):
        close = [p[4 * t + 4] for t in range(NSTEP)]
        low = [min(p[4 * t + 1: 4 * t + 5]) for t in range(NSTEP)]
        winh = vol_tracker(p)
        win = [winh[4 * t + 4] for t in range(NSTEP)]
        rets = [math.log(p[i] / p[i - 1]) for i in range(1, len(p))]
        mu = sum(rets) / len(rets)
        rv = math.sqrt(sum((r - mu) ** 2 for r in rets) / len(rets) * 8760)
        world[name] = dict(close=close, low=low, win=win, rv=rv, ret=p[-1] - 1.0,
                           mdd=min(p) - 1.0, open_frac=sum(win) / NSTEP,
                           windows=sum(1 for t in range(NSTEP) if win[t] and (t == 0 or not win[t - 1])),
                           closes_per_epoch=[0] * NEPOCH)
        for t in range(1, NSTEP):
            if win[t - 1] and not win[t]:
                world[name]["closes_per_epoch"][EP[t]] += 1
    world["bors"] = gen_borrowers(seed)
    return world


def vol_tracker(p):
    """Replica of VolatilityTracker._observe/isVolatile, observed every hour."""
    out = [False] * len(p)
    stored = p[0]
    last = 0
    count = 0
    latest = 0.0
    ewS = ewL = 0.0
    for h in range(1, len(p)):
        raw = abs(p[h] - stored) / stored
        if raw >= 0.01:                       # MIN_SAMPLE_MOVE (:112); cadence 1h (:116) holds
            if count == 0:
                ewS = ewL = raw
            else:
                ewS += (raw - ewS) / 8.0      # _ewmaStep(.., 3)
                ewL += (raw - ewL) / 64.0     # _ewmaStep(.., 6)
            count = min(count + 1, 48)
            latest = raw
            stored = p[h]
            last = h
        if count == 0 or h - last > 48:       # STALENESS_GATE_S 48h (:130)
            out[h] = False
        elif latest >= 0.02:                  # SPIKE_ABS_MOVE (:122)
            out[h] = True
        else:
            out[h] = count >= 8 and ewS * 4 > ewL * 5   # MIN_SAMPLES_LIVE, ratio 1.25 (:134)
    return out


def gen_borrowers(seed):
    rng = random.Random(30_000 + seed)
    bors = []
    for i in range(N_BORROWERS):
        u = rng.random()
        acc = 0.0
        for ty in TYPES:
            acc += ty[1]
            if u <= acc:
                break
        name, _, (flo, fhi), iv, tadd, rlv, pact = ty
        ua = rng.random()
        asset = "ETH" if ua < 0.45 else ("BTC" if ua < 0.75 else "STB")
        A = ASSETS[asset]
        M = A["M"]
        f = rng.uniform(flo, fhi)
        if asset == "STB":
            f = min(0.96, f + 0.06)
        tgt = f * M
        if tadd is None:
            trig = M - 0.01
        else:
            trig = min(tgt + tadd, M - 0.005)
        trig = max(trig, tgt + 0.005)
        D0 = math.exp(rng.gauss(math.log(15_000), 1.2))
        carry = rng.uniform(0.02, 0.05) if asset == "STB" else rng.uniform(0.04, 0.12)
        dep = 0.7 if asset == "STB" else 0.2
        bors.append(dict(i=i, type=name, asset=asset, M=M, prem=A["prem"], tgt=tgt, trig=trig, iv=iv,
                         off=(rng.randrange(iv) if iv else 0), rlv=rlv, pact=pact,
                         repay=rng.random() < 0.5, D0=D0, carry=carry, dep=dep,
                         L1=line_t1(M), L2=line_t2(M, A["sigma"]), rseed=40_000 * seed + i))
    scale = BOOK / sum(b["D0"] for b in bors)
    for b in bors:
        b["D0"] *= scale
        b["C0"] = b["D0"] / b["tgt"]          # collateral fixed; a target shift moves DEBT
    return bors


_WORLDS = {}


def world(regime, seed):
    k = (regime, seed)
    if k not in _WORLDS:
        _WORLDS[k] = gen_world(regime, seed)
    return _WORLDS[k]


# ----------------------------------------------------------------------------- behaviour
STREAK = ("T1", "T2", "T3", "T1u", "T2u")


def respond(b, treat, kappa, price, bucket, Vb):
    beh = dict(tgt=b["tgt"], trig=b["trig"], iv=b["iv"], pact=b["pact"], rlv=b["rlv"],
               repay=b["repay"], q0=0.0, mover=0)
    if treat == "NONE":
        return beh
    V = Vb[treat] * price * bucket / BUCKET
    x = kappa * V / b["carry"]
    if treat in STREAK:
        line = b["L1"] if treat in ("T1", "T1u") else b["L2"]
        aim = line - DELTA
        t0 = b["tgt"]
        if t0 > aim:                                   # notch: move all the way or not at all
            if x >= t0 - aim:
                beh["tgt"] = aim
                beh["mover"] = -1
        elif treat.endswith("u"):                      # lever-up channel: weight is per $ of debt
            new = min(t0 + UP_FRAC * x, aim)
            if new - t0 > 0.005:
                beh["tgt"] = new
                beh["mover"] = 1
        if b["iv"] and x > 0.005 and (beh["mover"] or line - beh["tgt"] < 0.03):
            beh["trig"] = max(min(b["trig"] + (beh["tgt"] - t0), line), beh["tgt"] + 0.005)
            if not beh["mover"]:
                beh["mover"] = 2                       # defends the line, target unchanged
    elif treat == "T4":
        s = min(1.0, x / X_FULL)
        if s > 0.02:
            beh["mover"] = 2
            if not b["iv"]:                            # inattentive borrowers stay inattentive
                beh["mover"] = 0
                return beh
            beh["iv"] = max(1, int(round(b["iv"] * (1 - 0.5 * s))))
            beh["pact"] = beh["pact"] + 0.5 * s * (1 - beh["pact"])
            if beh["trig"] > b["L2"]:
                beh["trig"] = max(beh["trig"] - 0.5 * s * (beh["trig"] - b["L2"]), beh["tgt"] + 0.005)
    elif treat == "T0":
        s = min(1.0, x / X_FULL)
        if s > 0.02 and b["iv"]:
            beh["q0"] = 0.25 * s                       # retire into each window, re-borrow after;
            beh["mover"] = 3                           # cures inside a window switch to repay (hook)
    return beh


# ----------------------------------------------------------------------------- one position
def sim_pos(b, beh, A, daily=False):
    close, low, win = A["close"], A["low"], A["win"]
    M = b["M"]
    T = M * (1 + TTD)
    B = M - GAP
    L1, L2 = b["L1"], b["L2"]
    prem = b["prem"]
    tgt, trig, iv, pact, rlv, repay_pref, q0 = (beh["tgt"], beh["trig"], beh["iv"], beh["pact"],
                                               beh["rlv"], beh["repay"], beh["q0"])
    off = b["off"] % iv if iv else 0
    rate_dt = (1 - b["dep"]) * RATE * DT
    rnd = random.Random(b["rseed"]).random
    C = b["C0"]
    D = tgt * C
    D_open = D
    z = [0.0] * NEPOCH
    w0, w0l, w0f, w1, w2, w3, c4, d4 = (z[:], z[:], z[:], z[:], z[:], z[:], z[:], z[:])
    events = []
    alive = True
    snap = False
    init = snap_liq = 0.0
    armed = False
    armed_at = 0
    inband = False
    vis_obs = False
    bandv = bando = saved = cures = 0
    tau = 0
    cyc = False
    interest = fee = bad = loss = liqvol = dy = liqwin = 0.0
    day_in = counted = False
    day_D = 0.0
    ep_start = -1
    eps = short_eps = 0
    exit1 = [0.0] * DAYS if daily else None
    in1d = [0.0] * DAYS if daily else None
    for t in range(NSTEP):
        ua = rnd()
        uc = rnd()
        if not alive:
            break
        e = EP[t]
        c = close[t]
        lo = low[t]
        w = win[t]
        if snap and not w:                    # settleWindow is permissionless; owner calls it
            r = init - D
            if r > 0:
                w0[e] += r
                w0l[e] += min(r, snap_liq)
            snap = False
        Lw = D / (C * lo)
        dd = D * DT
        dy += dd
        in1 = Lw <= L1
        if in1:
            w1[e] += dd
            if ep_start >= 0:
                eps += 1
                if t - ep_start < SPD:
                    short_eps += 1
                ep_start = -1
        elif ep_start < 0:
            ep_start = t
        if daily:                              # share of day-start in-buffer debt that exits that day
            if t % SPD == 0:
                day_in = in1
                day_D = D
                counted = False
                if in1:
                    in1d[t // SPD] += D
            if day_in and not in1 and not counted:
                exit1[t // SPD] += day_D
                counted = True
        if Lw <= L2:
            w2[e] += dd
            tau += 1
            w3[e] += dd * (1.2 + 0.8 * (tau / NSTEP if tau < NSTEP else 1.0))
        else:
            tau = 0
        # ---------------- liquidation engine
        liq = 0
        pl = c
        if Lw > T:
            liq = 1
            pl = lo
            if not inband:
                bandv += 1
                inband = True
                vis_obs = False
        elif Lw > M:
            if not inband:
                inband = True
                bandv += 1
                vis_obs = False
            if armed:
                el = t - armed_at
                if el >= AMNESTY:
                    armed = False
                elif el >= DELAY and D / (C * c) > M:
                    liq = 2
                    pl = c
            if not armed and not liq and ua < P_ARM:
                armed = True
                armed_at = t
                if not vis_obs:
                    vis_obs = True
                    bando += 1
        else:
            inband = False
            if armed:
                if ua < P_POKE:
                    armed = False
                    saved += 1
                elif t - armed_at >= AMNESTY:
                    armed = False
        if liq:
            L = D / (C * pl)
            R = D if L >= 1.0 else D * (L - B) / (L * (1.0 - B))
            if R < CHUNK_MIN:
                R = D if (D < CHUNK_MIN or D - CHUNK_MIN < CHUNK_MIN) else CHUNK_MIN
            caller = (L - T) / L if L > T else 0.0
            if caller > FEE_RAMP_CAP:
                caller = FEE_RAMP_CAP
            cost = caller + GAS_RATE + LIQ_FEE + prem
            cvp = C * pl
            Dpre = D
            if w:
                liqwin += R if R < D * 0.999999 else D
            if R >= D * 0.999999 or R * (1 + cost) >= cvp:
                R = D
                if cvp >= D * (1 + cost):
                    loss += D * cost
                    fee += D * LIQ_FEE
                elif cvp >= D * (1 + prem):
                    loss += cvp - D
                    fee += min(D * LIQ_FEE, cvp - D * (1 + prem))
                else:
                    bad += D - cvp / (1 + prem)
                liqvol += D
                events.append((e, R, 1, 1.0))
                if snap:
                    w0[e] += init
                    w0l[e] += min(init, snap_liq + D)
                    w0f[e] += init
                    snap = False
                D = 0.0
                alive = False
                continue
            loss += R * cost
            fee += R * LIQ_FEE
            C -= R * (1 + cost) / pl
            D -= R
            liqvol += R
            events.append((e, R, 0, R / Dpre))
            if snap:
                snap_liq += R
            armed = False
            inband = False
        # ---------------- borrower monitoring
        if iv and t % iv == off:
            cv = C * c
            L = D / cv
            if q0 and w and not cyc:          # T0 game: retire into the window
                if not snap:
                    snap = True
                    init = D
                    snap_liq = 0.0
                D *= 1 - q0
                cyc = True
                L = D / cv
            if L > trig:
                if uc < pact:
                    if L > L2:
                        c4[e] += D - tgt * cv
                    if repay_pref or (q0 and w):
                        if w and not snap:
                            snap = True
                            init = D
                            snap_liq = 0.0
                        D = tgt * cv
                    else:
                        C = D / (tgt * c)
                    cures += 1
                    if armed and D / (C * c) <= M and uc < 0.5 * pact:
                        armed = False         # borrower clears own recovered timer sometimes
                        saved += 1
            elif (cyc and not w) or (rlv and L < tgt - rlv):
                newD = tgt * cv
                if newD > D:
                    if w and not snap:
                        snap = True
                        init = D
                        snap_liq = 0.0
                    d4[e] += newD - D
                    D = newD
                cyc = False
        i_ = D * rate_dt
        D += i_
        interest += i_
    w4 = [max(0.0, c4[k] - d4[k]) for k in range(NEPOCH)]
    return dict(w0=w0, w0l=w0l, w0f=w0f, w1=w1, w2=w2, w3=w3, w4=w4, events=events, alive=alive,
                bandv=bandv, bando=bando, saved=saved, cures=cures, interest=interest, fee=fee,
                bad=bad, loss=loss, liqvol=liqvol, dy=dy, liqwin=liqwin, D_open=D_open, eps=eps, short_eps=short_eps,
                exit1=exit1, in1d=in1d)


# ----------------------------------------------------------------------------- payouts
WKEY = {"T0": "w0", "T1": "w1", "T2": "w2", "T3": "w3", "T4": "w4", "T1u": "w1", "T2u": "w2"}
TREATS = ("T0", "T1", "T2", "T3", "T4", "T1u", "T2u")


def payouts(res, treat, bucket):
    key = WKEY[treat]
    tot = [sum(r[key][e] for r in res) for e in range(NEPOCH)]
    pays, forf = [], []
    vest = treat in STREAK
    for r in res:
        p = f = 0.0
        w = r[key]
        for e in range(NEPOCH):
            if w[e] <= 0 or tot[e] <= 0:
                continue
            amt = bucket * EPOCH_FRAC[e] * w[e] / tot[e]
            keep = 1.0
            if vest:
                for (ek, _, _, frac) in r["events"]:
                    if e <= ek <= e + VEST_EPOCHS:
                        keep *= 1.0 - frac
            p += amt * keep
            f += amt * (1 - keep)
        pays.append(p)
        forf.append(f)
    return pays, forf, tot


def run_case(task):
    regime, seed, treat, rlabel, kappa, price, bucket, Vb, ninfo = task
    none_liq = ninfo["liq"] if ninfo else None
    W = world(regime, seed)
    bors = W["bors"]
    behs = [respond(b, treat, kappa, price, bucket, Vb) for b in bors]
    daily = treat in ("NONE", "T1", "T1u") and regime == "crash"
    res = [sim_pos(b, beh, W[b["asset"]], daily) for b, beh in zip(bors, behs)]
    out = dict(regime=regime, seed=seed, treat=treat, rlabel=rlabel, kappa=kappa, price=price,
               bucket=bucket)
    liqd = [1 if r["events"] else 0 for r in res]
    out["liq_flags"] = liqd
    out["liq_events"] = sum(len(r["events"]) for r in res)
    out["liq_pos"] = sum(liqd)
    out["full_liq"] = sum(1 for r in res if not r["alive"])
    for k in ("liqvol", "liqwin", "bad", "loss", "fee", "interest", "dy", "bandv", "bando", "saved", "cures",
              "eps", "short_eps"):
        out[k] = sum(r[k] for r in res)
    out["D_open"] = sum(r["D_open"] for r in res)
    for k in ("w0", "w0l", "w0f", "w1", "w2", "w3", "w4"):
        out[k + "_ep"] = [sum(r[k][e] for r in res) for e in range(NEPOCH)]
        out[k] = sum(out[k + "_ep"])
    # turnover for V (per $ debt-yr among borrowers with any credit)
    for k in ("w0", "w4"):
        tv = sorted(sum(r[k]) / r["dy"] for r in res if sum(r[k]) > 0 and r["dy"] > 0)
        out[k + "_turn"] = tv[len(tv) // 2] if tv else 0.0
    out["q0"] = [1 if sum(r["w0"]) > 0 else 0 for r in res]
    out["q4"] = [1 if sum(r["w4"]) > 0 else 0 for r in res]
    out["movers_down"] = sum(1 for b in behs if b["mover"] == -1)
    out["movers_up"] = sum(1 for b in behs if b["mover"] == 1)
    out["engaged"] = sum(1 for b in behs if b["mover"] != 0)
    if daily:
        ex = [sum(r["exit1"][d] for r in res) for d in range(DAYS)]
        ind = [sum(r["in1d"][d] for r in res) for d in range(DAYS)]
        out["max_exit_share"] = max(ex[d] / ind[d] if ind[d] > 0 else 0.0 for d in range(DAYS))
    # bunching: (target - line) for the treatment's line, debt-weighted at open
    lk = "L1" if treat in ("T1", "T1u") else "L2"
    out["bunch"] = [(beh["tgt"] - b[lk], beh["tgt"] * b["C0"], b["asset"]) for b, beh in zip(bors, behs)]
    out["bunch_L1"] = [(beh["tgt"] - b["L1"], beh["tgt"] * b["C0"]) for b, beh in zip(bors, behs)]
    if treat in WKEY:
        pays, forf, tot = payouts(res, treat, bucket)
        P = sum(pays)
        out["paid"] = P
        out["forfeit"] = sum(forf)
        safe = sum(p for p, l0, l1 in zip(pays, none_liq, liqd) if not l0 and not l1)
        saved_ = sum(p for p, l0, l1 in zip(pays, none_liq, liqd) if l0 and not l1)
        toliq = sum(p for p, l1 in zip(pays, liqd) if l1)
        if treat in STREAK:
            lk2 = "L1" if treat in ("T1", "T1u") else "L2"
            infl = [1 if b["tgt"] <= b[lk2] - DELTA else 0 for b in bors]
        else:
            infl = ninfo["q0"] if treat == "T0" else ninfo["q4"]
        inframarg = sum(p for p, f in zip(pays, infl) if f)
        unchanged = sum(p for p, beh in zip(pays, behs) if beh["mover"] == 0)
        out["sh_safe"] = safe / P if P else 0
        out["sh_saved"] = saved_ / P if P else 0
        out["sh_toliq"] = toliq / P if P else 0
        out["sh_unchanged"] = unchanged / P if P else 0
        out["sh_infra"] = inframarg / P if P else 0
        out["sh_stb"] = sum(p for p, b in zip(pays, bors) if b["asset"] == "STB") / P if P else 0
        out["forfeit_per_liq"] = out["forfeit"] * price / max(1, out["liq_events"])
        out["avoided"] = sum(1 for l0, l1 in zip(none_liq, liqd) if l0 and not l1)
        out["new_liq"] = sum(1 for l0, l1 in zip(none_liq, liqd) if l1 and not l0)
    return out


# ----------------------------------------------------------------------------- gaming: sybil split
def run_sybil(task):
    regime, seed, V1 = task
    W = world(regime, seed) if seed in SEEDS else gen_world(regime, seed)
    A = W["ETH"]
    M = ASSETS["ETH"]["M"]
    L1 = line_t1(M)
    L2 = line_t2(M, ASSETS["ETH"]["sigma"])
    coll = 100_000.0
    blend = 0.74
    safe_t = L1 - DELTA
    wsafe = 0.6
    risky_t = (blend - wsafe * safe_t) / (1 - wsafe)

    def mk(tgt, C0, trig, rs):
        return dict(M=M, prem=ASSETS["ETH"]["prem"], L1=L1, L2=L2, off=rs % 6, dep=0.2, rseed=rs,
                    C0=C0, tgt=tgt)

    def beh(tgt, trig):
        return dict(tgt=tgt, trig=trig, iv=6, pact=0.8, rlv=0.05, repay=False, q0=0.0)

    rs = 77_000 + seed * 7
    single = sim_pos(mk(blend, coll, M - 0.01, rs), beh(blend, M - 0.01), A)
    safe = sim_pos(mk(safe_t, coll * wsafe, L1, rs + 1), beh(safe_t, L1), A)
    risky = sim_pos(mk(risky_t, coll * (1 - wsafe), M - 0.01, rs + 2), beh(risky_t, M - 0.01), A)

    def pts(r):  # $ at the streak's realized $/(debt-yr in buffer), per epoch (for forfeits)
        return [V1 * x for x in r["w1"]]

    ps, pr = pts(safe), pts(risky)
    p_single = sum(pts(single))
    own = sum(ps) + sum(pr)
    # same-wallet rule: any risky-leg liquidation forfeits the safe leg's unvested tranches
    kept_wallet = 0.0
    for e in range(NEPOCH):
        keep = 1.0
        for (ek, _, _, frac) in risky["events"] + safe["events"]:
            if e <= ek <= e + VEST_EPOCHS:
                keep = 0.0
        kept_wallet += ps[e] * keep
    kept_sybil = 0.0
    for e in range(NEPOCH):
        keep = 1.0
        for (ek, _, _, frac) in safe["events"]:
            if e <= ek <= e + VEST_EPOCHS:
                keep *= 1 - frac
        kept_sybil += ps[e] * keep
    return dict(regime=regime, single_pts=p_single, split_pts=own, kept_wallet=kept_wallet,
                kept_sybil=kept_sybil,
                single_liq=len(single["events"]), split_liq=len(safe["events"]) + len(risky["events"]),
                single_vol=single["liqvol"], split_vol=safe["liqvol"] + risky["liqvol"],
                single_loss=single["loss"], split_loss=safe["loss"] + risky["loss"],
                risky_t=risky_t, safe_t=safe_t)


# ----------------------------------------------------------------------------- robustness: cure method
def run_robust(task):
    regime, seed, treat, mode, Vb = task
    W = world(regime, seed)
    bad = lv = dy = lp = 0.0
    for b0 in W["bors"]:
        b = dict(b0)
        if mode != "as-is":
            b["repay"] = mode == "all-repay"
        beh = respond(b, treat, 0.3, 1.0, BUCKET, Vb)
        r = sim_pos(b, beh, W[b["asset"]])
        bad += r["bad"]
        lv += r["liqvol"]
        dy += r["dy"]
        lp += 1 if r["events"] else 0
    return dict(regime=regime, seed=seed, treat=treat, mode=mode, bad=bad, liqvol=lv, dy=dy, liq_pos=lp)


# ----------------------------------------------------------------------------- reporting helpers
def mean(xs):
    xs = list(xs)
    return sum(xs) / len(xs) if xs else 0.0


def fm(x):
    if abs(x) >= 1e6:
        return f"{x / 1e6:.2f}M"
    if abs(x) >= 1e3:
        return f"{x / 1e3:.1f}K"
    return f"{x:.0f}"


def table(headers, rows, title=None):
    w = [max(len(str(h)), *(len(str(r[i])) for r in rows)) for i, h in enumerate(headers)]
    lines = []
    if title:
        lines.append(title)
    lines.append("  ".join(str(h).rjust(w[i]) for i, h in enumerate(headers)))
    lines.append("  ".join("-" * w[i] for i in range(len(headers))))
    for r in rows:
        lines.append("  ".join(str(c).rjust(w[i]) for i, c in enumerate(r)))
    print("\n".join(lines))
    print()


# ----------------------------------------------------------------------------- main
def main():
    t0 = time.time()
    print(f"Safety Streak MC | N={N_BORROWERS} borrowers, book ${fm(BOOK)}, {DAYS}d x {STEP_H}h, "
          f"seeds={SEEDS}, regimes={REGIMES} | bucket {BUCKET:.0f} MBRN/epoch (x{EPY:.2f}/yr)")
    print("All market/behaviour inputs are ASSUMPTIONS; constants cite code (see header).\n")
    pool = Pool(4)

    # ---- phase 1: no-points counterfactual (NONE) -------------------------------------------
    p1 = pool.map(run_case, [(rg, sd, "NONE", "-", 0.0, 0.0, 0.0, None, None)
                             for rg in REGIMES for sd in SEEDS])
    none = {(o["regime"], o["seed"]): o for o in p1}
    byr = {rg: [none[(rg, sd)] for sd in SEEDS] for rg in REGIMES}
    BY = BUCKET * EPY
    Vb = {
        "T1": mean(BY / o["w1"] for o in p1),
        "T2": mean(BY / o["w2"] for o in p1),
        "T3": mean(BY / o["w2"] for o in p1),
        "T4": mean(BY / o["w4"] * o["w4_turn"] for o in p1),
        "T0": mean(BY / o["w0"] * o["w0_turn"] for o in p1),
    }
    Vb["T1u"], Vb["T2u"] = Vb["T1"], Vb["T2"]

    # world diagnostics
    rows = []
    for rg in REGIMES:
        for a in ANAMES:
            ws = [world(rg, sd)[a] for sd in SEEDS]
            rows.append((rg, a, f"{mean(x['rv'] for x in ws):.0%}", f"{mean(x['ret'] for x in ws):+.0%}",
                         f"{mean(x['mdd'] for x in ws):+.0%}", f"{mean(x['open_frac'] for x in ws):.1%}",
                         f"{mean(x['windows'] for x in ws):.0f}"))
    table(["regime", "asset", "realized vol", "1y return", "max drawdown", "vol-window open",
           "windows/yr"], rows, "== W. Price paths and VolatilityTracker replica (mean of seeds) ==")

    rows = []
    for rg in REGIMES:
        os_ = byr[rg]
        rows.append((rg, f"{mean(o['liq_events'] for o in os_):.0f}", f"{mean(o['liq_pos'] for o in os_):.0f}",
                     f"{mean(o['full_liq'] for o in os_):.0f}", "$" + fm(mean(o['liqvol'] for o in os_)),
                     "$" + fm(mean(o['bad'] for o in os_)), "$" + fm(mean(o['loss'] for o in os_)),
                     "$" + fm(mean(o['interest'] for o in os_)),
                     "$" + fm(DISCO_SHARE * mean(o['interest'] for o in os_)),
                     "$" + fm(mean(o['fee'] for o in os_)), "$" + fm(mean(o['dy'] for o in os_))))
    table(["regime", "liq events", "liq positions", "full", "liq volume", "bad debt", "borrower liq loss",
           "interest rev", "Disco 20%", "liq fee (owner)", "avg debt"], rows,
          f"== B. Baseline: NO borrower points (counterfactual), {N_BORROWERS} positions, mean of {len(SEEDS)} seeds ==")

    print("Expected points value per $ of 'playing' debt-year at MBRN $1, 5K/epoch (input to response):")
    print("  " + "  ".join(f"{k}={v * 100:.3f}%" for k, v in sorted(Vb.items())))
    print("  (T1/T2 = per $-yr inside the line; T0/T4 = per $-yr of debt of a median credited borrower)\n")

    # ---- phase 2: treatments x response ---------------------------------------------------------
    resp = [(f"{kl}/${p:g}/5K", k, p, BUCKET) for (kl, k) in KAPPAS for p in PRICES]
    resp += [(f"med/$1/{b / 1000:g}K", 0.3, 1.0, b) for b in BUCKET_SENS]
    tasks = []
    for rg in REGIMES:
        for sd in SEEDS:
            o = none[(rg, sd)]
            ni = dict(liq=o["liq_flags"], q0=o["q0"], q4=o["q4"])
            for tr in TREATS:
                for (lab, k, p, bk) in resp:
                    tasks.append((rg, sd, tr, lab, k, p, bk, Vb, ni))
    p2 = pool.map(run_case, tasks, chunksize=2)
    agg = {}
    for o in p2:
        agg.setdefault((o["regime"], o["treat"], o["rlabel"]), []).append(o)

    for rg in REGIMES:
        base = byr[rg]
        bl = mean(o["liq_events"] for o in base)
        bv = mean(o["liqvol"] for o in base)
        bb = mean(o["bad"] for o in base)
        bi = mean(o["interest"] for o in base)
        bp = mean(o["liq_pos"] for o in base)
        rows = []
        bd = mean(o["dy"] for o in base)
        for tr in TREATS:
            for (lab, k, p, bk) in resp:
                os_ = agg[(rg, tr, lab)]
                le = mean(o["liq_events"] for o in os_)
                lp = mean(o["liq_pos"] for o in os_)
                paid_usd = mean(o["paid"] for o in os_) * p
                avoided_net = bp - lp
                cpa = (paid_usd / avoided_net) if avoided_net > 0.05 else float("inf")
                rows.append((tr, lab, f"{mean(o['movers_down'] for o in os_):.0f}/{mean(o['movers_up'] for o in os_):.0f}/{mean(o['engaged'] for o in os_):.0f}",
                             f"{le - bl:+.1f}", f"{lp - bp:+.1f}",
                             "$" + fm(mean(o['liqvol'] for o in os_) - bv),
                             "$" + fm(mean(o['bad'] for o in os_) - bb),
                             "$" + fm(mean(o['interest'] for o in os_) - bi),
                             "$" + fm(mean(o['dy'] for o in os_) - bd),
                             "$" + fm(paid_usd), f"{paid_usd / bd:.2%}",
                             f"{mean(o['sh_safe'] for o in os_):.0%}",
                             f"{mean(o['sh_saved'] for o in os_):.0%}",
                             f"{mean(o['sh_toliq'] for o in os_):.0%}",
                             f"{mean(o['sh_infra'] for o in os_):.0%}",
                             f"{mean(o['sh_stb'] for o in os_):.0%}",
                             ("inf" if cpa == float("inf") else "$" + fm(cpa))))
        table(["T", "kappa/price/bucket", "dn/up/eng", "dLiqEv", "dLiqPos", "dLiqVol", "dBadDebt",
               "dInterest", "dAvgDebt", "points $/yr", "% of debt", "->safe", "->saved", "->liquidated",
               "->inframarg", "->STB", "$/liq-pos avoided"],
              rows, f"== C[{rg}]. Treatment effects vs no-points baseline (mean of {len(SEEDS)} seeds; "
                    f"baseline liq positions {bp:.1f}, events {bl:.1f}) ==")
    print("  dn/up/eng = borrowers who moved target DOWN to the line / moved UP toward the line / changed any behaviour.")
    print("  ->safe = share of points to positions liquidated in NEITHER run (pure deadweight);")
    print("  ->saved = to positions liquidated without points but not with them (upper bound on productive spend);")
    print("  ->liquidated = to positions liquidated in the treatment run; ->inframarg = to borrowers who qualified")
    print("  with no points (streak: opening target already inside the line; T0/T4: credited in the no-points run);")
    print("  ->STB = to yield-dollar collateral. T1u/T2u add the lever-up channel (borrowers inside the line raise")
    print("  debt by 0.5x the elasticity, because the weight is per $ of debt). $/liq-pos avoided = points $ / net")
    print("  liquidated positions avoided ('inf' = none avoided or more liquidations).\n")

    # ---- T0 composition ---------------------------------------------------------------------------
    rows = []
    for rg in REGIMES:
        for lab in ("low/$1/5K", "med/$1/5K", "high/$5/5K"):
            os_ = agg[(rg, "T0", lab)]
            w0 = mean(o["w0"] for o in os_)
            lw = mean(o["liqwin"] for o in os_)
            w0l = mean(o["w0l"] for o in os_)
            rows.append((rg, lab, "$" + fm(w0), f"{w0l / w0:.1%}",
                         f"{mean(o['w0f'] for o in os_) / w0:.1%}", "$" + fm(lw),
                         f"{lw / (w0 - w0l + lw):.0%}", f"{mean(o['sh_toliq'] for o in os_):.0%}",
                         f"{mean(o['sh_stb'] for o in os_):.0%}"))
        nb = byr[rg]
        w0 = mean(o["w0"] for o in nb)
        lw = mean(o["liqwin"] for o in nb)
        w0l = mean(o["w0l"] for o in nb)
        rows.append((rg, "no response", "$" + fm(w0), f"{w0l / w0:.1%}",
                     f"{mean(o['w0f'] for o in nb) / w0:.1%}", "$" + fm(lw), f"{lw / (w0 - w0l + lw):.0%}", "-", "-"))
    table(["regime", "response", "T0 weight ($ retired)", "liq-driven (organic arming)",
           "full-liq (incl. bad debt)", "liq volume inside windows", "liq share if liquidatees self-arm",
           "points to liquidated pos", "points to STB pos"], rows,
          "== D. T0 (today's machine): how much 'retired debt' is liquidation ==")

    # ---- bunching ---------------------------------------------------------------------------------
    print("== E. Bunching: debt-weighted distribution of opening target LTV minus the streak line "
          "(crash regime, seed 1; pp) ==")
    bins = list(range(-10, 11))

    def hist(pairs):
        h = [0.0] * (len(bins) + 1)
        tot = sum(d for _, d, *rest in pairs)
        for gap_, d, *rest in pairs:
            pp = gap_ * 100
            if pp < bins[0]:
                continue
            k = int(math.floor(pp)) - bins[0]
            if k >= len(bins):
                continue
            h[k] += d
        return [x / tot for x in h[:len(bins)]], tot

    sets = [("NONE (vs T1 line)", [(g, d) for g, d in none[("crash", 1)]["bunch_L1"]])]
    for tr, lab in (("T1", "med/$1/5K"), ("T1", "high/$5/5K"), ("T1u", "high/$5/5K"), ("T2", "high/$5/5K")):
        o = [x for x in agg[("crash", tr, lab)] if x["seed"] == 1][0]
        sets.append((f"{tr} {lab}", [(g, d) for g, d, a in o["bunch"]]))
    hs = [(name, hist(p)[0]) for name, p in sets]
    print("   bin(pp) " + " ".join(f"{n[:18]:>18}" for n, _ in hs))
    for k, bb in enumerate(bins):
        print(f"  [{bb:+3d},{bb + 1:+3d}) " + " ".join(
            f"{h[k] * 100:5.1f}% {('#' * min(11, int(round(h[k] * 60))) + ('+' if h[k] * 60 > 11.5 else '')):<12}"
            for _, h in hs))
    print("  (negative = inside the buffer; [-1,+0) is the 'just inside the line' bin)\n")

    rows = []
    o_n = none[("crash", 1)]
    if "max_exit_share" in o_n:
        for tr in ("T1", "T1u"):
            for lab in ("med/$1/5K", "high/$5/5K"):
                xs = agg[("crash", tr, lab)]
                rows.append((tr, lab, f"{mean(n_['max_exit_share'] for n_ in byr['crash']):.0%}",
                             f"{mean(x['max_exit_share'] for x in xs):.0%}"))
        table(["T", "response", "NONE: max 1-day exit share", "treatment: max 1-day exit share"], rows,
              "== E2. Crash: largest share of in-buffer debt that leaves the T1 buffer in one day (mean of seeds) ==")

    # ---- observability ----------------------------------------------------------------------------
    rows = []
    for rg in REGIMES:
        os_ = byr[rg]
        bv_ = mean(o["bandv"] for o in os_)
        rows.append((rg, f"{bv_:.0f}", f"{mean(o['bando'] for o in os_) / max(bv_, 1):.0%}",
                     f"{mean(o['saved'] for o in os_):.0f}",
                     f"{mean(o['eps'] for o in os_):.0f}",
                     f"{mean(o['short_eps'] for o in os_) / max(1, mean(o['eps'] for o in os_)):.0%}"))
    table(["regime", "cure-window (band) visits", "visits a keeper armed (on-chain visible)",
           "SavedByDelay recorded", "T1 out-of-buffer episodes", "episodes < 1 day (miss a daily checkpoint)"],
          rows, "== F. Observability of the proposal's events (no-points run) ==")

    # ---- forfeit vs penalty -------------------------------------------------------------------------
    rows = []
    for rg in REGIMES:
        for tr in ("T1", "T3"):
            for lab in ("med/$1/5K", "high/$5/5K"):
                os_ = agg[(rg, tr, lab)]
                le = mean(o["liq_events"] for o in os_)
                lossv = mean(o["loss"] for o in os_)
                fpl = mean(o["forfeit_per_liq"] for o in os_)
                rows.append((rg, tr, lab, f"{le:.0f}", "$" + fm(lossv / max(le, 1)), "$" + fm(fpl),
                             f"{fpl / max(lossv / max(le, 1), 1):.1%}"))
    table(["regime", "T", "response", "liq events", "avg liq loss / event", "avg forfeit / event",
           "forfeit as % of liq loss"], rows, "== G. Does forfeiture add meaningful deterrence? ==")

    # ---- bucket sensitivity summary --------------------------------------------------------------
    rows = []
    for rg in REGIMES:
        bp = mean(o["liq_pos"] for o in byr[rg])
        for tr in ("T1", "T1u", "T2", "T4"):
            for lab in ("med/$1/2.5K", "med/$1/5K", "med/$1/10K"):
                os_ = agg[(rg, tr, lab)]
                rows.append((rg, tr, lab, f"{mean(o['liq_pos'] for o in os_) - bp:+.1f}",
                             "$" + fm(mean(o['paid'] for o in os_) * mean(o['price'] for o in os_)),
                             f"{mean(o['sh_safe'] for o in os_):.0%}", f"{mean(o['engaged'] for o in os_):.0f}"))
    table(["regime", "T", "kappa/price/bucket", "dLiqPos", "points $/yr", "->safe", "engaged"], rows,
          "== H. Bucket sensitivity (2.5K / 5K / 10K per epoch at MBRN $1, med elasticity) ==")

    # ---- gaming: tenure farm / T0 cycle farm -----------------------------------------------------
    rows = []
    for rg in REGIMES:
        for tr in ("T2", "T3", "T0", "T4"):
            os_ = agg[(rg, tr, "med/$1/5K")]
            for F in (1e6, 5e6, 20e6):
                shares = []
                for o in os_:
                    org = o[WKEY[tr] + "_ep"]
                    mb = 0.0
                    for e in range(NEPOCH):
                        if tr == "T2":
                            fw = F * EPOCH_FRAC[e] * 30 / 365
                        elif tr == "T3":
                            fw = F * DT * sum(1.2 + 0.8 * min(1.0, (t + 1) / NSTEP)
                                              for t in range(e * EPOCH_STEPS, min(NSTEP, (e + 1) * EPOCH_STEPS)))
                        elif tr == "T0":
                            fw = F * world(rg, o["seed"])["ETH"]["closes_per_epoch"][e]
                        else:
                            fw = 0.0          # T4 nets re-borrows: a riskless farm has no cures
                        tot_ = org[e] + fw
                        mb += BUCKET * EPOCH_FRAC[e] * (fw / tot_ if tot_ else 0)
                    shares.append(mb)
                mbrn = mean(shares)
                rows.append((rg, tr, "$" + fm(F), f"{mbrn / (BUCKET * EPY):.0%}", f"{mbrn:,.0f}",
                             f"{mbrn * 1 / F:.2%}", f"{mbrn * 5 / F:.2%}",
                             "0% (covered, CS-1)" if tr in ("T2", "T3") else ("4% idle CDT" if tr == "T0" else "-")))
    table(["regime", "T", "farm size", "bucket share", "MBRN/yr", "yield @ $1", "yield @ $5", "carry cost"],
          rows, "== I. Farming: riskless low-LTV debt (T2/T3), window cycling (T0), vs T4 ==")
    print("  T2/T3 farm: STB collateral at 50% LTV, debt deployed (zero-rate, CII Cdp.sol:5073-5098), never leaves")
    print("  the line, so T3 tenure climbs to 2.0x while organic streaks break. T0 farm: repay 100% inside every ETH")
    print("  window, re-borrow after it closes; each window credits the full farm size. Organic weights from the")
    print("  med/$1/5K run of the same treatment; farm added on top (dilutes organic borrowers 1:1).\n")

    # ---- gaming: sybil safe/risky split -------------------------------------------------------------
    V1real = mean(o["paid"] * o["price"] / o["w1"] for rg in REGIMES for o in agg[(rg, "T1", "med/$1/5K")])
    syb_tasks = [(rg, sd, V1real) for rg in REGIMES for sd in list(SEEDS) + list(range(101, 131))]
    sy = pool.map(run_sybil, syb_tasks)
    rows = []
    for rg in REGIMES:
        s = [x for x in sy if x["regime"] == rg]
        for mult, lab in ((1.0, "$1"), (5.0, "$5")):
            rows.append((rg, lab, f"{s[0]['safe_t']:.3f}/{s[0]['risky_t']:.3f}",
                         "$" + fm(mult * mean(x['single_pts'] for x in s)),
                         "$" + fm(mult * mean(x['kept_wallet'] for x in s)),
                         "$" + fm(mult * mean(x['kept_sybil'] for x in s)),
                         f"{mean(x['single_liq'] for x in s):.2f} / {mean(x['split_liq'] for x in s):.2f}",
                         "$" + fm(mean(x['single_vol'] for x in s)) + " / $" + fm(mean(x['split_vol'] for x in s)),
                         "$" + fm(mean(x['single_loss'] for x in s)) + " / $" + fm(mean(x['split_loss'] for x in s))))
    table(["regime", "MBRN", "safe/risky LTV", "single: pts $", "split same wallet: pts kept",
           "split 2 wallets: pts kept", "liq events single/split", "liq vol single/split", "liq loss single/split"],
          rows, f"== J. Sybil safe/risky split: $100K ETH collateral at blended LTV 0.74 vs 60% at the T1 line + 40% "
                f"risky ({len(syb_tasks) // 2} paths/regime) ==")
    print(f"  Points valued at the realized T1 rate {V1real * 100:.3f}%/yr per in-buffer $ at MBRN $1 (med response).\n")

    # ---- robustness of the crash bad-debt result to the cure method ----------------------------------
    rb = pool.map(run_robust, [("crash", sd, tr, m, Vb) for sd in SEEDS for tr in ("NONE", "T1", "T2", "T4")
                               for m in ("all-repay", "all-deposit")])
    rows = []
    for m in ("all-repay", "all-deposit"):
        b0 = [x for x in rb if x["mode"] == m and x["treat"] == "NONE"]
        for tr in ("NONE", "T1", "T2", "T4"):
            xs = [x for x in rb if x["mode"] == m and x["treat"] == tr]
            rows.append((m, tr, f"{mean(x['liq_pos'] for x in xs):.1f}", "$" + fm(mean(x['liqvol'] for x in xs)),
                         "$" + fm(mean(x['bad'] for x in xs)),
                         f"{mean(x['bad'] for x in xs) / max(1.0, mean(x['bad'] for x in b0)) - 1:+.0%}",
                         "$" + fm(mean(x['dy'] for x in xs))))
    table(["cures by", "T", "liq positions", "liq volume", "bad debt", "bad debt vs NONE", "avg debt"], rows,
          "== R. Robustness (crash, med/$1/5K): does the bad-debt increase survive forcing one cure method? ==")

    # ---- compact summary ---------------------------------------------------------------------------
    rows = []
    for rg in REGIMES:
        base = byr[rg]
        bp = mean(o["liq_pos"] for o in base)
        bv = mean(o["liqvol"] for o in base)
        bb = mean(o["bad"] for o in base)
        bi = mean(o["interest"] for o in base)
        for tr in TREATS:
            for lab in ("med/$1/5K", "high/$5/5K"):
                os_ = agg[(rg, tr, lab)]
                p = os_[0]["price"]
                paid_usd = mean(o["paid"] for o in os_) * p
                lp = mean(o["liq_pos"] for o in os_)
                dI = mean(o["interest"] for o in os_) - bi
                dB = mean(o["bad"] for o in os_) - bb
                cpa = paid_usd / (bp - lp) if bp - lp > 0.05 else float("inf")
                rows.append((rg, tr, lab, f"{(lp - bp) / bp:+.1%}", f"{(mean(o['liqvol'] for o in os_) - bv) / bv:+.1%}",
                             "$" + fm(dB), "$" + fm(dI), "$" + fm(DISCO_SHARE * dI - dB), "$" + fm(paid_usd),
                             f"{mean(o['sh_safe'] for o in os_):.0%}", f"{mean(o['sh_infra'] for o in os_):.0%}",
                             f"{mean(o['sh_toliq'] for o in os_):.0%}",
                             "inf" if cpa == float("inf") else "$" + fm(cpa)))
    table(["regime", "T", "response", "dLiqPos", "dLiqVol", "dBadDebt", "dInterest", "Disco: 20%*dInt - dBad",
           "points $/yr", "->safe", "->inframarg", "->liquidated", "$/liq-pos avoided"], rows,
          "== K. Summary (mean of seeds; Disco is first loss after the reserve, so dBadDebt is charged to it) ==")

    pool.close()
    print(f"[done in {time.time() - t0:.0f}s]")


if __name__ == "__main__":
    main()
