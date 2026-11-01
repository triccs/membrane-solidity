#!/usr/bin/env python3
"""Hardened-streak checks (stdlib, seeded). Every market input is an ASSUMPTION.

Part 1  Can VolatilityTracker supply sigma for a sigma-scaled buffer?
        Replica of the save rule (CII contracts/VolatilityTracker.sol:112 MIN_SAMPLE_MOVE 1%,
        :116 1h cadence, :94 48-slot ring, anchored stored price :297-307, meanVolatility :411).
        Hourly GBM at several annual vols, observed every hour (upper bound on samples).
        Reports: meanVolatility (what the contract exposes), saves/day, days spanned by the
        48-slot ring, and a satellite estimator (EWMA of daily log returns, 30d half-life).
Part 2  Buffer geometry: LTV at sigma-distance d for launch assets, linear DD
        d = (1 - LTV/maxLTV) / (sigma * sqrt(h)), h = 7d, vs a fixed 5pp margin below borrow LTV.
Part 3  Reward-maximizer attractor for per-$-of-debt weights D*S(d) with collateral fixed:
        notch at d=2 vs linear ramp S=clip((d-1)/2,0,1).
"""
import math
import random

H = 24 * 365


def gbm_hourly(sigma, days, seed):
    rng = random.Random(seed)
    s = sigma / math.sqrt(H)
    p = 1.0
    out = [p]
    for _ in range(days * 24):
        p *= math.exp(-0.5 * s * s + s * rng.gauss(0, 1))
        out.append(p)
    return out


def tracker(path):
    """Return (saves list of (hour, sample)), anchored like VolatilityTracker._observe."""
    stored = path[0]
    last = 0
    saves = []
    for h in range(1, len(path)):
        if h < last + 1:
            continue
        raw = abs(path[h] - stored) / stored
        if raw < 0.01:
            continue
        saves.append((h, raw))
        stored = path[h]
        last = h
    return saves


def sat_est(path, half_life_d=30):
    lam = 0.5 ** (1 / half_life_d)
    var = None
    for d in range(1, len(path) // 24):
        r = math.log(path[d * 24] / path[(d - 1) * 24])
        var = r * r if var is None else lam * var + (1 - lam) * r * r
    return math.sqrt(var * 365) if var else 0.0


def part1():
    print("== Part 1: VolatilityTracker as a sigma source (365d hourly GBM, 6 seeds, obs every hour) ==")
    print(f"{'true sigma':>10} {'meanVol (contract)':>19} {'saves/day':>10} {'ring span (days)':>17} "
          f"{'satellite EWMA sigma':>21}")
    for sig in (0.02, 0.05, 0.15, 0.30, 0.50, 0.70, 1.00):
        mv, spd, span, se = [], [], [], []
        for seed in range(1, 7):
            path = gbm_hourly(sig, 365, 1000 + seed + int(sig * 1000))
            sv = tracker(path)
            spd.append(len(sv) / 365)
            last48 = sv[-48:]
            mv.append(sum(x for _, x in last48) / len(last48) if last48 else 0.0)
            span.append((last48[-1][0] - last48[0][0]) / 24 if len(last48) >= 2 else float("inf"))
            se.append(sat_est(path))
        f = lambda xs: sum(xs) / len(xs)
        sp = f(span)
        sps = "n/a (<2 saves)" if sp == float("inf") else f"{sp:.1f}"
        print(f"{sig:>10.0%} {f(mv):>18.2%} {f(spd):>10.2f} {sps:>17} {f(se):>20.1%}")
    print("  meanVolatility is a mean of |moves| CONDITIONAL on >=1%, so it is floored near 1% and nearly")
    print("  flat in sigma; the ring holds no timestamps, so its time base is unknown. A stable produces")
    print("  almost no saves -> meanVolatility 0 -> an uncapped sigma-distance would be infinite.")
    print()


def ltv_at(M, sig, d, h_days=7):
    return M * (1 - d * sig * math.sqrt(h_days / 365))


def part2():
    print("== Part 2: buffer lines, linear DD over 7 days (d = sigma-units of price drop to maxLTV) ==")
    rows = [
        ("WETH (CII deploy placeholder)", 0.80, 0.70, "70%/yr assumed"),
        ("WETH, stressed floor", 0.80, 0.90, "90%/yr stressed"),
        ("sUSDS bootstrap temp_ltv", 0.88, 0.15, "stable-class floor 15%"),
        ("sUSDS at 96% cap (MAIN)", 0.96, 0.15, "stable-class floor 15%"),
    ]
    print(f"{'asset':<30} {'maxLTV':>6} {'sigma':>16} {'d=1':>6} {'d=2':>6} {'d=3':>6} "
          f"{'fixed B-5pp':>11} {'d of fixed':>10}")
    for name, M, sig, lab in rows:
        fixed = M - 0.03 - 0.05
        dfix = (1 - fixed / M) / (sig * math.sqrt(7 / 365))
        print(f"{name:<30} {M:>6.2f} {lab:>16} {ltv_at(M, sig, 1):>6.3f} {ltv_at(M, sig, 2):>6.3f} "
              f"{ltv_at(M, sig, 3):>6.3f} {fixed:>11.3f} {dfix:>10.2f}")
    print("  A fixed margin is ~1 sigma_7d for WETH but ~3-4 sigma_7d for a stable: same rule, 3-4x")
    print("  different liquidation odds. Sigma-scaling equalizes the odds, not the LTV.")
    print()


def part3():
    print("== Part 3: where a pure points-maximizer puts its LTV (collateral fixed, weight = D*S(d)) ==")
    for name, M, sig in (("WETH", 0.80, 0.70), ("stable@0.96", 0.96, 0.15)):
        s = sig * math.sqrt(7 / 365)
        best = {}
        for kind in ("notch d>=2", "ramp [1,3]", "no cap: S=1-exp(-(d-1))"):
            bx, br = 0, -1
            for i in range(1, 10000):
                x = i / 10000            # LTV / maxLTV
                d = (1 - x) / s
                if kind.startswith("notch"):
                    S = 1.0 if d >= 2 else 0.0
                elif kind.startswith("ramp"):
                    S = min(1.0, max(0.0, (d - 1) / 2))
                else:
                    S = 1 - math.exp(-(d - 1)) if d > 1 else 0.0
                r = x * S
                if r > br:
                    br, bx = r, x
            best[kind] = (bx * M, (1 - bx) / s)
        print(f"  {name:<12} " + " | ".join(f"{k}: LTV {v[0]:.3f} (d={v[1]:.2f})" for k, v in best.items()))
    print("  Every per-$-of-debt weight has ONE attractor per asset (reward is C*f(x), homogeneous in C),")
    print("  so sigma-scaling moves the bunch away from the line and makes it asset-specific; it cannot")
    print("  disperse it within an asset. The ramp puts the kink at 3 sigma_7d instead of a cliff at 2.")
    print()


if __name__ == "__main__":
    part1()
    part2()
    part3()
