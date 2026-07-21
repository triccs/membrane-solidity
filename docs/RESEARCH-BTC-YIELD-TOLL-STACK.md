# BTC → USD-Yield Toll Stack: Hop-by-Hop Accounting

**Data date: 2026-07-13 (all rates live-sampled).** BTC ≈ $62,150 (Aave oracle). Mainnet gas 0.063 gwei.
Sources: app.aave.com, app.morpho.org, app.spark.fi, ethena.fi, DefiLlama yields, LlamaSwap aggregator quotes, Etherscan gas tracker.

**Headline finding:** at current rates, the toll stack eats essentially the *entire* strategy yield on every route that borrows from an external lender. Three of five routes are negative carry. The only clearly positive route is the one where the lender mints its own borrow asset (Aave/GHO). Friction (gas, slippage) is nearly dead — the stack is almost 100% structural tolls.

Conventions:
- bps are annualized on the **borrowed USD** unless marked "one-time" or "per $ collateral."
- Baseline position: borrow at 40% LTV.
- Common Hop 0 for all routes: BTC → WBTC/cbBTC wrap — 0 bps if already wrapped; ~10–25 bps one-time via merchant/CEX for native BTC (assumption, no live quote; applies equally to all routes, excluded from totals).
- $100k vs $1M: gas + slippage differ by <1 bp everywhere at 0.063 gwei — the cases genuinely do not diverge in this regime.

---

## Route 1 — WBTC on Aave → borrow USDC → sUSDe

