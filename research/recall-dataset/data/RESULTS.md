# Recall Coverage Dataset — results, release 0.2.3

Built 2026-10-04T20:00:00.000Z (argument) by `research/recall-dataset/src/replay/build.ts` from files committed to this repository only, with no RPC call: `data/chain/e4` (20 tables, 22,595 rows, pulled 2026-10-04, canonical-hash mismatches 0), `data/chain/e3` (17 tables, 91,765 rows, pulled 2026-10-04, canonical-hash mismatches 0), `data/chain/e1` (20 tables, 20,104 rows, pulled 2026-10-04, canonical-hash mismatches 0), the owner's raw Oct 10 pull `inputs/oct10/` (`aave_liquidations_enriched.csv` 3,111 rows, `chainlink_rounds.csv` 343 rows, `morpho_liquidations.csv` 886 rows; sha256 equal to `inputs/oct10/PROVENANCE.md`), and the pinned membrane-app census `28c674d1` (E1). Code basis: master `32056e97`; carry lines add the Carry `236cdf97` return leg, bonds and rates (master `32056e97` liquidation with the Carry `236cdf97` return leg; not one system on any branch yet). Spec: `docs/RESEARCH-RECALL-COVERAGE-DATASET.md`. Every number below is recomputed from the written rows by `src/replay/results.ts`. Wallets are salted hashes with salt source `dev` (NOT publishable).

## In short

