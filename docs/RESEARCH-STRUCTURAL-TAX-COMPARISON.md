# Structural "Tax" Comparison — Membrane vs Incumbent Lending/Stablecoin Architectures

**Date:** 2026-07-14
**Thesis under test:** Every incumbent lending/stablecoin architecture imposes structural "taxes" on borrowers or holders to protect some other party (suppliers, the DAO treasury, the peg, or regulators). This memo quantifies each tax in bps with live + historical data.
**Protocols:** Membrane (CDT / BTC collateral / tranched credit) · Aave v3 · Spark/Sky · Morpho Blue · Liquity v2 (BOLD) · Ethena (USDe) · GHO (Aave).

## Method & confidence legend

- **Rate data (Task 1)** is computed locally from full 2-year daily series (731 obs) pulled from Messari standardized subgraphs (Aave v3, SparkLend) via the user-supplied Graph key and Morpho's official GraphQL API. The Morpho stats were reproduced independently by a second agent against the same API and agree to two decimals.
- **Mechanics/governance/legal (Tasks 2–4)** come from a fan-out web-research pass with 3-vote adversarial verification. 57 of 60 verified claims survived; the 3 refuted claims all concerned one LitePSM mechanism (corrected below).
- **Confidence tags:** `[MEASURED]` computed from raw data · `[DOC]` verified against primary protocol docs/contracts · `[EST]` estimated, assumption stated · `[LOW]` little/no primary data, general-knowledge estimate — treat as a placeholder to verify.
- **Unflattering findings are not smoothed** — including for Membrane, which is pre-launch and whose cells are therefore *design-derived, not live*.

---

## MASTER TABLE — structural tax by protocol

Cells are bps unless noted. "n/a — not deployed" ≠ "zero"; it means the surface does not exist in that architecture.

| Tax ↓  /  Protocol → | **Membrane (CDT)** | **Aave v3** | **Spark/Sky (USDS)** | **Morpho Blue** | **Liquity v2 (BOLD)** | **Ethena (USDe)** | **GHO** |
|---|---|---|---|---|---|---|---|
| **1. Rate-variance tax** (bps/yr, realized burn cost of a cap @1.5× median, WBTC/USDC-type borrow) | **0** by design `[DOC]` — per-position *fixed-rate* interest segments; no utilization curve | **289** `[MEASURED]` | **93** `[MEASURED]` (but see governance repricing) | **48** `[MEASURED]` | **0** on debt `[DOC]` — borrower sets own fixed rate; variance moves to *redemption* risk instead | **0** as borrow `[DOC]`; but sUSDe *yield* swings 4.1–35% `[DOC]` (holder yield-variance) | **~50–150** `[EST]` gov-set base rate, repriceable |
| **2. Liquidation event cost** (borrower loss as % of debt repaid = penalty × close factor) | **≤ liq. discount** `[DOC]`, tranche-absorbed; no fixed penalty windfall to keeper beyond discount | WBTC **2.5%** `[DOC]` (5% penalty × 50% close; **5%** deep at 100% close); cbBTC **3.75%** (→7.5%) | inherits Aave-fork params `[EST]` | up to **4.4%** `[DOC]` (LIF 4.384% at 86% LLTV, up-to-100% close) | ~0% on *redemption*; Stability-Pool liq. ≈ **10%** `[DOC]` | as collateral: sUSDe **~4%** on Aave `[EST]`; USDe itself no user-liquidation | ~5–8% `[EST]` (Aave-style, collateral-dependent) |
| **3. Redemption / exit-risk tax** | Payment-ordered redemption + PSM inventory `[DOC, design]` — floats beyond inventory | PSM-less; exit = sell on market `[DOC]` | **0 bps** at par via LitePSM, but **governance-revocable** `[DOC]` | n/a (not a stablecoin) | **≥50 bps** hard floor, rises with volume; hits *lowest-rate borrowers first* `[DOC]` | **par gated to KYC'd non-US minters only** `[DOC]`; retail exits at market (hit **$0.65** on Binance, Oct-2025) | **fee + freezable** GSM, capacity-capped, auto-freezes on depeg `[DOC]` |
| **4. Freeze-exposure tax** (freezable-backing ratio) | **low** if BTC-backed `[EST, design]`; = PSM USDC inventory share | **~100%** for USDC positions `[DOC]` | **~78%** `[DOC]` (40% RWA + 38% USDC) | = whatever the market's loan asset is (USDC ⇒ ~100%) `[DOC]` | **~0%** `[DOC]` — ETH/wstETH/rETH only | **~40–80%** `[EST]` — issuer-freezable stablecoin/RWA legs (unbounded across custodians); perp legs only ~11% | **~10–40%** `[EST]` — crypto-backed + capped GSM stablecoin legs |
| **5. Governance-attention tax** (how much borrower terms are administratively repriced) | **frozen-core / autonomous** target `[design]` | **HIGH** `[DOC]` — slope, RF, LTV, caps all repriced; risk-vendor asymmetry | **HIGHEST** `[DOC]` — rate *is* a governance variable | **NONE on rates** `[DOC]` — IRM immutable; risk lives in curator/market choice | **LOW** `[DOC]` — immutable core, no rate governance | **HIGH** `[DOC]` — Risk Committee sets custodian/exchange/collateral roster; mix shifted perp→stablecoin | HIGH `[DOC]` — rate, caps, freeze all DAO-set |

