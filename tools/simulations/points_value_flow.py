#!/usr/bin/env python3
"""Points value-flow simulation (docs/CURATOR-POINTS-ACQUISITION-PLAN.md §1c, §1d, §1e).

Pure Python, stdlib only, seeded. Sizes the OPEN decisions; it does not decide
them. Every scenario input is a stated assumption at the top of its section --
change the assumption, re-run, re-read. Nothing here is calibrated to live data.

Run:  python3 tools/simulations/points_value_flow.py [--out docs/POINTS-VALUE-FLOW-SIM.md]

Sections
  S1  Value flow: MBRN/epoch and MBRN per $ of value by class, per scenario.
  S2  Curator pie: Disco stakers vs vault curators (R11 weight = protocol $).
  S3  Retention: unvested stack vs liquid income by tenure (4y linear tranches).
  S4  Acquisition: how often a 90%-utilization trigger mints, and the
      self-dealing manipulation margin (uniform pay to supply present, A3').
  S5  Phi hike ceiling (F-1a): repeated trips vs the cheapest-9% avoidance rate.
  S6  Loss burn: ratio (R12 uncapped, ADOPTED) vs the withdrawn 10%/incident cap.
  S7  Protocol-yield points as a rate subsidy (F-5).
  S8  MBRN supply from zero + Disco revenue per staked MBRN (R13e).
  S9  Emission rules capped by revenue: fixed vs ∝ revenue vs ∝ revenue growth.
"""

from __future__ import annotations

import argparse
import math
import random
from dataclasses import dataclass, field

EPOCHS_PER_YEAR = 365 / 30

# Buckets, MBRN per 30-day epoch (R9).
BUCKETS = {
    "curator_vested": 200_000,
    "curator_liquid": 100_000,
    "borrower": 5_000,  # R13 (2026-10-03): risk-reduction bucket only
    "lender_revenue": 25_000,
    "lender_acquisition": 50_000,  # only while triggered
}


def fmt(x: float, d: int = 0) -> str:
    if abs(x) >= 1e6:
        return f"{x/1e6:,.{max(d,1)}f}M"
    if abs(x) >= 1e3:
        return f"{x/1e3:,.{max(d,1)}f}K"
    return f"{x:,.{d}f}"


def table(headers, rows) -> str:
    out = ["| " + " | ".join(headers) + " |", "|" + "|".join("---" for _ in headers) + "|"]
    out += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(out)


# ---------------------------------------------------------------------------
# S1/S2 — value flow
# ---------------------------------------------------------------------------


@dataclass
class Scenario:
    name: str
    cdp_debt: float              # $ outstanding CDT debt
    undeployed_frac: float       # share of debt NOT deployed (pays interest)
    avoidance_rate: float        # annual rate paid by undeployed debt
    disco_share_of_interest: float  # share of interest revenue paid to Disco stakers
    vault_aum: float             # $ in curator vaults (redemption-exposed)
    vault_protocol_apr: float    # protocol payment rate on vault AUM (R11 weight)
    transmuter_tvl: float        # $ lender capital
    lender_apr: float            # realized lender appreciation APR
    borrower_retired_per_epoch: float  # $ debt retired across vol windows / epoch


SCENARIOS = [
    Scenario("launch", 20e6, 0.6, 0.03, 0.5, 10e6, 0.02, 15e6, 0.05, 1e6),
    Scenario("growth", 200e6, 0.4, 0.04, 0.5, 120e6, 0.025, 150e6, 0.06, 8e6),
    Scenario("mature", 1e9, 0.3, 0.045, 0.5, 700e6, 0.03, 800e6, 0.06, 30e6),
]


def value_flow(s: Scenario):
    per_epoch = 1 / EPOCHS_PER_YEAR
    interest = s.cdp_debt * s.undeployed_frac * s.avoidance_rate * per_epoch
    disco_value = interest * s.disco_share_of_interest
    vault_value = s.vault_aum * s.vault_protocol_apr * per_epoch
    curator_value = disco_value + vault_value
    lender_value = s.transmuter_tvl * s.lender_apr * per_epoch
    borrower_value = s.borrower_retired_per_epoch
    curator_mbrn = BUCKETS["curator_vested"] + BUCKETS["curator_liquid"]
    rows = [
        ("curators (all)", curator_value, curator_mbrn),
        ("  of which Disco stakers", disco_value, curator_mbrn * disco_value / curator_value),
        ("  of which vault curators", vault_value, curator_mbrn * vault_value / curator_value),
        ("lenders (revenue)", lender_value, BUCKETS["lender_revenue"]),
        ("borrowers (debt retired)", borrower_value, BUCKETS["borrower"]),
    ]
    return rows


