# Recall Coverage Dataset — results, release 0.2.0

Built 2026-10-04T20:00:00.000Z (argument) by `research/recall-dataset/src/replay/build.ts` from committed inputs only, with no RPC call: `data/chain/e4` (20 tables, 22,595 rows, pulled 2026-10-04, canonical-hash mismatches 0), `data/chain/e3` (17 tables, 91,765 rows, pulled 2026-10-04, canonical-hash mismatches 0), `data/chain/e1` (20 tables, 20,104 rows, pulled 2026-10-04, canonical-hash mismatches 0), and the pinned membrane-app census `28c674d1` (E1). Code basis: master `32056e97`; carry lines add the Carry `236cdf97` return leg, bonds and rates (master `32056e97` liquidation with the Carry `236cdf97` return leg; not one system on any branch yet). Spec: `docs/RESEARCH-RECALL-COVERAGE-DATASET.md`. Every number below is recomputed from the written rows by `src/replay/results.ts`. Wallets are salted hashes with salt source `dev` (NOT publishable).

## In short

- **E4, incumbent (observed on chain):** 20 borrower-market pairs liquidated, all of them loopers, in 33 Liquidate logs: $36.14M repaid (USDC $35.19M, USDT $956.0K), $945.8K lost to the liquidation incentive, $0 bad debt. The incumbent rule (full close at the first HF < 1) liquidates the same 20 and repays $37.35M, an upper bound. Median looper SALR over EV-4: −193 bps.
- **E4, Membrane on real liquidity (master `32056e97`; recall runs CuratorVault → DeploymentVault → bbqUSDC, the external venue):** bbqUSDC's queue walk held $9.89M or more at every pulled block (t0 − 300 … t0 + 600); the largest 1x recall in any E4 replay is $1.22M, so the venue never bound a 1x request. On the market's own oracle (master, baseline, MR-CODE, 1x, back) 532 EV-4 replays call and 532 cure; 0 sell collateral (X = $0 sold). A cure still pays the keeper and protocol fee from collateral (median $103 per call-replay) and de-levers the position: recall pulls up to the whole debt, landing LTV median 0.0536. Over every oracle, class and leg of the baseline cells, 1859 of 1859 EV-4 call-replays cure (one row per engine run; carry rows: master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates, not one system on any branch yet). 102 of them read bbqUSDC past the pull end or the sale model; on their worst side (bbqUSDC pays nothing after t0 + 600, the SY leg sold on Curve) 93 of 102 cure.
- **E3, incumbent:** 214 pure USD loops on Aave Core ($1.44B of USDC/USDT debt) paid the observed variable rate through the lock (USDC borrow index +0.417%, USDT +0.460% over the window); none reached HF < 1 (lowest 1.0065) and no LiquidationCall hit them. Median loop SALR −131 bps over the window.
- **E3, Membrane:** on the P0 oracle (spec §8.2 membrane_core, bound_best: convertToAssets × the 3,600 s TWAP of USDe on its deepest Curve pool, pulled every 25 blocks; USDT / DAI underlyings at $1; recall runs CuratorVault → DeploymentVault → Aave Core USDC or steakUSDC) the USDe TWAP stayed within −0.109% … +0.034% of its start value. Of 45318 feasible replays, 10 engine runs call (52 rows over rate scenarios), from 2 members in delayed_w04 0.9 same_ltv that start 0.003–0.056 pp below M; 10 of 10 cure and 0 sell collateral (X = $0), fees median $5545 per run, landing LTV median 0.0537; no call read a held venue value or the sale model, so no worst side is written. The P0 oracle is always safe by spec, so a halt or a deeper DEX price is not tested. Under MR-DESIGN-a-seed (ov0, master, Aave Core USDC venue) the median ΔSALR is +153 bps over the 21.3 days.
- **L₀ > B:** 153102 of 811476 feasible E4/E3 Membrane replays start above B = M − 3pp: they are feasible only because 93% (B) is not a borrow limit on master; a borrower can borrow up to M and be liquidated on the next accrual tick (OQ-16).
- **Clean-story test:** E4 cells: 46719 near_miss, 10201 miss, 0 incomplete; E3 cells: 9672 near_miss, 1924 miss, 1092 incomplete. No cell can pass before the owner signs a one-sentence story: a near_miss is a cell whose Real, Material and Honest tests pass.
- **E1:** the spec mechanism closes $28.64M where the census closes $54.16M (Δ −$25.52M); the spec rows sell at the oracle value with no slippage (census parity; proxy bound_best). Gate 1 (committed tier) does NOT pass the spec's literal ±0.005 USD rule (1659/2350 rows pass); it passes the rounding-envelope rule (2350/2350). No logic difference: every mismatch on all 2350 rows is reproduced by the same code inside the row's committed-input rounding box.
- **Proxy sides:** 4529 engine runs have inputs on both proxy sides (e.g. the AMM-only PT sale, bound_worst, with the SY leg at NAV, bound_best); spec §7.1 labels them bound_worst (the highest). Every carry row is bound_worst through bridge_required_usd (the tracked-AUM exposure upper bound).

## What changed from 0.1.0 (proxies retired and kept)

| 0.1.0 input | 0.2.0 |
| --- | --- |
| E4 positions from Wamia's API fixture | retired: `positions_t0` (Σ borrow shares = market totals in both markets); 149 loopers, the same count |
| venue liquidity: best/worst pair (venue pays all / nothing) | retired inside the pull: bbqUSDC's queue walk at every block t0 − 300 … t0 + 600 ($9.89M–$11.09M, stored totals, not accrued) under the §6.3 fill bound of each cell; kept after t0 + 600 as a pair (read by 7594 engine runs): bound = best holds the last walk, bound = worst pays nothing (9495 worst-side runs) |
| venue_proxy: the Morpho market stood in for its MetaMorpho vault | retired for USDC loopers (bbqUSDC resolved); kept for USDT loopers (no USDT DV, B3: substituted onto bbqUSDC, venue_proxy = true) |
| PT sale: constant 50 bps discount | retired: Pendle AMM closed form at the call block (AMM only → bound_worst); the SY → USDC leg at NAV on the bound = best side and sold on the Curve reUSD/USDC pool on the bound = worst side |
| incumbent EV-4: rule upper bound | retired: observed per-transaction Liquidate logs (bound = none); the rule line is kept as its own bound = worst cells |
| Pendle state held after t0 + 51 min | retired: every UpdateImpliedRate log through t0 + 7 d; the rate path matches the pulled readState at 1916 blocks exactly |
| 3,600 s TWAPs read a flat pre-t0 rate | retired: the rate logs since market creation; model TWAP900 vs observe() max |Δln| 5.1e-13 |
| incumbent oracle: modeled | retired on EV-4: the observed oracle price() at every tick (the model matches it to 1.5e-13 relative at 1916 ticks); EV-4s keeps the model |
| capped_discount cap: placeholder | retired: the calm-window cap from the rate logs (max 0.494%, p99 0.211% APY per hour); kept bound_worst (no swap-size filter) |
| underlying flat at $1 | retired on EV-4: 3,600 s TWAP of Curve reUSD market/NAV; kept on EV-4s (the scenario holds it) |
| incumbent debt accrual: none | retired: the markets' borrow rate path |
| SALR, calm gap, holding days: null | computed (E4 and E3); E3 holding days are not pulled (null) |
| EV-3: not run | run: 21.3-day window, Aave Core USDC per state-changing block, steakUSDC hourly; membrane_core on the pulled USDe Curve TWAP and vault rates (every 25 blocks) |
| exit_curves: not written | written: 1368 rows (Morpho markets, MetaMorpho vaults, Aave reserves, Pendle, Curve) |
| transmuter_state: TM-unbound only | TM-launch-1 and TM-launch-10 rows and cells added |
| event windows: spec estimates | chain-resolved (EV-1 clock times, EV-3 start and fallback end, EV-4 and EV-4s ends) |