**One-line reading of the table:** the taxes don't disappear across architectures — they *relocate*. Aave/Spark/GHO concentrate the tax on **borrowers via rate variance + governance repricing**; Morpho pushes it into **immutable mechanical spikes** (lower, but un-appealable); Liquity moves it to a **redemption tax on the cheapest borrowers** and near-zero freeze exposure; USDC-backed everything carries a **~100% freeze surface**; BOLD is the freeze-exposure floor (~0%) but pays for it with redemption churn. Membrane's design bet is to zero out rows 1–2 (fixed-rate, tranche-absorbed liquidation) and minimize row 4 (BTC not USDC backing), accepting a **redemption-ordering + junior-tranche subordination** tax instead — but this is unproven because it is not deployed.

---

## APPENDIX 1 — Rate-variance tax (MEASURED)

**Series:** daily variable borrow APR, 2024-07-14 → 2026-07-14 (731 obs; Spark 730, one missing day 2024-10-17, not interpolated). Aave v3 Ethereum USDC (`marketDailySnapshots`, Messari subgraph `JCNWRypm…`); SparkLend USDC (Messari subgraph `GbKdmBe4…`); Morpho Blue market `0x3a85e6…fee49` (WBTC collateral / USDC loan, 86% LLTV, largest such market at ~$104M borrowed / ~$195M collateral) via `blue-api.morpho.org`.

| Metric | Aave v3 USDC | Spark USDC | Morpho WBTC/USDC |
|---|---|---|---|
| Median APR | 5.43% | 5.14% | 4.65% |
| Mean APR | 8.77% | 6.37% | 5.43% |
| Mean − median (spike-driven excess) | **+334 bps** | +122 bps | +79 bps |
| Stdev of rate level | 10.27 pp | 3.90 pp | 2.61 pp |
| Realized ann. vol (stdev daily Δ ×√365) | 130.5 pp | 61.3 pp | 44.1 pp |
| Max single-day APR | 63.6% (2024-11-11) | 26.9% | 32.0% (2024-12-19) |
| Max 30-day spike above median | +58.1 pp | +21.7 pp | +27.4 pp |
| Worst 30-day *average* APR | 40.9% | 16.2% | 11.5% |
| % days > 2× median | **17.8%** | 11.8% | 6.2% |
| **Cap burn cost @1.5× median (bps/yr)** | **289** | **93** | **48** |

**Cap-pricing model (stated as required):** the cap-cost figure is a **backward-looking realized/actuarial payoff**, `mean( max(APR − 1.5×median, 0) )` over the 731 daily observations, expressed in bps/yr. It is *not* a risk-neutral option price — a proper option would carry a volatility premium above this and cost **more**. It also ignores behavioral feedback (a live cap would change borrower/supplier behavior). It is the honest defensible number given no traded market for DeFi rate caps exists. `[EST — model assumption]`

**Sampling caveat (makes every number a floor):** these are daily point-in-time snapshots; intraday spikes between snapshots are under-sampled. The true variance tax is **≥** what is shown. The independent Morpho recompute found the same median/mean/max to two decimals, so the Morpho figures are the most trustworthy.

**Honest note on the Nov–Dec 2024 cluster:** all three venues show a large spike cluster in mid-to-late Nov 2024 (Aave USDC hit 62% on 2024-11-11 and held 37–48% for a week). This is a real utilization/liquidity-crunch event, but it dominates the tail stats — Aave's 289 bps and 130 pp vol are *heavily* driven by that fortnight. Excluding it, Aave's cap cost would fall toward Spark's range. I am leaving it **in** because it is exactly the tail a borrower buys protection against.

### Spark governance rate-change ledger (Task 1 sub-ask: "administratively repriced" vs "mechanically stable")