def section_value_flow() -> str:
    out = ["## S1/S2 — Value flow per epoch\n",
           "Assumptions per scenario are in `SCENARIOS` (the script). Steady state, "
           "no acquisition window. `MBRN per $` = MBRN emitted to the class ÷ $ of "
           "value that class generated in the epoch. A large spread between classes "
           "means the bucket split, not the value created, decides who is paid.\n"]
    for s in SCENARIOS:
        rows = []
        for name, value, mbrn in value_flow(s):
            rows.append((name, "$" + fmt(value, 1), fmt(mbrn, 1), f"{mbrn / value:.3f}" if value else "—"))
        out.append(f"**{s.name}** (debt ${fmt(s.cdp_debt)}, vault AUM ${fmt(s.vault_aum)}, "
                   f"Transmuter ${fmt(s.transmuter_tvl)})\n")
        out.append(table(["class", "value / epoch", "MBRN / epoch", "MBRN per $"], rows))
        out.append("")
    return "\n".join(out)


# ---------------------------------------------------------------------------
# S3 — retention value of the vested stack
# ---------------------------------------------------------------------------


def tenure_w(years: float) -> float:
    y = int(years)
    return 2.0 if y >= 3 else 1.2 + 0.8 * y / 3


def section_retention() -> str:
    """A curator with a constant share of curator value. Liquid income per
    epoch L; vested accrual per epoch V = 2·L·w/w̄ (200K vs 100K bucket, w
    relative to the cohort-average w̄). Unvested stack after t years of
    4-year linear tranches, expressed in years of liquid income — the design
    claims this settles near ~4 years for a mature cohort."""
    out = ["## S3 — Retention: unvested stack in years of liquid income\n",
           "Constant curator share; cohort average tenure weight `w̄` as stated. "
           "Departure forfeits nothing accrued; the stack is what a leaver stops "
           "*growing*, so it upper-bounds the switching cost.\n"]
    rows = []
    for cohort_wbar, label in [(1.2, "early cohort (w̄=1.2)"), (1.9, "mature cohort (w̄≈1.9)")]:
        for years in [1, 2, 4, 6]:
            unvested = 0.0
            epochs = int(years * EPOCHS_PER_YEAR)
            liquid_per_epoch = 1.0
            for k in range(epochs):
                tenure_at_accrual = k / EPOCHS_PER_YEAR
                vest_amt = 2.0 * liquid_per_epoch * tenure_w(tenure_at_accrual) / cohort_wbar
                tranche_age = (epochs - k) / EPOCHS_PER_YEAR
                unvested += vest_amt * max(0.0, 1 - tranche_age / 4)  # still-locked fraction
            rows.append((label, years, f"{unvested / (liquid_per_epoch * EPOCHS_PER_YEAR):.2f}"))
    out.append(table(["cohort", "years curating", "unvested stack (years of liquid income)"], rows))
    out.append("\nRead: with 4-year linear tranches the locked stack plateaus at "
               "**2 years of vested accrual** = `4·w/w̄` years of liquid income "
               "(vested bucket = 2× liquid). A veteran in a mature cohort plateaus "
               "near 4.2; the design's \"~4 years of liquid income\" holds, but only "
               "after 4 years of continuous curation and only while the 200K/100K "
               "ratio holds.\n")
    return "\n".join(out)


# ---------------------------------------------------------------------------
# S4 — acquisition trigger frequency + manipulation margin
# ---------------------------------------------------------------------------


@dataclass
class UtilProcess:
    mean: float = 0.75
    vol: float = 0.06       # daily shock sd
    revert: float = 0.08    # daily mean reversion
    days: int = 3650
    seed: int = 7


def simulate_util(p: UtilProcess) -> list[float]:
    rng = random.Random(p.seed)
    u, path = p.mean, []
    for _ in range(p.days):
        u += p.revert * (p.mean - u) + rng.gauss(0, p.vol)
        u = min(1.0, max(0.0, u))
        path.append(u)
    return path