## What the dataset contains

| table | rows | files |
| --- | --- | --- |
| events | 5 | `events.csv`, `events.jsonl` |
| venues | 91 | `venues.csv`, `venues.jsonl` |
| venue_state | 18028 | `venue_state.csv.gz`, `venue_state.jsonl.gz` |
| transmuter_state | 6 | `transmuter_state.csv`, `transmuter_state.jsonl` |
| oracle_paths | 50891 | `oracle_paths.csv.gz`, `oracle_paths.jsonl.gz` |
| exit_curves | 1368 | `exit_curves.csv`, `exit_curves.jsonl` |
| positions | 2897 | `positions.csv`, `positions.jsonl` |
| replays | 990197 | `replays.csv.gz` (JSONL dropped: > 4 MiB) |
| hypotheses | 74309 | `hypotheses.csv.gz` (JSONL dropped: > 4 MiB) |

- **E4:** 149 Morpho PT-reUSD-10DEC2026 loopers (debt ≥ $1,000) at block 25,829,822, in 15 clusters; 44 smaller positions excluded. 447 incumbent rows, 929196 Membrane rows in 56920 cells (17826 engine runs; the others never breach on their oracle path).
- **E3:** 214 pure USD loops on Aave v3 Core (USD-family collateral only) in 32 clusters; 140 accounts that also post volatile collateral are listed, not scored. 214 incumbent rows, 55640 Membrane rows in 12688 cells.
- **E1:** 4700 rows: every census account (2350) under mechanism = spec and census_compat.
- **Grid:** `release` (400 E4 run specs, 50 E3 run specs; blocks in MANIFEST.json `grid`). One engine run writes one row per rate scenario. `--grid=full` runs the factorial.

## E4 (Morpho PT-reUSD oracle dip, Aug 25 2026): EV-4 real path and EV-4s synthetic repricing

- **Inputs checked:** the market oracle model min(900 s TWAP, 1 − 6%·τ) reproduces the observed price() at all 1916 EV-4 ticks to 1.5e-13 relative; the rate path's 900 s / 3,600 s TWAPs match the pulled observe() to 5.1e-13 / 1.9e-13 in ln rate; the Morpho flow rebuild matches market() liquidity at 2220 + 2220 grid blocks to $3.7e-9. Wamia's fork replay (the 0.1.0 input): 149 of its 149 loopers are the chain's; its oracle equals the chain's (≤ 1e-6) through block 25829881 and departs from block 25829882 on (max 2.4% over 76 compared blocks: its fork does not carry the PT recovery the chain shows). The chain values are used.

### Incumbent: Morpho Blue, LLTV 91.5%

- **Observed (Liquidate logs):** 33 logs, 20 borrower-market pairs, $36.14M repaid (USDC $35.19M, USDT $956.0K), incentive $945.8K (LIF 1.026167), bad debt $0.
- **Rule (bound = worst cells):** 20 liquidated (0 rule-only, 0 observed-only), $37.35M repaid: the observed repaid 99.2% of the rule amount on USDC and 50.7% on USDT.
- **EV-4 loopers (observed):** 20 liquidated, $36.14M repaid, $945.8K incentive; SALR median −193 bps (liquidated: −3591 bps).
- **EV-4s loopers (rule on the synthetic path):** 20 liquidated, $37.35M repaid, $977.4K incentive; SALR median −1551 bps (liquidated: −3731 bps).

### Membrane counterparts on real liquidity (market oracle, master `32056e97`, baseline, MR-CODE, 1x, back, TM-unbound)

X is collateral **sold** (code form, spec §4.3), in dollars; the sale clears on the Pendle AMM at the call block. A recall that cures still pays the keeper and protocol fee from collateral. The bbqUSDC walk is pulled for t0 − 300 … t0 + 600 only: a (cell, cluster) group with a run that reads the venue later, or reads the sale model, is written on both sides (spec §7.2): bound = best holds the last pulled walk and values the SY leg at NAV; bound = worst gives the venue no liquidity after the pull and sells the SY leg on Curve. The cured column counts the bound = none and best rows; "of which in a paired group" counts the best-side rows among them, and the worst side is their twin. On EV-4s almost every call is after t0 + 600.