SparkLend's stablecoin borrow rate is **set by Sky governance and is explicitly independent of pool utilization** `[DOC]` — Sky mints USDS into Spark via a Direct Deposit Module up to a debt ceiling, which is what flattens the rate. So Spark's low *measured* volatility (93 bps) is **administratively produced, not mechanically stable**: the rate doesn't spike because a committee holds it, not because a curve dampens it. Documented governance-driven moves:

| Date | Variable | Old → New | Rationale | Class |
|---|---|---|---|---|
| 2025 (Jan) | Sky Savings Rate | 12.5% → 8.75% | monetary tightening | administrative |
| 2025 (Q1) | SSR | 8.75% → 6.5% | " | administrative |
| 2025 (Mar) | SSR | 6.5% → 4.5% | " | administrative |
| ongoing | SparkLend borrow = SSR + gov spread | e.g. 4.5% SSR → 5.5% borrow (100 bps spread) | protocol margin | administrative |

**Finding:** an 800 bps SSR swing in ~3 months, entirely by vote. Spark borrowers get predictability, but the price is that a committee can reprice them at will; the volatility didn't vanish, it moved from the market to the governance calendar. (Source note: the cleanest write-up of the spread mechanic is Alea Research, which discloses it is *commissioned by Spark* — discount favorable framing accordingly. No dated **WBTC/cbBTC-specific** Spark borrow-rate change log was found; the SSR trajectory is the proxy.)

**Morpho contrast `[DOC]`:** the AdaptiveCurveIRM targets 90% utilization; its address is **immutable** — neither governance nor the market creator can change the rate model. So Morpho has a **zero** administrative-repricing channel: rate variance is 100% mechanical (curve steepness ×4 per 90→100% utilization move; target rate doubles in ~5 days at 100% util). Lowest measured tax *and* no governance hand — but also no appeal when the curve spikes.

**Aave contrast `[DOC]`:** Aave is *both* mechanical (kinked two-slope curve; an 80→90% util move can jump the rate 4%→30%+) *and* administratively repriced — e.g. Nov 2022 emergency USDT change (optimal util 90→80%, slope2 60→75%), and a Nov 2024 proposal to raise slope1 to 9.5% across all stablecoins **explicitly to increase protocol revenue**. Worst of both worlds for the borrower.

---

## APPENDIX 2 — Exit-guarantee tiering (Task 2)

### Sky LitePSM (USDS/DAI ↔ USDC) `[DOC]` — **with correction**

⚠️ **Corrected finding (3 refuted claims):** the `buf` parameter (raised 200M→400M in the Sept 2024 Phase-3 migration) is **not** an "idle USDC exit buffer." `buf` is **pre-minted DAI** on the *entry* (USDC→DAI) side. **DAI→USDC par exits draw on the separate "Pocket" contract's USDC balance**, which is held at Coinbase custody **earning yield** and is multi-billion, not 400M. So the instant par-exit capacity is far larger than the buffer figure and is *deployed to yield*, not idle.

| Tier | Capacity | Detail |
|---|---|---|
| **Instant par** | Full Pocket USDC balance (multi-$B) | 0% tin/tout as of Phase 3; two-class fees (whitelisted `*NoFee` vs public) |
| **Latent par** | DC-IAM line 10B DAI, gap 400M / 12h ttl | mint side refills 400M per 12h window; keeper `fill`/`trim`/`chug` permissionless |
| **Beyond capacity** | hard revert, no queue, no slippage protection | **governance can set tin/tout = uint256.max mid-block to halt either direction** — par guarantee is revocable |

**March 2023 depeg (USDC → $0.87):** Maker held ~$2.4B USDC (~5% of USDC supply), ~all in the PSM. The zero-fee PSM acted as an **unlimited par exit for the *depegged* asset** — holders dumped ~$2B more USDC into Maker, minting DAI, socializing USDC risk onto DAI holders. Governance went to **emergency mode: added a 1% PSM fee (tin 0→1%), cut USDC-collateral debt limits, bypassed the GSM timelock.** So the "instant par" guarantee was *administratively repriced during the exact stress it exists for*. `[DOC]`

### GHO — GSM + sGHO `[DOC]`

| Tier | Capacity | Detail |
|---|---|---|
| **Instant par** | Per-token **exposure cap** (gov-set), not % of supply | GSM converts GHO↔USDC/USDT at fixed 1:1; **non-zero fee** to Aave DAO treasury on both sides |
| **sGHO** | atomic, no cooldown | but par bounded by downstream GSM capacity + DEX liquidity (LlamaRisk flags peg risk on mass exit); yield is a **DAO-subsidized ASR**, not organic |
| **Beyond / stress** | **auto-freeze** | `OracleSwapFreezer` freezes GSM swaps when Chainlink price breaches bounds — **par exit mechanically shuts during a depeg**; "Last Resort Liquidations" let the DAO dispose of backing over holder redemption |