| Hop | Party taking the cut | bps | Source / date |
|---|---|---|---|
| Supply WBTC (73% max LTV, 78% LT, 5% penalty) | — (you *earn* supply APY) | −1 (credit, <0.01%) | app.aave.com WBTC reserve, 7/13/26 |
| Borrow USDC @ 4.04% | Aave USDC suppliers | 364 (90% of interest) | app.aave.com, 7/13/26 |
| — reserve factor 10% | Aave DAO treasury | 40 (10% of interest) | USDC reserve page, 7/13/26 |
| Swap USDC→USDe | DEX LPs | ~0 one-time ($100k fills at 100,000.28 USDe; $1M: −0.4 bps) | LlamaSwap quote, 7/13/26 |
| Stake USDe→sUSDe | Ethena | 0 explicit fee; see take-rate note | ethena.fi, 7/13/26 |
| sUSDe yield | — (credit) | −410 instant / −375 30d-avg | DefiLlama, 7/13/26 |
| Exit: 7-day unstake cooldown | dead carry (borrow accrues, yield doesn't) | ~8 one-time | computed: 404 × 7/365 |
| Exit swap USDe→USDC | DEX LPs | ~1 one-time ($1M: 999,901 out) | LlamaSwap, 7/13/26 |
| Gas, full cycle (~8 txs) | validators | $0.30–0.50 total → 0.05 bp @$100k, 0.005 bp @$1M | Etherscan, 0.063 gwei, 7/13/26 |

**Net carry on borrowed: +6 bps instant; ≈ −3 bps with one-times amortized over 1yr; −29 bps at 30d-avg sUSDe.**
Per $ of BTC collateral at 40% LTV: **≈ 0 to +2 bps.**

*Ethena take-rate note (no live disclosure — flagged):* Ethena charges no staking fee, but skims via the reserve fund + fee switch (est. 10–20% of gross flow). Counterintuitively, the sUSDe staker is *cross-subsidized*: only ~34% of USDe is staked ($1.57B of $4.6B), so stakers capture yield generated on the 66% unstaked float. The party actually paying the venue toll is the unstaked USDe holder. Also: ethena.fi is geo-blocked from the US — mint/redeem at par is whitelist-only, so this cohort's entry/exit is *only* the DEX hop (fine today at ~1bp; in stress, past dislocations of 30–200 bps land entirely on the exiting depositor).

---

## Route 2 — WBTC on Morpho (best market) → USDC → sUSDe

Best live WBTC/USDC market: 86% LLTV, $116.4M size, $11.2M available liquidity.

| Hop | Party taking the cut | bps | Source / date |
|---|---|---|---|
| Supply WBTC collateral | — (Morpho collateral earns nothing) | 0 | app.morpho.org, 7/13/26 |
| Borrow USDC @ 4.73% (6h avg) | Morpho USDC suppliers | 473 (100% — Morpho protocol fee switch currently 0%) | app.morpho.org, 7/13/26 |
| Swap + stake + exit hops | same as Route 1 | ~9 one-time | LlamaSwap / computed |
| Gas | validators | <0.1 bp either size | Etherscan, 7/13/26 |

**Net carry on borrowed: −63 bps** (410 − 473). Per $ collateral at 40% LTV: **−25 bps.**
Strictly dominated by Route 1 today — the market runs ~91% utilization, pricing borrows 69 bps above Aave. (Deeper cbBTC/USDC market is worse: 5.17%.) Caveats: 6h rate is volatile; Morpho DAO *can* switch on a fee up to 25% of interest.

---

## Route 3 — WBTC on Morpho → USDC → curated Morpho USDC vault

Reference vault: Steakhouse USDC (0xBEEF01…64CB), $95.3M TVL, allocating to cbBTC/WBTC/wstETH-collateralized USDC markets.

| Hop | Party taking the cut | bps | Source / date |
|---|---|---|---|
| Borrow USDC @ 4.73% | Morpho USDC suppliers | 473 | app.morpho.org, 7/13/26 |
| Vault gross (market supply ~4.18–4.38% @ ~90.6% utilization) | idle-liquidity drag inside markets | ~44 (borrowers pay 4.62–4.73, suppliers receive ~4.18–4.38) | vault allocation table, 7/13/26 |
| Curator performance fee 5% of yield | Steakhouse Financial | ~21 | vault page, 7/13/26 |
| Vault net APY | — (credit) | −414 instant / −346 30d-avg | vault page, 7/13/26 |
| Peg friction | none (USDC in, USDC out) | 0 | — |
| Gas (~5 txs) | validators | <0.1 bp | Etherscan, 7/13/26 |

**Net carry on borrowed: −59 bps instant; −127 bps at 30d-avg.** Per $ collateral at 40% LTV: **−24 bps.**
Note the circularity: you borrow at 4.73% from the same class of markets the vault lends back into at ~4.18% — the round trip *guarantees* losing the utilization gap plus the curator fee.

---

## Route 4 — cbBTC on Spark → borrow USDS → sUSDS

(The classic Maker WBTC vault route is gone — Sky offboarded WBTC; SparkLend's WBTC market no longer allows borrowing against it. cbBTC is the live BTC path: 81% max LTV / 82% LT / 8% penalty.)

| Hop | Party taking the cut | bps | Source / date |
|---|---|---|---|
| Supply cbBTC | — | 0 (<0.01% supply APY) | app.spark.fi cbBTC page, 7/13/26 |
| Borrow USDS @ 3.90% ("automated" Sky rate) | Sky treasury (Sky mints USDS — no external supplier) | 390 | app.spark.fi, 7/13/26 |
| Deposit USDS→sUSDS | none — savings module at par, instant, no fee | 0 | Spark/Sky, 7/13/26 |
| sUSDS yield (Sky Savings Rate) | — (credit) | −360 | DefiLlama + Spark Savings, 7/13/26 |
| Peg friction | none (mint at par, repay at par) | 0 | — |
| Gas (~4 txs) | validators | <0.1 bp | Etherscan, 7/13/26 |

**Net carry on borrowed: −30 bps.** Per $ collateral at 40% LTV: **−12 bps.**
The −30 bps *is* Sky's entire net interest margin — what a vertically integrated issuer charges end-to-end. (Spark's SPK farming currently pays +350 bps in incentives on USDS — token emission, not structural; excluded.)

---

## Route 5 — cbBTC on Aave → borrow GHO → sGHO

| Hop | Party taking the cut | bps | Source / date |
|---|---|---|---|
| Supply cbBTC (73% LTV / 78% LT / 7.5% penalty) | — | 0 | app.aave.com cbBTC reserve, 7/13/26 |
| Borrow GHO @ 3.82% | Aave DAO treasury (GHO is Aave-minted — 100% of interest to DAO) | 382 | app.aave.com, 7/13/26 |
| Deposit GHO→sGHO | none — no fee, instant withdrawals | 0 | app.aave.com "Earn into sGHO", 7/13/26 |
| sGHO yield | — (credit; includes Aave subsidy) | −425 | app.aave.com, 7/13/26 |
| Peg friction | none in the loop (mint at par, repay at par; only realized yield needs a GHO→USDC swap) | ~0 | — |
| Gas (~4 txs) | validators | <0.1 bp | Etherscan, 7/13/26 |

**Net carry on borrowed: +43 bps.** Per $ collateral at 40% LTV: **+17 bps.**
The only structurally positive route — positive because Aave pays sGHO *above* its own GHO borrow rate (deliberate treasury subsidy; $148M deposited). Both legs are governance-set and the subsidy can be voted away — real but not durable by construction.

---

## Summary

Per $ of borrowed USD, instantaneous rates, 7/13/26.

| Route | Gross strategy yield | Total toll stack | Net on borrowed | Net per $ BTC @40% LTV | Net ÷ liq-proximity (LTV/LT)¹ |
|---|---|---|---|---|---|
| 1. Aave WBTC→USDC→sUSDe | 410 | 404 + ~9 one-time | **+6** | +2 | +5 |
| 2. Morpho WBTC→USDC→sUSDe | 410 | 473 + ~9 one-time | **−63** | −25 | −54 |
| 3. Morpho WBTC→Morpho USDC vault | 435 gross (414 after fee) | 473 + 21 fee + 44 util-gap | **−59** | −24 | −51 |
| 4. Spark cbBTC→USDS→sUSDS | 360 | 390 | **−30** | −12 | −25 |
| 5. Aave cbBTC→GHO→sGHO | 425 | 382 | **+43** | +17 | +34 |

¹ Net bps per collateral $ divided by LTV/liq-threshold at 40% LTV (0.51 Aave, 0.47 Morpho 86% LLTV, 0.49 Spark).

**Liquidation risk premium** (yield forgone by the safety buffer): idle borrow capacity between 40% and max LTV is 33 pts of collateral value (41 pts Spark, 46 pts Morpho). At Route 5's +43 bps spread that is **14 bps/yr of collateral forgone**; at Route 1's +6 bps it is 2 bps. On negative-carry routes the buffer is free — the "premium" is that running them at all is uncompensated. If liquidated: 5% penalty (Aave WBTC), 7.5% (Aave cbBTC), 8% (Spark), plus Morpho's liquidation incentive factor (~4.4% at 86% LLTV).

**Data gaps / assumptions flagged:** Ethena's internal take rate (no disclosure; est. 10–20% of gross flow via reserve fund + fee switch, stakers net cross-subsidized by the 66% unstaked float); BTC→WBTC merchant wrap fee (10–25 bps one-time est.); Morpho 6h rates are volatile snapshots; sGHO subsidy budget durability; stress-regime peg friction (today's ~1bp USDe exit was 30–200 bps in past dislocations).