def twap(path, window):
    out, acc = [], 0.0
    for i, x in enumerate(path):
        acc += x
        if i >= window:
            acc -= path[i - window]
        out.append(acc / min(i + 1, window))
    return out


def section_acquisition() -> str:
    out = ["## S4 — Acquisition (A3' uniform pay, opens at TWAP util ≥ 90%)\n",
           "Utilization is a mean-reverting daily process (assumed). Windows open "
           "at TWAP ≥ OPEN and close below CLOSE after MIN_WINDOW days. Emission "
           "accrues at `k·(u−OPEN)·TVL` up to 50K/epoch. `k` is solved so a 10-pt "
           "excess fills the bucket in one epoch at the stated TVL.\n"]
    tvl = 150e6
    k = BUCKETS["lender_acquisition"] / (0.10 * tvl * 30)  # MBRN per $·day of excess
    rows = []
    for mean in [0.70, 0.80, 0.85]:
        for close in [0.85, 0.80]:
            p = UtilProcess(mean=mean)
            tw = twap(simulate_util(p), 3)
            open_, min_window = 0.90, 3
            in_win, since, days_open, minted, epoch_mint = False, 0, 0, 0.0, {}
            for d, u in enumerate(tw):
                if not in_win and u >= open_:
                    in_win, since = True, 0
                elif in_win and since >= min_window and u < close:
                    in_win = False
                if in_win:
                    since += 1
                    days_open += 1
                    e = d // 30
                    room = BUCKETS["lender_acquisition"] - epoch_mint.get(e, 0.0)
                    amt = min(room, k * max(0.0, u - open_) * tvl)
                    epoch_mint[e] = epoch_mint.get(e, 0.0) + amt
                    minted += amt
            years = p.days / 365
            rows.append((f"{mean:.2f}", f"{close:.2f}", f"{100*days_open/p.days:.1f}%",
                         fmt(minted / years, 1),
                         f"{100 * (minted / years) / (BUCKETS['lender_acquisition'] * EPOCHS_PER_YEAR):.1f}%"))
    out.append(table(["mean util", "CLOSE", "days open", "MBRN minted / yr", "% of max"], rows))
    out.append("\nNote: CLOSE changes days-open but not MBRN minted, because emission "
               "accrues only on excess above OPEN. Hysteresis then only affects the "
               "surcharge gate and the retention metric, not the mint.\n")

    out.append("\n**Self-dealing margin.** An actor supplying share `s` of the pool borrows "
               "to push TWAP util from `u0` to OPEN+Δ and holds it one epoch. Gain = "
               "`s · k·Δ·TVL·30 · P_mbrn` (capped at `s·50K·P`); cost = borrow interest on "
               "`(OPEN+Δ−u0)·TVL` for 30 days at `r_b`. Positive margin = profitable fake.\n")
    rows = []
    for P in [0.25, 1.0, 4.0]:
        for u0 in [0.80, 0.88]:
            for share in [0.2, 0.6]:
                delta = 0.05
                gain = share * min(BUCKETS["lender_acquisition"], k * delta * tvl * 30) * P
                cost = (0.90 + delta - u0) * tvl * 0.05 * 30 / 365  # r_b = 5% (assumed)
                rows.append((f"${P}", f"{u0:.2f}", f"{share:.0%}", "$" + fmt(gain, 1),
                             "$" + fmt(cost, 1), "**PROFIT**" if gain > cost else "loss"))
    out.append(table(["MBRN price", "organic util u0", "attacker supply share", "gain", "cost", "fake?"], rows))
    out.append("\nRead: faking is unprofitable when organic utilization is far below the "
               "trigger, and can turn profitable when it already sits near it with a "
               "high MBRN price and a large attacker share — the uniform-pay dilution "
               "(share < 1) is the main brake. A6's surcharge on the attacker's own "
               "undeployed borrow (not modeled here) adds cost.\n")
    return "\n".join(out)


# ---------------------------------------------------------------------------
# S5 — phi hike ceiling (F-1a)
# ---------------------------------------------------------------------------