| event | class | M | ltv_map | feasible members | L₀ > B members | breached members | cured / call-replays | of which in a paired group | cured / call-replays, worst side | sold | X per selling replay, median (range) | recalled per call-replay, median | fees per call-replay, median | landing LTV, median | LiquidationRaisedLtv replays |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| EV-4 | no_delay | 0.88 | same_ltv | 119 | 49 | 45 | 129/129 | 0 | 129/129 | 0 | n/a | $7310 | $59 | 0.0532 | 0 |
| EV-4 | no_delay | 0.88 | same_buffer | 149 | 25 | 20 | 59/59 | 0 | 59/59 | 0 | n/a | $43.1K | $159 | 0.0527 | 0 |
| EV-4 | no_delay | 0.96 | same_ltv | 149 | 0 | 0 | 0/0 | 0 | 0/0 | 0 | n/a | n/a | n/a | n/a | 0 |
| EV-4 | no_delay | 0.96 | same_buffer | 149 | 25 | 21 | 62/62 | 0 | 62/62 | 0 | n/a | $47.0K | $318 | 0.0576 | 0 |
| EV-4 | delayed_w04 | 0.86 | same_ltv | 81 | 25 | 22 | 64/64 | 0 | 64/64 | 0 | n/a | $4749 | $49 | 0.0521 | 0 |
| EV-4 | delayed_w04 | 0.86 | same_buffer | 149 | 25 | 20 | 59/59 | 0 | 59/59 | 0 | n/a | $42.1K | $142 | 0.0514 | 0 |
| EV-4 | delayed_w04 | 0.9 | same_ltv | 136 | 33 | 25 | 69/69 | 0 | 69/69 | 0 | n/a | $33.5K | $137 | 0.0539 | 0 |
| EV-4 | delayed_w04 | 0.9 | same_buffer | 149 | 25 | 20 | 59/59 | 0 | 59/59 | 0 | n/a | $44.1K | $179 | 0.0539 | 0 |
| EV-4 | delayed_w95 | 0.4 | same_ltv | 3 | 0 | 0 | 0/0 | 0 | 0/0 | 0 | n/a | n/a | n/a | n/a | 0 |
| EV-4 | delayed_w95 | 0.4 | same_buffer | 143 | 25 | 11 | 31/31 | 0 | 31/31 | 0 | n/a | $7420 | $47 | 0.0239 | 0 |
| EV-4s | no_delay | 0.88 | same_ltv | 119 | 49 | 41 | 123/123 | 123 | 111/123 | 0 | n/a | $7310 | $43 | 0.0526 | 0 |
| EV-4s | no_delay | 0.88 | same_buffer | 149 | 25 | 20 | 60/60 | 60 | 54/60 | 0 | n/a | $38.2K | $115 | 0.0525 | 0 |
| EV-4s | no_delay | 0.96 | same_ltv | 149 | 0 | 0 | 0/0 | 0 | 0/0 | 0 | n/a | n/a | n/a | n/a | 0 |
| EV-4s | no_delay | 0.96 | same_buffer | 149 | 25 | 20 | 60/60 | 60 | 56/60 | 0 | n/a | $41.7K | $226 | 0.0574 | 0 |
| EV-4s | delayed_w04 | 0.86 | same_ltv | 81 | 25 | 21 | 63/63 | 54 | 57/63 | 0 | n/a | $4749 | $44 | 0.0515 | 0 |
| EV-4s | delayed_w04 | 0.86 | same_buffer | 149 | 25 | 19 | 57/57 | 57 | 51/57 | 0 | n/a | $42.1K | $113 | 0.0513 | 0 |
| EV-4s | delayed_w04 | 0.9 | same_ltv | 136 | 33 | 19 | 57/57 | 54 | 54/57 | 0 | n/a | $56.0K | $174 | 0.0537 | 0 |
| EV-4s | delayed_w04 | 0.9 | same_buffer | 149 | 25 | 20 | 60/60 | 60 | 54/60 | 0 | n/a | $39.1K | $130 | 0.0537 | 0 |
| EV-4s | delayed_w95 | 0.4 | same_ltv | 3 | 0 | 0 | 0/0 | 0 | 0/0 | 0 | n/a | n/a | n/a | n/a | 0 |
| EV-4s | delayed_w95 | 0.4 | same_buffer | 143 | 25 | 9 | 27/27 | 27 | 24/27 | 0 | n/a | $14.5K | $41 | 0.0238 | 0 |

- **Sell-wall refusals (all cells):** 15 engine runs met a Pendle AMM refusal (MarketProportionTooHigh: the pool sat at its 0.96 PT cap during the attack); the liquidation call reverts (Cdp.sellCollateralViaWall has no try/catch, Cdp.sol:5321) and the keeper calls again on a later tick.
- **Coarse ticks (all cells):** 928 engine runs called on a tick coarser than one block (EV-4 after t0 + 2 h; EV-4s after the ramp + 1 h); their latency rounds up to the tick (label coarse_tick_call).

### SALR and the calm gap (market oracle, baseline, 1x, back)

SALR is realized bps of the starting equity over the event window, at the market oracle's PT mark (spec §4.5). The Membrane counterpart holds the looper's **equity** as PT collateral (C = C_i − D_i, spec §11 step 3), so it carries about 1/(1 − L) times less PT exposure than the loop: most of ΔSALR on EV-4 is that leverage on the PT mark and the liquidation incentive, not recall. The calm gap (30 daily points before t0) is negative: the loop earns its leverage on the PT yield in calm days. Holding days (closed episodes in the market): USDC 2.62 d (n 65), USDT 6.46 d (n 25).

**EV-4**

| leg | rate scenario | ov | replays | Membrane SALR, median | ΔSALR, median | ΔSALR p10 | ΔSALR p90 | calm gap, median |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| master | MR-CODE | n/a | 3681 | −24 bps | +143 bps | +44 bps | +727 bps | −987 bps/yr |
| master | MR-DESIGN-a-seed | ov0 | 3681 | −24 bps | +142 bps | +44 bps | +727 bps | −1067 bps/yr |
| master | MR-DESIGN-a-seed | ova | 3681 | −24 bps | +142 bps | +44 bps | +727 bps | −1067 bps/yr |
| master | MR-DESIGN-a-track | ov0 | 3681 | −24 bps | +142 bps | +44 bps | +727 bps | −1058 bps/yr |
| master | MR-DESIGN-a-track | ova | 3681 | −24 bps | +142 bps | +44 bps | +727 bps | −1058 bps/yr |
| carry | MR-CARRY | ov0 | 3681 | −24 bps | +149 bps | +53 bps | +808 bps | −987 bps/yr |
| carry | MR-CARRY | ova | 3681 | −24 bps | +149 bps | +53 bps | +808 bps | −1067 bps/yr |
| carry | MR-DESIGN-a-seed | ov0 | 3681 | −24 bps | +149 bps | +53 bps | +808 bps | −1067 bps/yr |
| carry | MR-DESIGN-a-seed | ova | 3681 | −24 bps | +149 bps | +53 bps | +808 bps | −1067 bps/yr |
| carry | MR-DESIGN-a-track | ov0 | 3681 | −24 bps | +149 bps | +53 bps | +808 bps | −1058 bps/yr |
| carry | MR-DESIGN-a-track | ova | 3681 | −24 bps | +149 bps | +53 bps | +808 bps | −1058 bps/yr |

**EV-4s**

| leg | rate scenario | ov | replays | Membrane SALR, median | ΔSALR, median | ΔSALR p10 | ΔSALR p90 | calm gap, median |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| master | MR-CODE | n/a | 3681 | −203 bps | +1254 bps | +459 bps | +2993 bps | −987 bps/yr |
| master | MR-DESIGN-a-seed | ov0 | 3681 | −204 bps | +1253 bps | +458 bps | +2993 bps | −1067 bps/yr |
| master | MR-DESIGN-a-seed | ova | 3681 | −204 bps | +1253 bps | +458 bps | +2993 bps | −1067 bps/yr |
| master | MR-DESIGN-a-track | ov0 | 3681 | −204 bps | +1253 bps | +458 bps | +2993 bps | −1058 bps/yr |
| master | MR-DESIGN-a-track | ova | 3681 | −204 bps | +1253 bps | +458 bps | +2993 bps | −1058 bps/yr |
| carry | MR-CARRY | ov0 | 3681 | −203 bps | +1257 bps | +459 bps | +3084 bps | −987 bps/yr |
| carry | MR-CARRY | ova | 3681 | −204 bps | +1255 bps | +458 bps | +3084 bps | −1067 bps/yr |
| carry | MR-DESIGN-a-seed | ov0 | 3681 | −204 bps | +1255 bps | +458 bps | +3084 bps | −1067 bps/yr |
| carry | MR-DESIGN-a-seed | ova | 3681 | −204 bps | +1255 bps | +458 bps | +3084 bps | −1067 bps/yr |
| carry | MR-DESIGN-a-track | ov0 | 3681 | −204 bps | +1255 bps | +458 bps | +3084 bps | −1058 bps/yr |
| carry | MR-DESIGN-a-track | ova | 3681 | −204 bps | +1255 bps | +458 bps | +3084 bps | −1058 bps/yr |