**Finding:** GHO's par exit is capped, fee-bearing, and self-closing precisely when holders most need it. Structurally the least holder-favorable exit of the three.

### Liquity v2 (BOLD) `[DOC]`

| Tier | Capacity | Detail |
|---|---|---|
| **Instant par** | Up to total redeemable Trove debt | any holder swaps 1 BOLD → $1 collateral (minus fee); hard $1 floor claim |
| **Fee** | **≥ 0.5% floor** + base rate (6h half-life decay, spikes ∝ redeemed/supply, α=1) | so instant par costs holders **≥50 bps** |
| **Who pays** | **lowest-interest-rate Troves first**, ascending | split across ETH/wstETH/rETH by "outside" debt (branch debt − Stability Pool) |
| **Borrower impact** | forced deleveraging, **not a penalty** | debt repaid at par; redemption-fee share of collateral *stays with the borrower* — cost is loss of collateral exposure, not a haircut |

**Finding:** BOLD's exit tax is explicit and falls on borrowers who chose to pay low rates — it's a *self-selected* tax (raise your rate to buy redemption protection). Cleanest mechanical design, but redemption churn is a live cost borrowers must actively manage.

---

## APPENDIX 3 — Liquidation tax & governance capture (Task 3)

### Governance history — proposals touching liquidation penalties / thresholds / LTVs on BTC collateral

| Date | Venue | Proposal | Direction | Outcome | Opposition |
|---|---|---|---|---|---|
| 2021-09-24 | Aave v2 | Prop 38 (Gauntlet: Cannon/Fu) — WBTC liq bonus **9% → 7.5%** (+ 10 other assets) | **REDUCE penalty** | **Passed unanimously** 425,211–0 | **None** — risk vendor *proposed* the cut; prior round saved ~$100k on ~$7M liquidations, no new insolvencies |
| 2024-09-19 | Aave v3 (all) | Chaos Labs — WBTC **LT 78→76%, LTV 73→71%** (ETH); harsher on Arb/Opt (LTV 73→68%); **RF 20→40%**; borrow cap 28k→3k WBTC | **TIGHTEN borrower** | merged/closed 2024-10-24 | **None recorded** in thread |
| 2026-02-08 | Aave v3 Polygon | Chaos Labs — WBTC liq bonus **6.5% → 8.5%** | **RAISE penalty** | proposed (Direct-to-AIP) | **None** — LlamaRisk *endorsed* 2026-02-11 |
| 2026-02 | Aave v3 Polygon | EURS reserve factor **50% → 99%** (deprecate market) | confiscatory | proposed | none — 2nd vendor endorsed |

**Findings — the governance asymmetry is real but not absolute:**
1. **Counterexample to the thesis:** in 2021 the risk vendor (Gauntlet) itself *lowered* the WBTC penalty, unanimously, with a quantified borrower saving. Governance does not *always* block borrower-friendly changes.
2. **But the modern pattern is one-directional:** every 2024–2026 BTC-collateral change found *tightens* the borrower — lower LTV/LT, higher liquidation bonus, higher reserve factor, slashed caps — and faces **zero recorded opposition**, often with a second risk vendor endorsing. Risk-reducing (borrower-costly) changes sail through; borrower-friendly ones are rare.
3. **The stated rationale for tightening WBTC was off-chain counterparty risk** (BitGo/BiT Global/Justin Sun custody), not on-chain loss data — borrowers bore the cost of a *custodian* judgment. The same proposal **doubled the reserve factor to divert more borrower interest to the DAO treasury.**

### Current liquidation params — LIVE on-chain read (2026-07-15)

Read directly from subgraphs (Aave, via Graph key) and contract calls (Compound Comet `getAssetInfoByAddress`; Morpho GraphQL). The user's formula `penalty × LTV × close factor` gives cost as a fraction of position; `penalty × close` gives it as a fraction of debt repaid.

