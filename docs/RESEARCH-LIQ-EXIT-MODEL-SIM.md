# RESEARCH — Liquidation-Collateral Exit Models: LqBidderVault vs Yearn yBOLD (Monte Carlo)

**Date:** 2026-09-02. **Artifacts:** `docs/research-sims/liq-exit-sim/{sim.py,results.json}` (numpy, N=10,000 paths/cell, common random numbers across models within a path). **Question:** expected depositor loss of our no-underwater-sale model vs Yearn's fast bounded-slippage exit, across market regimes — and which design is better.

## The two models

Both start identically: a liquidation hands the vault collateral worth (1+π)·D at the current price for burning D of CDT/BOLD. They differ only in the exit:

| | **Y — Yearn yBOLD** | **M — LqBidderVault** |
|---|---|---|
| Venue | strategy-owned Dutch auction; searchers fill, can hedge off-chain | fixed UniswapV3 route (`sellToCdtFrom`) via permissionless `compound()` |
| Floor | never below 95% of contemporaneous oracle | never below `oracle/(1+π)` — tolerance π/(1+π): **4.76% at π=5 (stricter than Y), 13.04% at π=15 (looser)** |
| On no-fill | auction re-kicks; exits the moment a ≤5% concession is available | holds collateral (economically = the in-kind `accClaimPerShareWad` distribution) |

Modeled regimes: BLEED (−40%/30d drift, liquidity flees with drawdown), FLASH-CRASH-V (−25% gap at a random hour ≤48h, 72h recovery), TERMINAL (−80%/30d, liquidity permanently impaired), CRISIS-CHOP (120% vol, no drift, thin). Swept: π ∈ {5,10,15}%, first-attempt DEX slippage S0 ∈ {2,6,12,20}% (liquidation size vs pool depth), and two liquidity worlds for Y: **World A** (DEX-thin/CEX-deep — searchers exit at bounded cost; majors/LSTs) and **World B** (globally thin — searchers face the same slippage we do; long-tail collateral).

## Findings

1. **Wherever a bounded-cost exit exists, taking it beats holding.** In World A, Y's mean P&L and CVaR-5% dominate M in essentially every stressed cell of the sweep. Fast conversion at a capped concession is the right trade for a depositor product.
2. **Our floor is a knife-edge, not a gradient.** Because slippage worsens as price falls (depth rides drawdown), M either sells within hours (S0 ≲ π/(1+π)) or **never sells** and rides the drawdown: mean −35.9% (BLEED), −77.3% (TERMINAL) with ~100% of paths unconverted. Intermediate outcomes barely exist (one mixed cell: TERMINAL π=15/S0=12, 18.8% unconverted, −13.9%).
3. **The elected premium is the real risk dial.** Raising π 5→15% moves the exit-vs-ride boundary from ~4.8% to ~13% slippage — in World B that flips TERMINAL/S0=6 from −76% (Y, locked out by its fixed 5% floor) to +6.7% (M escapes early at a bigger concession). This is the strongest argument FOR our design: the π-relative floor is an *adjustable* escape valve; Yearn's 5% is not.
4. **In World B (long-tail collateral) M weakly dominates Y in monotone-decline regimes** (BLEED, TERMINAL: no crossover at any S0/π) — but the loose floor cuts the other way in mean-reverting crashes: FLASH-V π=15/S0=20, M dumps at a 13% concession mid-crash (−11.7%) while Y-B's stricter floor forces waiting for recovery (+0.4%). **The floor election is implicitly a bet on whether down-moves are permanent or mean-reverting.**
5. **Flash-crash tails are price risk, not mechanism risk** — conditional on crash-before-sale, M's hold is better (−10.1% vs Y −18.5%); unconditionally Y's speed wins because it's usually out before the crash. Both CVaRs land −16..−24% either way.
6. **"Hold" upside in CRISIS-CHOP (+11..22% mean, CVaR −42..−47%) is volatility convexity, not alpha** — an unhedged long with a brutal tail; wrong trade where conversion was available.

Caveats: oracle==market (no lag/manipulation), single event (no cascades), stylized fill/searcher behavior, S0 grid floors at 2% (below ~1% slippage M beats Y on spread paid — first-run result).

## Recommendation

Neither uniformly better — the venue assumption decides. Yearn's model is the right one for CEX-deep collateral; ours is only defensible for globally-thin long-tail collateral, and there it needs the premium elected **above stress-scaled first-attempt slippage** or it falls off the ride-to-zero cliff.

Concretely for LqBidderVault:
1. **Calibrate the slippage-EMA tier floor (`currentTierFloor`) to stress slippage, not calm EMA** — the EMA measures realized (calm) sales; the cliff is set by first-attempt slippage *during* the drawdown. A depth-scaled stress multiplier on the EMA is the cheapest fix with the biggest expected-loss impact.
2. **Add a Dutch-auction exit venue** (Yearn's pattern, and HP-46 Option B's original recommendation) for collateral with real off-DEX depth — venue aggregation converts World B into World A, which dominates everywhere.
3. **Consider a time-decaying floor**: π-relative (strict) for the first ~72h so we don't dump into a V-shaped crash, relaxing toward a bounded concession over days so we escape permanent impairment instead of riding it to −78%. Mean-reversion resolves fast; impairment persists — a time-decay captures both sides of finding 4.
4. Judge the design on **CVaR-5%, not mean** — depositor protection is a tail product.