---

## Structural vs. frictional — the internalization ceiling

**Frictional tolls are almost extinct** in July 2026: peg slip ≈ 0–1 bp per leg even at $1M, gas < 0.1 bp, cooldown carry ~8 bps one-time. A vertically integrated system saves almost nothing here.

**Structural tolls (external party must profit), per route on borrowed $:**

| Route | Structural components | Structural sum |
|---|---|---|
| 1 | 364 to Aave USDC suppliers + 40 Aave RF + est. 40–80 Ethena skim | **~445–485** |
| 2 | 473 to Morpho suppliers + est. 40–80 Ethena skim | **~515–555** |
| 3 | 473 to suppliers + 21 curator + 44 utilization gap | **~495–540** |
| 4 | Sky net interest margin (390 out, 360 back) | **~30** |
| 5 | Aave GHO margin (382 out, 425 back) | **~−43 (subsidy)** |

The theoretical maximum advantage of a system that mints its own borrow asset, routes credit internally, and returns venue yield **is ~440–550 bps against the popular external stacks (Routes 1–3)** — essentially the entire external borrow rate. But **Sky and Aave/GHO have already built that machine**, and their end-to-end structural take is only ±30–43 bps. The realistic competitive bar for a new integrated system is not "beat the 400bp toll stack" (Routes 1–3 are already uneconomic and self-eliminating at current rates) — it is "beat Sky's −30 and Aave's subsidized +43," where the game is (a) how much venue yield you return instead of keeping, and (b) whether your carry is structural rather than a governance subsidy.

