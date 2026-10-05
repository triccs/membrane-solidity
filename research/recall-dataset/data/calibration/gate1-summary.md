# Gate 1 — census_compat vs the oct10 census (tier = committed)

Target: `github.com/The-Membrane/membrane-app` `evm-migration` @ `28c674d1`, `public/data/oct10-2025/evidence.json` (sha256 `85603cacb2adeba0…`) with `prices-1m.json` (sha256 `f539e615784bf882…`). Spec: docs/RESEARCH-RECALL-COVERAGE-DATASET.md §8.2. Built by `src/calibration/gate1.ts`; full detail in `gate1-report.json`.

## Result

- No logic difference: every mismatch on all 2350 rows is reproduced by the same code inside the row's committed-input rounding box.
- Where the committed inputs determine the output (no change inside the row's rounding box): categorical fields match on 2345/2345 rows, membraneClosedUsd on 1069/1069, membraneOneRepayUsd on 999/999 (within ±0.005 + the ≤ 0.01 envelope).
- Categorical fields (outcome, closedAtIndex, breaches, sales, excluded) match on 2346/2350 rows (1747/1751 of the census-included rows); the 4 flips are rounding-caused and logged, not failed.
- USD fields within ±0.005: 1309/1751 included rows. The ±0.005 committed tolerance (spec §8.2) assumes only OUTPUTS are rounded; the INPUTS are too (healthFactor 6 dp moves B by ~4e-7, i.e. ~2e-6 x collateral in repay), so a cent match is unattainable from committed files on most rows above ~$2.5k collateral. Tier = raw (the owner's raw pull, inputs/oct10) is the only cent-level certification: gate1-raw-summary.md.
- Independent cent-scale check of the walk: with B recovered from the published one-repay, membraneClosedUsd of later sales matches within 1 cent on 177/188 rows and inside the propagated rounding envelope on 188/188 (max |diff| $0.018923); categorical fields match on 188/188.
- Meta totals and sensitivity scalars: 85 recomputed, 22 within tolerance, 37 inside the summed rounding envelope, 26 explained by the logged rounding flips (with or without envelope), 0 unexplained; 4 partial (inputs heuristic or bounded), 2 not reproducible from committed files (wstETH market-feed sensitivity needs the round log; tier = raw reproduces it).
- Literal verdict (±0.005 USD of the published value, reported beside the envelope verdict): 1659/2350 rows pass (4 by a logged rounding flip; 1309/1751 census-included rows), 63 reproducible totals outside tolerance: gate 1 at tier = committed does NOT pass on the literal rule.
- Rounding-envelope verdict (each row's committed-input rounding box, ±0.005 around it): 2350/2350 rows pass (1751/1751 census-included rows), 0 totals unexplained by rounding: gate 1 at tier = committed PASSES. This is the spec's gate 1 rule at tier = committed (§8.2) and the census_compat hypotheses verdict (§7.1); each row's result also records its literal verdict.
- liqLine (5 dp) as the line would flip categorical fields on 97 rows vs 4 with the hf-derived line: the 5 dp LTV rounding is the dominant committed-file loss, and healthFactor x snapshot USD recovers it.

## Per field (all rows / published-included rows)

| Field | Matched (all) | Mismatched (all) | Matched (included) | Mismatched (included) | Causes (all) |
| --- | ---: | ---: | ---: | ---: | --- |
| outcome | 2347 | 3 | 1748 | 3 | rounding_hf_6dp 2, missing_raw_input 1 |
| closedAtIndex | 2347 | 3 | 1748 | 3 | rounding_hf_6dp 2, missing_raw_input 1 |
| breaches | 2346 | 4 | 1747 | 4 | rounding_hf_6dp 2, rounding_combined 1, missing_raw_input 1 |
| sales | 2350 | 0 | 1751 | 0 | — |
| excluded | 2348 | 2 | 1749 | 2 | rounding_hf_6dp 2 |
| membraneClosedUsd | 1732 | 618 | 1382 | 369 | rounding_hf_6dp 607, rounding_usd_cents 6, rounding_combined 5 |
| membraneOneRepayUsd | 1684 | 666 | 1334 | 417 | rounding_hf_6dp 658, rounding_usd_cents 4, rounding_combined 4 |

Rows: 2350 (1751 included by the census). Strict pass 1655; rounding-envelope verdict (the spec rule) pass 2350; literal verdict pass 1659; explained by committed rounding 2350; logic difference 0.

| Verdict rule | Rows pass | Totals not matched / unexplained | Gate 1 |
| --- | ---: | ---: | --- |
| rounding envelope (spec §8.2 rule at tier = committed; the hypotheses verdict) | 2350/2350 | 0 | pass |
| literal ±0.005 of the published value (reported beside it) | 1659/2350 | 63 | fail |

Secondary walk outputs (not in the verdict): minutesToFirstCure 2349/2350, priced 2350/2350, collClass 2350/2350, cure 2135/2350.

## Meta totals and sensitivity scalars

22 match within tolerance; 63 do not. Explained by: flips 25, exact 22, rounding 37, rounding_and_flips 1, n/a 2. 4 partial, 2 not reproducible from committed files.

`rounding` = inside the sum of the rows' rounding envelopes; `flips` = the gap is exactly the rows whose classification flipped on rounding (a count within the number of logged flips, or a value that matches once the census's own row membership is used); `rounding_and_flips` = both.

| Path | Published | Ours | Diff | Census-membership diff | Explained by | Status |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| accounts | 1751 | 1749 | -2 | — | flips | reproduced |
| excluded.accounts | 599 | 601 | 2 | — | flips | reproduced |
| excluded.membraneOneRepayUsd | 22902854.26 | 22902945.29 | 91.03 | 52.3 | rounding | reproduced |
| excluded.rebasedIntoBreach | 4 | 2 | -2 | — | flips | reproduced |
| cureModel.outcomes.sold-at-band | 393 | 392 | -1 | — | flips | reproduced |
| cureModel.outcomes.sold-at-expiry | 116 | 114 | -2 | — | flips | reproduced |
| cureModel.outcomes.sold-immediately-no-series | 599 | 600 | 1 | — | flips | reproduced |
| cureModel.headline.accounts | 1751 | 1749 | -2 | — | flips | reproduced |
| cureModel.headline.aaveClosedUsd | 47453657.29 | 47453618.57 | -38.72 | 0 | flips | reproduced |
| cureModel.headline.membraneOneRepayUsd | 77784962.79 | 77784967.67 | 4.88 | 43.61 | rounding | reproduced |
| cureModel.headline.membraneClosedUsd | 54161185.13 | 54161136.67 | -48.46 | -9.73 | rounding | reproduced |
| cureModel.priced.accounts | 748 | 746 | -2 | — | flips | reproduced |
| cureModel.priced.aaveClosedUsd | 34685232.67 | 34685193.95 | -38.72 | 0 | flips | reproduced |
| cureModel.priced.membraneOneRepayUsd | 45815023.96 | 45815030.14 | 6.18 | 44.91 | rounding | reproduced |
| cureModel.priced.membraneClosedUsd | 22191246.3 | 22191199.14 | -47.16 | -8.43 | rounding | reproduced |
| cureModel.allIncluded.accounts | 1751 | 1749 | -2 | — | flips | reproduced |
| cureModel.allIncluded.aaveClosedUsd | 47453657.29 | 47453618.57 | -38.72 | 0 | flips | reproduced |
| cureModel.allIncluded.membraneOneRepayUsd | 77784962.79 | 77784967.67 | 4.88 | 43.61 | rounding | reproduced |
| cureModel.allIncluded.membraneClosedUsd | 54161185.13 | 54161136.67 | -48.46 | -9.73 | rounding | reproduced |
| cureModel.priced.membraneClosesMore | 401 | 398 | -3 | — | flips | reproduced |
| cureModel.membraneOneRepayUsd | 77784962.79 | 77784967.67 | 4.88 | 43.61 | rounding | reproduced |
| cureModel.delayCreditUsd | 23623777.66 | 23623831 | 53.34 | — | rounding | reproduced |
| cureModel.cureCreditGrossUsd | 29883860.54 | 29883913.71 | 53.17 | — | rounding | reproduced |
| cureModel.counterCreditUsd | 6260082.88 | 6260082.71 | -0.17 | — | rounding | reproduced |
| cureModel.cureCreditUsd | 29883860.54 | 29883913.71 | 53.17 | — | rounding | reproduced |
| cureModel.soldAtT0.membraneClosedUsd | 33960178.85 | 33960173.1 | -5.75 | — | rounding | reproduced |
| cureModel.gapByOutcome.sold-at-band.accounts | 393 | 392 | -1 | — | flips | reproduced |
| cureModel.gapByOutcome.sold-at-band.membraneClosedUsd | 14552585.76 | 14552584.21 | -1.55 | — | rounding | reproduced |
| cureModel.gapByOutcome.sold-at-expiry.accounts | 116 | 114 | -2 | — | flips | reproduced |
| cureModel.gapByOutcome.sold-at-expiry.membraneClosedUsd | 1477670.21 | 1477630.84 | -39.37 | -0.64 | rounding_and_flips | reproduced |
| cureModel.gapByOutcome.sold-at-grid-end.membraneClosedUsd | 20247.67 | 20247.58 | -0.09 | — | rounding | reproduced |
| cureModel.gapByOutcome.sold-at-t0.membraneClosedUsd | 33960178.85 | 33960173.1 | -5.75 | — | rounding | reproduced |
| cureModel.gapByOutcome.sold-immediately-no-series.accounts | 599 | 600 | 1 | — | flips | reproduced |
| cureModel.gapByOutcome.sold-immediately-no-series.membraneClosedUsd | 4150502.64 | 4150500.94 | -1.7 | — | rounding | reproduced |
| cureModel.withExcludedKept.membraneClosedUsd | 77064039.39 | 77064081.96 | 42.57 | — | rounding | reproduced |
| cureModel.withExcludedKept.membraneOneRepayUsd | 100687817.05 | 100687912.96 | 95.91 | — | rounding | reproduced |
| cureModel.bandSensitivity.0.membraneClosedUsd | 80772993 | 80772991.53 | -1.47 | 37.26 | rounding | reproduced |
| cureModel.bandSensitivityPriced.0.membraneClosedUsd | 48803054.32 | 48803053.9 | -0.42 | 38.31 | rounding | reproduced |
| cureModel.bandSensitivity.1.membraneClosedUsd | 54161184.99 | 54161136.76 | -48.23 | -9.5 | rounding | reproduced |
| cureModel.bandSensitivityPriced.1.membraneClosedUsd | 22191246.32 | 22191199.13 | -47.19 | -8.46 | rounding | reproduced |
| cureModel.bandSensitivity.2.membraneClosedUsd | 46704438.87 | 46704390.73 | -48.14 | -9.41 | rounding | reproduced |
| cureModel.bandSensitivityPriced.2.membraneClosedUsd | 14734500.19 | 14734453.11 | -47.08 | -8.35 | rounding | reproduced |
| sensitivity.noDebtFloorMembraneClosedUsd | 53515003.77 | 53514988.28 | -15.49 | -9.53 | rounding | reproduced |
| sensitivity.debtFloorDeltaUsd | 646181.36 | 646148.39 | -32.97 | -0.2 | rounding | reproduced |
| sensitivity.debtFloorAccountsChanged | 1168 | 1166 | -2 | — | flips | reproduced |
| sensitivity.debtFloorOneRepayAccountsChanged | 1264 | 1262 | -2 | — | flips | reproduced |
| sensitivity.singleSaleMembraneClosedUsd | 53987959.67 | 53987911.59 | -48.08 | -9.35 | rounding | reproduced |
| sensitivity.repeatSaleDeltaUsd | 173225.46 | 173225.08 | -0.38 | — | rounding | reproduced |
| sensitivity.noEarlyClearMembraneClosedUsd | 54270724.63 | 54270677.91 | -46.72 | -7.99 | rounding | reproduced |
| sensitivity.noEarlyClearDeltaUsd | 109539.5 | 109541.24 | 1.74 | — | rounding | reproduced |
| sensitivity.withExcludedMembraneClosedUsd | 77064039.39 | 77064081.96 | 42.57 | — | rounding | reproduced |
| sensitivity.alignment.blockNMinus1.accounts | 1751 | 1749 | -2 | — | flips | reproduced |
| sensitivity.alignment.blockNMinus1.excludedAccounts | 599 | 601 | 2 | — | flips | reproduced |
| sensitivity.alignment.blockNMinus1.membraneClosedUsd | 54154757.12 | 54154708.49 | -48.63 | -9.9 | rounding | reproduced |
| sensitivity.alignment.blockNMinus1.aaveClosedUsd | 49984555.01 | 49984516.29 | -38.72 | 0 | flips | reproduced |
| sensitivity.aaveAnchored.priced.accounts | 748 | 746 | -2 | — | flips | partial |
| sensitivity.aaveAnchored.priced.membraneClosedUsd | 17489009.25 | 17488998.64 | -10.61 | 28.12 | rounding | partial |
| sensitivity.aaveAnchored.allIncluded.accounts | 1751 | 1749 | -2 | — | flips | partial |
| sensitivity.aaveAnchored.allIncluded.membraneClosedUsd | 49458948.08 | 49458936.17 | -11.91 | 26.82 | rounding | partial |
| sensitivity.liquidityBound.priced.accounts | 748 | 746 | -2 | — | flips | reproduced |
| sensitivity.liquidityBound.priced.membraneClosedUsd | 20805681.92 | 20805644.73 | -37.19 | 1.54 | rounding | reproduced |
| sensitivity.liquidityBound.allIncluded.accounts | 1751 | 1749 | -2 | — | flips | reproduced |
| sensitivity.liquidityBound.allIncluded.membraneClosedUsd | 27531317.37 | 27531282.89 | -34.48 | 4.25 | rounding | reproduced |
| sensitivity.wstethMarketFeedMembraneClosedUsd.priced | 54263951.31 | — | — | — | n/a | not_reproducible |
| sensitivity.wstethMarketFeedMembraneClosedUsd.allIncluded | 86233890.14 | — | — | — | n/a | not_reproducible |

(Totals that match are omitted here; all are in the JSON, with their envelopes and notes.)

## Every categorical mismatch (4)

| Row | Included | Debt USD | Fields | Cause | Reason |
| --- | --- | ---: | --- | --- | --- |
| arbitrum:3ef6e5b94c2… | yes | 29.74 | outcome "sold-at-expiry"→"sold-immediately-unlocated-line"; closedAtIndex 480→0; breaches 1→0; excluded false→true | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.00e-7, coupled to D/C) |
| arbitrum:40854763839… | yes | 8.99 | outcome "sold-at-expiry"→"sold-immediately-unlocated-line"; closedAtIndex 480→0; breaches 1→0; excluded false→true | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.00e-7, coupled to D/C) |
| optimism:f56d0fc43c7… | yes | 0.19 | breaches 5→3 | rounding_combined | reproduced only with several inputs moved within their rounding at once |
| base:26e97caec97cce7… | yes | 0 | outcome "sold-at-band"→"sold-immediately-no-series"; closedAtIndex 3→0; breaches 1→0 | missing_raw_input | input below committed precision (usd_below_cent) |