| Venue + asset | Max LTV | Liq. threshold | Penalty | Close factor | Reserve factor | Loss/event (% debt) | Loss/event (% collat @maxLTV) |
|---|---|---|---|---|---|---|---|
| Aave v3 Eth **WBTC** | 73% | 78% | **5%** | 50% (100% if HF<0.95) | 50% | 2.5% (→5% deep) | 1.83% (→3.65%) |
| Aave v3 Eth **cbBTC** | 73% | 78% | **7.5%** | 50% (100% deep) | 50% | 3.75% (→7.5%) | 2.74% (→5.48%) |
| Aave v3 Base **cbBTC** | 73% | 78% | **7.5%** | 50% (100% deep) | 50% | 3.75% (→7.5%) | 2.74% (→5.48%) |
| Compound v3 Eth (USDC) **WBTC** | 80% | 85% | **10%** (LF 0.90) | **100%** (full `absorb`) | n/a | **10%** | **8.0%** |
| Compound v3 Eth (USDC) **cbBTC** | 80% | 85% | **10%** | 100% (full) | n/a | 10% | 8.0% |
| Compound v3 Base (USDC) **cbBTC** | 80% | 85% | **5%** (LF 0.95) | 100% (full) | n/a | 5% | 4.0% |
| Morpho Eth **WBTC/USDC** (86% LLTV) | 86% | 86% | **4.384%** (LIF) | up to 100% | 0% | up to 4.38% | up to 3.77% |
| Liquity v2 (SP liq.) | ~90.9% | 110% MCR | ~10% `[DOC]` | 100% | n/a | ~10% | ~9.1% |

**All BTC cells are now `[DOC]`/on-chain** (block ~25.5M Eth, ~48.7M Base). Notes:
- **This corrects my earlier estimate:** Aave v3 Eth WBTC penalty is **5%, not ~10%** — the placeholder was wrong. cbBTC carries the higher 7.5%.
- **Compound is the harshest BTC venue:** 10% penalty **× full-account liquidation** (no 50% close-factor mercy) → a 10%-of-debt hit in one shot on Ethereum, plus a further 60% storefront discount to the liquidator on `buyCollateral`. Base cbBTC is milder at 5%.
- Aave close factor is protocol-level (50%, →100% when HF<0.95), not per-asset. Compound and Morpho liquidate up to the full position in one call.
- Morpho's 4.384% is computed from the published LIF formula `min(1.15, 1/(0.3·LLTV+0.7))` at LLTV=0.86 (the API exposes no LIF field to scrape). Market `fee` (RF analogue) is a live 0% but curator-settable.
- **Governance-state check:** the Sept-2024 Chaos Labs proposal to cut Aave WBTC to **LTV 71% / LT 76%** is **NOT reflected on-chain** — current live state is **73% / 78%**. Either it did not pass or was reverted. The reserve-factor doubling (20→40%) is also not visible (current RF 50%, a different baseline than the 20% the proposal cited). Treat that 2024 proposal as *proposed, not enacted* pending a vote-history check.

---

## APPENDIX 4 — Censorship / freeze exposure (Task 4)

### Freezable-backing ratio (share of backing an issuer/custodian can freeze or seize)

| Asset | Freezable ratio | Composition | Blast radius | Confidence |
|---|---|---|---|---|
| **USDC-collateralized Aave position** | **~100%** | USDC reserve ~80% Circle Reserve Fund (BlackRock/BNY Mellon) + ~20% GSIB deposits — all US-jurisdiction | **Per-address** freeze (Circle `Blacklistable`), but reserve itself 100% within US reach; Circle **cannot burn**, only freeze | `[DOC]` |
| **USDS/DAI** | **~78%** | ~40% RWA T-bills + ~38% USDC (PSM); ~22% on-chain crypto | USDC-PSM leg = one large seizable pool; RWA via off-chain trustees; crypto 22% verifiable/non-freezable | `[DOC]` |
| **GHO** | **~10–40%** | crypto over-collateralization (Aave) + capped GSM USDC/USDT legs | bounded — GSM legs are exposure-capped; bulk is crypto | `[EST]` |
| **USDe (Ethena)** | **~40–80%** | ~11% CEX perp margin + majority stablecoin buffer / stablecoin-denominated DeFi lending / RWA wrappers | **the stablecoin legs are the freeze vector, and they're UNbounded** — issuer freeze (Circle/Tether) hits every Ethena wallet at once regardless of custodian diversification | `[EST — see Appendix 6]` |
| **BOLD (Liquity v2)** | **~0%** | ETH / wstETH / rETH only | essentially nothing an issuer can freeze; LST governance is the only residual centralization | `[DOC]` |
| **Membrane CDT** | **low, = PSM USDC inventory share** | BTC collateral + tranche capital; freezable only to the extent the Transmuter/PSM holds USDC as swap inventory | bounded to inventory, not whole reserve | `[EST — design-derived, pre-launch]` |

### Realized freeze activity (this is not hypothetical) `[DOC]`