def avoidance(vaults, depth=0.09):
    """Depth-weighted average rate of the cheapest `depth` of AUM."""
    total = sum(a for _, a in vaults)
    need, acc, w = depth * total, 0.0, 0.0
    for r, a in sorted(vaults):
        take = min(a, need - w)
        if take <= 0:
            break
        acc += r * take
        w += take
    return acc / w


def section_phi() -> str:
    rng = random.Random(11)
    vaults = [(max(0.0, rng.gauss(0.05, 0.02)), rng.uniform(1e6, 20e6)) for _ in range(60)]
    out = ["## S5 — Phi hike ceiling (F-1a)\n",
           "60 vaults, rates ~N(5%, 2%), AUM U(1M, 20M) (assumed). Each round, every "
           "vault below the current avoidance rate `a` fails a redemption and is "
           "tripped to `a` (worst case: all cheap vaults fail every round).\n"]
    a0 = avoidance(vaults)
    slice_max = 0.0
    total = sum(a for _, a in vaults)
    acc = 0.0
    for r, a in sorted(vaults):
        acc += a
        slice_max = r
        if acc >= 0.09 * total:
            break
    rows = [(0, f"{100*a0:.3f}%")]
    for rnd in range(1, 9):
        a = avoidance(vaults)
        vaults = [(max(r, a) if r < a else r, au) for r, au in vaults]
        rows.append((rnd, f"{100*avoidance(vaults):.3f}%"))
    out.append(table(["round", "avoidance rate a"], rows))
    out.append(f"\nCeiling: rate of the marginal vault at the 9% depth = **{100*slice_max:.3f}%** "
               f"(start {100*a0:.3f}%). Repeated trips converge toward it and stop; the "
               "undeployed-debt hike from failures alone is bounded by the 9%-slice "
               "spread, independent of how much redemption demand is unmet.\n")
    return "\n".join(out)


# ---------------------------------------------------------------------------
# S6 — loss burn cap (F-6)
# ---------------------------------------------------------------------------


def section_burn() -> str:
    out = ["## S6 — Loss burn: ratio (R12, adopted — uncapped) vs the withdrawn 10% cap\n",
           "A curator built an unvested stack at $100M AUM, then shrank. One loss "
           "event of $L. Burn = `min(s, cap)·U`, `s = L/AUM`.\n"]
    U = 1_000_000
    rows = []
    for aum in [100e6, 10e6, 1e6]:
        for loss in [50e3, 500e3]:
            s = min(1.0, loss / aum)
            rows.append((f"${fmt(aum)}", f"${fmt(loss)}", f"{s:.2%}",
                         fmt(s * U), fmt(min(s, 0.10) * U)))
    out.append(table(["AUM at loss", "loss $", "s", "burn (ratio)", "burn (10% cap)"], rows))
    out.append("\nRead: burn-by-ratio scales with the *relative* loss, so the same $500K "
               "loss burns 0.5% of the stack at $100M and 50% at $1M. The cap bounds "
               "one incident; repeated incidents still ratchet.\n")
    return "\n".join(out)


# ---------------------------------------------------------------------------
# S7 — protocol-yield points as a rate subsidy (F-5)
# ---------------------------------------------------------------------------


def section_subsidy() -> str:
    out = ["## S7 — Points per protocol $ as a subsidy on declared rates (F-5)\n",
           "Under R11, a vault curator earns curator-bucket points per $ of protocol "
           "yield paid. The implied rebate = (MBRN per protocol $) × MBRN price. A "
           "rebate of x% means a vault can declare a rate x% higher at the same "
           "net cost — which lifts the cheapest-9% avoidance rate and so the "
           "undeployed-debt rate.\n"]
    rows = []
    for s in SCENARIOS:
        flows = value_flow(s)
        curator_value = flows[0][1]
        mbrn_per_dollar = (BUCKETS["curator_vested"] + BUCKETS["curator_liquid"]) / curator_value
        for P in [0.25, 1.0]:
            rows.append((s.name, f"${P}", f"{mbrn_per_dollar:.3f}", f"{100 * mbrn_per_dollar * P:.1f}%"))
    out.append(table(["scenario", "MBRN price", "MBRN per protocol $", "rebate on each protocol $"], rows))
    out.append("\nRead: at launch scale the rebate exceeds 100% (points are worth more "
               "than the payment), so declared rates are not a market signal until "
               "curator value grows; the effect shrinks as protocol revenue scales.\n")
    return "\n".join(out)