Master rows model master `32056e97`; carry rows model master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates (not one system on any branch yet). Under MR-CODE covered debt accrues 0% (Cdp._accruePosition STEP 1b): never quote the MR-CODE rows as Membrane's borrow cost. MR-DESIGN charges a on the deployed debt (a-seed 1%; a-track follows the venue's supply rate).

### Policy counterfactuals against baseline (market oracle, 1x, back; never Membrane behaviour)

| policy | leg | event | class | M | ltv_map | replays with a call | baseline X | ΔX | ΔX % | Δfees | Δcured replays | Δrolled back |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| restore_gap_scaled | master | EV-4 | no_delay | 0.96 | same_buffer | 62 | $0 | $0 | n/a | −$33.3K | 0 | $0 |
| restore_gap_scaled | master | EV-4 | delayed_w04 | 0.9 | same_ltv | 69 | $0 | $0 | n/a | −$3091 | 0 | $0 |
| restore_gap_scaled | master | EV-4 | delayed_w04 | 0.9 | same_buffer | 59 | $0 | $0 | n/a | −$5124 | 0 | $0 |
| restore_gap_scaled | master | EV-4s | no_delay | 0.96 | same_buffer | 60 | $0 | $0 | n/a | −$27.1K | 0 | $0 |
| restore_gap_scaled | master | EV-4s | delayed_w04 | 0.9 | same_ltv | 57 | $0 | $0 | n/a | −$2293 | 0 | $0 |
| restore_gap_scaled | master | EV-4s | delayed_w04 | 0.9 | same_buffer | 60 | $0 | $0 | n/a | −$3650 | 0 | $0 |

- No change in the other 42 policy cells with a call.
- 0 of the 0 E4 baseline sales (master, market oracle) sit at or below the 2,000 CDT chunk minimum, which sets those sales whatever the restore target.
- §4.1 mid-window calls were sent in 0 replays (all cells).

### Return leg, Transmuter scenario, fill bound (market oracle, baseline, 1x)

- **master `32056e97` vs carry (master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates; not one system on any branch yet; TM-unbound):** master pays $1.13M of Transmuter fee on the recall conversion of $112.07M recalled over 1039 call-replays (1.01%; master charges 1–5% there); carry pays $0 on that conversion over 1039. Both legs still pay the public Transmuter fee when each DV pre-converts the CDT half of its buffer (rebalanceBuffer, DeploymentVaultBase.sol:711): 0.0250% of Σ at the 1% usage fee, a cost to the DV's depositors that these rows do not charge. Cured: master 1039, carry 1039. The probe still haircuts 5% on both legs (B15).
- **TM-launch-1 (master):** 1039 call-replays, 1039 cured, Transmuter fee $1.13M (1.01% of the CDT delivered); 0 differ from TM-unbound: a 1x line converts once, at u₀ = 0 (fee = usage_fee 1%), and the k·Σ budget (≥ Σ) covers any 1x recall (≤ 95% of Σ).
- **TM-launch-10 (master):** 1039 call-replays, 1039 cured, Transmuter fee $1.13M (1.01% of the CDT delivered); 0 differ from TM-unbound: a 1x line converts once, at u₀ = 0 (fee = usage_fee 1%), and the k·Σ budget (≥ Σ) covers any 1x recall (≤ 95% of Σ).
- **fill_rule front:** 1039 call-replays, 1039 cured; 0 differ from back (the walk never bound a request, so the bound does not matter here).
- **fill_rule prorata:** 1039 call-replays, 1039 cured; 0 differ from back (the walk never bound a request, so the bound does not matter here).
- **10x line (subject + 9 cluster-median clones in one vault; cured / call-replays by serve rank):** first 1039/1039 (0 cured at 1x but not here), median 1039/1039 (0 cured at 1x but not here), last 891/1039 (148 cured at 1x but not here). In 147 of the 148 lost cures the vault was banned: the clones served earlier each recall up to their whole debt and take the DV's USDC (venue share and idle); what is left is the DV's pre-converted CDT share, so the subject's call delivers 0 and bans the vault (first-come inside the DV, B7; not the external venue).

## E3 (KelpDAO rsETH exploit and the Aave Core USDC lock, Apr 18 – May 10 2026)

- **Window:** block 24908285 (the exploit transaction) to 25061022, the end rule's labeled fallback (excursions above optimal shorter than 1 h ignored; the strict rule is unresolved through 2026-08-17). 5 UTC days of the window reached ≥ 99.9% Core USDC utilization (2026-04-19 … 2026-04-23); the strict-rule scan to 2026-08-17 finds 31 such days in all.
- **Positions:** 214 pure USD loops ($1.44B of USDC/USDT debt): USDe 46 (SALR median −158 bps); sUSDe 143 (SALR median −137 bps); syrupUSDT 9 (SALR median −74 bps); sDAI 1 (SALR median −35 bps); eUSDe 4 (SALR median −284 bps); 11 PT loops. 14 of the loops ($39.30M of debt) post syrupUSDT, sDAI or eUSDe, USD-yielding Core reserves that the spec's lists do not name (scored, label usd_yielding_outside_spec_list). 140 accounts with volatile collateral are not scored.
- **Incumbent:** the loops paid the observed variable index (USDC +0.417%, USDT +0.460% over the window). Lowest modeled HF 1.0065; 0 observed LiquidationCalls on these accounts. Loop SALR median −131 bps, p10 −276 bps, p90 −6 bps.
- **Membrane:** on the P0 oracle (spec §8.2 membrane_core, always safe, bound_best) the 3,600 s Curve TWAP of USDe moved −0.109% … +0.034% from its start (lowest 2026-05-02T21:35Z), vault rates as pulled, USDT / DAI underlyings at $1. Of 45318 feasible replays, 10 engine runs call (52 rows over rate scenarios), from 2 members in delayed_w04 0.9 same_ltv that start 0.003–0.056 pp below M; 10 of 10 cure and 0 sell collateral (X = $0), fees median $5545 per run, landing LTV median 0.0537; no call read a held venue value or the sale model, so no worst side is written. MR-DESIGN debt accrual, which the engine leaves out, moves an LTV by at most 0.160% over the window. Whether recall mattered under a halt or a deeper DEX price is not tested.

### Spread (Aave Core USDC venue, baseline, 1x, back)