- **Tether:** blacklisted **7,200+ addresses / $3.29B** (2023–2025); 2025 alone 4,163 addresses / $1.26B, of which **55.6% ($698M) was destroyed** via `destroyBlackFunds` (permanent burn); only 3.6% of addresses ever unfrozen. April 2026: froze ~$344M in Iranian USDT with OFAC. T3 unit cumulative $450M.
- **Circle:** ~$110M across <500 USDC addresses total — **~30× less** than Tether, and **freeze-only (cannot destroy)**.
- **Asymmetry matters for the master table:** USDT-backed exposure carries *seizure* (burn) risk; USDC-backed exposure carries *freeze* (immobilize) risk. Both are ~100% reachable; the difference is whether your tokens can be zeroed.

### Post-GENIUS Act obligations `[DOC]`

- GENIUS Act (signed 2025): a permitted payment stablecoin issuer (PPSI) may issue **only if it can comply with "lawful orders" to seize, freeze, burn, or prevent transfer** — freeze capability is a **statutory precondition**, not a policy choice.
- Joint **FinCEN/OFAC proposed rule** (docket FINCEN-2026-0100), **published 2026-04-10, comments closed 2026-06-09** — requires technical capability to block/freeze/reject transactions + OFAC blocking + 10-day reporting + 10-yr records. **Still PROPOSED as of 2026-07-14; final rule expected later in 2026.** Secondary-market P2P/DEX monitoring is explicitly *carved out*, but the freeze/burn capability still reaches any address holding the token.
- **Foreign issuers (USDT):** not automatically in PPSI scope absent a US issuance entity — handled via equivalence/reciprocity.

**Implication for the thesis:** any protocol whose backing includes regulated USD stablecoins or their wrappers inherits a **legally-mandated** freeze surface. This is the tax BOLD (~0%) and a BTC-backed Membrane (low) structurally avoid, and that USDC-collateralized Aave/USDS/GHO cannot.

### Scatter data (freezable-ratio vs circulating supply)

Supply figures `[EST — approximate mid-2026, verify before charting]`:

| Asset | Freezable ratio | Circ. supply (approx) |
|---|---|---|
| USDC (as backing) | ~100% | ~$60–75B `[LOW]` |
| USDT | ~100% (74% US Treasuries + seizable) | ~$183B `[DOC-ish]` |
| USDS/DAI | ~78% | ~$7–9B `[LOW]` |
| GHO | ~10–40% | ~$0.2–0.3B `[LOW]` |
| USDe | ~60–90% | ~$5–6B `[LOW]` |
| BOLD | ~0% | ~$0.2B `[LOW]` |
| CDT (Membrane) | low | pre-launch |

The visual takeaway: the largest-supply assets (USDT, USDC, USDS) cluster in the **high-freezable** band; the low-freezable assets (BOLD, and a BTC-backed CDT) are small and new. Membrane's competitive claim is to occupy the empty **low-freeze / scalable** quadrant.

---

## APPENDIX 5 — Non-USD credit demand (Task 5, lower priority)

**On-chain non-USD lending is tiny and structurally taxed harder than USD.** `[DOC]`

- **EURC on Aave v3 Base:** ~$9.4M supplied / ~$5.0M borrowed, ~54% util, borrow ~4.5% (30-day avg 3.1% — recent upward variance). `[DOC]`
- **Extreme rate variance from thin caps:** EURC on Aave v3 **Ethereum** spiked to ~20% and fell below 8% **within ~5 hours** (Dec 2025) — small net borrows push a tightly-capped market past the kink. The rate-variance tax is *structurally worse* for non-USD stables on the same venues. `[DOC]`
- **Aggregate euro-stablecoin market cap ~$540M** (Dec 2025) — a rounding error vs USD (>99% of stablecoin value is USD-pegged per Treasury). `[DOC]`
- **Segmentation:** EURC lacks a native CCTP burn-and-mint bridge; €10k cross-chain hops cost 22–49 bps, killing rate arbitrage and keeping euro markets fragmented. Observed EURC yields were largely **incentive-driven** (Jupiter Lend 2-mo program >7%), not organic. `[DOC]`
- **Venues are shrinking non-USD supply:** Aave moved to **deprecate EURS** (reserve factor 50→99%), and a 477K EURS position could only be cleared in **1,814 micro-liquidations averaging $263** — non-USD markets too illiquid for orderly liquidation. `[DOC]`
- **Unmet demand is for USD exposure, not non-USD:** Argentina — official/parallel peso gap ~7% created 3–4%/trade stablecoin arbitrage; Ripio +40% WoW stablecoin-to-peso sales after Oct-2025 capital controls; ~62% of Argentine exchange volume is stablecoins. Turkey ~$190B lira crypto volume (2024). **But the demand is explicitly for "cheaper dollars"** — USD-pegged tokens — *not* non-USD stables. `[DOC]`