# ---------------------------------------------------------------------------
# S8 — MBRN supply from zero + Disco revenue per staked MBRN (R13e)
# ---------------------------------------------------------------------------


def section_supply() -> str:
    """No initial supply (owner, 2026-10-03): points ARE the issuance.
    Circulating supply = liquid buckets minted + vested tranches UNLOCKED
    (not the 200K accrued — tranches unlock linearly over 48 epochs) +
    founder vest (9% of the non-founder basis, linear over 4 years,
    Vesting.sol). Disco revenue ramps launch → growth (m12) → mature (m36)
    using the S1 scenarios. ASSUMED: half of circulating MBRN is staked in
    the Disco; acquisition fires in 10% of epochs (S4 ballpark)."""
    liquid = BUCKETS["curator_liquid"] + BUCKETS["lender_revenue"] + BUCKETS["borrower"]
    acq_avg = 0.10 * BUCKETS["lender_acquisition"]
    vest = BUCKETS["curator_vested"]
    staked_frac = 0.5
    disco = {s.name: value_flow(s)[1][1] for s in SCENARIOS}

    def disco_rev(m):
        pts = [(1, disco["launch"]), (12, disco["growth"]), (36, disco["mature"])]
        if m >= 36:
            return disco["mature"]
        for (m0, v0), (m1, v1) in zip(pts, pts[1:]):
            if m0 <= m <= m1:
                return v0 + (v1 - v0) * (m - m0) / (m1 - m0)
        return disco["launch"]

    out = ["## S8 — MBRN supply from zero, and Disco revenue per staked MBRN\n",
           "No initial supply: emissions are the issuance. Circulating = liquid "
           "buckets + **unlocked** vested tranches (4-year linear) + founder vest "
           "(9% of non-founder basis over 4 years). Assumes 50% of circulating "
           "MBRN staked in the Disco and acquisition firing in 10% of epochs. "
           "`$/staked MBRN/yr` is the revenue a Disco staker earns per token — "
           "the fundamental the MBRN price rests on (R13e).\n"]
    rows, circ, founder, tranches = [], 0.0, 0.0, []
    for m in range(1, 49):
        minted = liquid + acq_avg
        tranches.append(vest)
        unlocked = sum(t / 48 for t in tranches)  # each live tranche unlocks 1/48 per epoch
        circ += minted + unlocked
        target_founder = 0.09 * circ * min(1.0, m / 48)
        add_f = max(0.0, target_founder - founder)
        founder += add_f
        total = circ + founder
        if m in (1, 3, 6, 12, 24, 36, 48):
            locked = sum(t * max(0.0, 1 - (m - i) / 48) for i, t in enumerate(tranches, start=1))
            rev_yr = disco_rev(m) * EPOCHS_PER_YEAR
            per = rev_yr / (staked_frac * total)
            infl = 100 * (minted + unlocked) * EPOCHS_PER_YEAR / max(total - minted - unlocked, 1)
            rows.append((m, fmt(total, 1), fmt(locked, 1), "$" + fmt(rev_yr, 1),
                         f"${per:,.3f}", f"{infl:,.0f}%" if m > 1 else "—"))
    out.append(table(["month", "circulating MBRN", "locked (unvested)", "Disco revenue / yr",
                      "$ / staked MBRN / yr", "annualized supply growth"], rows))
    out.append("\nRead:\n"
               "- Epoch 1 mints at most **130K liquid + 50K acquisition = 180K**. The 200K "
               "vested accrual is locked and unlocks at 1/48 per epoch per tranche. "
               "Steady-state *accrual* is 330K, plus up to 50K acquisition (380K max); "
               "the owner's \"400K\" counted pre-R13 buckets.\n"
               "- Supply grows linearly, so the dilution rate falls like 1/t. Disco "
               "revenue per staked MBRN holds up only if revenue grows at least linearly "
               "with time. The table shows whether the launch→mature ramp clears that bar.\n")
    return "\n".join(out)


# ---------------------------------------------------------------------------
# S9 — emission rules vs revenue: fixed buckets / ∝ revenue / ∝ revenue growth
# ---------------------------------------------------------------------------