| leg | rate scenario | ov | replays | Membrane SALR, median | ΔSALR, median | ΔSALR p10 | ΔSALR p90 | calm gap, median |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| master | MR-CODE | n/a | 1743 | +40 bps | +158 bps | +36 bps | +301 bps | +853 bps/yr |
| master | MR-DESIGN-a-seed | ov0 | 1743 | +36 bps | +153 bps | +34 bps | +297 bps | +779 bps/yr |
| master | MR-DESIGN-a-seed | ova | 1743 | +36 bps | +153 bps | +34 bps | +297 bps | +779 bps/yr |
| master | MR-DESIGN-a-track | ov0 | 1743 | +33 bps | +150 bps | +33 bps | +293 bps | +777 bps/yr |
| master | MR-DESIGN-a-track | ova | 1743 | +33 bps | +150 bps | +33 bps | +293 bps | +777 bps/yr |
| carry | MR-CARRY | ov0 | 1743 | +40 bps | +158 bps | +36 bps | +301 bps | +853 bps/yr |
| carry | MR-CARRY | ova | 1743 | +36 bps | +153 bps | +34 bps | +297 bps | +779 bps/yr |
| carry | MR-DESIGN-a-seed | ov0 | 1743 | +36 bps | +153 bps | +34 bps | +297 bps | +779 bps/yr |
| carry | MR-DESIGN-a-seed | ova | 1743 | +36 bps | +153 bps | +34 bps | +297 bps | +779 bps/yr |
| carry | MR-DESIGN-a-track | ov0 | 1743 | +33 bps | +150 bps | +33 bps | +293 bps | +777 bps/yr |
| carry | MR-DESIGN-a-track | ova | 1743 | +33 bps | +150 bps | +33 bps | +293 bps | +777 bps/yr |

Under MR-CODE covered debt accrues 0% on master (Cdp._accruePosition STEP 1b): never quote it as Membrane's borrow cost. MR-DESIGN charges a on the deployed debt (a-seed 1%; a-track follows the venue's supply rate).

### Buffer-only recall capacity: what a DV request gets from the venue (exit_curves, fill bound back; start = the lock onset 24911164 and the full lock 24911858, the first block at ≥ 99.9% utilization)

| venue | start block | need | same block | 1 h | 1 d | 4 d | 14 d |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Aave Core USDC | 24911164 | $1.00M | $1.00M | $1.00M | $1.00M | $1.00M | $1.00M |
| Aave Core USDC | 24911164 | $10.00M | $10.00M | $10.00M | $10.00M | $10.00M | $10.00M |
| Aave Core USDC | 24911164 | $100.00M | $100.00M | $100.00M | $100.00M | $100.00M | $100.00M |
| Aave Core USDC | 24911858 | $1.00M | $1.00M | $1.00M | $1.00M | $1.00M | $1.00M |
| Aave Core USDC | 24911858 | $10.00M | $2.34M | $2.34M | $10.00M | $10.00M | $10.00M |
| Aave Core USDC | 24911858 | $100.00M | $2.34M | $2.34M | $10.90M | $90.14M | $100.00M |
| steakUSDC (hourly) | 24911285 | $1.00M | $1.00M | $1.00M | $1.00M | $1.00M | $1.00M |
| steakUSDC (hourly) | 24911285 | $10.00M | $10.00M | $10.00M | $10.00M | $10.00M | $10.00M |
| steakUSDC (hourly) | 24911285 | $100.00M | $34.58M | $34.58M | $63.29M | $63.29M | $63.29M |
| steakUSDC (hourly) | 24911885 | $1.00M | $1.00M | $1.00M | $1.00M | $1.00M | $1.00M |
| steakUSDC (hourly) | 24911885 | $10.00M | $10.00M | $10.00M | $10.00M | $10.00M | $10.00M |
| steakUSDC (hourly) | 24911885 | $100.00M | $32.28M | $32.28M | $63.29M | $63.29M | $63.29M |

## Clean-story test

Real passes for every cell with a feasible member. Material is decided in the MR-DESIGN siblings of each cell (a-seed and a-track, both ov values for a base cell): ΔSALR + calm gap × h/365 > 0, medians over each sibling's replays; with h unknown (E3) only when ΔSALR and the calm gap share a sign. Honest passes when every sibling carries SALR and the calm gap beside the exposed slice and the fees. **One sentence fails on every cell: no owner-signed sentence exists**, so the best verdict a cell can reach is near_miss; a pass needs the owner's sentence.

| event / change / verdict | cells |
| --- | --- |
| e1 / baseline replay / incomplete | 1 |
| e3 / baseline replay / incomplete | 1092 |
| e3 / baseline replay / miss | 1924 |
| e3 / baseline replay / near_miss | 9672 |
| e4 / baseline replay / miss | 8742 |
| e4 / baseline replay / near_miss | 39513 |
| e4 / policy counterfactual / miss | 1459 |
| e4 / policy counterfactual / near_miss | 7206 |

- **E4 near_miss cells by oracle:** incumbent 33234, fixed_curve 1905, membrane_esa_max15 2175, membrane_esa_max25 2295, membrane_esa_max50 2295, capped_discount_max 2435, capped_discount_p99 2380.
- **E3 near_miss cells by collateral:** USDe 2574, sUSDe 5408, eUSDe 546, PT-sUSDE-7MAY2026 156, syrupUSDT 520, sDAI 234, PT-USDe-27NOV2025 234.

**Largest Material margins among near_miss cells** (the best cell of each cluster and venue; baseline, 1x, back, TM-unbound, the leg's base scenario, bound none or best; margin = the worst MR-DESIGN sibling's median of ΔSALR + gap·h/365, or the median ΔSALR where h is unknown). Candidate numbers for a story, not a story: no sentence is signed. "L₀ > B replays" start above B = M − 3pp, feasible only because B limits no borrowing on master (OQ-16).

| event | cluster | venue | oracle | class, M | ltv_map | leg | replays | L₀ > B replays | ΔSALR (a-seed ov0) | calm gap | Material margin (worst sibling) | X median (all replays) | fees median (call-replays) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| EV-4 | PT-reUSD-10DEC2026/USDC/d1-2pp/s100k-1m | metamorpho | fixed_curve | delayed_w04 0.9 | same_ltv | master | 3 | 3 | +4270 bps | −1579 bps/yr | +4258 bps | $0 | n/a |
| EV-4s | PT-reUSD-10DEC2026/USDT/d2-5pp/s100k-1m | metamorpho | fixed_curve | delayed_w04 0.9 | same_ltv | master | 3 | 3 | +4173 bps | −2483 bps/yr | +4129 bps | $0 | n/a |
| EV-4s | PT-reUSD-10DEC2026/other | metamorpho | fixed_curve | delayed_w04 0.9 | same_ltv | master | 15 | 15 | +4049 bps | −1618 bps/yr | +4017 bps | $0 | n/a |
| EV-4s | PT-reUSD-10DEC2026/USDC/d1-2pp/s100k-1m | metamorpho | fixed_curve | delayed_w04 0.9 | same_ltv | master | 3 | 3 | +3950 bps | −1579 bps/yr | +3938 bps | $0 | n/a |
| EV-4 | PT-reUSD-10DEC2026/other | metamorpho | fixed_curve | delayed_w04 0.9 | same_ltv | master | 15 | 15 | +3936 bps | −1618 bps/yr | +3916 bps | $0 | $324 |
| EV-3 | eUSDe/other | aave-v3 | membrane_core | no_delay 0.96 | same_buffer | master | 1 | 1 | +467 bps | +3766 bps/yr | +463 bps | $0 | n/a |
| EV-3 | eUSDe/other | metamorpho | membrane_core | no_delay 0.96 | same_buffer | master | 1 | 1 | +455 bps | +3784 bps/yr | +454 bps | $0 | n/a |
| EV-3 | USDe/USDT/d2-5pp/s10m+ | aave-v3 | membrane_core | delayed_w04 0.9 | same_ltv | master | 1 | 1 | +416 bps | +3026 bps/yr | +413 bps | $0 | n/a |
| EV-3 | USDe/USDT/d2-5pp/s10m+ | metamorpho | membrane_core | delayed_w04 0.9 | same_ltv | master | 1 | 1 | +405 bps | +3043 bps/yr | +404 bps | $0 | n/a |
| EV-3 | sUSDe/other | aave-v3 | membrane_core | no_delay 0.96 | same_buffer | master | 3 | 3 | +368 bps | +1507 bps/yr | +364 bps | $0 | n/a |

