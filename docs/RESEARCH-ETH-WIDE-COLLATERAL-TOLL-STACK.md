# ETH & Wide-Collateral Yield Toll-Stack — Full-Stack Leak Accounting

**Date:** 2026-07-16
**Extends:** the BTC toll-stack study (external routes leak **400–550 bps** structural; integrated issuers **±40 bps**). Same definition: a *structural toll* is a recurring bps cost imposed by a route's architecture (fees, spreads, skims, queue/exit costs, variance drag) — **not** market beta.
**Scope:** ETH (stETH/wstETH/rETH + restaking LRTs) and non-ETH wide collaterals (SOL LSTs, non-yielding majors).

## Headline answer (the comparability question)

**On the route that actually has a BTC analogue — post collateral → borrow USDC → deploy into the same USD yield — ETH (wstETH) collateral is structurally *advantaged*, not leakier, by ~260 bps.** The staking yield is *additive to* the identical USD route (it accrues on the collateral leg the whole time), not the thing being defended. BTC collateral sits idle; wstETH keeps earning.

- **Same USD-yield route:** ETH net = BTC net **+ ~260 bps** (retained wstETH staking, net of Lido's 10% skim). The USD-leg toll stack (**400–550 bps**, from the BTC study) is *identical* for both — same USDC borrow, same deployment, same tolls. ETH simply adds a yielding collateral leg BTC lacks.
- **Borrowing spendable dollars** against wstETH costs **~260 bps less** than against WBTC: measured median (USDC borrow − retained staking) = **2.64%/yr** vs BTC's full **~5.4%**. The collateral yield is a permanent offset BTC can't reproduce.
- **The price ETH pays** is a *mechanical* exit-tail — validator queue to **46 days** (Sept 2025), LST depeg to **0.94** (June 2022), LRT **−79%** (ezETH, Apr 2024) `[DOC]`. BTC swaps this for a *custodial/depeg* tail (WBTC BiT Global episode, cbBTC custody). Neither is free; they're different tail shapes.
- **The thin +0.23pp "loop" is a *separate*, ETH-only play** (borrow WETH, not USDC — an ETH-denominated leverage carry with no BTC analogue). It is genuinely thin and negative 14% of days, but it is **not** the BTC-comparable route and should not be read as one.

> **Correction (this supersedes an earlier draft).** The first version of this memo computed the USDC route as `USDC borrow − staking yield` and called it "structurally underwater." That mis-specified the comparison: it treated the staking yield as a substitute for the USD-deployment yield rather than an additive bonus on idle-otherwise collateral. Corrected above — the same measured numbers now show ETH ~260 bps *ahead* on the identical route.

**And the integrated-issuer result replicates the BTC finding:** Liquity v2 and crvUSD let the holder keep **~100% of native staking yield** and charge only a **self-set / peg-coupled borrow rate** — no LST-yield skim. For an integrated issuer this is even stronger on ETH than BTC: the ~260 bps of collateral staking yield is a *revenue source the protocol can also skim*, which BTC collateral simply doesn't generate.

**Confidence legend:** `[MEASURED]` computed from raw 2yr daily series · `[DOC]` verified against primary docs/data (0 of 108 extracted claims were refuted) · `[EST]` estimated, assumption stated · `[LOW]` little primary data.

---

## MASTER TOLL-STACK TABLE

Bps, tracing gross staking yield → net retained, per route. Gross ETH staking ≈ **289 bps** (consensus+EL+MEV; = Lido net 260 ÷ 0.9). "Drag" rows are *expected* recurring costs; tail costs are noted separately since they're episodic, not amortized evenly.

| Toll layer ↓ / Route → | **stETH held raw** | **wstETH loop (Aave e-mode)** | **wstETH→USDC borrow (Aave)** | **wstETH/WETH (Morpho)** | **weETH restaking (ether.fi)** | **Liquity v2 wstETH** | **crvUSD wstETH** | **jitoSOL held (SOL)** |
|---|---|---|---|---|---|---|---|---|
| Gross native yield | 289 | 289 | 289 | 289 | 289 + AVS (unrealized) | 289 | 289 | ~810 (incl MEV) |
| **Issuer skim** | −29 (Lido 10%) `[DOC]` | −29 | −29 | −29 | −29 + LRT fee `[EST]` | −29 | −29 | −32 (Jito 4%) `[DOC]` |
| **Wrapper/bridge** | 0 | 0 | 0 | 0 | ~0 (native) | 0 | 0 | 0 |
| **Venue spread** (supply−borrow) | n/a | ~57 bps `[DOC]` | ~57 bps | curve-set | n/a | n/a | n/a | n/a |
| **Rate-variance drag** (cap-burn @1.5×median) | 0 | **7 bps/yr** (WETH leg) `[MEASURED]` | **291 bps/yr** (USDC leg) `[MEASURED]` | ~7–15 bps `[MEASURED]` | inherits venue | borrower self-set | peg-coupled, DAO-tunable `[DOC]` | 0 |
| **Exit toll** (calm / stress) | ~1–2 / **500–600** `[DOC]` | ~1 / **∞** (pool drains) `[DOC]` | same | ~1 / high | ~1 / **−79% tail** `[DOC]` | queue via redemption | soft-liq band | <25 bps / 1–3% depeg `[DOC]` |
| **Protocol skim** | 0 | 0 | 0 | 0% fee (curator-settable) `[DOC]` | 0 | **0 on yield** (borrower rate only) `[DOC]` | **0 on yield** (dynamic rate) `[DOC]` | 0 |
| **≈ Net retained (calm, expected)** | **~260** | ~260 + thin leverage carry (**+23 median, −14% of days**) | **~260 on collateral + (USD-deploy yield − USDC borrow − tolls)** = BTC route **+260** | ~260 + **+46 median** carry | ~260, AVS uncertain | **~260 − self-set rate** | ~260 − dynamic rate | **~778** |

**Reading the bottom row:** raw-held stETH retains ~260 bps (90% of gross). The *ETH-denominated* leverage loop (borrow WETH) adds only a razor-thin **+23 bps median**, negative 14% of days — that leverage play buys little. **The USDC route is the BTC-comparable one, and it is *not* underwater:** the borrowed USDC is deployed into the same USD yield the BTC routes use, while the wstETH collateral keeps earning ~260 bps — so this route equals the BTC net **plus ~260 bps** of retained collateral yield. (The **291 bps/yr** cap-burn on the USDC *borrow* leg is a real rate-variance drag, but it hits the BTC route identically — it is not an ETH-specific leak.) Morpho's ETH-loop is marginally better than Aave's (+46 median). Restaking's AVS bps are real but **unrealized/AVS-token-denominated**, offset by a −79% tail. **The integrated issuers (Liquity/crvUSD) neither skim the staking yield nor impose venue rate-variance drag** — and that ~260 bps of collateral yield is itself protocol-skimmable, a revenue source BTC collateral never generates.

### Direct comparability vs the BTC study

| Dimension | BTC study | ETH finding | Verdict |
|---|---|---|---|
| USD-yield route toll stack (borrow USDC → deploy) | 400–550 bps leak | **identical** — same USDC borrow, same deployment, same tolls | **Same** |
| Collateral-leg yield (retained while posted) | **0** (BTC idle) | **+~260 bps** (wstETH staking, net of Lido skim) | **ETH advantaged +260 bps** |
| ⇒ Net on the identical route | baseline | baseline **+ ~260 bps** | **ETH tighter/richer** |
| Cost to borrow spendable USD | full USDC rate (~5.4% median) | **~2.64%** (rate − retained staking) | **ETH ~260 bps cheaper** |
| Exit toll (tail) | custodial/depeg (WBTC BiT Global, cbBTC custody) | *mechanical*: validator queue to **46 days**; LST/LRT depeg **−6% to −79%** | **Different tail shape, not clearly worse** |
| ETH-only extras | n/a | leverage loop (+0.23pp, thin); restaking (unrealized AVS + −79% tail) | ETH-only, optional |
| Integrated issuer band | ±40 bps | Liquity/crvUSD skim **0 bps** of staking yield; ~260 bps is *also protocol-skimmable* | **Tight — replicates, richer on ETH** |

---

## APPENDIX 1 — ETH base yield, LST issuer skim, exit toll (Task 1)

**Gross yield (as-of mid-2026):** network staking APR **2.64%** (40.6M ETH staked, 33.3% of supply, ~880k validators) `[DOC]`; STYETH composite benchmark **2.8329%** (May 2026), YTD return **−1.47%** `[DOC]`. Yield = consensus + execution-layer priority fees + MEV; MEV adds only "a few dozen bps" `[DOC]`. This is **half** the ~4% that made the loop math work in 2024 — the thin-yield problem is recent and worsening.

**LST issuer-skim table** (fee on rewards → net APR to holder):

| LST | Fee | Net APR | Note | Conf |
|---|---|---|---|---|
| Lido stETH | 10% | **2.6%** (May 2026) | dominant; share fell to 25% (3yr low) | `[DOC]` |
| Rocket Pool rETH | ~14% of consensus rewards to node ops | **2.19%** | node-operator commission model | `[DOC]` |
| Coinbase cbETH | ~25% | **2.1–2.5%** | custodial, highest skim | `[DOC]` |
| Binance WBETH | not found | — | flag for verification | `[LOW]` |
| Frax sfrxETH, StakeWise | not found | — | flag for verification | `[LOW]` |

**Exit toll — the ETH-specific tail:**
- **June 2022 (stress anchor):** pre-Shanghai there was *no* redemption path — DEX was the only exit `[DOC]`. stETH depegged to **0.94 (−6%)** `[DOC]`; Curve pool TVL collapsed **86.5%** ($4.6B→$621M), depth to ~132k stETH `[DOC]`; Celsius dumped 445k→409k stETH in 2 days `[DOC]`; large holders took OTC discounts *worse* than the Curve pool — **retail bore the worse effective toll** `[DOC]`.
- **July 2025:** withdrawal queue hit **235k stETH** (record); validator exit queue **475k validators / 9-day wait**; the trilemma for loopers — **eat a 5–6% DEX loss, wait 9+ days paying high interest, or hold** `[DOC]`. Peg held near 0.995 but AMM depth fell $280M→$180M — **depth, not peg, is the binding constraint** `[DOC]`.
- **Sept 2025:** exit queue **all-time-high 46 days (2.65M ETH)**; a single infra provider exiting added **1.6M ETH ($7B)** to the queue `[DOC]`. Hard cap: **256 ETH/epoch = 57,600 ETH/day** churn limit `[DOC]`.
- **Current (2026-07-16):** exit queue **empty (0 wait)** — but the mirror-image **entry queue is 2.6M ETH / ~46 days** `[DOC]`, and a fixed **7.6-day post-exit sweep delay** always applies `[DOC]`. So "instant exit" today = 7.6 days minimum, and the tail (46-day congestion) recurs.
- **Quantified exit toll:** instant DEX exit ≈ **1–2 bps in calm** (wstETH→WETH ~1 bp) `[DOC]`, but **500–600 bps in stress** (the 5–6% June-2022/July-2025 discount) `[DOC]`. The queue alternative trades the discount for **up to 46 days** of illiquidity + missed rewards (11–140 days of rewards forgone in bad cases) `[DOC]`.

---

## APPENDIX 2 — Restaking / LRT layer (Task 2)

**Realized ≠ advertised.** ether.fi eETH base yield starts at the **~2.8% consensus benchmark**; the advertised **10–15% APR is an indicative upper bound, not realized** — actual return depends on AVS token valuations `[DOC]`. Treat published restaking yields as ceilings.

**The tail toll is the story — ezETH, 2024-04-24:**
- ezETH fell **−79% in under an hour** (to ~$700 on some markets) `[DOC]`, or −18.3% on primary trackers `[DOC]`; **$56M liquidations across 250+ users** `[DOC]`, concentrated in leveraged loop venues: **Gearbox 115 users / $33M**, **Morpho 146 users / $23M** `[DOC]`.
- **Structural cause:** Renzo did **not permit native ezETH→ETH redemption** — holders could only sell into thin secondary liquidity `[DOC]`. The peg was propped by **points-era incentives, not redeemability**; a disappointing REZ airdrop (5% to holders vs team/investors >60%) triggered the rush `[DOC]`.

**Verdict:** restaking does **not** currently pay for its added toll stack in any documented, realized sense. The incremental AVS yield is unrealized/token-denominated, while the added tolls are concrete: an extra wrapper, no native redemption on some LRTs, and a demonstrated **−79% depeg tail**. `[DOC]`

---

## APPENDIX 3 — Venue carry economics (Task 3, MEASURED)

Full 2yr daily series (2024-07-16→2026-07-15), computed locally from Messari Aave subgraph (via Graph key), Lido/DefiLlama APR, and Morpho API. See the BTC-study memo for method parity.

| Route | Median | % days negative | Tail | Cap-burn (borrow leg) |
|---|---|---|---|---|
| **ETH-denominated** loop, Aave e-mode (stETH − WETH borrow) | **+0.23 pp** carry | **14.0%** | −6.6pp (1d), −1.5pp (30d) | **7 bps/yr** (WETH) |
| wstETH/WETH, Morpho (96.5% LLTV) | +0.46 pp carry | 16.8% | — | ~7–15 bps |
| weETH/WETH, Morpho (94.5% LLTV) | +0.41 pp carry | 19.8% | — | — |
| **Cost to borrow USD** vs wstETH (rate − retained staking) | **2.64 pp** net cost | — | +37.9pp (30d, Nov-24) | **291 bps/yr** (USDC) |

**On that last row — read it correctly (this is where the first draft erred):** the 2.64 pp is the net *cost of borrowing spendable dollars* against wstETH, after crediting the ~260 bps the collateral still earns. It is **~260 bps cheaper than the BTC equivalent** (WBTC earns nothing, so the same borrow costs the full ~5.4%). If instead the borrowed USDC is *deployed* into a USD yield (the actual BTC-comparable route), you add that deployment yield back and the wstETH route sits **~260 bps ahead of the BTC route**, not underwater. The 291 bps/yr borrow-leg cap-burn is a genuine rate-variance drag, but it applies to the BTC route identically and is therefore not an ETH-specific leak.

**Corroboration:** an independent arXiv model puts the loop at **6.2% APY on $10k but only 3.7% on $10M** (size pushes utilization/borrow cost up) `[DOC]`, and Talos documents the exact carry mechanic — **+170 bps at 2.3% borrow / 4% staking, flipping to −4.7% at 8.7% borrow** (a 620 bps swing from borrow variance alone) `[DOC]`. My measured Feb-2026 WETH spike (8.91%) matches the workflow's independent **9.01% at 99.85% utilization** on the same date `[DOC]` — the slope2 risk-oracle capped it at 9% vs the ~22.45% the old static curve would have produced `[DOC]`.

**Earn-vs-strip (the load-bearing distinction):** Aave aTokens keep accruing while borrowed against `[DOC]` — wstETH collateral earns ~260 bps *the entire time it is posted*, on every lending route. This is the structural advantage over BTC: **the collateral leg is never idle.** BTC posted as collateral earns zero; wstETH posted as collateral earns ~260 bps that is additive to whatever the borrowed dollars are doing. So for the BTC-comparable route (borrow USDC → deploy to USD yield), ETH is **~260 bps richer**, not leakier.

**Thesis implication (corrected):** the ETH-*denominated* leverage loop is thin (+0.23–0.46 pp median, negative 1 day in 5–7) — but that is a niche carry trade, not the demand engine. The demand engine is the *same USD-yield route as BTC, with a yielding collateral leg bolted on*. There, ETH collateral is structurally advantaged by ~260 bps, and — crucially for a vault-skim integrated issuer — that ~260 bps is a **protocol-skimmable revenue stream that BTC collateral cannot produce**. So ETH strengthens, not weakens, the integrated-issuer case: the issuer can hand the borrower zero-interest dollars *and* skim the collateral's staking yield, a lever unavailable on BTC.

---

## APPENDIX 4 — Integrated-issuer comparison (Task 4)

The Membrane-relevant benchmark: protocols where yielding ETH collateral backs a minted stablecoin. Expressed as **retained bps = gross yield − tolls**.

- **Liquity v2 (BOLD)** `[DOC]` — accepts wstETH + rETH. **Skims 0% of staking yield** — the holder keeps the full ~260 bps net. The only toll is a **borrower-*self-set* interest rate** (the borrower picks it, trading cost against redemption risk) plus a **7-day upfront origination fee** (and again if the rate is changed within 7 days). Liquidation penalty 5%; redistribution tail up to **20% of debt for wstETH/rETH** if the Stability Pool is empty. **Redeemed borrowers incur no loss/fee — may profit** (redeemer's fee accrues to them); redemptions hit the **lowest-rate borrower first**. → *Retained = ~260 − self-set rate. This is the tight-integrated band.*
- **crvUSD (wstETH/sfrxETH markets)** `[DOC]` — **0% skim of staking yield**; collateral sits in the LLAMMA still earning. The toll is a **dynamic, peg-coupled borrow rate** `r = rate0·e^power`, rising when crvUSD < $1, with `sigma` a **DAO-tunable** knob on rate sensitivity. So the rate-variance drag is real but **coupled to peg, not utilization**, and governance-adjustable. → *Retained = ~260 − dynamic rate.*
- **Ethena (stETH leg)** `[DOC]` — **not really a staked-ETH-collateral issuer**: yield comes from delta-neutral funding/basis + RWA, *not* ETH staking; stETH is a minor leg. Plain USDe retains **0 bps** (earns nothing); only sUSDe captures yield, and reward pass-through is **discretionary** (0% currently to the Reserve Fund, 100% to incentives). sUSDe is insulated from negative funding (downside absorbed by Reserve Fund). → *Not comparable as an LST-collateral route; belongs in the structural-tax study instead.*
- **Lybra / Prisma-class** — **dead/moribund; not surveyed** per the "don't survey ghosts" instruction. Flag if a live successor is in scope.

**Finding:** the integrated ETH issuers replicate the BTC study's tight band — **zero skim on the native yield**, with the borrower's cost being a self-selected or peg-coupled rate rather than a stacked series of external tolls. This is the structural argument for the Membrane vault-skim design, *on ETH collateral specifically*: the external loop leaks venue spread + rate-variance drag + exit toll to capture a 23-bps edge, whereas the integrated route hands the holder ~260 bps and prices only the debt.

---

## APPENDIX 5 — Non-ETH wide collaterals (Task 5)

**SOL LST stack** `[DOC]`: jitoSOL **4%** skim (~7.5–8.5% APY incl MEV), mSOL **6%** (~6.8–7.5%), bSOL **5%** (~7.0–7.8%); Sanctum LSTs 0.01–0.10% swap spread, JupSOL 0% commission (subsidized) ~8–9%. **Exit toll far milder than ETH:** instant DEX exit **<25 bps for <5,000 SOL**; delayed unstake **1 epoch (~2–3 days)** at 0.1% fee; instant unstake via Sanctum Reserve ~10 bps (dynamic 0.01–3%), backed by 200k+ SOL depth. Network caps deactivation at **25% of stake/epoch**; depegs limited to **1–3%** in congestion. **SOL's higher base yield + shorter epoch make its toll stack proportionally *tighter* than ETH's.**

**Non-yielding wide collaterals (LINK, UNI, etc.)** — the thesis **confirmed**: their only "yield routes" are (a) supply APY ≈ **0**, (b) covered-call vaults, or (c) LP with IL. Covered calls are **not free carry** — they are impermanent-loss-equivalent `[DOC]`: a 2.5yr ETH covered-call backtest **lost ~25% in coin terms** (−0.25 ETH) and underperformed spot by ~400% `[DOC]`; a SOL covered-call left **~0.30 SOL from 1** (−70%) `[DOC]`. Advertised DOV yields of **15–50% are forward-looking, not realized** `[DOC]`. → **Non-yielding collateral pays the full borrow toll with zero offset**, and the "covered-call yield" offset is negative in coin terms. This is the sharpest collateral for an integrated design to differentiate on: there is *nothing* to skim and *nothing* for the holder to lose by handing custody to a zero-interest issuer.

---

## Data sources & dates

- **Carry series (Appendix 3, MEASURED):** Messari Aave v3 Ethereum subgraph `JCNWRypm…` (WETH market `0x4d5f47…`, USDC market `0x98c23e…`) via user-supplied Graph key; Lido net APR via DefiLlama chart `747c1d2a…`; Morpho `blue-api.morpho.org` (wstETH/WETH `0xb8fc70…` 96.5% LLTV; weETH/WETH `0x37e748…` 94.5% LLTV, series from 2024-09-24 = market creation). Window 2024-07-16→2026-07-15. CSVs + `eth_carry_stats.json` in session scratchpad.
- **Qualitative (Appendices 1,2,4,5):** deep-research pass, 108 extracted claims, 0 refuted. Primary sources include Lido/Rocket Pool/Coinbase docs, Galaxy Research (June-2022 + July-2025 stETH episodes), validatorqueue.com (live queue), Talos & arXiv 2601.14005 (loop economics), Liquity v2 docs, Curve crvUSD docs, Ethena docs, Renzo/ezETH depeg coverage (Apr 2024), Solana LST docs, covered-call backtests.

## Register of estimated / low-confidence cells

1. **Gross-yield 289 bps decomposition** — consensus/EL/MEV split not itemized per-component; used Lido-net ÷ 0.9. `[EST]`
2. **Binance WBETH, Frax sfrxETH, StakeWise skims** — not returned by the research pass. `[LOW — verify]`
3. **weETH/LRT fee bps** — restaking issuer fees not itemized; AVS yield is unrealized/token-denominated by nature. `[EST]`
4. **Master-table exit-toll cells** — calm figures are `[DOC]`; stress figures are episodic maxima (June-2022/July-2025), not amortized expected values — do not sum them into the net row. `[EST framing]`
5. **crvUSD retained bps** — dynamic rate is peg-state-dependent; no 2yr daily crvUSD-rate series was pulled (unlike the Aave/Morpho legs). `[gap — pullable next]`
6. **Membrane's own position** — not modeled here; this study is the *incumbent baseline* the Membrane ETH-collateral case would be argued against. Design-derived Membrane cells belong in the structural-tax memo.