## First 20 mismatching rows (cohort order: largest debt first)

| Row | Included | Fields | Cause | Reason |
| --- | --- | --- | --- | --- |
| mainnet:dceda90dba7a… | yes | membraneOneRepayUsd 19213241.27→19213277.5028 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.15e-7, coupled to D/C) |
| mainnet:0eef0f6d9c8b… | no | membraneClosedUsd 4229778.33→4229782.0039; membraneOneRepayUsd 4229778.33→4229782.0039 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.92e-7, coupled to D/C) |
| mainnet:a557bb7df33b… | yes | membraneClosedUsd 25741568.84→25741569.2902; membraneOneRepayUsd 25741568.84→25741569.2902 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 6.00e-7, coupled to D/C) |
| mainnet:e2e6237d9053… | no | membraneClosedUsd 2490857.18→2490909.871; membraneOneRepayUsd 2490857.18→2490909.871 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.10e-7) |
| mainnet:c338f985a7f8… | no | membraneClosedUsd 707620.4→707615.7698; membraneOneRepayUsd 707620.4→707615.7698 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.84e-7, coupled to D/C) |
| mainnet:fa95216a12bd… | no | membraneClosedUsd 454534.35→454548.2075; membraneOneRepayUsd 454534.35→454548.2075 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.83e-7, coupled to D/C) |
| mainnet:6a7dc663f982… | yes | membraneOneRepayUsd 5748019.95→5748034.7668 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.13e-7, coupled to D/C) |
| mainnet:4bb1e4aa8a96… | no | membraneClosedUsd 706182.6→706161.6428; membraneOneRepayUsd 706182.6→706161.6428 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.85e-7, coupled to D/C) |
| mainnet:375b341d2cf9… | no | membraneClosedUsd 1718684.29→1718700.756; membraneOneRepayUsd 1718684.29→1718700.756 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.96e-7, coupled to D/C) |
| mainnet:697cbfdd5935… | no | membraneClosedUsd 987662.88→987661.3314; membraneOneRepayUsd 987662.88→987661.3314 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.92e-7, coupled to D/C) |
| mainnet:13d9636ae48d… | yes | membraneClosedUsd 1718649.3→1718645.0547; membraneOneRepayUsd 1718649.3→1718645.0547 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.04e-7, coupled to D/C) |
| arbitrum:6a7dc663f98… | yes | membraneClosedUsd 2674101.92→2674093.9284; membraneOneRepayUsd 1511241.55→1511231.8368 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.04e-7, coupled to D/C) |
| mainnet:2d479f75273f… | no | membraneClosedUsd 704938.28→704929.3183; membraneOneRepayUsd 704938.28→704929.3183 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.94e-7, coupled to D/C) |
| mainnet:2f9cb7459a7e… | no | membraneClosedUsd 347120.92→347119.7366; membraneOneRepayUsd 347120.92→347119.7366 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.88e-7, coupled to D/C) |
| arbitrum:0a116454cf4… | yes | membraneClosedUsd 2145943.85→2145943.7102; membraneOneRepayUsd 1160221.39→1160221.1976 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.05e-7, coupled to D/C) |
| mainnet:51b3d8662147… | no | membraneClosedUsd 402571.24→402575.4717; membraneOneRepayUsd 402571.24→402575.4717 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.91e-7, coupled to D/C) |
| mainnet:48dee4954d65… | no | membraneClosedUsd 312969.64→312969.0661; membraneOneRepayUsd 312969.64→312969.0661 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.89e-7, coupled to D/C) |
| mainnet:b12c5987284c… | no | membraneClosedUsd 344659.3→344653.1366; membraneOneRepayUsd 344659.3→344653.1366 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.90e-7, coupled to D/C) |
| mainnet:9709845e3cf2… | no | membraneClosedUsd 633192.8→633200.0632; membraneOneRepayUsd 633192.8→633200.0632 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 4.98e-7, coupled to D/C) |
| arbitrum:aea01444f7e… | yes | membraneOneRepayUsd 724035.98→724040.3254 | rounding_hf_6dp | reproduced by moving healthFactor within its 6th decimal (line rel err 5.04e-7, coupled to D/C) |