- **Why the others are not near_miss:**
  - 10751 cells: Real fails: every member is infeasible at this M (no Membrane position)
  - 1374 cells: Material fails (margin < 0); One sentence: no owner-signed sentence (the release drafts none); the test fails until the owner signs one
  - 1092 cells: Material: ΔSALR and the calm gap differ in sign and holding days are unknown
  - 1 cells: Material: no MR-DESIGN sibling exists for EV-1 (E1 SALR and calm history are not built; no grid writes one)
- **Claim constraints (spec §14) for any story drawn from these cells:** name the code base (master `32056e97`; a carry line is master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates, not one system on any branch yet); name the venue chain (the CuratorVault, its DeploymentVault, then the external venue); the exposed slice is sold from collateral, say so in dollars, and a curing recall still pays the keeper and protocol fee; borrow cost is not 0% (quote the scenario: MR-DESIGN here); name the return-leg fee (master 1–5% on the recall conversion, carry 0 there; on both, each DV pays the public fee when it pre-converts its buffer, and the probe haircuts 5%); never say the spread cannot go negative; no bond pays a borrower's negative spread, on either code base; no DEX return leg exists on any code base; 93% (B = M − 3pp) is not a borrow limit on master (OQ-16); on today's code a mid-window partial recall is rolled back, and a committed partial recall is an owner-proposed change that is not built (OQ-2); recall pulls up to the whole debt at breach, so a cured position is de-levered, not restored; the four events are scenarios, not probabilities; no 8h window at the 96% line.

## E1 (Oct 10–11 2025, Aave census and the E1 chain pull)