Transferable observation: Ethena's staker yield and Aave's sGHO are both funded by an idle float that earns the house money — the float-funding mechanic is the current market-winning pattern.

---

## Addendum: LTV sensitivity — what leverage does to the outcomes

**Mechanics:**

1. **Net yield per $ collateral = LTV × net carry on borrowed.** Linear — but the carries are ±6–43 bps, so doubling leverage doubles a rounding error. Route 5 goes from +17 bps (40% LTV) to +31 bps at max 73%: +14 bps/yr gained.
2. **Drawdown headroom shrinks as 1 − LTV/LT.** At LT 78%: 49% headroom at 40% LTV → 23% at 60% → 6.4% at 73%. The "net per unit of proximity" metric in the summary is LTV-invariant (numerator and denominator both scale with L) — it hides that the *probability* of touching the threshold is sharply convex in LTV.
3. **One liquidation erases years of carry.** Event cost ≈ penalty × LTV × close-factor. Route 5 at max LTV: 7.5% × 73% × 50% ≈ 274 bps of collateral ≈ 9 years of the +31 bps carry — with only 6.4% headroom, BTC hits that within weeks.

**Passive-holder EV sweep, Route 5 (best route).** Drawdown priors are rough historical BTC frequencies, flagged as assumptions: P(≥10% dip within 1y) ≈ 1.0; P(≥25%) ≈ 0.8; P(≥50%) ≈ 0.3; P(≥75%) ≈ 0.2.

| LTV | Carry (bps/coll) | Headroom to liq. | P(liq/yr) est. | E[liq cost] (bps) | Passive EV (bps) |
|---|---|---|---|---|---|
| 20% | +9 | 74% | ~0.2 | −15 | **~−6** |
| 40% | +17 | 49% | ~0.3 | −45 | **~−28** |
| 60% | +26 | 23% | ~0.8 | −180 | **~−154** |
| 73% (max) | +31 | 6% | ~1.0 | −274 | **~−243** |

Passively, increasing LTV monotonically destroys EV on every route — even the best one. Negative-carry routes just lose linearly faster: Morpho→sUSDe goes from −25 bps at 40% LTV to −54 bps at 86% LLTV *before* any liquidation cost. (Spark's max 81% LTV vs 82% LT leaves 1.2% headroom — unusable.)

**Active management flips the picture — but only on instant-exit venues:**

- **Route 5 (sGHO)** and **Route 4 (sUSDS)** exit instantly at par: deleveraging is same-block and costs ~zero (gas 0.063 gwei, repay at par). With automation, liquidation probability can be driven to ~0 even at 60–65% LTV. Route 5 at 65% LTV ≈ **+28 bps/yr per collateral $, genuinely capturable**.
- **Routes 1–2 (sUSDe)** have a 7-day unstake cooldown: you cannot deleverage quickly except by market-selling sUSDe at a discount. The buffer must cover ~7 days of BTC tail movement (weekly 2σ ≈ 15%+), capping prudent LTV near 40–50% regardless of automation.

Side effects of higher LTV worth noting: your own borrow size moving utilization-based rates is negligible at ≤$1M against $1.9B+ pools; larger borrowed base amortizes the fixed one-time costs better, also negligible.

**Bottom line:** LTV is a linear multiplier on a near-zero number and a convex multiplier on liquidation cost. The only routes where raising it is rational are the instant-exit, mint-at-par ones — exactly the integrated-issuer routes. An integrated system with instant par exits lets depositors safely run ~1.6× the LTV of a cooldown-gated venue, which at current spreads is worth more than the toll savings themselves.
