# Gate 1 — census_compat vs the oct10 census (tier = raw)

Target: `github.com/The-Membrane/membrane-app` `evm-migration` @ `28c674d1`, `public/data/oct10-2025/evidence.json` (sha256 `85603cacb2adeba0…`), re-run from the owner's raw pull: `inputs/oct10/aave_liquidations_enriched.csv` (3111 rows, sha256 `6c103a21d83956da…`, matches PROVENANCE.md), `inputs/oct10/chainlink_rounds.csv` (343 rows, sha256 `a87b9f193ce0d126…`, matches PROVENANCE.md), with the committed `prices-1m.json`. Spec: docs/RESEARCH-RECALL-COVERAGE-DATASET.md §8.2, §8.1 'Raw E1 pull', OQ-14. Built by `src/calibration/gate1Raw.ts`; full detail in `gate1-raw-report.json`. The committed tier is `gate1-summary.md`.

## Result

- The census re-run on the owner's raw pull (membrane-app build-evidence.ts @ 28c674d1, vendored, adapted only in paths and imports) reproduces evidence.json byte for byte (sha256 85603cacb2adeba0…, 96960 JSON leaves): inputs/oct10/aave_liquidations_enriched.csv and chainlink_rounds.csv are the files the census read.
- census_compat at tier = raw (the census input stage ported onto the typed loaders, the census_compat walk): spec tier = raw rule (categorical exactly; USD within 1e-9 relative of the unrounded re-run): 2350/2350 rows pass (1751/1751 census-included); max relative USD difference 0.00e+0. Gate 1 at tier = raw PASSES.
- Spec literal rule against the published evidence.json (categorical exactly; USD within ±0.005): 2350/2350 rows pass (1751/1751 census-included); categorical fields match on 2350/2350; max |ours − published| membraneClosedUsd $0.004995, membraneOneRepayUsd $0.004996 (the cents rounding of evidence.json itself, ≤ 0.005).
- Residual mismatches: none (0 evidence_rounding, 0 input_drift, 0 census_bug, 0 logic_difference).
- Whole-cohort rebuilds against the re-run's unrounded rows: headline exact (2350 rows, max rel 0.0e+0); alignmentBlockNMinus1 exact (2350 rows, max rel 0.0e+0); aaveAnchored exact (2350 rows, max rel 0.0e+0); wstethMarket exact (2350 rows, max rel 0.0e+0); liquidityBound exact (2350 rows, max rel 0.0e+0); headline walk inputs identical on 2350/2350 rows (1741434/1741434 ratio cells equal).
- Meta totals and sensitivity scalars recomputed by census_compat with the census's arithmetic: 259/259 equal the re-run and 259/259 the published meta within 1e-9 relative (259 of them exactly); the other 306 meta leaves (texts, concentration and wallet tables, per-asset medians) are covered by the re-run's byte identity.
- Values the committed tier could not reproduce, now reproduced: 146/146 (meta.anchor residuals by block rule and price class, exactMatchToAnyRound, coverage; meta.sensitivity.wstethMarketFeedMembraneClosedUsd priced/allIncluded/deltas/movers; aaveAnchored; liquidityBound with the unrounded cap table; the alignment corner's Aave side).
- Committed-tier audit: the raw inputs lie inside the committed rounding box on 2350/2350 rows; of the 1296 committed-tier field mismatches on 695 rows the raw tier resolves 1296; 691/691 committed literal misses pass at tier = raw: the committed misses were input rounding, not mechanism. The committed cause label (the first rounding corner that reproduces the published value) names an input that alone breaks the match on 1204/1296 fields; on the rest the label was a sufficient corner but the cause is another input alone or only the joint rounding (rounding_hf_6dp -> usd 81, rounding_hf_6dp -> combined 11).
- Census code audits: its naive CSV split equals the RFC 4180 parse on every line (aave_liquidations_enriched.csv 3112/3112, chainlink_rounds.csv 344/344); the round log's (ts, block, log) order is its (block, log) order, so its early stop is exact; the documented in-force rule gives the census's p_state / p_liq on 2350/2350 rows. Rows that price a leg from the seed (prices-1m.json minute 0, rounded to the grid's decimals) because no in-window round precedes them, per census run: headline 0/2350, alignmentBlockNMinus1 0/2350, aaveAnchored 0/2350, liquidityBound 0/2350, wstethMarket 4/2350 (wstETH/ETH 4); meta.anchor points read off the seed, per round rule: N-2 0/107, N-1 0/107, N 0/107, N-logIndexFilter 0/107.
- Mechanism correction on the raw inputs (mechanism = spec, E = 0; written as change = spec rows, verdict n/a, a result and not a gate failure): over the 1751 census-included rows the census closes $54161184.99 and the spec mechanism $28643162.85 (Δ $-25518022.15); 268 rows change their closed amount, 1231 move their first sale, 70 sell under one mechanism only.
- Every published per-row number is the census's own rounding of the unrounded value (2 / 5 / 6 / 8 decimals by field, build-evidence.ts:731-768): the re-run's on 49350/49350 field-rows, census_compat's on 49350/49350; the 5 dp liqLine / ltv0 / fractions and the 6 dp healthFactor / prices in evidence.json are rounding, not a different computation.
- evidence.json rounds each row to cents before summing: the unrounded headline membraneClosedUsd over 1751 included rows is $54161184.994868 vs the published $54161185.13 (Δ $-0.135132); census_compat reproduces the census's rounded-sum arithmetic, so this is reported, not a mismatch.

| Verdict rule | Rows pass | Totals not matched | Gate 1 |
| --- | ---: | ---: | --- |
| tier = raw: categorical exact, USD ≤ 1e-9 relative of the unrounded re-run (spec §8.2) | 2350/2350 | 0 | pass |
| literal: categorical exact, USD ±0.005 of the published cents | 2350/2350 | 0 | pass |

## Per field (all rows)

| Field | = published | = re-run | Residuals |
| --- | ---: | ---: | --- |
| outcome | 2350/2350 | 2350/2350 | — |
| closedAtIndex | 2350/2350 | 2350/2350 | — |
| breaches | 2350/2350 | 2350/2350 | — |
| sales | 2350/2350 | 2350/2350 | — |
| excluded | 2350/2350 | 2350/2350 | — |
| membraneClosedUsd | 2350/2350 | 2350/2350 | — |
| membraneOneRepayUsd | 2350/2350 | 2350/2350 | — |

## Whole-cohort rebuilds (census_compat vs the re-run, unrounded)

| Mode | Rows | Categorical mismatches | Max relative difference | Within 1e-9 |
| --- | ---: | ---: | ---: | --- |
| headline | 2350 | 0 | 0.00e+0 | yes |
| alignmentBlockNMinus1 | 2350 | 0 | 0.00e+0 | yes |
| aaveAnchored | 2350 | 0 | 0.00e+0 | yes |
| wstethMarket | 2350 | 0 | 0.00e+0 | yes |
| liquidityBound | 2350 | 0 | 0.00e+0 | yes |

## Values the committed tier could not reproduce

| Path | Published | Re-run | census_compat (raw) | Match |
| --- | ---: | ---: | ---: | --- |
| meta.sensitivity.alignment.blockNMinus1.aaveClosedUsd | 49984555.01 | 49984555.01 | 49984555.01 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.priced | 54263951.31 | 54263951.31 | 54263951.31 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.allIncluded | 86233890.14 | 86233890.14 | 86233890.14 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.pricedDeltaUsd | 32072705.01 | 32072705.01 | 32072705.01 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.allIncludedDeltaUsd | 32072705.01 | 32072705.01 | 32072705.01 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.pricedAccounts | 749 | 749 | 749 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.allIncludedAccounts | 1752 | 1752 | 1752 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.0.account | "mainnet:dceda90dba7a7171ac03233c75f084861d3cc99b833c70e250ddbbdeca9443f0" | "mainnet:dceda90dba7a7171ac03233c75f084861d3cc99b833c70e250ddbbdeca9443f0" | "mainnet:dceda90dba7a7171ac03233c75f084861d3cc99b833c70e250ddbbdeca9443f0" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.0.collSymbol | "wstETH" | "wstETH" | "wstETH" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.0.deltaUsd | 24452675.76 | 24452675.76 | 24452675.76 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.0.outcomeWrap | "cured-then-held" | "cured-then-held" | "cured-then-held" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.0.outcomeMarketFeed | "sold-at-band" | "sold-at-band" | "sold-at-band" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.1.account | "mainnet:6a7dc663f98284fd182a36c8586fbf4d1940a5e07d5ca9f6bcbcc52b85345742" | "mainnet:6a7dc663f98284fd182a36c8586fbf4d1940a5e07d5ca9f6bcbcc52b85345742" | "mainnet:6a7dc663f98284fd182a36c8586fbf4d1940a5e07d5ca9f6bcbcc52b85345742" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.1.collSymbol | "wstETH" | "wstETH" | "wstETH" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.1.deltaUsd | 7430647.02 | 7430647.02 | 7430647.02 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.1.outcomeWrap | "cured-then-held" | "cured-then-held" | "cured-then-held" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.1.outcomeMarketFeed | "sold-at-band" | "sold-at-band" | "sold-at-band" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.2.account | "mainnet:e2e6237d9053c4851e0c35c127b42347e673466e5eb1b37ab22875ccc4720ec3" | "mainnet:e2e6237d9053c4851e0c35c127b42347e673466e5eb1b37ab22875ccc4720ec3" | "mainnet:e2e6237d9053c4851e0c35c127b42347e673466e5eb1b37ab22875ccc4720ec3" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.2.collSymbol | "wstETH" | "wstETH" | "wstETH" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.2.deltaUsd | -2490857.18 | -2490857.18 | -2490857.18 | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.2.outcomeWrap | "sold-immediately-unlocated-line" | "sold-immediately-unlocated-line" | "sold-immediately-unlocated-line" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.2.outcomeMarketFeed | "cured-then-held" | "cured-then-held" | "cured-then-held" | yes |
| meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.length | 3 | 3 | 3 | yes |
| meta.sensitivity.aaveAnchored.priced.accounts | 748 | 748 | 748 | yes |
| meta.sensitivity.aaveAnchored.priced.aaveClosedUsd | 34685232.67 | 34685232.67 | 34685232.67 | yes |
| meta.sensitivity.aaveAnchored.priced.membraneClosedUsd | 17489009.25 | 17489009.25 | 17489009.25 | yes |
| meta.sensitivity.aaveAnchored.priced.membraneOneRepayUsd | 45815023.96 | 45815023.96 | 45815023.96 | yes |
| meta.sensitivity.aaveAnchored.allIncluded.accounts | 1751 | 1751 | 1751 | yes |
| meta.sensitivity.aaveAnchored.allIncluded.aaveClosedUsd | 47453657.29 | 47453657.29 | 47453657.29 | yes |
| meta.sensitivity.aaveAnchored.allIncluded.membraneClosedUsd | 49458948.08 | 49458948.08 | 49458948.08 | yes |
| meta.sensitivity.aaveAnchored.allIncluded.membraneOneRepayUsd | 77784962.79 | 77784962.79 | 77784962.79 | yes |
| meta.sensitivity.aaveAnchored.pricedDeltaUsd | -4702237.05 | -4702237.05 | -4702237.05 | yes |
| meta.sensitivity.aaveAnchored.allIncludedDeltaUsd | -4702237.05 | -4702237.05 | -4702237.05 | yes |
| meta.sensitivity.liquidityBound.priced.accounts | 748 | 748 | 748 | yes |
| meta.sensitivity.liquidityBound.priced.aaveClosedUsd | 34685232.67 | 34685232.67 | 34685232.67 | yes |
| meta.sensitivity.liquidityBound.priced.membraneClosedUsd | 20805681.92 | 20805681.92 | 20805681.92 | yes |
| meta.sensitivity.liquidityBound.priced.membraneOneRepayUsd | 45815023.96 | 45815023.96 | 45815023.96 | yes |
| meta.sensitivity.liquidityBound.allIncluded.accounts | 1751 | 1751 | 1751 | yes |
| meta.sensitivity.liquidityBound.allIncluded.aaveClosedUsd | 47453657.29 | 47453657.29 | 47453657.29 | yes |
| meta.sensitivity.liquidityBound.allIncluded.membraneClosedUsd | 27531317.37 | 27531317.37 | 27531317.37 | yes |
| meta.sensitivity.liquidityBound.allIncluded.membraneOneRepayUsd | 77784962.79 | 77784962.79 | 77784962.79 | yes |
| meta.sensitivity.liquidityBound.pricedDeltaUsd | -1385564.38 | -1385564.38 | -1385564.38 | yes |
| meta.sensitivity.liquidityBound.allIncludedDeltaUsd | -26629867.76 | -26629867.76 | -26629867.76 | yes |
| meta.sensitivity.liquidityBound.capTable.0.symbol | "WBTC" | "WBTC" | "WBTC" | yes |
| meta.sensitivity.liquidityBound.capTable.0.largestSingleAaveRepayUsd | 11241468.85 | 11241468.85 | 11241468.85 | yes |
| meta.anchor.recoveredPrices | 627 | 627 | 627 | yes |
| meta.anchor.pointsWithAFeed | 107 | 107 | 107 | yes |
| meta.anchor.residualByBlockRule.N-2.points | 107 | 107 | 107 | yes |
| meta.anchor.residualByBlockRule.N-2.medianAbsPct | 0.8173 | 0.8173 | 0.8173 | yes |
| meta.anchor.residualByBlockRule.N-2.p90AbsPct | 3.1107 | 3.1107 | 3.1107 | yes |
| meta.anchor.residualByBlockRule.N-2.maxAbsPct | 13.1614 | 13.1614 | 13.1614 | yes |
| meta.anchor.residualByBlockRule.N-2.over1Pct | 49 | 49 | 49 | yes |
| meta.anchor.residualByBlockRule.N-2.medianSignedPct | -0.2091 | -0.2091 | -0.2091 | yes |
| meta.anchor.residualByBlockRule.N-1.points | 107 | 107 | 107 | yes |
| meta.anchor.residualByBlockRule.N-1.medianAbsPct | 0.8147 | 0.8147 | 0.8147 | yes |
| meta.anchor.residualByBlockRule.N-1.p90AbsPct | 3.2254 | 3.2254 | 3.2254 | yes |
| meta.anchor.residualByBlockRule.N-1.maxAbsPct | 13.1614 | 13.1614 | 13.1614 | yes |
| meta.anchor.residualByBlockRule.N-1.over1Pct | 49 | 49 | 49 | yes |
| meta.anchor.residualByBlockRule.N-1.medianSignedPct | -0.2091 | -0.2091 | -0.2091 | yes |
| meta.anchor.residualByBlockRule.N.points | 107 | 107 | 107 | yes |
| meta.anchor.residualByBlockRule.N.medianAbsPct | 0.8147 | 0.8147 | 0.8147 | yes |
| meta.anchor.residualByBlockRule.N.p90AbsPct | 3.5477 | 3.5477 | 3.5477 | yes |
| meta.anchor.residualByBlockRule.N.maxAbsPct | 13.1614 | 13.1614 | 13.1614 | yes |
| meta.anchor.residualByBlockRule.N.over1Pct | 48 | 48 | 48 | yes |
| meta.anchor.residualByBlockRule.N.medianSignedPct | -0.1702 | -0.1702 | -0.1702 | yes |
| meta.anchor.residualByBlockRule.N-logIndexFilter.points | 107 | 107 | 107 | yes |
| meta.anchor.residualByBlockRule.N-logIndexFilter.medianAbsPct | 0.8147 | 0.8147 | 0.8147 | yes |
| meta.anchor.residualByBlockRule.N-logIndexFilter.p90AbsPct | 3.5477 | 3.5477 | 3.5477 | yes |
| meta.anchor.residualByBlockRule.N-logIndexFilter.maxAbsPct | 13.1614 | 13.1614 | 13.1614 | yes |
| meta.anchor.residualByBlockRule.N-logIndexFilter.over1Pct | 49 | 49 | 49 | yes |
| meta.anchor.residualByBlockRule.N-logIndexFilter.medianSignedPct | -0.2091 | -0.2091 | -0.2091 | yes |
| meta.anchor.residualByPriceClass.exact.points | 100 | 100 | 100 | yes |
| meta.anchor.residualByPriceClass.exact.medianAbsPct | 0.8009 | 0.8009 | 0.8009 | yes |
| meta.anchor.residualByPriceClass.exact.p90AbsPct | 3.2254 | 3.2254 | 3.2254 | yes |
| meta.anchor.residualByPriceClass.exact.maxAbsPct | 5.7209 | 5.7209 | 5.7209 | yes |
| meta.anchor.residualByPriceClass.exact.over1Pct | 45 | 45 | 45 | yes |
| meta.anchor.residualByPriceClass.exact.medianSignedPct | -0.2091 | -0.2091 | -0.2091 | yes |
| meta.anchor.residualByPriceClass.proxied.points | 7 | 7 | 7 | yes |
| meta.anchor.residualByPriceClass.proxied.medianAbsPct | 1.7049 | 1.7049 | 1.7049 | yes |
| meta.anchor.residualByPriceClass.proxied.p90AbsPct | 13.1614 | 13.1614 | 13.1614 | yes |
| meta.anchor.residualByPriceClass.proxied.maxAbsPct | 13.1614 | 13.1614 | 13.1614 | yes |
| meta.anchor.residualByPriceClass.proxied.over1Pct | 4 | 4 | 4 | yes |
| meta.anchor.residualByPriceClass.proxied.medianSignedPct | 0.0255 | 0.0255 | 0.0255 | yes |
| meta.anchor.exactMatchToAnyRound | 0 | 0 | 0 | yes |
| meta.anchor.coverage.priced.accounts | 748 | 748 | 748 | yes |
| meta.anchor.coverage.priced.accountsAnchored | 231 | 231 | 231 | yes |
| meta.anchor.coverage.priced.anchoredDebtUsd | 119347413.73 | 119347413.73 | 119347413.73 | yes |
| meta.anchor.coverage.priced.anchoredShareOfDebt | 0.7107 | 0.7107 | 0.7107 | yes |
| meta.anchor.coverage.allIncluded.accounts | 1751 | 1751 | 1751 | yes |
| meta.anchor.coverage.allIncluded.accountsAnchored | 231 | 231 | 231 | yes |
| meta.anchor.coverage.allIncluded.anchoredDebtUsd | 119347413.73 | 119347413.73 | 119347413.73 | yes |
| meta.anchor.coverage.allIncluded.anchoredShareOfDebt | 0.5244 | 0.5244 | 0.5244 | yes |

(capTable rows after the first are omitted here; every recomputed path, 259 in all, is in the JSON.)

## evidence.json rounds rows before summing

| Path | Published | Σ unrounded rows | Δ | Rows |
| --- | ---: | ---: | ---: | ---: |
| meta.cureModel.headline.aaveClosedUsd | 47453657.29 | 47453657.177344 | -0.112656 | 1751 |
| meta.cureModel.headline.membraneClosedUsd | 54161185.13 | 54161184.994868 | -0.135132 | 1751 |
| meta.cureModel.headline.membraneOneRepayUsd | 77784962.79 | 77784962.709483 | -0.080517 | 1751 |
| meta.cureModel.priced.aaveClosedUsd | 34685232.67 | 34685232.642016 | -0.027984 | 748 |
| meta.cureModel.priced.membraneClosedUsd | 22191246.3 | 22191246.316883 | 0.016883 | 748 |
| meta.cureModel.priced.membraneOneRepayUsd | 45815023.96 | 45815024.031498 | 0.071498 | 748 |

## Mechanism correction on the raw inputs (mechanism = spec, E = 0)

| Rows | Included | Census closed | Spec closed | Δ | Rows changed | First sale moved | Sold by one only |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 2350 | 1751 | $54161184.99 | $28643162.85 | $-25518022.15 | 268 | 1231 | 70 |

## Committed-tier audit

Raw inputs inside the committed rounding box: 2350/2350 rows. Committed-tier field mismatches: 1296 on 695 rows; resolved at tier = raw: 1296. Committed literal misses that pass at tier = raw: 691/691.

Which rounded input alone breaks the match on the raw input (rows: the committed cause label):

| Committed label | line (hf 6 dp + snapshot cents) | usd (walk cents) | px (p_liq 6 dp) | combined only | several alone |
| --- | ---: | ---: | ---: | ---: | ---: |
| rounding_hf_6dp | 297 | 81 | 0 | 11 | 884 |
| rounding_usd_cents | 0 | 5 | 0 | 0 | 5 |
| rounding_combined | 0 | 0 | 0 | 0 | 10 |
| missing_raw_input | 0 | 3 | 0 | 0 | 0 |

## Residual mismatches (0)

None.
