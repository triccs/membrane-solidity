# Recall Coverage Dataset — results, release 0.1.0-offline

Built 2026-10-04T16:06:26.000Z (argument) by `research/recall-dataset/src/replay/build.ts` from offline sources only: Wamia `f54a161e` (E4), membrane-app `28c674d1` (E1 census), kaskad `ae1a3e57`. Code basis: master `32056e97`; carry lines add the Carry `236cdf97` return leg (not one system on any branch yet). Spec: `docs/RESEARCH-RECALL-COVERAGE-DATASET.md`. Every number below is recomputed from the written rows by `src/replay/results.ts`.

## In short

- **E4, incumbent:** the market's own oracle liquidated 20 PT-reUSD loopers (LTV 0.894–0.910 at t0); they lost $939.6K to the liquidation incentive on $35.91M repaid.
- **E4, Membrane at the same LTV:** the oracle fell at most 2.68% on EV-4. At the 96% no-delay line 0 of the 149 counterparts breach (EV-4 and EV-4s). At the lower lines (EV-4): no_delay 0.88: 30/149 infeasible, 42 breach; delayed_w04 0.86: 68/149 infeasible, 22 breach; delayed_w04 0.9: 13/149 infeasible, 24 breach; delayed_w95 0.4: 146/149 infeasible, 0 breach.
- **E4, Membrane at the same buffer (incumbent oracle, 1x):** 534 replays call; recall alone cures 480 of them even when the external venue pays nothing (the DV's 2.5% USDC idle covers the dip), and 534/534 when it pays. Of the 54 that do not cure on the worst side, 24 sell (X $1693 ($1636–$1827)) and 30 are stuck in the monotone-check lock band (OQ-12: the sale reverts, nothing is sold).
- **Oracles:** fixed_curve never calls a liquidation (it only rises as τ decays); ESA max 15%/yr turns the PT unpriceable 41 min into EV-4, which halts liquidation; ESA 25%/50% stay within 1.91% of the incumbent oracle on EV-4.
- **Autonomous class (M = 40%):** 3 of 149 loopers are feasible at the same LTV; at the same buffer 143 are feasible and 10 breach.
- **Master vs carry:** master charges the 1% usage fee on every converted dollar of recall; carry charges 0 and so delivers ~1% more CDT, which on the worst side cures 6 more of 1041 call-replays (master 840, carry 846). Both run master's liquidation lanes and 1-day ban; carry keeps the venue pointer after a ban.
- **Serve order at 10x (venue pays nothing):** subject first cures 1041/1041 call-replays; at the median 0/1041; last 0/1041.
- **E1:** the spec mechanism closes $28.64M where the census closes $54.16M (Δ −$25.52M); 22 rows locked by the monotone check (OQ-12) account for −$26.44M of it.
- **Nothing passes the clean-story test offline:** Material needs data the offline sources do not have (calm gap, SALR). Every tested cell is `incomplete`.

## What the dataset contains

| table | rows | files |
| --- | --- | --- |
| events | 5 | `events.csv`, `events.jsonl` |
| venues | 19 | `venues.csv`, `venues.jsonl` |
| venue_state | 78 | `venue_state.csv`, `venue_state.jsonl` |
| transmuter_state | 1 | `transmuter_state.csv`, `transmuter_state.jsonl` |
| oracle_paths | 50414 | `oracle_paths.csv.gz`, `oracle_paths.jsonl.gz` |
| positions | 2499 | `positions.csv`, `positions.jsonl` |
| replays | 130366 | `replays.csv.gz`, `replays.jsonl.gz` |
| hypotheses | 11783 | `hypotheses.csv.gz`, `hypotheses.jsonl.gz` |

- **E4 positions:** 149 Morpho PT-reUSD-10DEC2026 loopers (debt ≥ $1,000) at block 25,829,822, in 15 clusters (sources/clusters.ts); 44 smaller or non-loop positions excluded.
- **E4 replays:** 298 incumbent rows (each looper on EV-4 and EV-4s) and 125368 Membrane rows (117426 replays + 7942 infeasible rows) in 7082 cells; 14667 ran the engine, 102759 never breach on their oracle path and carry the no-call outcome.
- **E1 replays:** 4700 rows: every census account (2350) under mechanism = spec and = census_compat.
- **Grid:** `release` (316 cell specs; blocks in MANIFEST.json `grid`). Every written cell holds all of its replays (cluster members × k_first ∈ {12, 60, 600} s, k_exp = 3,600 s); whole cells outside the blocks are not written. `--grid=full` runs the factorial.
- **Wallets:** salted hashes only (salt source `dev` — NOT publishable: set RCD_SALT and rebuild).

## E4 (Morpho PT-reUSD oracle dip, Aug 25 2026): EV-4 real path and EV-4s synthetic repricing

The incumbent-oracle model (min(900 s Pendle TWAP, 1 − 6%·τ)) reproduces Wamia's observed oracle at all 76 on-grid points to 7.0e-16 relative. EV-4 data end at t0 + 51 min (3.6% of the window); after that the Pendle state is held (bound_worst).

### Incumbent: Morpho Blue, LLTV 91.5%

- **Observed (mainnet, Wamia reconciliation):** 20 borrowers liquidated; $35.91M repaid (USDC $35.19M, USDT $718.3K). Borrower cost at the oracle = repaid × (LIF − 1) = **$939.6K** (LIF 1.026167, no bad debt).
- **Rule (full close at the first tick with HF < 1) on the real oracle path:** liquidates the same 20 borrowers (0 rule-only, 0 observed-only) and repays $37.35M, an upper bound (USDC 99.2% of the rule amount was actually repaid, USDT 38.1%).
- **EV-4 incumbent rows (loopers):** 20 liquidated, $37.35M repaid, $977.4K incentive cost, $0 bad debt.
- **EV-4s incumbent rows (loopers):** 20 liquidated, $37.35M repaid, $977.4K incentive cost, $0 bad debt.

### Exposed slice X and cures (incumbent oracle, master, baseline, 1x)

X is collateral **sold** (code form, spec §4.3), in dollars; `worst` = the venue pays nothing (recall = the DV's USDC idle), `best` = every request fills.
Rows with no breach under either side are omitted.

| event | class | M | ltv_map | breached members | cured (worst) | cured (best) | sold (worst) | X per selling replay, median (range) | X total, k_first 60 s | fees per call-replay, median | landing LTV, median | LiquidationRaisedLtv replays |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| EV-4 | no_delay | 0.88 | same_ltv | 42 | 84/126 | 126/126 | 27 | $2000 ($752–$21.9K) | $33.8K | $29 | 0.8628 | 15 |
| EV-4 | no_delay | 0.88 | same_buffer | 20 | 54/60 | 60/60 | 3 | $1674 ($1674–$1674) | $1674 | $35 | 0.8609 | 3 |
| EV-4 | no_delay | 0.96 | same_buffer | 20 | 54/60 | 60/60 | 3 | $1827 ($1827–$1827) | $1827 | $36 | 0.9390 | 3 |
| EV-4 | delayed_w04 | 0.86 | same_ltv | 22 | 39/66 | 66/66 | 18 | $1273 ($249–$2909) | $9031 | $28 | 0.8423 | 12 |
| EV-4 | delayed_w04 | 0.86 | same_buffer | 20 | 54/60 | 60/60 | 3 | $1636 ($1636–$1636) | $1636 | $34 | 0.8411 | 3 |
| EV-4 | delayed_w04 | 0.9 | same_ltv | 24 | 51/72 | 72/72 | 13 | $20.4K ($752–$179.9K) | $212.4K | $38 | 0.8806 | 6 |
| EV-4 | delayed_w04 | 0.9 | same_buffer | 20 | 54/60 | 60/60 | 3 | $1712 ($1712–$1712) | $1712 | $35 | 0.8803 | 3 |
| EV-4 | delayed_w95 | 0.4 | same_buffer | 10 | 27/30 | 30/30 | 0 | n/a | $0 | $24 | 0.3913 | 3 |
| EV-4s | no_delay | 0.88 | same_ltv | 41 | 93/123 | 123/123 | 15 | $1677 ($752–$2000) | $7277 | $25 | 0.8600 | 15 |
| EV-4s | no_delay | 0.88 | same_buffer | 20 | 54/60 | 60/60 | 3 | $1674 ($1674–$1674) | $1674 | $33 | 0.8590 | 3 |
| EV-4s | no_delay | 0.96 | same_buffer | 20 | 54/60 | 60/60 | 3 | $1827 ($1827–$1827) | $1827 | $34 | 0.9372 | 3 |
| EV-4s | delayed_w04 | 0.86 | same_ltv | 21 | 39/63 | 63/63 | 12 | $1273 ($831–$2366) | $5741 | $24 | 0.8406 | 12 |
| EV-4s | delayed_w04 | 0.86 | same_buffer | 19 | 51/57 | 57/57 | 3 | $1636 ($1636–$1636) | $1636 | $33 | 0.8396 | 3 |
| EV-4s | delayed_w04 | 0.9 | same_ltv | 19 | 54/57 | 57/57 | 0 | n/a | $0 | $35 | 0.8786 | 3 |
| EV-4s | delayed_w04 | 0.9 | same_buffer | 20 | 54/60 | 60/60 | 3 | $1712 ($1712–$1712) | $1712 | $33 | 0.8786 | 3 |
| EV-4s | delayed_w95 | 0.4 | same_buffer | 9 | 24/27 | 27/27 | 0 | n/a | $0 | $24 | 0.3905 | 3 |

### Policy deltas against baseline (incumbent oracle, master, 1x, worst; counterfactuals, never Membrane behaviour)

| policy | event | class | M | ltv_map | replays with a call | baseline X | ΔX | ΔX % | Δfees | Δcured replays | Δrolled back |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| restore_to_M_nodelay | EV-4 | no_delay | 0.88 | same_ltv | 126 | $101.8K | −$58.1K | -57.0% | −$638 | 0 | $0 |
| restore_gap_scaled | EV-4 | delayed_w04 | 0.9 | same_ltv | 72 | $659.3K | −$82.3K | -12.5% | −$823 | 0 | $0 |

- No change in the other 20 policy cells with a call (restore_to_M_nodelay EV-4 no_delay 0.88 same_buffer; restore_to_M_nodelay EV-4 no_delay 0.96 same_buffer; restore_to_M_nodelay EV-4s no_delay 0.88 same_ltv; restore_to_M_nodelay EV-4s no_delay 0.88 same_buffer; restore_to_M_nodelay EV-4s no_delay 0.96 same_buffer; restore_gap_scaled EV-4 no_delay 0.96 same_buffer; restore_gap_scaled EV-4 delayed_w04 0.9 same_buffer; restore_gap_scaled EV-4s no_delay 0.96 same_buffer; restore_gap_scaled EV-4s delayed_w04 0.9 same_ltv; restore_gap_scaled EV-4s delayed_w04 0.9 same_buffer; commit_partial_recall EV-4 delayed_w04 0.86 same_ltv; commit_partial_recall EV-4 delayed_w04 0.86 same_buffer; commit_partial_recall EV-4 delayed_w04 0.9 same_ltv; commit_partial_recall EV-4 delayed_w04 0.9 same_buffer; commit_partial_recall EV-4 delayed_w95 0.4 same_buffer; commit_partial_recall EV-4s delayed_w04 0.86 same_ltv; commit_partial_recall EV-4s delayed_w04 0.86 same_buffer; commit_partial_recall EV-4s delayed_w04 0.9 same_ltv; commit_partial_recall EV-4s delayed_w04 0.9 same_buffer; commit_partial_recall EV-4s delayed_w95 0.4 same_buffer).
- **F1 `restore_to_M_nodelay`** and **F2 `restore_gap_scaled`** act only on a sale above the 2,000 CDT chunk minimum: 90 of the 109 baseline sales (worst, 1x) sit at or below it (the Membrane counterpart's C is the looper's equity), so the minimum, not the restore target, sets those sales.
- **`commit_partial_recall`** changes nothing on E4. Under `best` the first call cures; under `worst` the vault has nothing left to deliver after the arming call. The episode runner also sends no §4.1 hourly mid-window pokes (it sends cure, break, break-attempt and expiry calls only; see the engine module's KEEPER_RULES), so a poke that would strand the DV CDT buffer and ban the vault is not modeled.

### Return leg: master vs carry

- **best:** over 1041 replays with a call, master pays $1.13M of Transmuter fee on $112.34M recalled (1.01% of the CDT delivered: 1% of the USDC converted); carry pays $0 and delivers $113.47M. X: master $0, carry $0; cured replays: master 1041, carry 1041.
- **worst:** over 1041 replays with a call, master pays $29.9K of Transmuter fee on $2.96M recalled (1.01% of the CDT delivered: 1% of the USDC converted); carry pays $0 and delivers $2.99M. X: master $868.4K, carry $829.2K; cured replays: master 840, carry 846.
- The fee is borne by the liquidated borrower through the share burn (master); the probe still haircuts 5% on both legs (B15).

### Size line (incumbent oracle, master, baseline, worst): first-come inside the vault decides who cures

| line | subject replays with a call | cured | subject X | subject recall | subject CDT stranded (B7) | venue banned |
| --- | --- | --- | --- | --- | --- | --- |
| 1x (only) | 1041 | 840 | $868.4K | $2.96M | $2.69M | 111 |
| 10x (first) | 1041 | 1041 | $0 | $11.43M | $9.88M | 0 |
| 10x (median) | 1041 | 0 | $39.44M | $0 | $1322 | 2 |
| 10x (last) | 1041 | 0 | $39.44M | $0 | $1322 | 2 |

- The 10x line adds 9 clones of the cluster-median draw that breach in the same block. Under `worst` the DV's USDC idle is 2.5% of the whole vault: the subject served first takes it (and strands DV CDT that the vault does not credit, B7); served at the median or last it gets nothing and is sold.

## E1 (Oct 10–11 2025, Aave census)

- **Gate 1 (census_compat, tier = committed):** No logic difference: every mismatch on all 2350 rows is reproduced by the same code inside the row's committed-input rounding box. Categorical fields (outcome, closedAtIndex, breaches, sales, excluded) match on 2346/2350 rows (1747/1751 of the census-included rows); the 4 flips are rounding-caused and logged, not failed.
- **Mechanism correction (spec engine, E = 0, deploy fees, no_delay above a 90% line else delayed 4%):** on the 1749 census-included rows the census closes $54.16M; the spec mechanism closes $28.64M (Δ −$25.52M). 266 rows change their closed amount, 1230 move their first sale, 71 are sold by one mechanism only.
- **Most of the gap is the monotone check (OQ-12):** 22 included rows never sell under the spec mechanism because every selling call reverts `LiquidationRaisedLtv` (the delayed-class keeper ramp is measured from T, so a position far above T pays a ramp larger than 1/L − 1). The census sold $26.44M on them (largest: $25.74M).

| census → spec outcome (included rows) | rows |
| --- | --- |
| sold-immediately-no-series → sold-at-expiry | 583 |
| sold-at-t0 → sold-at-t0 | 440 |
| sold-at-band → sold-at-band | 341 |
| cured-then-held → held | 134 |
| sold-at-expiry → sold-at-expiry | 109 |
| sold-at-band → sold-at-t0 | 44 |
| sold-at-grid-end → held | 32 |
| sold-at-t0 → held-raised-ltv-lock | 22 |
| sold-immediately-no-series → held | 17 |
| sold-at-grid-end → sold-at-expiry | 10 |
| sold-at-band → sold-at-expiry | 7 |
| sold-at-expiry → sold-at-t0 | 5 |
| sold-at-t0 → sold-at-band | 4 |
| sold-at-t0 → sold-at-expiry | 1 |

| group | rows | included | census closed | spec closed | spec fees | lock-band rows | no-delay rows |
| --- | --- | --- | --- | --- | --- | --- | --- |
| usd_loop | 2 | 2 | $49.5K | $0 | $0 | 1 | 0 |
| cross_asset | 2255 | 1667 | $51.47M | $26.31M | $915.8K | 22 | 1 |
| stable_other | 93 | 80 | $2.64M | $2.33M | $190.6K | 2 | 4 |

- **USD-loop rows (the E1 looper cells):** sUSDe/USDC debt $72.9K, line 0.7572, LTV 0.8925: census sold-at-t0 ($49.5K), spec held-raised-ltv-lock ($0); USDe/GHO debt $44, line 0.7836, LTV 0.7855: census sold-immediately-no-series ($44), spec held ($0). Only the sUSDe/USDC account is a looper (the USDe/GHO one has GHO debt and $44 of it). Both have no price series in the census, so the spec run holds the price flat.
- **Cross-asset rows** (volatile collateral) are labeled rung 5 (8-Hour Carry segment) and kept out of looper scoring.

## Clean-story test

No cell passes, and none is scored a miss: **every tested cell is `incomplete`.** Material needs `calm_gap_bps_yr` (90 days of pre-event net yields for the Membrane carry and the incumbent loop) and SALR over the event (borrow-rate paths, PT accretion, unwind cost); none is in the offline sources, and the build does not invent them. Real passes for every E4 and E1 looper cell (the PT-reUSD and sUSDe loops existed); Honest and One sentence need the calm gap and an owner-signed sentence.

| hypotheses change / verdict | rows |
| --- | --- |
| baseline replay / incomplete | 7083 |
| census_compat / miss | 691 |
| census_compat / pass | 1659 |
| spec / n/a | 2350 |

## What is proxied

Replay rows by proxy: bound_worst 61413, none 61582, bound_best 7371; by bound: worst 109741, none 4849, best 15776. A replay's proxy is the highest of its oracle path, the venue-liquidity side (when it called), and the sale model (when it sold).

| proxy | side | value | applies to |
| --- | --- | --- | --- |
| pre_event_rate | bound_best | flat_at_t0 | EV-4 ESA and capped_discount ticks in the first hour (3,600 s TWAP reads before t0) |
| hold_last_state | bound_worst | hold_last_pendle_state | EV-4 ticks after Wamia's last point (t0 + 3,072 s), every oracle but fixed_curve |
| capped_discount_cap | bound_best | {"capped_discount_max":0.01,"capped_discount_p99":0.0025} | capped_discount_max / _p99 paths on EV-4 and EV-4s |
| underlying_flat | label | underlying (PT accounting asset) $1, flat | fixed_curve, ESA, capped_discount paths |
| tick_schedule | label | {"EV-4":[{"untilS":7200,"stepS":12},{"untilS":86400,"step… | keeper clock of every E4 replay (calls on coarse ticks counted in label_counts.coarse_tick_call) |
| esa_band_interim | label | twap 3600 s, baseline 3%/yr, max 15/25/50%/yr | membrane_esa_* paths |
| venue_liquidity | bound_best | every request to the Morpho USDC market fills | Membrane replays with bound=best and n_calls>0 |
| venue_liquidity | bound_worst | the Morpho USDC market pays 0 (DV USDC idle only) | Membrane replays with bound=worst and n_calls>0 |
| venue_proxy | label | DV over morpho-blue:1:0x1e9d614631a7df0ec07fb05b2c8cb2491… | every Membrane E4 replay (venue_proxy=true) |
| pt_sale_discount | bound_worst | 0.005 | Membrane replays with a sale |
| incumbent_rule_vs_observed | bound_worst | rule full close at first HF<1 (upper bound on observed co… | incumbent rows on EV-4 |
| incumbent_accrual | label | none | incumbent rows |
| tm_scenario | label | TM-unbound | every Membrane E4 replay |
| carry_line_ban | label | 86400 s (master's 1-day ban) with the venue pointer kept … | carry Membrane replays |
| rate_scenario_not_in_engine | label | MR-CODE/MR-CARRY labels only; no accrual inside the event | every Membrane replay |
| wamia_source | label | HediKharouf0/Wamia@f54a161e674126d72f2f8c7d25e498a8882ce955 | E4 positions, oracle paths, venue_state |
| usd_assumptions | label | LOAN_ASSET_USD=1, PT_ASSET_USD=1 | every E4 USD value |
| deploy_fees | label | liqFee 0.01, stipend $20, liqDebtMinimum 2000 | every Membrane replay |
| e1_minute_grid_residual | label | median |residual| 0.8147% of price (proxy_err_usd = that … | EV-1 spec replays |
| e1_keeper_latency | label | 12 s first / 12 s expiry, quantized to the 60 s grid | EV-1 spec replays |
| e1_sale_discount | label | 0 | EV-1 spec replays (census parity) |
| e1_recall | label | E = 0 (no deployedTo venue) | every EV-1 replay |
| e1_census_commit | label | 28c674d10b80f9e3350782fa013a44890a7184e1 | every EV-1 row |

## What is missing

- **EV-2 and EV-3:** no offline source. EV-3 needs per-block Aave v3 Core USDC state; EV-2 needs resolved vault and market ids per chain (MQ-7).
- **Venue liquidity under the synthetic vault:** Wamia's market snapshot has no supply or borrow. Every Membrane E4 row runs on a best/worst pair instead of a fill bound.
- **Per-liquidation amounts (E4):** the offline fixtures carry no decoded `Liquidate` logs, so incumbent EV-4 rows are a rule-based upper bound; only market totals are observed.
- **PT sale depth:** no Pendle reserves offline; the sell wall is a constant 50 bps discount.
- **Pre-event history:** the 3,600 s TWAPs read a flat pre-t0 rate; the capped-discount cap has no calm history.
- **SALR, calm gap, holding days:** no borrow-rate paths, yields or position open/close history → `salr_bps`, `calm_gap_bps_yr`, `holding_days_median` are null; Material is incomplete everywhere.
- **E1 `tier = raw`:** needs the owner's raw pull (aave_liquidations_enriched.csv, chainlink_rounds.csv; OQ-14), not RPC.
- **`exit_curves`:** not written (no withdrawal curve or DEX depth offline).
- **Mid-window pokes (§4.1):** the engine module's keeper rules send no hourly pokes, so `commit_partial_recall` is measured only on break/cure/expiry calls.

## What FORK_URL unlocks

The pullers exist (src/sources/pull/, tested against a mock node only); `build.ts` does not call them yet. With an archive node in `FORK_URL`:

| puller | reads | replaces |
| --- | --- | --- |
| `pullMorphoVenueStateSeries` / `pullMorphoMarket` | Morpho `market(id)` for both E4 markets at every event block | the venue-liquidity best/worst pair (fill rule `back` on observed Λ, venues/fill.ts); MQ-7 ($52.2M vs $76.8M) |
| `pullMorphoLiquidations` | `Liquidate` logs, blocks 25,829,821–25,829,936 | the incumbent EV-4 rule upper bound (observed repaid / seized / bad debt per borrower) |
| `pullPendleMarketState` | `readState(router)`, `_storage()`, `observe()` at each call block | the constant sale discount (Pendle depth at size X, venues/pendle.ts) and the flat pre-t0 TWAP history |
| `pullPendleImpliedRateHistory` | `UpdateImpliedRate` since market creation | the capped-discount cap proxy (largest calm hourly move, p99) |
| `buildMorphoPositions` | positions from `SupplyCollateral`/`Borrow` logs, `position(id,user)` | a check that Wamia's API user list is complete (`sharesComplete`), and open_ts |
| `pullAaveVenueStateSeries` | Aave Core USDC reserve state and flows | EV-3 (utilization lock) inputs |
| `pullCurveDepth` / `pullSusdeCooldown` | Curve `get_dy`, sUSDe `cooldownDuration` | DEX depth and cooldown legs for sUSDe-family collateral (E1/E3) |

Not unlocked by RPC: the MetaMorpho vault behind the E4 market (address-kit TODO), `tier = raw` for gate 1 (owner pull), calm-gap yields over 90 days (an indexer or many archive reads), and holding days (needs a closed-position builder).

## Detail tables

### Breached members by oracle (master, baseline, 1x; a member is breached when any of its k_first replays calls)

| event | class | M | ltv_map | feasible | incumbent | fixed_curve | esa_max15 | esa_max25 | esa_max50 | capped_max | capped_p99 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| EV-4 | no_delay | 0.88 | same_ltv | 119 | 42 | 0 | 32 | 42 | 42 | 42 | 32 |
| EV-4 | no_delay | 0.88 | same_buffer | 149 | 20 | 0 | 12 | 20 | 20 | 20 | 12 |
| EV-4 | no_delay | 0.96 | same_ltv | 149 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4 | no_delay | 0.96 | same_buffer | 149 | 20 | 0 | 13 | 20 | 20 | 20 | 13 |
| EV-4 | delayed_w04 | 0.86 | same_ltv | 81 | 22 | 0 | 13 | 22 | 22 | 22 | 12 |
| EV-4 | delayed_w04 | 0.86 | same_buffer | 149 | 20 | 0 | 12 | 20 | 20 | 20 | 11 |
| EV-4 | delayed_w04 | 0.9 | same_ltv | 136 | 24 | 0 | 8 | 24 | 24 | 24 | 8 |
| EV-4 | delayed_w04 | 0.9 | same_buffer | 149 | 20 | 0 | 12 | 20 | 20 | 20 | 12 |
| EV-4 | delayed_w95 | 0.4 | same_ltv | 3 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4 | delayed_w95 | 0.4 | same_buffer | 143 | 10 | 0 | 2 | 10 | 10 | 10 | 2 |
| EV-4s | no_delay | 0.88 | same_ltv | 119 | 41 | 0 | 32 | 41 | 41 | 41 | 41 |
| EV-4s | no_delay | 0.88 | same_buffer | 149 | 20 | 0 | 12 | 20 | 20 | 20 | 19 |
| EV-4s | no_delay | 0.96 | same_ltv | 149 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4s | no_delay | 0.96 | same_buffer | 149 | 20 | 0 | 13 | 20 | 20 | 20 | 20 |
| EV-4s | delayed_w04 | 0.86 | same_ltv | 81 | 21 | 0 | 14 | 21 | 21 | 20 | 20 |
| EV-4s | delayed_w04 | 0.86 | same_buffer | 149 | 19 | 0 | 12 | 19 | 19 | 19 | 19 |
| EV-4s | delayed_w04 | 0.9 | same_ltv | 136 | 19 | 0 | 8 | 19 | 19 | 19 | 19 |
| EV-4s | delayed_w04 | 0.9 | same_buffer | 149 | 20 | 0 | 12 | 20 | 20 | 20 | 20 |
| EV-4s | delayed_w95 | 0.4 | same_ltv | 3 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4s | delayed_w95 | 0.4 | same_buffer | 143 | 9 | 0 | 2 | 9 | 9 | 9 | 9 |

### Largest oracle − market gap per path (|oracle − Pendle spot| / spot over priceable ticks)

| event | oracle | largest gap | unpriceable ticks | path proxy |
| --- | --- | --- | --- | --- |
| EV-4 | incumbent | 1.99% | 0 | bound_worst |
| EV-4 | fixed_curve | 3.96% | 0 | none |
| EV-4 | membrane_esa_max15 | 2.47% | 1718 | bound_worst |
| EV-4 | membrane_esa_max25 | 2.47% | 0 | bound_worst |
| EV-4 | membrane_esa_max50 | 2.47% | 0 | bound_worst |
| EV-4 | capped_discount_max | 2.48% | 0 | bound_worst |
| EV-4 | capped_discount_p99 | 2.68% | 0 | bound_worst |
| EV-4s | incumbent | 0.05% | 0 | none |
| EV-4s | fixed_curve | 3.71% | 0 | none |
| EV-4s | membrane_esa_max15 | 0.21% | 4027 | none |
| EV-4s | membrane_esa_max25 | 0.21% | 0 | none |
| EV-4s | membrane_esa_max50 | 0.21% | 0 | none |
| EV-4s | capped_discount_max | 0.94% | 0 | bound_best |
| EV-4s | capped_discount_p99 | 2.10% | 0 | bound_best |