- **Gate 1 (census_compat, tier = committed):** No logic difference: every mismatch on all 2350 rows is reproduced by the same code inside the row's committed-input rounding box. Where the committed inputs determine the output (no change inside the row's rounding box): categorical fields match on 2345/2345 rows, membraneClosedUsd on 1069/1069, membraneOneRepayUsd on 999/999 (within ±0.005 + the ≤ 0.01 envelope). Categorical fields (outcome, closedAtIndex, breaches, sales, excluded) match on 2346/2350 rows (1747/1751 of the census-included rows); the 4 flips are rounding-caused and logged, not failed. USD fields within ±0.005: 1309/1751 included rows. The ±0.005 committed tolerance (spec §8.2) assumes only OUTPUTS are rounded; the INPUTS are too (healthFactor 6 dp moves B by ~4e-7, i.e. ~2e-6 x collateral in repay), so a cent match is unattainable from committed files on most rows above ~$2.5k collateral. Tier = raw (OQ-14) is the only cent-level certification. Independent cent-scale check of the walk: with B recovered from the published one-repay, membraneClosedUsd of later sales matches within 1 cent on 177/188 rows and inside the propagated rounding envelope on 188/188 (max |diff| $0.018923); categorical fields match on 188/188. Meta totals and sensitivity scalars: 85 recomputed, 22 within tolerance, 37 inside the summed rounding envelope, 26 explained by the logged rounding flips (with or without envelope), 0 unexplained; 4 partial (inputs heuristic or bounded), 2 not reproducible (wstETH market-feed sensitivity needs the round log). Spec-literal verdict (±0.005 USD): 1659/2350 rows pass (4 by a logged rounding flip; 1309/1751 census-included rows), 63 reproducible totals outside tolerance: gate 1 at tier = committed does NOT pass on the literal rule. Rounding-envelope verdict (each row's committed-input rounding box, ±0.005 around it): 2350/2350 rows pass (1751/1751 census-included rows), 0 totals unexplained by rounding: gate 1 PASSES on the envelope rule. The spec's verdict is the literal one; the envelope verdict says whether any miss is more than lost digits. liqLine (5 dp) as the line would flip categorical fields on 97 rows vs 4 with the hf-derived line: the 5 dp LTV rounding is the dominant committed-file loss, and healthFactor x snapshot USD recovers it.
- **Mechanism correction (spec engine, E = 0, deploy fees, no_delay above a 90% line else delayed 4%; the sale clears at the oracle value with no slippage, census parity, so these rows are bound_best):** on the 1749 rows census_compat includes on the rebuilt inputs (evidence.json itself includes 1751; 2 rows flip the excluded flag on input rounding, logged in gate 1) the census closes $54.16M; the spec mechanism closes $28.64M (Δ −$25.52M). 266 rows change their closed amount. E1 M is each account's census line (LT = hf·D/C), so an E1 cell mixes members with different M (m_used = n/a).
- **Monotone-check lock (OQ-12):** 22 included rows never sell under the spec mechanism; the census sold $26.44M on them.
- **Morpho USD loops on Oct 10 (data/chain/e1, MQ-7):** 32 USDe-family markets with ≥ 1,000 borrowed at 23,549,570 (10 priced by a market-price oracle); 1 had a liquidation in EV-1 (sUSDe/USDT: 2 logs, $200.0K repaid, $0 bad debt).
- **Aave EV-1 liquidations on chain:** 799 LiquidationCalls, $117.35M repaid at AaveOracle N−1 prices; 3 with USD-yielding collateral ($39.9K).
- **Cross-asset rows** (volatile collateral) are labeled rung 5 (8-Hour Carry segment) and kept out of looper scoring. E1 looper cells stay `incomplete`: no E1 SALR or calm history is built.

## What is proxied (every remaining proxy and named assumption)

Replay rows by proxy: none 604117, bound_worst 324850, bound_best 61230; by bound: none 773040, worst 108653, best 108504. A replay's proxy is the highest among its inputs (spec §7.1): the oracle path, the venue liquidity it read (when it called), a venue value past the pull end (bound_best when held on the best side, bound_worst when zero on the worst side), the sale model (when the run read it: the AMM-only PT sale is bound_worst, the SY leg bound_best at NAV and bound_worst on Curve), and the carry bridge rule (bound_worst, on every row with bridge_required_usd). 4529 engine runs have inputs on both sides (label proxy_sides_mixed); the spec has no rule for them, so they take the highest (spec-change request).

| proxy | side | value | applies to |
| --- | --- | --- | --- |
| venue_liquidity | label | bbqUSDC queue walk per block 25829522…25830422, §6.3 fill bound per… | every Membrane E4 replay with a call |
| venue_liquidity_held | bound_best | bbqUSDC walk held after block 25830422 (t0 + 600): the bound = best… | the bound = best rows of every (cell spec, cluster) group with a run that read the venue after the pull end (label venue_liquidity_held_after_last_row) |
| venue_liquidity_zero_after_pull | bound_worst | bbqUSDC pays nothing after block 25830422 (Λ = 0): the bound = wors… | the bound = worst rows of the same groups (spec §7.2 pair) |
| venue_substitution | label | venue_substituted:usdt_market_looper_on_bbqUSDC (B3: no USDT DV) | USDT-market members (venue_proxy = true per member; USDC members of a merged cluster keep false) |
| pt_sale | bound_worst | Pendle AMM closed form at the call block (limit orders excluded) | Membrane E4 replays with a sale |
| sy_exit_leg | bound_best | sy_exit_leg_at_nav_not_chained | the bound = best rows of groups with a run that read the sale model |
| sy_exit_leg_worst | bound_worst | sy_exit_leg_via_curve_reusd_usdc (reUSD decimals 18 from curve_state) | the bound = worst rows of the same groups |
| ev4s_pendle_reserves | label | ev4s_pendle_reserves_held_at_t0 | EV-4s sales |
| capped_discount_cap | bound_worst | {"max":0.004941430151414794,"p99":0.0021081522281066883,"hours":720… | capped_discount_max / _p99 paths |
| underlying | label | EV-4: 3600 s TWAP of reUSD market/NAV (Curve EMA, sampled every 25 … | fixed_curve, ESA, capped_discount paths |
| esa_band_interim | label | twap 3600 s, baseline 3%/yr, max 15/25/50%/yr | membrane_esa_* paths |
| ev4s_tick_schedule | label | [{"untilS":25200,"stepS":12},{"untilS":172800,"stepS":60},{"untilS"… | EV-4s keeper clock (EV-4 ticks are the pulled grid blocks) |
| ev4s_blocks | label | provenance:slot_estimated | EV-4s tick blocks (synthetic path) |
| venue_apr | label | bbqUSDC_share_price_growth_t0-300..t0+600_held = 5.375%/yr | E4 Membrane SALR venue yield and the a-track a(t) |
| incumbent_accrual | label | market borrow rate (market_state), hourly mean (3600 s steps) | E4 incumbent rows and their SALR |
| incumbent_rule_upper_bound | bound_worst | rule: full close at the first tick with HF < 1 on the observed oracle | EV-4 incumbent rows with bound = worst (the observed line has bound = none) |
| holding_days | label | venue_level_closed_episodes: usdc 2.62 d (n 65), usdt 6.46 d (n 25)… | E4 holding_days_median (one h per cluster) |
| calm_window_e4 | label | 30 daily calm points (the spec's 90 days cannot exist: the Pendle m… | E4 calm_gap_bps_yr |
| usd_assumptions | label | LOAN_ASSET_USD=1, PT_ASSET_USD=1 | every E4 USD value |
| tm_scenario | label | TM-unbound (reference); TM-launch-1 / TM-launch-10 cells build k·Σ … | every Membrane replay |
| carry_line_ban | label | 86400 s (master's 1-day ban), pointer removed (swap-and-pop) | every Membrane replay, carry lines included |
| carry_ban_12h | label | 43200 s, pointer kept (carry Cdp.sol:3335-3344) | carry replays with policy_scenario = carry_ban_12h |
| mid_window_calls | label | §4.1: hourly pokes at t_arm + n·3600 s and every tick with pre-reca… | delayed-class Membrane replays |
| carry_bond_required | label | 0.0005 × tracked AUM | replays.bond_required_usd on carry rows |
| carry_bridge_required | bound_worst | exposure = tracked AUM (tracked_aum_upper_bound) × 0.01/yr × 14/365 | replays.bridge_required_usd on carry rows; folded into the row proxy (spec §7.1: the highest among its inputs), so every carry row with a bridge value is bound_worst |
| deploy_fees | label | liqFee 0.01, stipend $20, liqDebtMinimum 2000 | every Membrane replay |
| e3_membrane_oracle | bound_best | membrane_core = convertToAssets (vault_rate_observed_every_25_block… | every EV-3 Membrane replay (spec §8.2: always safe, bound_best) |
| e3_stable_underlying | label | USDT / DAI / USDC underlyings (syrupUSDT, sDAI, stables) at $1 in m… | EV-3 replays with such a leg (label membrane_core_stable_underlying_at_1) |
| e3_sale | bound_best | constant 50 bps sell-wall discount (no USDe depth curve pulled: und… | EV-3 runs that read the sale model |
| e3_usd_yielding_outside_spec_list | label | syrupUSDT, sDAI, eUSDe: USD-yielding Core reserves the spec §8.1 (b… | EV-3 rows of accounts posting them (label usd_yielding_outside_spec_list) |
| e3_venue_liquidity | label | Aave Core USDC virtualUnderlyingBalance at every state-changing blo… | EV-3 replays on aave_usdc and the Aave exit curves |
| e3_steakusdc_hourly | hourly | steakUSDC queue walk sampled hourly (net flows between samples) | EV-3 replays on steakusdc and its exit curves |
| e3_b1_probe | label | DeploymentVaultAaveV3 code probe = min(aToken balance, USDC.balance… | EV-3 aave_usdc replays (baseline) |
| e3_uniform_lt | label | hf_path_uniform_account_lt | EV-3 incumbent HF path |
| e3_other_debt | label | other_debt_held_flat | EV-3 incumbent rows with non-USDC/USDT debt |
| e3_holding_days | label | not pulled (no closed-position history before the start block): hol… | every EV-3 row |
| e3_calm_window | label | 30 daily calm points (30 days; the spec asks for 90) | EV-3 calm_gap_bps_yr |
| e3_rate_drift | label | MR-DESIGN debt accrual is not in the engine: largest LTV drift over… | EV-3 MR-DESIGN rows |
| e3_end_rule | label | EV-3 end = 25,061,022, the 1 h excursion fallback (tier rule_fallba… | every EV-3 row (SALR window) |
| e3_venue_substitution | label | USDT borrowers' counterparts deposit into the USDC venues (B3: no U… | EV-3 USDT-debt clusters |
| e1_minute_grid_residual | label | median |residual| 0.8147% of price (proxy_err_usd = that × collateral) | EV-1 spec replays |
| e1_keeper_latency | label | 12 s first / 12 s expiry, quantized to the 60 s grid | EV-1 spec replays |
| e1_sale_discount | bound_best | 0: the sale clears at the oracle value, no slippage (census parity) | EV-1 spec replays that sell (proxy bound_best) |
| e1_m_used | label | M = the census line inverted from Aave's health factor per account … | every EV-1 row |
| e1_recall | label | E = 0 (no deployedTo venue) | every EV-1 replay |
| e1_census_commit | label | 28c674d10b80f9e3350782fa013a44890a7184e1 | every EV-1 row |
| provenance_slot_estimated | label | provenance:slot_estimated | events: EV-2.start_block:estimated, EV-2.end_block:estimated, EV-3.end_block:rule_fallback, EV-3.end_ts:rule_fallback; EV-4s tick blocks |
| salr_nav_pt | label | PT NAV mark = the market oracle (EV-4: observed price(); EV-4s: the… | every E4 salr_bps |
| rate_scenario_in_salr_only | label | the engine holds debt flat inside an event; rate scenarios enter sa… | every Membrane replay |
| rate_variants_written | label | MR-CARRY stress gate_u95/u100 and bond carry_design equal stress of… | carry rows |
| synthetic_layer_state_reference | label | venue_state rows of the synthetic CuratorVaults and DVs show the §6… | venue_state rows with a cv-syn-* or dv-* venue_id |
| walk_accrual_basis | label | stored market totals, not accrued: the walk under-states the vault'… | every MetaMorpho queue-walk value (E4 bbqUSDC walk, E3 steakUSDC hourly) |
| proxy_sides_mixed | label | rows whose inputs sit on both proxy sides (e.g. the AMM-only PT sal… | replays with label proxy_sides_mixed |

## What is still missing

- **EV-2:** not pulled (vault and market ids per chain, MQ-7).
- **E3 holding days:** no closed-position history before the start block; Material on E3 is decided only where ΔSALR and the calm gap share a sign.
- **E3 Membrane oracle:** the USDe leg is the deepest Curve pool's mid sampled every 25 blocks (3,600 s TWAP); Uniswap and FRAX / crvUSD-quoted pools are not compared; USDT / DAI underlyings are held at $1; the P0 oracle's halt or unsafe states are not modeled (spec §8.2: always safe, bound_best).
- **Vault walk after t0 + 600 (E4):** not pulled; written as a pair (held = best, zero = worst). Vault V2 adapters (82% of the USDC market's supply) are Membrane-reachable 0 (B2) and modeled as detection only.
- **Synthetic vault state per call:** venue_state holds the CuratorVault / DV start split at a reference Σ; the state after each keeper call is per replay and not written.
- **Calm windows:** 30 days, not 90 (E4: the markets are 71–77 days old; E3: the pull took 30).
- **Owner sign-off:** no one-sentence story is signed, so no cell can pass.
- **E1 `tier = raw`:** the chain pull rebuilds the 593 mainnet census rows; the L2 rows still need L2 archive endpoints or the owner's raw pull (OQ-14).
- **Pendle limit orders, reUSD redemption, Curve swap replay:** the PT sale is AMM only; the SY leg is at NAV (best side) or sold on the Curve reUSD/USDC pool (worst side), never redeemed; Curve TokenExchange logs were not pulled.

## Detail tables

### Breached members by oracle (master, baseline, MR-CODE, 1x, back; a member is breached when any of its k_first replays calls)

| event | class | M | ltv_map | feasible | incumbent | fixed_curve | esa_max15 | esa_max25 | esa_max50 | capped_max | capped_p99 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| EV-4 | no_delay | 0.88 | same_ltv | 119 | 45 | 1 | 16 | 16 | 16 | 8 | 6 |
| EV-4 | no_delay | 0.88 | same_buffer | 149 | 20 | 0 | 10 | 10 | 10 | 1 | 0 |
| EV-4 | no_delay | 0.96 | same_ltv | 149 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4 | no_delay | 0.96 | same_buffer | 149 | 21 | 0 | 11 | 11 | 11 | 1 | 0 |
| EV-4 | delayed_w04 | 0.86 | same_ltv | 81 | 22 | 1 | 11 | 11 | 11 | 8 | 4 |
| EV-4 | delayed_w04 | 0.86 | same_buffer | 149 | 20 | 0 | 10 | 10 | 10 | 1 | 0 |
| EV-4 | delayed_w04 | 0.9 | same_ltv | 136 | 25 | 1 | 7 | 7 | 7 | 6 | 3 |
| EV-4 | delayed_w04 | 0.9 | same_buffer | 149 | 20 | 0 | 10 | 10 | 10 | 1 | 0 |
| EV-4 | delayed_w95 | 0.4 | same_ltv | 3 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4 | delayed_w95 | 0.4 | same_buffer | 143 | 11 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4s | no_delay | 0.88 | same_ltv | 119 | 41 | 0 | 32 | 41 | 41 | 41 | 39 |
| EV-4s | no_delay | 0.88 | same_buffer | 149 | 20 | 0 | 12 | 20 | 20 | 19 | 19 |
| EV-4s | no_delay | 0.96 | same_ltv | 149 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4s | no_delay | 0.96 | same_buffer | 149 | 20 | 0 | 13 | 20 | 20 | 20 | 20 |
| EV-4s | delayed_w04 | 0.86 | same_ltv | 81 | 21 | 0 | 15 | 21 | 21 | 20 | 20 |
| EV-4s | delayed_w04 | 0.86 | same_buffer | 149 | 19 | 0 | 12 | 19 | 19 | 19 | 19 |
| EV-4s | delayed_w04 | 0.9 | same_ltv | 136 | 19 | 0 | 8 | 19 | 19 | 19 | 19 |
| EV-4s | delayed_w04 | 0.9 | same_buffer | 149 | 20 | 0 | 12 | 20 | 20 | 20 | 19 |
| EV-4s | delayed_w95 | 0.4 | same_ltv | 3 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| EV-4s | delayed_w95 | 0.4 | same_buffer | 143 | 9 | 0 | 2 | 9 | 9 | 9 | 9 |

### Largest oracle − market gap per path (|oracle − Pendle spot| / spot over priceable ticks)

| event | oracle | largest gap | unpriceable ticks | path proxy |
| --- | --- | --- | --- | --- |
| EV-4 | incumbent | 2.09% | 0 | none |
| EV-4 | fixed_curve | 4.23% | 0 | none |
| EV-4 | membrane_esa_max15 | 2.66% | 0 | none |
| EV-4 | membrane_esa_max25 | 2.66% | 0 | none |
| EV-4 | membrane_esa_max50 | 2.66% | 0 | none |
| EV-4 | capped_discount_max | 2.89% | 0 | bound_worst |
| EV-4 | capped_discount_p99 | 2.97% | 0 | bound_worst |
| EV-4s | incumbent | 0.05% | 0 | none |
| EV-4s | fixed_curve | 3.71% | 0 | none |
| EV-4s | membrane_esa_max15 | 0.22% | 4027 | none |
| EV-4s | membrane_esa_max25 | 0.22% | 0 | none |
| EV-4s | membrane_esa_max50 | 0.22% | 0 | none |
| EV-4s | capped_discount_max | 1.72% | 0 | bound_worst |
| EV-4s | capped_discount_p99 | 2.17% | 0 | bound_worst |