def section_emission_rules() -> str:
    """Owner (2026-10-03): spend must be capped by revenue — total size scales
    with revenue, the split between classes does not. Three rules, same split:
      FIXED   E_t = 330K MBRN/epoch (today's R13 buckets, steady state)
      PROP    E_t = c · R_t            (c calibrated so E = 330K at month 12)
      GROWTH  E_t = c_g · max(0, R_t − R_{t−1}) + floor  (pays for revenue growth;
              floor = the 200K curator-vested retention layer only)
    Disco gets 20% of revenue (owner ruling 2026-11-01; coded disco_ratio 20e16); 50% of circulating MBRN is staked.
    Revenue paths are ASSUMED shapes, not forecasts."""
    months = 72
    disco_share, staked = 0.20, 0.5

    def path_growth_then_flat(m):   # $ revenue / epoch
        return 1e6 * min(m, 36) / 36 + 2e5
    def path_growth_then_decline(m):
        peak = 1e6 * min(m, 36) / 36 + 2e5
        return peak if m <= 36 else max(4e5, peak * (1 - 0.02 * (m - 36)))

    paths = {"grow→flat": path_growth_then_flat, "grow→decline": path_growth_then_decline}
    out = ["## S9 — Emission rules capped by revenue (owner, 2026-10-03)\n",
           "Same class split under every rule; only the TOTAL changes. Disco = 20% of "
           "revenue, 50% of circulating MBRN staked. Revenue paths are assumed shapes. "
           "Column = Disco $ earned per staked MBRN per year (the fundamental under "
           "MBRN, R13e).\n"]
    for pname, R in paths.items():
        c = 330_000 / R(12)
        r12 = R(12) - R(11)
        c_g = (330_000 - 200_000) / r12 if r12 > 0 else 0
        rows = []
        for rule in ("FIXED", "PROP", "GROWTH"):
            supply, cells = 0.0, []
            for m in range(1, months + 1):
                if rule == "FIXED":
                    e = 330_000
                elif rule == "PROP":
                    e = c * R(m)
                else:
                    e = 200_000 + c_g * max(0.0, R(m) - R(m - 1))
                supply += e
                if m in (12, 36, 60, 72):
                    yld = disco_share * R(m) * EPOCHS_PER_YEAR / (staked * supply)
                    cells.append(f"${yld:,.2f}")
            rows.append((rule, *cells, fmt(supply, 1)))
        out.append(f"**Revenue path: {pname}**\n")
        out.append(table(["rule", "m12", "m36", "m60", "m72", "supply @ m72"], rows))
        out.append("")
    out.append("Read:\n"
               "- **No rule holds the per-MBRN Disco yield once revenue growth slows.** "
               "With issuance `E = c·R` and revenue growing at rate g, the yield settles "
               "at `0.20·g / (staked·c)`: it is proportional to the GROWTH RATE, not to "
               "the revenue level. A linear revenue ramp has a falling g, so the yield "
               "erodes even while revenue is still rising.\n"
               "- **PROP (∝ revenue level) is the worst here.** Calibrated at month 12, "
               "issuance then grows with revenue (42.6M supply by m72 vs 23.8M fixed). "
               "Tying the total to revenue LEVEL does not cap dilution; it scales it.\n"
               "- **GROWTH (∝ revenue growth) is the least bad**, but the 200K/epoch "
               "retention floor alone still dilutes once growth stops.\n"
               "- **Holding per-MBRN yield at maturity requires issuance → 0 (a decaying "
               "tail) or a revenue-funded sink (burn/buyback).** R13e says no buybacks "
               "today, so the open choice is a tail schedule.\n")
    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None)
    args = ap.parse_args()
    parts = [
        "# Points value-flow simulation — results\n",
        "Generated by `tools/simulations/points_value_flow.py` (stdlib, seeded). "
        "Every input is an ASSUMPTION stated in the script; these numbers size the "
        "open decisions in `docs/CURATOR-POINTS-ACQUISITION-PLAN.md` §1c–§1e, they "
        "do not settle them.\n",
        section_value_flow(), section_retention(), section_acquisition(),
        section_phi(), section_burn(), section_subsidy(), section_supply(), section_emission_rules(),
    ]
    text = "\n".join(parts)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
    print(text)


if __name__ == "__main__":
    main()