**Finding for Membrane:** the Task-5 evidence is a **caution, not an opportunity** — emerging-market demand is for dollar proxies, and on-chain non-USD credit is both tiny and penalized by thin-liquidity rate spikes. A non-USD CDT variant would inherit the worst rate-variance tax of any cell in this study.

---

## APPENDIX 6 — Ethena / USDe (the previously-thin column)

USDe is a **synthetic-dollar / delta-neutral basis product**, not a CDP or a borrow venue — so several tax rows are structurally 0 or n/a, and the interesting exposure is concentrated in exit + freeze.

- **Rate-variance tax = 0** (no borrow curve). But the *holder* bears **yield-variance** on sUSDe: all-time range ~4.1% (Aug-2024 funding inversion) to ~35.2% (Q1-2024 peak); mostly 5–15% through 2025–26, compressing to ~4–9% by mid-2026. `[DOC/SECONDARY]` Categorize as a holder yield risk, *not* a borrower rate tax.
- **Liquidation:** USDe/sUSDe carry no user-liquidation of their own. As *collateral*, sUSDe on Aave v3 (stablecoin E-Mode) is ~90% LTV / 92% LT / **~4% penalty**; on Morpho ~91.5% LLTV. `[EST — aggregator-sourced; the on-chain pass covered BTC, not sUSDe]`
- **Exit / redemption:** par redemption is **contractually available only to KYC/KYB-whitelisted non-US "Mint Users"** on an allowlist controlled by the Ethena multisig; ~10 bps mint/redeem fee. **Everyone else exits at secondary-market price** — there is no retail par-redemption right. sUSDe→USDe cooldown moved (Mar-2026) from a fixed 7 days to a **dynamic 1–7 days** keyed to liquid-reserve share. Stress precedent: **Oct 10–11 2025** liquidation cascade drove USDe to **$0.65 on Binance for ~90 min** (venue-specific; market-wide low ~$0.97); supply then contracted from a ~$14B peak to ~$5.9B by Mar-2026. So the retail "redemption tax" under stress = secondary-market slippage (worst observed ~35% on one venue), not a fixed fee. `[DOC]`
- **Freeze exposure — the reframe (`[EST]`, structural argument `[DOC]`):** the classic "short-perp legs on CEXs are the risk" view is **outdated** — perp margin is only **~11%** of backing (bounded across Binance/Bybit/OKX/Deribit/Hyperliquid, no single dominant venue). The backing has rotated into **stablecoin buffers + stablecoin-denominated DeFi lending + RWA wrappers**, and *those* are **issuer-freezable at the wallet level by Circle/Tether**. That freeze right lives at the stablecoin-issuer layer, so Ethena's six-custodian diversification (Copper/Ceffu/Cobo/Fireblocks/Anchorage/Kraken) gives **zero protection** — one Circle/Tether action hits every Ethena USDC/USDT wallet simultaneously. **Directly issuer-freezable ≈ 40–80% of backing**; the wide band is a genuine evidence gap (Ethena's own dashboard categorizes "DeFi lending 47.7%" vs "liquid stablecoins 52.7%" and I could not resolve whether "DeFi lending" is itself stablecoin-denominated — that one fact swings the ratio ~30–40 pp). Blast radius is therefore **unbounded** for the stablecoin slice, bounded for the perp (~11%) and custodied-crypto slices.
- **GENIUS Act:** USDe is **offshore-issued and characterized as a yield derivative, not a payment stablecoin**, and bars US persons from direct minting — so it likely sits **outside** direct US PPSI freeze/seizure obligations *today*. That exemption is a policy-discretion variable (depends on a Treasury "comparable-regime" determination for Ethena's domicile and on USDe not being reclassified as a payment stablecoin). Ethena's *US-compliant* vehicle is the separate **USDtb** (>90% BlackRock BUIDL, via OCC-chartered Anchorage), not USDe. The specific "Ethena BVI/GmbH" restructuring claim could **not** be confirmed from a primary filing — treat as unverified. `[DOC/SECONDARY]`
- **Governance-attention:** HIGH — an ENA-elected 3-member Risk Committee (6-month terms) has discretion over approved exchanges, custodians, collateral types, and reserve sizing, via a 7-day forum + vote process. The perp→stablecoin backing rotation is itself proof the mix is actively managed, not mechanically fixed. `[DOC]`

**Residual gaps (see register):** a single-date primary (crypto/stablecoin/RWA) reserve breakdown was geo-blocked at fetch time; resolve via Dune `@ethena_labs` or the Harris & Trotter attestation PDF. sUSDe on-chain liquidation params were not live-read.

---

## Data sources & dates

- **Rate series (Task 1):** Messari standardized subgraphs on The Graph decentralized network — Aave v3 Ethereum `JCNWRypm7FYwV8fx5HhzZPSFaMxgkPuw4TnR3Gpi81zk` (market `0x98c23e…`), SparkLend `GbKdmBe4ycCYCQLQSjqGg6UHYoYfbyJyq5WrG35pv1si` (market `0x377c3b…`); Morpho official GraphQL `blue-api.morpho.org` / `api.morpho.org` (market `0x3a85e6…fee49`). Window 2024-07-14→2026-07-14. Local CSVs + `stats.json` in session scratchpad.
- **Mechanics (Task 2):** `developers.sky.money/guides/psm/litepsm/` + `github.com/sky-ecosystem/dss-lite-psm`; Sky forum Phase-3 proposal (`forum.skyeco.com/t/…/25183`, 2024-09-20); Aave GHO GSM docs; Liquity v2 docs; March-2023 depeg post-mortems.
- **Governance (Task 3):** Aave governance forum (Prop 38 2021; Chaos Labs WBTC ARFC 2024-09; Polygon WBTC/EURS 2026-02); Morpho IRM docs `docs.morpho.org/learn/concepts/irm/`.
- **Liquidation params (Task 3, live 2026-07-15):** Messari Aave v3 Ethereum subgraph `JCNWRypm…` + Base `D7mapexM…`; Compound Comet contracts `0xc3d688B6…` (Eth USDC) / `0xb125E668…` (Base USDC) via `getAssetInfoByAddress`; Morpho `blue-api.morpho.org`.
- **Ethena/USDe (Appendix 6):** `docs.ethena.fi` (OES, mint/redeem, Risk Committee); Ethena transparency dashboard via secondary reporting (AMBCrypto, stablecoininsider, CoinDesk Oct-2025 depeg); Anchorage/Kraken/Ceffu/Cobo custody releases; DeFiLlama sUSDe yield series.
- **Legal (Task 4):** Federal Register 2026-04-10 (FINCEN-2026-0100); Treasury GENIUS Act materials; issuer attestations (Circle/Deloitte, Tether/BDO); on-chain freeze trackers.
- **Non-USD (Task 5):** Aavescan EURC (Base/Ethereum); Blockworks euro-stablecoin coverage (Dec 2025); Argentina/Turkey adoption reporting (Oct 2025).

## Register of estimated / low-confidence cells (verify before external use)

1. **Rate-cap burn cost** — backward-looking actuarial, not option price; true cost higher. `[EST model]`
2. ~~Aave/Compound WBTC/cbBTC liquidation params~~ — **RESOLVED** by live on-chain read (Appendix 3); Aave WBTC penalty corrected 10%→**5%**.
3. **USDe reserve breakdown** — column now `[DOC]`-grade except the freeze *ratio* (40–80% band): the "DeFi lending 47.7% vs liquid stablecoins 52.7%" categorization is unresolved and swings the ratio ~30–40 pp. sUSDe on-chain liquidation params not live-read (~4% is aggregator-sourced). "Ethena BVI/GmbH" restructuring unverified. `[EST]`
4. **GHO freezable ratio (10–40%)** — reasoned from crypto-backing + capped GSM legs, not a reserve breakdown. `[EST]`
5. **All circulating-supply figures in the scatter** — approximate mid-2026. `[LOW]`
6. **Entire Membrane column** — design-derived, **pre-launch, not live.** Rows 1–2 assume the fixed-rate/tranche-absorbed design ships as specified; row 4 assumes BTC (not USDC) dominates backing. `[EST design]`
7. ~~Morpho "largest WBTC/USDC market"~~ — **CONFIRMED**: market `0x3a85e6…` is $115.3M supplied / $103.9M borrowed; next-largest WBTC/USDC market is $1.6M/$1.4M. Not close.
8. **Spark WBTC/cbBTC-specific rate log** — not found; SSR trajectory used as proxy for "administratively repriced." `[gap]`
9. **Aave Sept-2024 WBTC tightening (LTV 71%/LT 76%, RF 40%)** — **proposed, not enacted**: current on-chain state is 73%/78%, RF 50%. Confirm against Aave vote history before citing as a live parameter. `[verify]`