- **E4, incumbent (observed on chain):** 20 borrower-market pairs liquidated, all of them loopers, in 33 Liquidate logs: $36.14M repaid (USDC $35.19M, USDT $956.0K), $945.8K lost to the liquidation incentive, $0 bad debt. The incumbent rule (full close at the first HF < 1) liquidates the same 20 and repays $37.35M, an upper bound. Median looper SALR over EV-4: −193 bps.
- **E4, Membrane on real liquidity (master `32056e97`; recall runs CuratorVault → DeploymentVault → bbqUSDC, the external venue):** bbqUSDC's queue walk held $9.89M or more at every pulled block (t0 − 300 … t0 + 600); the largest 1x recall in any E4 replay is $1.22M, so the venue never bound a 1x request. On the market's own oracle (master, baseline, MR-CODE, 1x, back) 532 EV-4 replays call and 532 cure; 0 sell collateral (X = $0 sold). A cure still pays the keeper and protocol fee from collateral (median $103 per call-replay) and de-levers the position: recall pulls up to the whole debt, landing LTV median 0.0536. To B (owner direction 2026-10-05, OQ-18; not built), the ask D − B·C on the same rows: 504 of 532 cure (28 fewer, 0 more; section "Recall ask"), X = $0 sold, recalled $2.42M instead of $56.01M, landing LTV median 0.8535, fees from collateral median $35 per call-replay ($51.6K in all against $322.4K, over 678 keeper calls against 532), master Transmuter fee $24.4K instead of $565.8K; 17 of the 532 first landings are above M (small positions whose fees exceed C(M − B)/M: still liquidatable, so they are called again). Over every oracle, class and leg of the baseline cells, 1859 of 1859 EV-4 call-replays cure (one row per engine run; carry rows: master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates, not one system on any branch yet). 102 of them read bbqUSDC past the pull end or the sale model; on their worst side (bbqUSDC pays nothing after t0 + 600, the SY leg sold on Curve) 93 of 102 cure. To B (owner direction 2026-10-05, OQ-18; not built) on the same cells: 1752 of 1859 cure (full debt 1859), X $0 / $0 sold; on the worst side, counting the 93 pairs whose full-debt worst twin equals its best side (written on both sides because the to-B or to-cure sibling read a paired input), full debt / to B cure 186 / 122 of 195 and sell X $0 / $3528, fees from collateral $17.3K / $7186.
- **E3, incumbent:** 214 pure USD loops on Aave Core ($1.44B of USDC/USDT debt) paid the observed variable rate through the lock (USDC borrow index +0.417%, USDT +0.460% over the window); none reached HF < 1 (lowest 1.0065) and no LiquidationCall hit them. Median loop SALR −131 bps over the window.
- **E3, Membrane:** on the P0 oracle (spec §8.2 membrane_core, bound_best: convertToAssets × the 3,600 s TWAP of USDe on its deepest Curve pool, pulled every 25 blocks; USDT / DAI underlyings at $1; recall runs CuratorVault → DeploymentVault → Aave Core USDC or steakUSDC) the USDe TWAP stayed within −0.109% … +0.034% of its start value. Of 45318 feasible replays, 10 engine runs call (52 rows over rate scenarios), from 2 members in delayed_w04 0.9 same_ltv that start 0.003–0.056 pp below M; 10 of 10 cure and 0 sell collateral (X = $0), fees median $5545 per run, landing LTV median 0.0537; no call read a held venue value or the sale model, so no worst side is written. The P0 oracle is always safe by spec, so a halt or a deeper DEX price is not tested. Under MR-DESIGN-a-seed (ov0, master, Aave Core USDC venue) the median ΔSALR is +153 bps over the 21.3 days. To B (owner direction 2026-10-05, OQ-18; not built) on the Aave Core USDC rows: 2 of 2 cure, recalled $138.2K instead of $3.91M, landing LTV median 0.8706, X = $0 sold.
- **Recall ask (spec §8.2, OQ-18): full debt (master `32056e97` today) vs to B (owner direction 2026-10-05, OQ-18; not built):** on the reference rows (market oracle for E4, Aave Core USDC for E3; master, MR-CODE, 1x, back) EV-4 cures 532 / 504 of 532 call-replays, recalls $56.01M / $2.42M, sells X $0 / $0, pays fees from collateral $322.4K / $51.6K and Transmuter fee $565.8K / $24.4K over 532 / 678 keeper calls; EV-4s cures 507 / 474 of 507 call-replays, recalls $56.06M / $2.12M, sells X $0 / $0, pays fees from collateral $175.7K / $33.7K and Transmuter fee $566.3K / $21.4K over 507 / 699 keeper calls; EV-3 cures 2 / 2 of 2 call-replays, recalls $3.91M / $138.2K, sells X $0 / $0, pays fees from collateral $11.1K / $1462 and Transmuter fee $39.5K / $1396 over 2 / 2 keeper calls. Over every block that has baseline (23049 call-replays, worst sides and 10x lines included; full / to B: X sold $14.41M / $5.30M, fees from collateral $8.21M / $1.68M, Transmuter fee $15.13M / $732.7K, keeper calls 24056 / 29796) the to-B ask cures fewer in 1348 (cure_lane_raised_ltv 1204, rebreach 144; on them it sells X $142.6K and takes $63.5K of fees from collateral against $33.1K) and more in 549 (clones_drain_vault 549; on them the full-debt ask sells X $9.21M). A delivered to-B ask lands at B·C/(C − fees): about B on a large position (restored, not de-levered, the rest of P deployed), above B by about B·fees/C on a small one, and above M, still liquidatable at the same price, when the fees exceed C(M − B)/M (with the $20 stipend alone: collateral below $587 at M = 0.88, $640 at 0.96): 553 of the 23049 to-B first landings are above M, and 1226 to-B runs pay more fees from collateral than their full-debt twin (section "Recall ask"). E1: n/a (E = 0, no venue). The ask is pre-fee with no dMin floor; OQ-18 (a) and (b) are open.
- **L₀ > B:** 153102 of 811476 feasible E4/E3 Membrane replays (baseline and the 0.2.2 counterfactuals) start above B = M − 3pp: they are feasible only because 93% (B) is not a borrow limit on master; a borrower can borrow up to M and be liquidated on the next accrual tick (OQ-16).
- **Clean-story test:** E4 cells: 46719 near_miss, 10201 miss, 0 incomplete; E3 cells: 9672 near_miss, 1924 miss, 1092 incomplete; E1 cells: 8 incomplete (no E1 SALR or calm history), 4 miss (every member infeasible). No cell can pass before the owner signs a one-sentence story: a near_miss is a cell whose Real, Material and Honest tests pass. recall_to_B cells (owner direction 2026-10-05, not built; counted apart): E4 40539 near_miss, 8366 miss, 0 incomplete; E3 9672 near_miss, 1924 miss, 1092 incomplete. The worst-side cells of groups paired only by a sibling of their recall-ask family (baseline 807, recall_to_B 157) are scored in `hypotheses` too and left out of both tallies here (their worst side equals their best; MANIFEST `validations.recall_ask.sibling_paired_cells`).
- **E1, Aave census replays on the owner's raw pull (gate 1, spec §8.2):** All 2,350 EV-1 census replays run on the owner's raw pull (`E1_REPLAY_INPUT_TIER = raw`), and every census_compat replay row equals membrane-app's evidence.json row for the same account (2,350/2,350 rows, 1,751/1,751 included rows, 0 excluded-flag flips). **How:** `src/replay/e1.ts` rebuilds each account from `aave_liquidations_enriched.csv` + `chainlink_rounds.csv` (sha256 checked against `inputs/oct10/PROVENANCE.md`) through `src/calibration/rawCensus.ts`, a port of the census input stage (build-evidence.ts:425-512 parse, :567-622 per account), with no rounding, then walks census_compat (the vendored cureWalk). These files are the census's own inputs: membrane-app's build-evidence.ts re-run on them reproduces evidence.json byte for byte. So each row's walk is the census's unrounded walk, and the census's own `toFixed(2)` of it is the published cent. **Evidence:** on every row sales, first-sale minute, outcome, breaches and the excluded flag are equal (mismatches: sales 0, closedAtIndex 0, outcome 0, breaches 0, excluded 0, membraneClosedUsd 0, membraneOneRepayUsd 0); closed and one-repay USD are equal after `toFixed(2)` (largest distance from the published cent $0.004996). Σ of the rows' cents over the 1,751 included rows is $54,161,185.13, evidence.json `meta.cureModel.headline.membraneClosedUsd` is $54,161,185.13; Σ unrounded is $54,161,184.994868 (the $0.14 is evidence.json summing cent-rounded rows). Filter: `replays` with event_id = EV-1 and mechanism = census_compat; MANIFEST `validations.e1_census_parity`. **Refuted if:** a census_compat row of `replays.csv.gz` whose exposed_usd rounds to a cent other than evidence.json's membraneClosedUsd for that account, or whose n_calls differs from its sales (`test/replay.e1.raw.test.ts` checks every committed row); or an owner file whose sha256 differs from PROVENANCE.md (the loader refuses to read it). **Does not show:** that the census models Aave's or Membrane's liquidation correctly (it sells at the oracle value, with no fee, every minute); it certifies the replay inputs and the walk only.
- **E1, gate 1 at both tiers:** at tier = committed (evidence.json's own rounded fields) gate 1 passes on the spec's rounding-envelope rule (2,350/2,350 rows); the literal ±0.005 USD rule passes 1,659/2,350 rows, because evidence.json's fields round the inputs too. At tier = raw (the owner's raw pull, the replay inputs) census_compat passes 2,350/2,350 rows on the spec's 1e-9 rule and 2,350/2,350 on the literal ±0.005 rule (0 residuals): gate 1 at tier = raw PASSES; 691/691 committed-tier literal misses pass at tier = raw, so they were input rounding.
- **E1, mechanism correction on the replay inputs:** On the 1,751 accounts the census includes, the spec mechanism (master `32056e97`, E = 0: no recall venue, so this tests the liquidation path alone) sells $28.64M of collateral (X, at the oracle value with no slippage: bound_best) where the census sells $54.16M (Δ −$25.52M); it also pays $1.11M of keeper and protocol fees from collateral and writes $307.6K of bad debt. 22 accounts held by the monotone check account for −$26.44M of Δ, more than all of it. **How:** a liquidation call reverts LiquidationRaisedLtv when it would raise D/C (Cdp.sol:2494-2499). With E = 0 a sale raises D/C when its haircut per repaid dollar (keeper ramp min((L − T)/L, 20%) with T = M·1.04 on the delayed class and M on no-delay, + liqFee 1% + stipend, LiquidationEngine.sol:1821-1835) exceeds 1/L − 1. The 22 accounts start at LTV 0.834–0.939 against census lines 0.49–0.77, so on 22/22 of them the ramp + liqFee alone exceed the bound at the first call. 20 of 22 have no price series and run on a held price (E1_NO_SERIES_PATH), so they never reach L ≥ 1, where the seize-all close skips the check (OQ-12); none of the 22 is ever sold. The census has no such check and sells each at t0. **Evidence:** the largest, mainnet:a557bb7df33b… (AAVE/USDC, $34.86M debt, LTV 0.9118, line 0.76, no price series): ramp 13.3% + liqFee 1% > bound 9.67%; the census sold $25.74M at t0, 97.4% of the 22 rows' $26.44M. Negative control (the same runs with liqFee, stipend and keeper ramp set to 0, e1.ts feeFreeSpecRun): 22/22 lock rows sell, $26.43M against the census's $26.44M (12 of them the census amount to 1e-6), so the fee legs are what trips the check. The rest of Δ by mechanism (the E1 section's table): fee-first sales that exhaust collateral −$226.4K (145 rows), extra sales +$1.13M (40 rows), timers still armed when the census grid ends −$3370 (48 rows), 15 rows +$18.0K not attributed. Filter: `hypotheses` with tier = raw, change = spec, and result.spec.outcome = held-raised-ltv-lock; MANIFEST `validations.e1_correction_buckets`. **Refuted if:** the AAVE/USDC account's call at LTV 0.9118 does not raise D/C (ramp + liqFee ≤ 9.67%), or a price series for AAVE on Oct 10 takes it to L ≥ 1 inside the grid; either lets it sell and shrinks Δ by up to $25.74M. **Does not show:** recall (E = 0); a sale price (bound_best); what the no-series accounts would do on a real price path (the held price is an assumption); any rate or frequency: the event is a scenario, not a probability.
- **E1, the owner's files against the E1 chain pull:** they match on every mainnet row both hold (Aave 902/902, Morpho 247/247 in EV-1, Chainlink rounds 343/343), and every field is equal or differs by a named, row-checked rule: Aave 808/902 rows equal in every field, 94 differ by rule (health_factor 50 float formatting, pre_debt_raw 37 pre-position netting, pre_collateral_raw 36 pre-position netting, intra_block_seq 8 definition); Morpho 247/247 rows equal in every field; Chainlink 340/343 rows equal in every field, 3 differ by rule (answer_float 3 float formatting); 0 unexplained differences.
- **E1, Morpho USD loops (MQ-7; the owner's `morpho_liquidations.csv` and `data/chain/e1`):** 10 of the 32 USDe-family Morpho markets on mainnet priced collateral with a market-price oracle; 1 of them had liquidations in EV-1 (sUSDe/USDT 0.915: 2 Liquidate logs, $199,951.21 repaid, $0.00 bad debt); the 22 fixed- or fundamental-priced markets had 0. The CSV's 247/247 mainnet EV-1 rows equal the chain's Liquidate logs. The one looper (sUSDe/USDT, LLTV 0.915, $199.8K debt, LTV 0.9119 at the EV-1 start) was liquidated at 22:01:35Z (in the block where it first reached HF < 1, on the oracle's price() at every block): $199.8K repaid, $5229 lost to the liquidation incentive (27.1% of its $19.3K equity), $0 bad debt. Its Membrane counterparts (master `32056e97`; E = 0, so no recall; the sale at the oracle value with no slippage, bound_best) post that equity as collateral (spec §11 step 3), about 11.4× smaller than the loop; at the E1 line point (M = LLTV, no_delay, same LTV, debt $17.6K; it starts above B = M − 3pp, feasible only because B is no borrow limit on master, OQ-16) the counterpart sells $5285 of collateral at 22:04:35Z and pays $82 of keeper and protocol fees (landing LTV 0.8903); 3 of its delayed-class runs are still armed when EV-1 ends, so their rows hold no sale (the expiry on observed prices past the pull is a diagnostic).
- **Proxy sides:** 10823 engine runs have inputs on both proxy sides (e.g. the AMM-only PT sale, bound_worst, with the SY leg at NAV, bound_best); spec §7.1 labels them bound_worst (the highest). Such a row bounds the outcome on neither side: never quote it as a best or a worst case (spec §7.1). Every carry row is bound_worst through bridge_required_usd (the tracked-AUM exposure upper bound).

## What changed from 0.2.2

| 0.2.2 | 0.2.3 |
| --- | --- |
| recall_to_B (spec §8.2 recall sizing) defined in the engine, run in no grid block | the owner's direction of 2026-10-05 (OQ-18, not built) runs beside baseline in every block that has baseline: E4 core (every oracle), carry, transmuter, fill_bounds, size_10x; E3 every block, venue, leg, fill and rate scenario: 853,111 recall_to_B rows, each joined to its baseline twin on cell_key (only policy_scenario differs; the build stops if one has no twin) |
| recall_to_cure: not run | run as the lower bound in the E4 policies block (market oracle, both legs) and every E3 block: 155,817 rows |
| the bound pairing (spec §7.2) decided per (spec, cluster) | decided per pairing family (baseline, recall_to_B, recall_to_cure of the same cell): when a run of any of them reads a paired input, all are written on both sides, so a pair's cell keys differ in policy_scenario alone. E4: 47 baseline (spec, cluster) groups, E3: 0, are paired by a sibling only; their worst twin equals their best side on every outcome column (the build checks it), and the 0.2.2 worst-side counts in this file leave them out (429 such baseline call-replays on the best side, one row per engine run) |
| RESULTS: the recall question answered for the full-debt ask only | section "Recall ask: full debt (master today) vs to B (owner direction, not built)": per event and class, cures, X sold (code and consistent form), recall, landing LTV, fees split, Transmuter fee, P left deployed, ΔSALR; where the asks cure differently, by rule, with replay ids |
| replays / hypotheses carry baseline and the 0.2.2 counterfactuals | replays 2,010,144 rows, hypotheses 160,447 rows (recall_to_B cells score as rung 7, change policy:recall_to_B, counted apart in the clean-story line) |

- Every 0.2.2 number in the sections below is unchanged: baseline statements read baseline rows; the worst-side, L₀ > B and clean-story counts leave out the recall-ask rows and the 1,041 worst-twin cells of groups paired only by a recall-ask sibling (MANIFEST `validations.recall_ask.sibling_paired_cells` lists every such cell, both sides, by policy; read their best side as bound = none to reproduce 0.2.2). Table-wide totals (rows per table, MANIFEST `verdict_counts`, `bound_counts`, `label_counts`) include the new rows.

## What changed from 0.2.1 to 0.2.2

| 0.2.1 | 0.2.2 |
| --- | --- |
| EV-1 census `replays` and `positions` built on the committed rebuild (evidence.json's rounded fields; `E1_REPLAY_INPUT_TIER = committed`) | built on the owner's raw pull (`E1_REPLAY_INPUT_TIER = raw`, through the census input-stage port `src/calibration/rawCensus.ts`): every census_compat row equals evidence.json (2,350/2,350 rows) |
| census_compat includes 1,749 rows; 2 rows flip evidence.json's excluded flag | 1,751 rows, as evidence.json (1,751); 0 flips |
| census closes $54,161,136.76, the spec mechanism $28,643,122.91 (Δ −$25,518,013.85); 266 rows change their closed amount | census $54,161,184.99, spec $28,643,162.85 (Δ −$25,518,022.15); 268 rows change |
| the mechanism correction reported as totals | split by the contract rule that produces it (MANIFEST `validations.e1_correction_buckets`; E1 section) |
| `--no-gate1` writes the tier = committed spec rows | `--no-gate1` writes the tier = raw spec rows (the replay inputs); the committed tier is written only with gate 1, for its tier = committed hypotheses rows |

- **Claim.** Moving the replays from evidence.json's rounded fields (0.2.1) to the raw pull (0.2.2) adds 2 included accounts (1,749 → 1,751) and moves the census total by $48.23 ($54,161,136.76 → $54,161,184.99) and the spec total by $39.94 ($28,643,122.91 → $28,643,162.85); the mechanism correction keeps its sign (Δ −$25,518,013.85 → −$25,518,022.15).
  - **How / why:** the census line is LT = HF·D/C (build-evidence.ts:570) and it excludes an account when ltv0 ≤ LT (:615-617). evidence.json writes HF at 6 dp. 2 accounts (arbitrum; rebase 1 on both legs) have a raw HF of 0.9999999998 and 0.9999999944, which evidence.json writes as 1.000000: with HF = 1, LT = D/C = ltv0 and the committed rebuild excluded them; with the raw HF < 1, ltv0 > LT and the census includes them, as evidence.json does. On every other row the raw inputs lie inside the committed rounding box, so the totals move by input rounding only.
  - **Evidence:** arbitrum:3ef6e5b94c2a… (USDC/USDC, $29.74 debt: committed ltv0 0.7799633 = LT 0.7799633; raw ltv0 0.7800000002 > LT 0.7800000000; census $29.74, spec $17.83); arbitrum:408547638391… (USD₮0/USD₮0, $8.99 debt: committed ltv0 0.7797051 = LT 0.7797051; raw ltv0 0.7800000044 > LT 0.7800000000; census $8.99, spec $8.99). Census $48.23 = $38.73 on the 2 added rows + $9.51 of input rounding on the 1,749 rows both tiers include; spec $39.94 = $26.82 + $13.12 (largest single-row move $7.99). Rows whose closed amount differs between the mechanisms: 266 → 268 (2 only on the raw inputs, 0 only on the committed). Spec replay rows that sell at one tier only: 3 on the raw inputs, 0 on the committed; a selling spec row is bound_best (the sale at the oracle value), so the replay proxy counts move by that many rows. MANIFEST `validations.e1_tier_change`.
  - **Refuted if:** a raw HF ≥ 1 on either added account (the census would exclude it on the raw inputs too), or a row both tiers include whose raw input lies outside its committed rounding box (gate1-raw-report.json `committedAudit.inputsInsideBox` < rows).
  - **Does not show:** anything about the mechanism; it accounts for the release-to-release change only.

## What changed from 0.2.0 to 0.2.1

| 0.2.0 | 0.2.1 |
| --- | --- |
| the owner's raw Oct 10 pull (`inputs/oct10/`, OQ-14 (i)): in the repo, not read by the build | read by the build (`aave_liquidations_enriched.csv` 3,111 rows, `chainlink_rounds.csv` 343 rows, `morpho_liquidations.csv` 886 rows), each file's sha256 checked against `inputs/oct10/PROVENANCE.md` |
| gate 1 at tier = committed only | tier = raw added: 4,700 hypotheses rows (census_compat and spec per census row, `tier = raw`); membrane-app's census re-run on the raw pull reproduces evidence.json byte for byte; census_compat passes 2,350/2,350 (MANIFEST `validations.gate1_raw`) |
| gate 1 census_compat verdict at tier = committed: the literal ±0.005 rule (1,659 pass, 691 miss) | the rounding-envelope rule, as the amended spec §7.1 / §8.2 say: 2,350/2,350 pass; the literal verdict (1,659/2,350) stays in each row's `result` |
| E1 Morpho: MQ-7 market counts from `data/chain/e1` only | per-event rows from `morpho_liquidations.csv`: 3 positions, 3 observed incumbent rows, 22 Membrane counterpart rows (8 infeasible), 11 looper cells, 3001 EV-1 oracle_paths rows (the sUSDe/USDT market oracle's price() at every block) |
| the owner's files: not cross-checked | joined to `data/chain/e1` on every mainnet row (MANIFEST `validations.oct10_crosscheck`): 0 unexplained differences |
| spec-change requests in MANIFEST `shared_schema_gaps` (verdict `incomplete`, `positions.venue_id`, the Aave reserve flags, provenance labels, the mixed-proxy-sides rule, E1 `m_used = n/a`) | spec text now (spec appendix A57; MANIFEST `shared_schema_gaps_closed`); 3 gaps remain: 2 from the E1 Morpho rows, and the recall_to_cure sizing against spec §8.2 (release 0.2.3) |

## What changed from 0.1.0 to 0.2.0 (proxies retired and kept)

| 0.1.0 input | 0.2.0 |
| --- | --- |
| E4 positions from Wamia's API fixture | retired: `positions_t0` (Σ borrow shares = market totals in both markets); 149 loopers, the same count |
| venue liquidity: best/worst pair (venue pays all / nothing) | retired inside the pull: bbqUSDC's queue walk at every block t0 − 300 … t0 + 600 ($9.89M–$11.09M, stored totals, not accrued) under the §6.3 fill bound of each cell; kept after t0 + 600 as a pair (read by 15488 engine runs): bound = best holds the last walk, bound = worst pays nothing (19488 worst-side runs) |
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
| venues | 93 | `venues.csv`, `venues.jsonl` |
| venue_state | 18028 | `venue_state.csv.gz`, `venue_state.jsonl.gz` |
| transmuter_state | 6 | `transmuter_state.csv`, `transmuter_state.jsonl` |
| oracle_paths | 53892 | `oracle_paths.csv.gz`, `oracle_paths.jsonl.gz` |
| exit_curves | 1368 | `exit_curves.csv`, `exit_curves.jsonl` |
| positions | 2900 | `positions.csv`, `positions.jsonl` |
| replays | 2010144 | `replays.csv.gz` (JSONL dropped: > 4 MiB) |
| hypotheses | 160447 | `hypotheses.csv.gz` (JSONL dropped: > 4 MiB) |

- **E4:** 149 Morpho PT-reUSD-10DEC2026 loopers (debt ≥ $1,000) at block 25,829,822, in 15 clusters; 44 smaller positions excluded. 447 incumbent rows, 1837838 Membrane rows in 112971 cells (34719 engine runs; the others never breach on their oracle path).
- **E3:** 214 pure USD loops on Aave v3 Core (USD-family collateral only) in 32 clusters; 140 accounts that also post volatile collateral are listed, not scored. 214 incumbent rows, 166920 Membrane rows in 38064 cells.
- **E1:** 4700 census rows: every census account (2350) under mechanism = spec and census_compat, on the owner's raw pull (`inputs/oct10`, `E1_REPLAY_INPUT_TIER = raw`; its census_compat rows equal evidence.json on 2,350/2,350 rows); 25 Morpho rows: the observed Liquidate line of 3 USD-loop positions and their Membrane counterparts.
- **Grid:** `release` (780 E4 run specs, 150 E3 run specs; blocks in MANIFEST.json `grid`). One engine run writes one row per rate scenario. `--grid=full` runs the factorial.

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
- **Coarse ticks (all cells):** 1907 engine runs called on a tick coarser than one block (EV-4 after t0 + 2 h; EV-4s after the ramp + 1 h); their latency rounds up to the tick (label coarse_tick_call).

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

## Recall ask: full debt (master today) vs to B (owner direction, not built)

Master `32056e97` asks every `CuratorVault` in `deployedTo[]` for min(retrievable, D − repaid): Step 1.5 runs with the target set to the full debt (LiquidationEngine.sol:1314-1320, :1451-1454), and Step 2 narrows it to the restore target (current LTV L down to B = M − 3pp, `_getRepayQuantities`) only after the recall (:1748-1761, :2700-2737). The owner's direction of 2026-10-05 (spec OQ-18), verbatim: "The engine needs to only ask for what needs to be liquidated, not full debt." and "I should ask for the liquidation amount which is current LTV down to borrowable LTV." It is **not built**. `policy_scenario = recall_to_B` models it: the ask is min(retrievable, (D − B·C) − repaid) at the call's pre-recall state (a recall leaves C in place, so landing at B needs D − B·C = D(L − B)/L; a sale needs D(L − B)/(L(1 − B))). It is pre-fee and has no dMin floor (`pre_fee_no_dmin`, engine.ts RECALL_TO_B_SIZING; label `owner_direction_2026-10-05_not_built`): OQ-18 (a) whether the ask adds the call's fees and (b) whether dMin applies to it are open, and this release does not rule them; pre-fee matches master's sale target, which ignores fees (:2700-2702). The cure test is on L′ = (D − E)/C before the fees (:1623), and Step 9 then takes the fees from collateral (:1922-1931), so a delivered to-B ask lands at B·C/(C − fees): marginally above B on a large position, well above B on a small one, and above M (still liquidatable) once the fees exceed C(M − B)/M. Every step after Step 1.5 is master's: the recall-only cure lane when L′ ≤ M (:1603-1657) with its fee base min(R_liq, E) (:1653-1654), the TimerActive rollback of a non-curing mid-window recall (Cdp.sol:2370), the sale lane sized by master's rule on the post-recall state, and the monotone check (Cdp.sol:2494-2499). X sold is the **code form** (`exposed_usd`: the target D_pre·(L′ − B)/(L′(1 − B)) minus E, with the pre-recall D, :1748-1761, spec §4.3); the **consistent form** (`exposed_consistent_usd`: R_liq(D − E, C), the sale sized on post-recall debt, as the proposed R19 fix on `fix/le-partial-recall-sale-sizing` @ `c6bf2110` does, not merged) is given beside it. `recall_to_cure` (the ask sized in CDT to land at M after the cure-lane fees, before the Transmuter fee; spec §8.2 sizes it to R_cure, a deviation recorded in MANIFEST `shared_schema_gaps`) is the lower-bound counterfactual. Each recall_to_B cell has a baseline twin whose cell_key differs only in policy_scenario (a group is written on both proxy sides when a run of either reads a paired input, spec §7.2). **E1:** E = 0 (no deployedTo venue on any E1 row), so the ask is never sent and recall_to_B equals baseline by construction; no E1 recall_to_B rows are written (n/a). The events are scenarios, not probabilities.

### Reference cells: EV-4 / EV-4s on the market oracle, EV-3 on Aave Core USDC (master `32056e97` engine, MR-CODE, 1x, back, TM-unbound, bound none or best; one row per engine run; both LTV maps pooled)

Each cell reads "full-debt ask (master today) / to-B ask (owner direction, not built)". X is collateral **sold**, in dollars (code form; the to-B consistent form beside it). A cure still pays the keeper and protocol fee from collateral. Landing LTV is the first episode's. "fewer / more": pairs where only the full-debt ask cures / only the to-B ask cures.

| event | class | M | call-replays | cured | sold | X sold (code form) | X to B, consistent form (R19) | recalled | landing LTV, median | to B cures fewer / more |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| EV-4 | no_delay | 0.88 | 188 | 188 / 176 | 0 / 0 | $0 / $0 | $0 | $13.93M / $583.5K | 0.0529 / 0.8520 | 12 / 0 |
| EV-4 | no_delay | 0.96 | 62 | 62 / 61 | 0 / 0 | $0 / $0 | $0 | $10.67M / $416.3K | 0.0576 / 0.9313 | 1 / 0 |
| EV-4 | delayed_w04 | 0.86 | 123 | 123 / 112 | 0 / 0 | $0 / $0 | $0 | $12.32M / $519.8K | 0.0517 / 0.8317 | 11 / 0 |
| EV-4 | delayed_w04 | 0.9 | 128 | 128 / 124 | 0 / 0 | $0 / $0 | $0 | $16.14M / $654.1K | 0.0539 / 0.8714 | 4 / 0 |
| EV-4 | delayed_w95 | 0.4 | 31 | 31 / 31 | 0 / 0 | $0 / $0 | $0 | $2.95M / $241.9K | 0.0239 / 0.3708 | 0 / 0 |
| EV-4s | no_delay | 0.88 | 183 | 183 / 168 | 0 / 0 | $0 / $0 | $0 | $13.93M / $504.9K | 0.0525 / 0.8514 | 15 / 0 |
| EV-4s | no_delay | 0.96 | 60 | 60 / 57 | 0 / 0 | $0 / $0 | $0 | $10.52M / $349.3K | 0.0574 / 0.9310 | 3 / 0 |
| EV-4s | delayed_w04 | 0.86 | 120 | 120 / 108 | 0 / 0 | $0 / $0 | $0 | $12.60M / $465.8K | 0.0513 / 0.8314 | 12 / 0 |
| EV-4s | delayed_w04 | 0.9 | 117 | 117 / 114 | 0 / 0 | $0 / $0 | $0 | $16.07M / $568.3K | 0.0537 / 0.8709 | 3 / 0 |
| EV-4s | delayed_w95 | 0.4 | 27 | 27 / 27 | 0 / 0 | $0 / $0 | $0 | $2.94M / $232.8K | 0.0238 / 0.3706 | 0 / 0 |
| EV-3 | delayed_w04 | 0.9 | 2 | 2 / 2 | 0 / 0 | $0 / $0 | $0 | $3.91M / $138.2K | 0.0537 / 0.8706 | 0 / 0 |

Fees from collateral (keeper ramp, gas stipend, protocol liqFee), the master Transmuter fee on the recall conversion (1% usage fee at u = 0 under TM-unbound; f(u)·converted USDC only, Transmuter.sol:2385-2405, CuratorVault.sol:1641; the CDT buffer part pays none), and P left deployed: the borrower's vault claim at the event end (P = D at the start, spec §11 step 3), summed over the call-replays. ΔSALR is the to-B SALR minus the full-debt SALR of the same run under MR-DESIGN-a-seed ov0 (a design scenario, not code: MR-CODE accrues 0% on covered debt), median over the call-replays, in bps of the starting equity.

| event | class | M | keeper ramp | stipend | protocol fee | Transmuter fee | P left deployed at the end | ΔSALR to B − full, median |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| EV-4 | no_delay | 0.88 | $27.7K / $4074 | $3760 / $4640 | $39.9K / $5835 | $140.7K / $5894 | $740.7K / $14.23M (P $14.81M) | +106 bps (n 188) |
| EV-4 | no_delay | 0.96 | $43.7K / $3030 | $1240 / $1480 | $60.1K / $4163 | $107.8K / $4206 | $567.3K / $10.93M (P $11.35M) | +139 bps (n 62) |
| EV-4 | delayed_w04 | 0.86 | $19.9K / $3321 | $2460 / $2560 | $31.3K / $5198 | $124.4K / $5250 | $655.0K / $12.57M (P $13.10M) | +98 bps (n 123) |
| EV-4 | delayed_w04 | 0.9 | $32.7K / $4194 | $2560 / $2660 | $51.1K / $6541 | $163.0K / $6607 | $858.0K / $16.50M (P $17.16M) | +108 bps (n 128) |
| EV-4 | delayed_w95 | 0.4 | $1361 / $825 | $620 / $620 | $4049 / $2419 | $29.8K / $2443 | $156.7K / $2.89M (P $3.13M) | +43 bps (n 31) |
| EV-4s | no_delay | 0.88 | $918 / $143 | $3660 / $4940 | $34.6K / $5049 | $140.7K / $5100 | $740.6K / $14.30M (P $14.81M) | +103 bps (n 183) |
| EV-4s | no_delay | 0.96 | $1342 / $93 | $1200 / $1560 | $50.4K / $3493 | $106.3K / $3529 | $559.4K / $10.84M (P $11.19M) | +134 bps (n 60) |
| EV-4s | delayed_w04 | 0.86 | $695 / $116 | $2400 / $2460 | $28.2K / $4658 | $127.2K / $4705 | $669.6K / $12.92M (P $13.39M) | +99 bps (n 120) |
| EV-4s | delayed_w04 | 0.9 | $1189 / $152 | $2340 / $2400 | $44.4K / $5683 | $162.3K / $5740 | $854.4K / $16.51M (P $17.09M) | +108 bps (n 117) |
| EV-4s | delayed_w95 | 0.4 | $100 / $61 | $540 / $540 | $3831 / $2328 | $29.7K / $2352 | $156.3K / $2.89M (P $3.13M) | +39 bps (n 27) |
| EV-3 | delayed_w04 | 0.9 | $308 / $40 | $40 / $40 | $10.7K / $1382 | $39.5K / $1396 | $207.7K / $4.01M (P $4.15M) | +123 bps (n 2) |

- **Claim.** On EV-4 (the market oracle, master `32056e97` liquidation, 532 call-replays), the to-B ask cures 504 where the full-debt ask cures 532; it recalls $2.42M instead of $56.01M and lands at LTV median 0.8535 instead of 0.0536 (restored to about B, not de-levered, on most positions; 17 small positions land above M at their first cure and are called again); fees from collateral fall from $322.4K to $51.6K over 532 / 678 keeper calls (keeper ramp $125.4K / $15.4K, stipend $10.6K / $12.0K, protocol $186.4K / $24.2K; 26 of the 532 to-B runs pay more than their full-debt twin) and the master Transmuter fee from $565.8K to $24.4K; $57.12M of the $59.56M P stays deployed at the end against $2.98M; X sold $0 / $0 (to B, consistent form $0); ΔSALR (to B − full, MR-DESIGN-a-seed ov0) median +109 bps. On EV-4s: cured 507 / 474 of 507, X sold $0 / $0; on EV-3 (Aave Core USDC): cured 2 / 2 of 2, recalled $3.91M / $138.2K, X sold $0 / $0.
  - **How / why:** master's Step 1.5 sends each venue min(retrievable, repayTarget − totalRepaid) with repayTarget = the full debt (LiquidationEngine.sol:1314-1320, :1451-1454); recall_to_B sends min(retrievable, (D − B·C) − totalRepaid) (engine.ts recallToBTarget). D − B·C exceeds R_cure = D − M·C because B < M, so a vault that delivers the to-B ask leaves L′ = B ≤ M and the recall-only lane commits with no sale (:1603-1657), exactly where a full-debt ask does. The cure-lane fee base is min(R_liq, E) (:1653-1654): R_liq = (D − B·C)/(1 − B) under the full-debt ask (E ≥ R_liq), E = D − B·C under the to-B ask, so the fee falls by about 1/(1 − B) (≈ 14× at B = 93%) less the fixed stipend. The Transmuter fee is f(u) × the USDC converted (Transmuter.sol:2385-2405; CuratorVault.sol:1641), so it scales with the ask. The vault burns the borrower's shares for the value spent (CuratorVault.sol:1659-1668), so the claim not asked for stays deployed. At a call where the vault delivers less than R_cure, both asks take the same E and sell by the same rule: the same call (test/membrane.engine.test.ts, "recall_to_B at a venue that delivers less than R_cure"). The cure test is on L′ before the fees (:1623); Step 9 takes the fees from collateral (:1922-1931) and Cdp.sol:2494-2499 only checks that D/C did not rise, so a delivered to-B ask lands at B·C/(C − fees) (on master a little higher: the Transmuter fee leaves E 1% short of the ask). That is above M once fees > C(M − B)/M: with the $20 stipend alone below $587 of collateral at M = 0.88 and $640 at 0.96. The call still commits while fees ≤ C(L − B)/L (the monotone check), so between the two edges the cure commits, leaves the position above M at the same price, the keeper calls again, and each committed call pays the stipend again until one reverts LiquidationRaisedLtv and the position locks (test/membrane.engine.test.ts, "recall_to_B on a small position in the above-M band"). The full-debt ask has E up to D and lands near 0.
  - **Evidence:** filter `replays`: event_id = EV-4, protocol = membrane, oracle_id = incumbent, return_leg = master, rate_scenario = MR-CODE, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound, bound ∈ {none, best}, infeasible = false, n_calls > 0, policy_scenario ∈ {baseline, recall_to_B}, joined on cell_key with policy_scenario := baseline, member (size_usd, ltv) and k_first_s. Example: EV-4 no_delay 0.88 same_ltv, market oracle, master, 1x, back, TM-unbound, bound none, D $6929 at L₀ 0.8710: full-debt ask `r-2183d86a0c0dd99a51e7`: 1 call, episodes cure, recalled $6516, X $0.00, landing 0.0527; to-B ask `r-2ae811943dbb5c59c06b`: 1 call, episodes cure, recalled $238.14, X $0.00, landing 0.8527. Of the 947 single-episode to-B cures on master in the three reference slices, 0 land below B (the ask never exceeds D − B·C; fees and the Transmuter fee only push the landing up). Of the 947 pairs that cure in one call under both asks, 0 pay more fees from collateral under the to-B ask. Small positions: 29 to-B first landings in the three reference slices are above M (debt ≤ $516.41); 26 of them are called again and end locked by a LiquidationRaisedLtv revert, X $0. 56 of the 1041 reference pairs pay more fees from collateral under the to-B ask ($4790 against $1494); the largest gap: EV-4 no_delay 0.88 same_ltv, market oracle, master, 1x, back, TM-unbound, bound best, D $516 at L₀ 0.8773: full-debt ask `r-1548a3cd0dbf5847817a`: 1 call, episodes cure, recalled $485.68, X $0.00, landing 0.0547; to-B ask `r-6356acbe7d0f898f9255`: 24 calls, episodes cure → cure → cure → cure → cure → cure → cure → cure → cure → cure → cure → open, recalled $199.76, X $0.00, landing 0.8806; 13 curing calls reverted LiquidationRaisedLtv (first at 2026-08-25 04:36:35Z: D $516.41, C $586.52, ask $17.87, recalled $17.69, fees from collateral $20.19 > E·C/D $20.09), fees from collateral $224.05 against $25.11.
  - **Refuted if:** a recall_to_B single-episode cure on master whose landing_ltv is below B = M − 3pp (its ask would have exceeded D − B·C); or a pair where the vault delivered more than D − B·C to the full-debt ask at its first call and the to-B call did not take the recall-only lane; or a pair that cures in one call under both asks where the to-B call pays more fees from collateral (the same call, and the fee base min(R_liq, E) cannot grow when E shrinks); or a single-call to-B cure that lands above M on a position whose collateral at the call, C = (D − r_cure_usd)/M, is at least (M·fees + Transmuter fee)/(M − B) (then (D − E)/(C − fees) ≤ M: the fees and the Transmuter shortfall could not lift it above M). A run with several calls can pay more in all (each committed call pays the stipend again): the small-position band above is that case, not a refutation.
  - **Does not show:** today's Membrane behaviour: recall_to_B is the owner's direction of 2026-10-05, not built (OQ-18). The ask is pre-fee with no dMin floor; OQ-18 (a) fees in the ask and (b) dMin on the ask are open and not ruled here. X is master's code-form sale; the consistent form is the unmerged R19 proposal. EV-4 holds bbqUSDC's walk past t0 + 600 on this side (bound best); the worst side is below. The event is a scenario, not a probability.

### Every other block that has baseline (full-debt ask / to-B ask, one row per engine run, feasible call-replays)

- **E4 worst side** (bbqUSDC pays nothing after t0 + 600, the SY leg sold on Curve; market oracle, master, 1x, back, TM-unbound): cured 482 / 450 of 528; sold 13 / 27; X sold $19.4K / $28.7K; recalled $16.54M / $1.63M; fees from collateral $69.9K / $28.2K. A group whose own runs read neither paired input but whose sibling did has a worst twin equal to its best side (checked by the build).
- **E4, the six other oracles** (core block, master, 1x, back, TM-unbound): cured 3113 / 2915 of 3113; X sold $0 / $0; recalled $361.08M / $13.43M; Transmuter fee $3.65M / $135.6K.
- **E4 carry** (master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates; not one system on any branch yet; MR-CARRY ov0): cured 1039 / 979 of 1039; recalled $113.20M / $4.58M; Transmuter fee $0 / $0 (fee-free conversion on carry); fees from collateral $498.2K / $85.8K; P left deployed $5.96M / $114.58M.
- **E4 TM-launch-1** (master and carry): cured 2078 / 1957 of 2078; Transmuter fee $1.13M / $45.8K; recalled $225.27M / $9.12M.
- **E4 TM-launch-10** (master and carry): cured 2078 / 1957 of 2078; Transmuter fee $1.13M / $45.8K; recalled $225.27M / $9.12M.
- **E4 fill_rule front** (master): cured 1039 / 978 of 1039; recalled $112.07M / $4.54M.
- **E4 fill_rule prorata** (master): cured 1039 / 978 of 1039; recalled $112.07M / $4.54M.
- **E4 10x line by serve rank** (subject + 9 cluster-median clones in one vault; the clones run the same ask as the subject): first cured 1039 / 978 of 1039; median cured 1039 / 978 of 1039; last cured 891 / 978 of 1039.
- **E3, the other blocks:** steakUSDC venue cured 2 / 2 of 2; carry cured 2 / 2 of 2; fill bounds front and prorata cured 4 / 4 of 4.
- **Rolled-back recall over the reference slices** (`recall_rolled_back_usd`, §4.1: the largest per episode, summed over episodes): $0 / $2865, by class delayed_w04 $0.00 / $721.12, delayed_w95 $0.00 / $0.00, no_delay $0.00 / $2144. By the revert that rolled it back (summed over the reverting calls): cure-lane LiquidationRaisedLtv 0 / 184 calls, $0.00 / $2941 (the small-position mechanism above; LiquidationEngine.sol:1603-1657, Cdp.sol:2494-2499); LiquidationRaisedLtv after a sale 0 / 0 calls, $0.00 / $0.00; TimerActive (master Cdp.sol:2370, a mid-window call that does not cure; unchanged under the to-B ask) 0 / 0 calls, $0.00 / $0.00. Runs with more than one episode (a second breach after a cure): full 0, to B 68.

### Where the two asks cure differently (every block; one row per engine run; feasible call-replays)

| event | side | line | call-replays | to B cures fewer | why (fewer) | to B cures more | why (more) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| EV-3 | best / none | 1x | 10 | 0 | — | 0 | — |
| EV-4 | best / none | 10x first | 532 | 28 | cure_lane_raised_ltv 28 | 0 | — |
| EV-4 | best / none | 10x last | 532 | 20 | cure_lane_raised_ltv 20 | 71 | clones_drain_vault 71 |
| EV-4 | best / none | 10x median | 532 | 28 | cure_lane_raised_ltv 28 | 0 | — |
| EV-4 | best / none | 1x | 5051 | 275 | cure_lane_raised_ltv 275 | 0 | — |
| EV-4 | worst | 10x first | 108 | 17 | cure_lane_raised_ltv 17 | 0 | — |
| EV-4 | worst | 10x last | 119 | 11 | cure_lane_raised_ltv 11 | 31 | clones_drain_vault 31 |
| EV-4 | worst | 10x median | 108 | 17 | cure_lane_raised_ltv 17 | 0 | — |
| EV-4 | worst | 1x | 321 | 130 | cure_lane_raised_ltv 130 | 0 | — |
| EV-4s | best / none | 10x first | 507 | 33 | cure_lane_raised_ltv 33 | 0 | — |
| EV-4s | best / none | 10x last | 507 | 24 | cure_lane_raised_ltv 24 | 60 | clones_drain_vault 60 |
| EV-4s | best / none | 10x median | 507 | 33 | cure_lane_raised_ltv 33 | 0 | — |
| EV-4s | best / none | 1x | 6374 | 408 | cure_lane_raised_ltv 408 | 0 | — |
| EV-4s | worst | 10x first | 504 | 51 | cure_lane_raised_ltv 27, rebreach 24 | 0 | — |
| EV-4s | worst | 10x last | 504 | 15 | rebreach 9, cure_lane_raised_ltv 6 | 41 | clones_drain_vault 41 |
| EV-4s | worst | 10x median | 504 | 21 | cure_lane_raised_ltv 12, rebreach 9 | 346 | clones_drain_vault 346 |
| EV-4s | worst | 1x | 6329 | 237 | cure_lane_raised_ltv 135, rebreach 102 | 0 | — |

- **Claim.** The to-B ask cures fewer than the full-debt ask in 1348 of 23049 call-replays: 1204 revert LiquidationRaisedLtv on the curing recall (small positions), 144 re-breach a venue that pays less, 0 lose the vault's liquidity to positions served earlier in the 10x line, 0 other. It cures more in 549 (clones_drain_vault 549).
  - **How / why:** **re-breach** (144): the position keeps its leverage: the first call cures, then either a later price fall breaches M again (the cure landed at or below M) or the fees of a small position left it above M at its first cure, so the keeper calls again at once; a later call's recall falls short of R_cure, so it sells. Two cases, by the first to-B landing: (i) 144 of the 144 landed at or below M (at about B on a large position, above B by about B·fees/C on a small one) and a later price fall breached M again; (ii) 0 landed above M at their first cure, because the fees exceeded C(M − B)/M (B·C/(C − fees) > M; the cure test is before the fees, LiquidationEngine.sol:1623, :1922-1931), so the next tick called again with no fall needed. Row by row (any attribution), 235 lost cures sold at a later call; 62 of them (EV-4 23, EV-4s 39) had a first to-B landing above M, and the rule above files 62 of those under cure-lane LiquidationRaisedLtv, because a curing call reverted before the sale. The full-debt ask pulled up to the whole debt at the first breach, so its position sits near LTV 0 and never breaches again. On the worst side bbqUSDC pays nothing after t0 + 600, and the first call took the DV's idle USDC (the DV pays idle first, then its venue, then its CDT buffer, DeploymentVaultBase._payout :729-756). At the second call the vault's probe still counts the DV's CDT buffer (maxWithdraw, DeploymentVaultBase.sol:452-457), which a USDC vault cannot credit (B7), so the call delivers 0 and bans the vault for 1 day with its pointer (Cdp.sol:3510-3538); that call and every later one sell by master's rule (below dMin = $2,000 of debt the rule repays the whole debt). The ban is global (Cdp.sol:3534-3536): on a 10x line the first position whose re-breach call meets the empty DV bans the vault for every position in it. Selling-call venue state: the vault reported liquidity and delivered 0, so the call banned it 36; no venue left in deployedTo[] (an earlier ban removed the pointer) 66; the vault was banned by an earlier call 32; no sale yet: the episode is open at the path end 10. **cure-lane LiquidationRaisedLtv** (1204; debt $205.42–$724.66, collateral at the first revert $229.86–$645.05): the curing recall reverts LiquidationRaisedLtv: on the recall-only lane the keeper ramp, the $20 stipend and liqFee leave collateral (LiquidationEngine.sol:1645-1656), and with a small E the fee exceeds E·C/D, so D/C rises (Cdp.sol:2494-2499) and the call rolls back with its recall. With E = D − B·C delivered, the call reverts while fees > C(L − B)/L at the calling LTV L (equivalently (φ·E + stipend)·D > E·C, φ = ramp + liqFee), that is with the $20 stipend below about L·$20/(L − B) of collateral at that call ($587 at L = M = 0.88, $640 at 0.96, less when L is further above M); between that edge and M·fees/(M − B) the cure commits but lands above M, so the position is called again at the same price (the headline claim above). The edge applies at the reverting call: 597 of the 1204 committed at least one to-B cure before it, whose fees shrank the collateral ($56.8K from collateral over the 1204 rows against $29.1K for their full-debt twins). The full-debt ask has E up to D, far above the stipend, so its recall cures. A dMin floor on the ask (OQ-18 (b), open) would make the ask min(D, 2,000) for such positions and remove this mechanism. 
  - **Evidence:** cure-lane revert: EV-4 no_delay 0.88 same_ltv, market oracle, master, 1x, back, TM-unbound, bound none, D $255 at L₀ 0.8592: full-debt ask `r-3d09ef3613dc767dcd5c`: 1 call, episodes cure, recalled $240.02, X $0.00, landing 0.0568; to-B ask `r-c91646aede92f8c07638`: 1 call, episodes open, recalled $0.00, X $0.00, landing n/a; 1 curing call reverted LiquidationRaisedLtv (first at 2026-08-25 04:48:23Z: D $255.21, C $289.85, ask $8.83, recalled $8.75, fees from collateral $20.09 > E·C/D $9.93) | EV-4 no_delay 0.88 same_ltv, market oracle, master, 1x, back, TM-unbound, bound none, D $255 at L₀ 0.8592: full-debt ask `r-0a8928348fdab09c6e16`: 1 call, episodes cure, recalled $240.02, X $0.00, landing 0.0569; to-B ask `r-2c3a316fed6da3755c4a`: 1 call, episodes open, recalled $0.00, X $0.00, landing n/a; 1 curing call reverted LiquidationRaisedLtv (first at 2026-08-25 04:49:11Z: D $255.21, C $289.50, ask $9.14, recalled $9.04, fees from collateral $20.11 > E·C/D $10.26). re-breach: EV-4s no_delay 0.88 same_ltv, market oracle, master, 1x, back, TM-unbound, bound worst, D $771 at L₀ 0.8778: full-debt ask `r-af2fd993d2250838a204`: 1 call, episodes cure, recalled $725.24, X $0.00, landing 0.0540; to-B ask `r-91c6781114c616df82cb`: 2 calls, episodes cure → sale, recalled $26.04, X $745.08, landing 0.8704; selling call at 2026-08-25 07:48:47Z recalls $0.00 against R_cure $0.01 (the vault reported liquidity and delivered 0, so the call banned it) | EV-4s no_delay 0.88 same_ltv, market oracle, master, 1x, back, TM-unbound, bound worst, D $771 at L₀ 0.8778: full-debt ask `r-d65aaf5b7dfe1724e533`: 1 call, episodes cure, recalled $725.24, X $0.00, landing 0.0540; to-B ask `r-82f8a414ade74bdf46dd`: 2 calls, episodes cure → sale, recalled $26.08, X $745.04, landing 0.8704; selling call at 2026-08-25 07:50:23Z recalls $0.00 against R_cure $0.05 (the vault reported liquidity and delivered 0, so the call banned it). Filter `replays`: protocol = membrane, policy_scenario ∈ {baseline, recall_to_B}, rate_scenario = MR-CODE or (MR-CARRY and ov0), infeasible = false, n_calls > 0, baseline cured = true and recall_to_B cured = false, joined on cell_key with policy_scenario := baseline, size_usd, ltv, k_first_s.
  - **Refuted if:** a re-breach pair whose to-B row has one episode (n_calls = 1 and cured = false would be a first-call sale, which the full-debt ask would share); or a cure-lane revert pair where the to-B recall's fees from collateral are at most E·C/D; or a pair on the best side whose later to-B call found the vault holding more than R_cure.
  - **Does not show:** a forecast: these are replays of scenario paths; the to-B ask is the owner's direction, not built, pre-fee and with no dMin floor; the worst side is a bound (zero venue liquidity past the pull), not an observation.

- **Claim.** The to-B ask cures in 549 call-replays where the full-debt ask does not (clones_drain_vault 549).
  - **How / why:** First-come inside one vault (10x line): the full-debt clones served earlier take the DV's USDC, the subject's call gets less than R_cure (0 and a ban when only the DV's CDT buffer is left, B7) and sells; under the to-B ask each clone takes only D − B·C, so the vault still holds the subject's cure.
  - **Evidence:** EV-4 no_delay 0.88 same_ltv, market oracle, master, 10x last, back, TM-unbound, bound best, D $516 at L₀ 0.8773: full-debt ask `r-8c9b8c5a5e5daa27e2d2`: 2 calls, episodes sale, recalled $0.00, X $516.41, landing 0.1687; selling call at 2026-08-25 04:46:59Z recalls $0.00 against R_cure $9.73 (the vault reported liquidity and delivered 0, so the call banned it); to-B ask `r-c0e78effb35323dd86f6`: 2 calls, episodes cure → cure, recalled $46.27, X $0.00, landing 0.8822 | EV-4 no_delay 0.88 same_ltv, market oracle, master, 10x last, back, TM-unbound, bound worst, D $516 at L₀ 0.8773: full-debt ask `r-ed26250a67e0e89d67f2`: 2 calls, episodes sale, recalled $0.00, X $516.41, landing 0.1722; selling call at 2026-08-25 04:46:59Z recalls $0.00 against R_cure $9.73 (the vault reported liquidity and delivered 0, so the call banned it); to-B ask `r-e3b2cd9c598c4bd843eb`: 2 calls, episodes cure → cure, recalled $46.27, X $0.00, landing 0.8822. Filter: the pairs of the table above with baseline cured = false and recall_to_B cured = true.
  - **Refuted if:** a 10x pair where the subject's to-B call is banned out as the full-debt one is (the clones would then not have left liquidity).
  - **Does not show:** the 10x clones are synthetic (spec §4.4: nine cluster-median positions in one vault); a forecast of the owner's direction, not built.

### recall_to_cure, the lower bound (counterfactual, not built: the ask sized in CDT to land at M after the cure-lane fees)

- **E4 reference** (market oracle, master and carry, 1x, back, TM-unbound): full-debt ask / to cure: cured 2078 / 1487 of 2078; recalled $225.27M / $6.46M; landing LTV median 0.0484 / 0.8800; keeper calls 2078 / 176299; fees from collateral $996.3K / $3.57M; Transmuter fee $1.13M / $32.6K. The to-B ask on the same slice: cured 1957 of 2078, recalled $9.12M, landing LTV median 0.8530.
- **By leg.** Carry (fee-free conversion): to cure cures 961 of 1039, 961 of them landing exactly at M; the other 78 revert LiquidationRaisedLtv (1 after a sale); keeper calls 87578. Master: 526 of 1039 cure and all 526 of those land above M (by at most 0.113%); the other 513 revert LiquidationRaisedLtv (2 after a sale); keeper calls 88721. So 513 of the 591 non-cures are master rows. On E3, 8 of the 10 to-cure cures land above M, all master.
- **How / why.** The ask E* solves (D − E*)/(C − fee(E*)) = M with the cure lane's fees (keeper ramp, $20 stipend, liqFee; engine.ts recallToCureSize), in CDT and before the Transmuter fee. On carry the conversion is fee-free, so E = E* and the position lands at M. On master the vault converts the USDC at f(u) = 1% (TM-unbound; Transmuter.sol:2385-2405) and delivers about 0.99·E* (the CDT buffer part pays none), so the call still passes the pre-fee cure test (L′ ≤ M, LiquidationEngine.sol:1623) but lands just above M, still liquidatable at the same price: the next call asks a few dollars, pays the stipend from collateral, and once the stipend exceeds E·C/D it reverts LiquidationRaisedLtv (Cdp.sol:2494-2499) and the position locks until the price moves. On both legs a position at M is called again on any later tick with a lower price, and each committed call pays the stipend and the ramp again; its fees from collateral can exceed the full-debt ask's.
- It is **not** the smallest ask that cures at the call: the cure test is before the fees, so a bare R_cure = D − M·C recall cures whenever the monotone check passes (test/membrane.engine.test.ts, "a bare R_cure recall cures at the call"). It is the smallest ask that lands at or below M after the cure lane's fees, on carry. Spec §8.2 sizes recall_to_cure to R_cure; this package sizes it after the fees (RECALL_TO_CURE_SIZING = cure_after_fees), a deviation recorded in MANIFEST `shared_schema_gaps`. Not a policy anyone proposed; the owner's direction is the to-B ask (OQ-18).

## Clean-story test

Real passes for every cell with a feasible member. Material is decided in the MR-DESIGN siblings of each cell (a-seed and a-track, both ov values for a base cell): ΔSALR + calm gap × h/365 > 0, medians over each sibling's replays; with h unknown (E3) only when ΔSALR and the calm gap share a sign. Honest passes when every sibling carries SALR and the calm gap beside the exposed slice and the fees. **One sentence fails on every cell: no owner-signed sentence exists**, so the best verdict a cell can reach is near_miss; a pass needs the owner's sentence.

| event / change / verdict | cells |
| --- | --- |
| e1 / baseline replay / incomplete | 8 |
| e1 / baseline replay / miss | 4 |
| e3 / baseline replay / incomplete | 1092 |
| e3 / baseline replay / miss | 1924 |
| e3 / baseline replay / near_miss | 9672 |
| e3 / recall_to_B (owner direction 2026-10-05, not built) / incomplete | 1092 |
| e3 / recall_to_B (owner direction 2026-10-05, not built) / miss | 1924 |
| e3 / recall_to_B (owner direction 2026-10-05, not built) / near_miss | 9672 |
| e3 / recall_to_cure (lower bound, counterfactual) / incomplete | 1092 |
| e3 / recall_to_cure (lower bound, counterfactual) / miss | 1924 |
| e3 / recall_to_cure (lower bound, counterfactual) / near_miss | 9672 |
| e4 / baseline replay / miss | 8742 |
| e4 / baseline replay / near_miss | 39513 |
| e4 / baseline replay, worst twin of a sibling-paired group / miss | 260 |
| e4 / baseline replay, worst twin of a sibling-paired group / near_miss | 547 |
| e4 / policy counterfactual / miss | 1459 |
| e4 / policy counterfactual / near_miss | 7206 |
| e4 / recall_to_B (owner direction 2026-10-05, not built) / miss | 8366 |
| e4 / recall_to_B (owner direction 2026-10-05, not built) / near_miss | 40539 |
| e4 / recall_to_B (owner direction 2026-10-05, not built), worst twin of a sibling-paired group / miss | 11 |
| e4 / recall_to_B (owner direction 2026-10-05, not built), worst twin of a sibling-paired group / near_miss | 146 |
| e4 / recall_to_cure (lower bound, counterfactual) / miss | 1375 |
| e4 / recall_to_cure (lower bound, counterfactual) / near_miss | 4730 |
| e4 / recall_to_cure (lower bound, counterfactual), worst twin of a sibling-paired group / miss | 33 |
| e4 / recall_to_cure (lower bound, counterfactual), worst twin of a sibling-paired group / near_miss | 44 |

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
  - 10755 cells: Real fails: every member is infeasible at this M (no Membrane position)
  - 1374 cells: Material fails (margin < 0); One sentence: no owner-signed sentence (the release drafts none); the test fails until the owner signs one
  - 1092 cells: Material: ΔSALR and the calm gap differ in sign and holding days are unknown
  - 8 cells: Material: no MR-DESIGN sibling exists for EV-1 (E1 SALR and calm history are not built; no grid writes one)
- **Claim constraints (spec §14) for any story drawn from these rows:**
  - Name the code base: a master line says master `32056e97`; a carry line says "master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates; not one system on any branch yet". The no-delay class, the paid recall-only lane and the monotone check exist on master only.
  - Never say the spread cannot go negative (covered debt accrues 0% on both, but venue losses reach depositors; do not cite `docs/CARRY-SPINE-DESIGN.md:125`).
  - No bond pays a borrower's negative spread, on either code base; do not say "bonds were dropped" (OQ-5).
  - Never say the curator bond covers venue losses: it returns about bond/AUM of a realized loss, pro rata; say "partly, pro rata" (OQ-11).
  - Never say lender yield is guaranteed: the lender bridge is required but its vault debit is not wired.
  - The exposed slice is sold from collateral: say so, in dollars. A recall that cures still pays the keeper and protocol fee from collateral: say that too.
  - Borrow cost is not 0%: quote the scenario (MR-DESIGN here); if quoting the code, list what deploying costs (protocol and curator legs, the Transmuter fee on recall, the DV buffer pre-conversion fee, liquidation fees, and on Carry the stress surcharge on undeployed debt).
  - Name the return-leg fee: master 1–5% on the recall conversion, Carry 0 there; on both, each DV pays the public Transmuter fee when it pre-converts half its buffer to CDT (`rebalanceBuffer`, `DeploymentVaultBase.sol:711`), and the recall probe haircuts 5% (B15).
  - No DEX return leg: no code base has one (§11.8.3); do not describe one as current or planned until OQ-17 is ruled.
  - The four events are scenarios, not probabilities.
  - Never promise an 8h window at the 96% line: on master launch USD collateral is no-delay; an 8h window exists on owner-listed segments at cap ≤ 90% and, in today's code, on autonomous listings. Do not claim it for an autonomous listing inside its 90-day onboarding window (owner Ruling E removes the delay there; not built); after graduation give M, and say that while w = 0.95 the keeper gets only the stipend below T on master (B12).
  - 93% is not a borrow limit: on master a borrower can borrow up to the 96% line and be liquidated on the next accrual tick (OQ-16); never present B = M − 3pp as the borrow limit.
  - Say what a partial recall does: on today's code a mid-window partial recall is rolled back; a committed partial recall is an owner-proposed change that is not built (OQ-2).
  - Say that recall closes the loop: recall pulls up to the whole debt at breach, so a cured position is de-levered, not restored. The owner's direction (2026-10-05, OQ-18) is to ask only down to B: describe it only as a planned change that is not built, and quote it from recall_to_B rows.
  - Name the venue chain: the `CuratorVault`, its DeploymentVault, then the external venue under it.

## E1 (Oct 10–11 2025: the Aave census, the owner's raw pull, the E1 chain pull, Morpho USD loops)

### Gate 1 (spec §8.2): census_compat against membrane-app's census, at both tiers

| tier | inputs | rule (the hypotheses verdict) | rows pass | literal ±0.005 rows pass | meta totals | gate 1 |
| --- | --- | --- | --- | --- | --- | --- |
| committed | evidence.json's rounded fields + prices-1m.json | rounding envelope: categorical exact, USD ±0.005 of the published value for some input in the row's committed rounding box | 2,350/2,350 | 1,659/2,350 | 0 unexplained by rounding (63 outside ±0.005) | pass |
| raw | `aave_liquidations_enriched.csv` + `chainlink_rounds.csv` + prices-1m.json | categorical exact, USD within 1e-9 relative of the unrounded census re-run | 2,350/2,350 | 2,350/2,350 | 259/259 recomputed meta values equal (0 unmatched) | pass |

- **tier = committed:** No logic difference: every mismatch on all 2350 rows is reproduced by the same code inside the row's committed-input rounding box. The census_compat hypotheses rows carry the rounding-envelope verdict, the spec's rule at this tier (§7.1, §8.2), and record the literal verdict in `result`. The committed files round the inputs as well as the outputs: healthFactor at 6 dp moves B by about 4e-7, about 2e-6 × collateral in repay, so a literal cent match is out of reach on most rows above about $2.5k of collateral (data/calibration/gate1-summary.md).
- **tier = raw:** the inputs are the owner's files (`aave_liquidations_enriched.csv` 3,111 rows, sha256 equal to PROVENANCE.md; `chainlink_rounds.csv` 343 rows, sha256 equal to PROVENANCE.md). membrane-app's build-evidence.ts (vendored at `28c674d1`; adapted only in its file paths and imports, plus an additive capture of the unrounded rows) re-run on them reproduces evidence.json byte for byte (sha256 `85603cacb2adeba0…`, 96,960 JSON leaves, 0 differ). census_compat on the raw inputs: categorical fields equal on 2,350/2,350 rows, USD fields at most 0 relative from the unrounded re-run and at most $0.004996 from the published cents; 0 residual mismatches (evidence_rounding, input_drift, census_bug, logic_difference). The census code audits find no census bug on this data: its naive CSV split reads every line as RFC 4180 does (aave_liquidations_enriched.csv 3112/3112, chainlink_rounds.csv 344/344), and its round-log order is block order. Rows that price a leg from the seed (prices-1m.json minute 0, written at the grid's decimals) because no in-window round precedes them, per census run: headline 0/2350, alignmentBlockNMinus1 0/2350, aaveAnchored 0/2350, liquidityBound 0/2350, wstethMarket 4/2350 (wstETH/ETH 4); meta.anchor points read off the seed, per round rule: N-2 0/107, N-1 0/107, N 0/107, N-logIndexFilter 0/107 (the seeds equal the chain's last round before the window at the grid's decimals, oct10-crosscheck.json).
- **What tier = raw settled that tier = committed could not:**
  - all 691/691 committed-tier literal misses (1,296/1,296 mismatched fields on 695 rows) pass: they were input rounding, not mechanism. The raw inputs lie inside the committed rounding box on 2,350/2,350 rows; the committed cause label names an input that alone breaks the match on 1,204/1,296 fields (the rest: rounding_hf_6dp → usd 81, rounding_hf_6dp → combined 11).
  - the categorical flips of the committed rebuild do not occur: categorical fields equal on 2,350/2,350 rows (committed tier: 2,346/2,350), and census_compat includes 1,751 rows, as evidence.json does (the committed rebuild: 1,749; the replays now run on these raw rows, What changed from 0.2.1 to 0.2.2).
  - 146/146 values the committed tier could not reproduce now equal both the published and the re-run value: the round-log anchor residuals (N−1 rule: median |residual| 0.8147%, p90 3.2254%), the wstETH market-feed sensitivity (priced $54,263,951.31, 3 movers; 4 of its rows price the STETH/ETH leg from the seed, as the census does), the Aave-anchored sensitivity (priced $17,489,009.25); in all, 259/259 recomputed meta totals and sensitivity scalars equal the published ones.
  - every published per-row number is the census's own rounding of the unrounded value (49,350/49,350 field-rows), so the 5 dp liqLine and ltv0 are rounding, not a different computation; evidence.json sums cent-rounded rows: the unrounded headline membraneClosedUsd is $54,161,184.994868 against the published $54,161,185.13 (rounding, not a mismatch).

### Replay inputs: the owner's raw pull (`E1_REPLAY_INPUT_TIER = raw`, since release 0.2.2)

- **Claim.** All 2,350 EV-1 census replays run on the owner's raw pull (`E1_REPLAY_INPUT_TIER = raw`), and every census_compat replay row equals membrane-app's evidence.json row for the same account (2,350/2,350 rows, 1,751/1,751 included rows, 0 excluded-flag flips).
  - **How / why:** `src/replay/e1.ts` rebuilds each account from `aave_liquidations_enriched.csv` + `chainlink_rounds.csv` (sha256 checked against `inputs/oct10/PROVENANCE.md`) through `src/calibration/rawCensus.ts`, a port of the census input stage (build-evidence.ts:425-512 parse, :567-622 per account), with no rounding, then walks census_compat (the vendored cureWalk). These files are the census's own inputs: membrane-app's build-evidence.ts re-run on them reproduces evidence.json byte for byte. So each row's walk is the census's unrounded walk, and the census's own `toFixed(2)` of it is the published cent.
  - **Evidence:** on every row sales, first-sale minute, outcome, breaches and the excluded flag are equal (mismatches: sales 0, closedAtIndex 0, outcome 0, breaches 0, excluded 0, membraneClosedUsd 0, membraneOneRepayUsd 0); closed and one-repay USD are equal after `toFixed(2)` (largest distance from the published cent $0.004996). Σ of the rows' cents over the 1,751 included rows is $54,161,185.13, evidence.json `meta.cureModel.headline.membraneClosedUsd` is $54,161,185.13; Σ unrounded is $54,161,184.994868 (the $0.14 is evidence.json summing cent-rounded rows). Filter: `replays` with event_id = EV-1 and mechanism = census_compat; MANIFEST `validations.e1_census_parity`.
  - **Refuted if:** a census_compat row of `replays.csv.gz` whose exposed_usd rounds to a cent other than evidence.json's membraneClosedUsd for that account, or whose n_calls differs from its sales (`test/replay.e1.raw.test.ts` checks every committed row); or an owner file whose sha256 differs from PROVENANCE.md (the loader refuses to read it).
  - **Does not show:** that the census models Aave's or Membrane's liquidation correctly (it sells at the oracle value, with no fee, every minute); it certifies the replay inputs and the walk only.

### Mechanism correction on the replay inputs (spec engine on master `32056e97`, E = 0, deploy fees, no_delay above a 90% line else delayed 4%; the sale clears at the oracle value with no slippage, census parity, so the spec rows are bound_best)

- **Claim.** On the 1,751 accounts the census includes, the spec mechanism (master `32056e97`, E = 0: no recall venue, so this tests the liquidation path alone) sells $28.64M of collateral (X, at the oracle value with no slippage: bound_best) where the census sells $54.16M (Δ −$25.52M); it also pays $1.11M of keeper and protocol fees from collateral and writes $307.6K of bad debt. 22 accounts held by the monotone check account for −$26.44M of Δ, more than all of it.
  - **How / why:** a liquidation call reverts LiquidationRaisedLtv when it would raise D/C (Cdp.sol:2494-2499). With E = 0 a sale raises D/C when its haircut per repaid dollar (keeper ramp min((L − T)/L, 20%) with T = M·1.04 on the delayed class and M on no-delay, + liqFee 1% + stipend, LiquidationEngine.sol:1821-1835) exceeds 1/L − 1. The 22 accounts start at LTV 0.834–0.939 against census lines 0.49–0.77, so on 22/22 of them the ramp + liqFee alone exceed the bound at the first call. 20 of 22 have no price series and run on a held price (E1_NO_SERIES_PATH), so they never reach L ≥ 1, where the seize-all close skips the check (OQ-12); none of the 22 is ever sold. The census has no such check and sells each at t0.
  - **Evidence:** the largest, mainnet:a557bb7df33b… (AAVE/USDC, $34.86M debt, LTV 0.9118, line 0.76, no price series): ramp 13.3% + liqFee 1% > bound 9.67%; the census sold $25.74M at t0, 97.4% of the 22 rows' $26.44M. Negative control (the same runs with liqFee, stipend and keeper ramp set to 0, e1.ts feeFreeSpecRun): 22/22 lock rows sell, $26.43M against the census's $26.44M (12 of them the census amount to 1e-6), so the fee legs are what trips the check. The rest of Δ by mechanism (the E1 section's table): fee-first sales that exhaust collateral −$226.4K (145 rows), extra sales +$1.13M (40 rows), timers still armed when the census grid ends −$3370 (48 rows), 15 rows +$18.0K not attributed. Filter: `hypotheses` with tier = raw, change = spec, and result.spec.outcome = held-raised-ltv-lock; MANIFEST `validations.e1_correction_buckets`.
  - **Refuted if:** the AAVE/USDC account's call at LTV 0.9118 does not raise D/C (ramp + liqFee ≤ 9.67%), or a price series for AAVE on Oct 10 takes it to L ≥ 1 inside the grid; either lets it sell and shrinks Δ by up to $25.74M.
  - **Does not show:** recall (E = 0); a sale price (bound_best); what the no-series accounts would do on a real price path (the held price is an assumption); any rate or frequency: the event is a scenario, not a probability.

| bucket (first test met) | why the spec differs (contract rule) | rows | census sold | spec sold (X) | Δ | spec fees | spec bad debt |
| --- | --- | --- | --- | --- | --- | --- | --- |
| monotone_lock | every sale reverts LiquidationRaisedLtv (Cdp.sol:2494-2499); the census has no such check | 22 | $26,438,397.57 | $0.00 | −$26,438,397.57 | $0.00 | $0.00 |
| timer_open_at_grid_end | the delayed-class timer is armed and has not expired when the census grid ends (LiquidationEngine.sol:1712-1720) | 48 | $3,370.47 | $0.00 | −$3,370.47 | $0.00 | $0.00 |
| fee_first_bad_debt | fees leave the collateral before the sale (LiquidationEngine.sol:1922-1928); the sale takes what is left (:2275); the rest is bad debt (Cdp.sol:2428-2436) | 145 | $1,116,902.85 | $890,548.37 | −$226,354.48 | $233,443.33 | $307,582.49 |
| extra_sales | the spec sells more times: after a sale sized for B (LiquidationEngine.sol:2700-2710) the fee legs land the position above B, on most rows above M, and the keeper sells again | 40 | $4,123,868.63 | $5,256,008.74 | $1,132,140.11 | $436,253.00 | $0.00 |
| equal | both close the same amount (|Δ| ≤ $0.005) or neither sells | 1,481 | $21,783,886.25 | $21,783,886.25 | $0.00 | $421,013.40 | $0.00 |
| other | not attributed row by row in this release | 15 | $694,759.21 | $712,719.48 | $17,960.27 | $15,740.08 | $0.00 |
| **all included** |  | 1,751 | $54,161,184.99 | $28,643,162.85 | −$25,518,022.15 | $1,106,449.80 | $307,582.49 |

- **Claim.** On 145 accounts the spec sells $226.4K less than the census and ends each in a full close with bad debt ($307.6K in all), because its fees come out of the collateral before the sale.
  - **How / why:** a call takes the keeper ramp, the $20 stipend and liqFee 1% from the collateral (LiquidationEngine.sol:1831-1835, deducted at :1922-1928) before the sell wall reads it; the sale sells at most the collateral left (:2275), so when the repay target plus the fees exceeds the collateral the call sells all of it and the rest of the debt is bad debt at the full close (Cdp.sol:2428-2436). The census charges no fee and, at L ≥ 1, sells the whole collateral value (calibration/vendor/membrane.ts:153-154).
  - **Evidence:** 121 of the 145 rows carry less than $2,000 of debt, where the $20 stipend is a large share of the collateral; 18 start underwater (L ≥ 1). The largest, mainnet:2c4179f7df26… (USDC/USDC, $518,202.59 debt, LTV 1.0713): fees $101,600.08, the sale $382,114.58 = the census's $483,714.66 − the fees, bad debt $136,088.01. Negative control (fee legs set to 0): the spec sells $1.10M on these rows against the census's $1.12M (125/145 rows the census amount to 1e-6), and the bad debt falls to $83.5K: the debt above the collateral value of the underwater rows, which no sale can cover.
  - **Refuted if:** a row in this bucket whose spec fees plus its census sale are less than its collateral at the call (the collateral would cover both and the sale would not be cut short), or a fee-free run that still sells less than the census on most rows.
  - **Does not show:** what the bad debt costs anyone (it is before any waterfall), or fees other than master's deploy values (liqFee 1%, $20 stipend, ramp cap 20%).

- **Claim.** On 40 accounts the spec sells more times than the census and sells $1.13M more; on 34 of them the fee legs leave the position above its line after a sale sized to land at B, so the keeper sells again.
  - **How / why:** the repay is sized to land at B = M − 3pp as if only the repaid collateral left: R = D·(L − B)/(L·(1 − B)) (LiquidationEngine.sol:2703-2710). The fee legs take more collateral, so the call lands at (D − R)/(C − R − fees) > B. The contract expects this to stay "marginally above B … still below maxLtv" (LiquidationEngine.sol:2700-2701); when the fee legs are a large share of the repay (12.3% on the largest row below) it lands above M, the position is liquidatable again, and the keeper sells again. The census lands at B exactly and stops.
  - **Evidence:** 34/40 rows land above M after the first spec sale; the other 6 land at or below M and sell again after the price falls further (the engine holds debt flat inside the event, so only a price move re-breaches). The largest, mainnet:f61a08a530da… (WBTC/USDC, $1,683,825.77 debt; at its first sale D $1,683,825.77, C $1,981,014.03, LTV 0.8500, M 0.7250, B 0.6950): the sale repays R = $1,006,536.54 (the census's single sale: $1,006,536.71); without the fee collateral it would land at (D − R)/(C − R) = 0.6950 = B; the fee legs take $123,711.02 more, so it lands at (D − R)/(C − R − fees) = 0.7961 > M; the spec sells 2 times, $1,298,483.35 in all, with $143,504.00 of fees. Negative control (fee legs set to 0): 39/40 rows sell no more times than the census, 33 the census amount to 1e-6, $4.13M in all against the census's $4.12M.
  - **Refuted if:** the largest row's first sale without the fee collateral, (D − R)/(C − R), lands anywhere but B, or with the fees it lands at or below M (then a held price would not re-breach it).
  - **Does not show:** whether the extra sales help the borrower (they retire more debt and sell more collateral, at the oracle value: bound_best).

- **Claim.** On 48 accounts the spec sells nothing where the census sells $3,370.47: all 48 are armed when the census grid ends, and on 40 the grid ends before the delay window can expire.
  - **How / why:** a line at or below 90% runs the delayed class (w = 4%): a breach below T = M·1.04 arms a timer of 8 h (LiquidationEngine.sol:1712-1720) and the sale waits for its expiry plus the keeper's latency; when the census grid ends first, the spec holds. The census sells at the grid end or, with no price series, at t0.
  - **Evidence:** 48/48 rows are armed when the grid ends; on 40 of them the grid holds fewer than 482 minutes after t0 (the 480-minute window plus two keeper steps); the other 8 are not attributed row by row.
  - **Refuted if:** one of the 40 rows whose grid ends within 482 minutes of t0 is not armed at the grid end.
  - **Does not show:** what happens after the grid (no prices past it); the census grid end is its own convention, not a market event.

- **The tier = raw spec rows in `hypotheses` are these runs:** their summary (gate 1 tier = raw) is $54,161,184.99 census, $28,643,162.85 spec on 1,751 included rows, 268 rows changed, 1,231 first sales moved, 70 sold under one mechanism only, equal to the replays.
- **tier = committed spec rows (`hypotheses` only, the evidence.json rebuild):** on the 1,749 rows census_compat includes on the rounded inputs (2 rows flip evidence.json's excluded flag, What changed from 0.2.1 to 0.2.2) the census closes $54,161,136.76 and the spec $28,643,122.91 (Δ −$25,518,013.85). No replay row is built on these inputs.
- E1 M is each account's census line (LT = hf·D/C), so an E1 census cell mixes members with different M (m_used = n/a, spec §7.1).

### The owner's raw pull against the E1 chain pull (calibration/oct10Crosscheck.ts; MANIFEST `validations.oct10_crosscheck`, `data/calibration/oct10-crosscheck.json`)

- **Aave LiquidationCalls (mainnet, key tx_hash and log_index):** 902/902 chain rows matched, 0 owner-only, 0 chain-only. Raw amounts, wallets (hashed with the chain pull's dev salt), assets, blocks and the USD totals are exact on every matched row. The owner's pre-position reads net the same user's earlier liquidations in the same block: pre_debt_raw 865/902 (+37 owner nets earlier same block repaid debt), pre_collateral_raw 866/902 (+36 owner nets earlier same block seized collateral); the owner's intra_block_seq counts per (block, user, debt asset) on 3,111/3,111 rows, the chain's per (block, user); health_factor 852/902 (+50 float formatting of the same wad). Matched is not equal: 808/902 rows are equal in every field, 94 differ only by these rules. arbitrum 938, base 470, optimism 801 rows (2,209) have no chain counterpart (the E1 pull is mainnet only).
- **Morpho Liquidates (mainnet):** 247/247 chain rows matched, 247/247 equal in every field; 21 owner-only rows lie outside the chain pull's blocks 23,549,570…23,552,570 (the owner's mainnet rows span 23,546,538…23,557,068); 0 chain-only. base 618 rows have no chain counterpart.
- **Chainlink rounds:** 343/343 rounds matched on (aggregator, round); round_id = phase << 64 | aggregator round on 343/343; the owner's feed labels name the aggregators BTC/USD = "BTC / USD", ETH/USD = "ETH / USD", wstETH/ETH = "STETH / ETH"; answer (raw int) 343/343, answer_float 340/343 (+3 float formatting of the same answer) (340/343 rounds equal in every field). The census seeds equal the chain's last round before the window at the grid's decimals for 3/3 feeds.
- **Unexplained differences: 0.** Every other difference is a named rule checked on each row.

### Morpho USD loops (the owner's `morpho_liquidations.csv`, `data/chain/e1`; spec §8.1 (c), MQ-7)

- **Screen:** 886 Liquidate rows (mainnet 268, base 618), mainnet 247, base 581 inside EV-1 (mainnet by block; Base, which the E1 chain pull does not cover, by the same clock times). USD loops in EV-1 (USD-yielding collateral against a USD debt asset: the spec §11 step 3 lists, plus labeled tokens beyond them, MQ-11): 1 × sAMM-USDC/cUSDO/USDC LLTV 0.86 on base (beyond the lists); 2 × sUSDe/USDT LLTV 0.915 on mainnet (spec list); outside EV-1, not selected: sUSDf/USDf on mainnet at block 23,546,538. The other 882 rows are not USD loops (the collateral is not USD-yielding or the debt is not a USD asset).
- **MQ-7 (answered from data/chain/e1):** 10 of the 32 USDe-family Morpho markets on mainnet priced their collateral with a market-price oracle on Oct 10 2025 (PT-pUSDe-16OCT2025/USDC 0.915, PT-sUSDE-27NOV2025/USDC 0.915, PT-pUSDe-16OCT2025/USDC 0.86, sUSDe/USDT 0.915, PT-USDe-27NOV2025/USDC 0.915, PT-pUSDe-16OCT2025/USDe 0.915, PT-sUSDE-27NOV2025/USDT 0.915, PT-sUSDE-27NOV2025/USDe 0.915, PT-sUSDE-27NOV2025/USDtb 0.915, PT-tUSDe-25SEP2025/USDC 0.915); only sUSDe/USDT 0.915 had liquidations in EV-1: 2 Liquidate logs, $199,951.21 repaid, 171515.24 collateral units seized, $0.00 bad debt, $5,232.18 liquidation-incentive cost at the oracle (loan units at $1). The 22 fixed-or-fundamental-priced markets had 0. The CSV's 247/247 mainnet EV-1 rows equal the chain's Liquidate logs (raw amounts, shares, LLTV and the borrower hash), 0 chain-only.
- **Incumbent, observed (Morpho Blue, bound none):**
  - sUSDe/USDT LLTV 0.915 on mainnet, $199.8K debt, LTV 0.9119 at the EV-1 start (block 23,549,570; position read on chain, unchanged until its liquidation): 1 Liquidate at 2025-10-10 22:01:35Z, $199.8K repaid, $5229 liquidation-incentive cost (27.1% of the position's $19.3K equity), $0 bad debt; liquidatable and liquidated in the same block (the oracle's price() at every block of EV-1).
  - sUSDe/USDT LLTV 0.915 on mainnet, $126 debt, LTV 0.9118 at the EV-1 start (block 23,549,570; position read on chain, unchanged until its liquidation), below the $1,000 looper floor: 1 Liquidate at 2025-10-11 03:17:23Z, $126 repaid, $3 liquidation-incentive cost (27.0% of the position's $12 equity), $0 bad debt; liquidatable from 22:01:35Z (the oracle's price() at every block of EV-1), 5.3 h before it was taken.
  - sAMM-USDC/cUSDO/USDC LLTV 0.86 on base, $176 debt, LTV 0.8600 at its liquidation (the debt the liquidation saw, after Morpho accrued interest inside it, at the price Morpho's LIF implies; no Base pull), below the $1,000 looper floor: 1 Liquidate at 2025-10-11 05:24:41Z, $176 repaid, $8 liquidation-incentive cost (26.9% of the position's $29 equity), $0 bad debt; no oracle path on this chain (no Base pull).

**Membrane counterparts of the sUSDe/USDT looper** (master `32056e97`, baseline, MR-CODE, TM-unbound; E = 0: no recall, so this tests the liquidation path alone; the sale clears at the oracle value with no slippage, so a selling row is bound_best; one-block keeper latency, 12 s, on the market oracle's price() at every block of EV-1, so the breach is the first block with L > M and the call the next block, spec §4.1). Each posts the looper's $19.3K equity as collateral (spec §11 step 3), so it is about 11.4× smaller than the loop: compare fees and the slice sold as shares of that equity, not with the loop's dollars. X is collateral sold, in dollars. The last column is a diagnostic, not a row: a delayed-class run still armed when EV-1 ends (2025-10-11 06:03:35Z, block 23,552,570), re-run on the market oracle's observed price() at every block past the pull (E1M_BLOCK_READS, through block 23,552,870).

| class | M | ltv_map | start LTV | debt | breach | sale | X sold | fees | landing LTV | expiry past the pull (diagnostic) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| no_delay | 0.88 | same_ltv | infeasible (L > M) | n/a | n/a | no sale | n/a | n/a | n/a | — |
| no_delay | 0.88 | same_buffer | 0.8769 | $16.9K | 22:04:23Z | 22:04:35Z | $4029 | $67 | 0.8538 | — |
| no_delay | 0.96 | same_ltv | 0.9119 | $17.6K | never | no sale | $0 | $0 | n/a | — |
| no_delay | 0.96 | same_buffer | 0.9569 | $18.5K | 22:04:23Z | 22:04:35Z | $8746 | $125 | 0.9412 | — |
| delayed_w04 | 0.86 | same_ltv | infeasible (L > M) | n/a | n/a | no sale | n/a | n/a | n/a | — |
| delayed_w04 | 0.86 | same_buffer | 0.8569 | $16.5K | 22:04:23Z | armed, open at the EV-1 end | $0 | $0 | n/a | 2025-10-11 06:04:47Z: $3439 sold, $54 fees |
| delayed_w04 | 0.9 | same_ltv | infeasible (L > M) | n/a | n/a | no sale | n/a | n/a | n/a | — |
| delayed_w04 | 0.9 | same_buffer | 0.8969 | $17.3K | 22:04:23Z | armed, open at the EV-1 end | $0 | $0 | n/a | 2025-10-11 06:04:47Z: $4522 sold, $65 fees |
| delayed_w95 | 0.4 | same_ltv | infeasible (L > M) | n/a | n/a | no sale | n/a | n/a | n/a | — |
| delayed_w95 | 0.4 | same_buffer | 0.3969 | $7659 | 22:49:47Z | armed, open at the EV-1 end | $0 | $0 | n/a | no sale on the reads past the pull |
| no_delay (E1 line) | 0.915 | same_ltv | 0.9119 | $17.6K | 22:04:23Z | 22:04:35Z | $5285 | $82 | 0.8903 | — |

- **sUSDe/USDT on mainnet ($126 debt, below the looper floor, not scored):** 5 of 7 feasible counterparts call, 3 sell (X $33.48 in all, fees $0.33); 4 are infeasible (L > M).

- **sAMM-USDC/cUSDO/USDC on base ($176 debt):** no Membrane counterpart (no oracle path: Base is not in the E1 chain pull (mainnet only)).

- **Not built:** E1 Morpho SALR, calm gap and holding days (null); a membrane_core sUSDe oracle path (the counterparts run on the market oracle); recall (E = 0); Base counterparts (no Base pull).

### Aave on chain and the cross-asset rows

- **Aave EV-1 liquidations on chain:** 799 LiquidationCalls, $117.35M repaid at AaveOracle N−1 prices; 3 with USD-yielding collateral ($39.9K).
- **Cross-asset rows** (volatile collateral) are labeled rung 5 (8-Hour Carry segment) and kept out of looper scoring. E1 looper cells stay `incomplete` (no E1 SALR or calm history is built), or `miss` where every member is infeasible at the cell's M.

## What is proxied (every remaining proxy and named assumption)

Replay rows by proxy: none 1188689, bound_worst 665066, bound_best 156389; by bound: none 1537527, worst 236383, best 236234. A replay's proxy is the highest among its inputs (spec §7.1): the oracle path, the venue liquidity it read (when it called), a venue value past the pull end (bound_best when held on the best side, bound_worst when zero on the worst side), the sale model (when the run read it: the AMM-only PT sale is bound_worst, the SY leg bound_best at NAV and bound_worst on Curve), and the carry bridge rule (bound_worst, on every row with bridge_required_usd). 10823 engine runs have inputs on both sides (label proxy_sides_mixed): spec §7.1 keeps proxy = bound_worst (the highest), but such a row bounds the outcome on neither side: never quote it as a best or a worst case.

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
| e1_minute_grid_residual | label | median |residual| 0.8147% of price (proxy_err_usd = that × collateral) | EV-1 census spec replays |
| e1_keeper_latency | label | 12 s first / 12 s expiry, quantized to the 60 s grid on census rows | EV-1 census spec replays and the EV-1 Morpho Membrane replays (e1morpho.ts) (on the market oracle's price() at every block, so exact to the block: breach_to_sale_s = k_first) |
| e1_sale_discount | bound_best | 0: the sale clears at the oracle value, no slippage (census parity) | EV-1 census spec replays and the EV-1 Morpho Membrane replays (e1morpho.ts) that sell (proxy bound_best) |
| e1_m_used | label | M = the census line inverted from Aave's health factor per account … | every EV-1 census row |
| e1_recall | label | E = 0 (no deployedTo venue) | every EV-1 census replay and the EV-1 Morpho Membrane replays (e1morpho.ts) |
| e1_census_commit | label | 28c674d10b80f9e3350782fa013a44890a7184e1 | every EV-1 census row |
| e1_replay_input_tier | label | raw: the EV-1 census replays and positions are built on the owner's… | every EV-1 census replay and position |
| e1m_source | label | inputs/oct10/morpho_liquidations.csv sha256 8e5b0bc20625… (owner de… | every EV-1 Morpho row |
| e1m_usd_loop_screen | label | USD-yielding collateral (spec §11 step 3 list, clusters.ts, PT-*) a… | EV-1 Morpho row selection (label e1m_usd_yielding_beyond_lists on rows beyond the lists) |
| e1m_start_position | label | Morpho position() at block 23549570 equals the CSV pre-liquidation … | EV-1 Morpho mainnet positions and counterparts |
| e1m_debt_basis | label | stored_market_totals_at_start_block: debt = toAssetsUp(borrowShares… | EV-1 Morpho positions.ltv / size_usd and counterparts |
| e1m_oracle_path | label | market oracle price() at every block of EV-1 (3,001 blocks, 17 pric… | EV-1 Morpho replays (incumbent t_breach_ts, Membrane runs); the after-pull diagnostic on the same reads past the pull |
| e1m_loan_usd | label | LOAN_ASSET_USD = 1 for USDC, USDT (the oracle quotes collateral in … | every EV-1 Morpho USD value |
| e1m_class_points | label | MQ-5 points (no_delay 0.88 / 0.96, delayed_w04 0.86 / 0.90, delayed… | EV-1 Morpho Membrane replays |
| e1m_base_rows | label | base_rows_in_ev1_by_timestamp; Base is not in the E1 chain pull: po… | EV-1 Morpho Base rows (positions.ltv / size_usd, the incumbent row) |
| gate1_raw_inputs | label | the owner's raw pull, inputs/oct10/aave_liquidations_enriched.csv (… | every EV-1 census replay and position (E1_REPLAY_INPUT_TIER = raw, through the census input-stage port calibration/rawCensus.ts) and the gate 1 tier = raw hypotheses rows (MANIFEST validations.gate1_raw) |
| provenance_slot_estimated | label | provenance:slot_estimated | events: EV-2.start_block:estimated, EV-2.end_block:estimated, EV-3.end_block:rule_fallback, EV-3.end_ts:rule_fallback; EV-4s tick blocks |
| salr_nav_pt | label | PT NAV mark = the market oracle (EV-4: observed price(); EV-4s: the… | every E4 salr_bps |
| rate_scenario_in_salr_only | label | the engine holds debt flat inside an event; rate scenarios enter sa… | every Membrane replay |
| rate_variants_written | label | MR-CARRY stress gate_u95/u100 and bond carry_design equal stress of… | carry rows |
| synthetic_layer_state_reference | label | venue_state rows of the synthetic CuratorVaults and DVs show the §6… | venue_state rows with a cv-syn-* or dv-* venue_id |
| walk_accrual_basis | label | stored market totals, not accrued: the walk under-states the vault'… | every MetaMorpho queue-walk value (E4 bbqUSDC walk, E3 steakUSDC hourly) |
| proxy_sides_mixed | label | rows whose inputs sit on both proxy sides (e.g. the AMM-only PT sal… | replays with label proxy_sides_mixed |

## What is still missing

- **EV-2:** not pulled (vault and market ids per chain, MQ-7).
- **Owner rows off mainnet:** 2,209 Aave rows (Arbitrum, Optimism, Base) and 618 Morpho Base rows of the owner's files have no chain counterpart (the E1 pull is mainnet only), and 21 owner-only Morpho mainnet rows lie outside the chain pull's blocks: they rest on the owner's pull alone. The E1 census replays run on the raw inputs (`E1_REPLAY_INPUT_TIER = raw`); the committed rebuild is kept for the tier = committed gate 1 hypotheses rows only.
- **E1 mechanism correction:** 15 included rows (+$18.0K of Δ) are not attributed to a contract rule row by row; the 20 no-series lock accounts run on a held price (no Oct 10 price series for their collateral in the census grid).
- **E1 Morpho:** 5 delayed-class counterpart runs are still armed when EV-1 ends and are written open (their expiry past the pull is a MANIFEST diagnostic, not a row; spec-change request for a rule); no Base counterpart (no Base pull); no membrane_core sUSDe path; no recall (E = 0); no E1 SALR, calm gap or holding days, so E1 looper cells stay `incomplete`.
- **E3 holding days:** no closed-position history before the start block; Material on E3 is decided only where ΔSALR and the calm gap share a sign.
- **E3 Membrane oracle:** the USDe leg is the deepest Curve pool's mid sampled every 25 blocks (3,600 s TWAP); Uniswap and FRAX / crvUSD-quoted pools are not compared; USDT / DAI underlyings are held at $1; the P0 oracle's halt or unsafe states are not modeled (spec §8.2: always safe, bound_best).
- **Vault walk after t0 + 600 (E4):** not pulled; written as a pair (held = best, zero = worst). Vault V2 adapters (82% of the USDC market's supply) are Membrane-reachable 0 (B2) and modeled as detection only.
- **Synthetic vault state per call:** venue_state holds the CuratorVault / DV start split at a reference Σ; the state after each keeper call is per replay and not written.
- **Calm windows:** 30 days, not 90 (E4: the markets are 71–77 days old; E3: the pull took 30).
- **Owner sign-off:** no one-sentence story is signed, so no cell can pass.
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
