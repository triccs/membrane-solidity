# Observed funded-rate outcome simulation

**Date:** 2026-09-12 · **Repo:** membrane-solidity
(`feat/curator-incentives-integration`)

**Scope:** Compare 14-, 28-, and 35-day `observedFundedRate` windows, then hold
the owner-selected 14-day window fixed while comparing uncapped authenticated
rate with `min(rawObservedRate, obligationRateCap)`. Every branch replays the
same exogenous yield, claim, liquidity, failure, and redemption requests. This
deterministic sensitivity model is not production code or a safety proof.

## Decision — owner-confirmed 2026-09-12

Use **14 days** as the initial `observedFundedRate` window (protocol owner
decision 2026-09-12). Re-open the parameter if production monitoring shows
that short temporary dips dominate the modeled event mix. Under equal scenario-family,
oracle-horizon, and phi-mode weights, 14 days dominates the registered primary
outcome means:

| Window | Misallocated redemption | Rate absolute error | Wrong-rank days | Avoidance-error days | Drop gap | Recovery gap | Total unserved |
|---:|---:|---:|---:|---:|---:|---:|---:|
| **14d** | **$8.459m** | **23.386 bp** | **24.413d** | **70.642d** | **3.490d** | **10.240d** | **$30.611m** |
| 28d | $10.765m | 30.064 bp | 31.997d | 79.872d | 6.590d | 19.311d | $31.304m |
| 35d | $11.645m | 32.327 bp | 32.615d | 80.899d | 9.878d | 23.597d | $31.197m |

Each row averages 1-, 7-, and 14-day truth horizons, six shock offsets, four
scenario families, and target-phi auto-return/sticky modes. Demand is $78.55m
per raw replay. The exact-truth routed reference leaves $31.875m unserved, so
candidate minus reference unserved demand is -$1.264m, -$0.571m, and -$0.678m
for 14, 28, and 35 days respectively. Negative regret means the candidate
served more, not that it created lender profit.

Twenty-eight days was not close to the best result on the benchmark outcomes.
Relative to 14 days it adds $2.306m of wrong-vault placement, 7.58 wrong-rank
days, 6.68 bp of exposure-weighted absolute rate error, 3.10 days of drop lag,
and 9.07 days of recovery lag. It does not win a registered primary mean.
It does have one narrow cell-level win: with automatic 12-hour phi return and a
14-day truth horizon, its $6.457m placement error is 2.6% below 14 days'
$6.630m. In that same cell it has 6.69 more wrong-rank days, 6.44 bp more rate
error, 2.21 days more drop lag, and 10.94 days more recovery lag. The conclusion
therefore depends on the outcome bundle rather than a single matching-horizon
placement score.

```text
same exogenous path
       │
       ├── 14d observed rate ── lowest error / fastest response ──┐
       ├── 28d observed rate ── middle result, no mean win ───────┤
       └── 35d observed rate ── filters mostly-noisy mixtures ────┤
                                                                  v
               0.1%-point rank bands -> persistent cursor -> service/phi
```

## Capped versus uncapped at the selected 14-day window

This comparison is policy-neutral. It does not select O=1 or O=2 from
`docs/CS3-CARRY-STAGE4-DECISION-PACKET.md:185-213`, and it does not reopen the
14-day window. For each candidate-world checkpoint it computes the design
memo's exact accumulator:

```text
rawRateWad         = floor(fundedNativeAtoms * YEAR * 1e18 / exposureSeconds)
obligationRateCap  = floor(sum(declaredRateWad * exposureSeconds) / exposureSeconds)
cappedRateWad      = min(rawRateWad, obligationRateCap)
bridgeFloorNative  = ceil(exposureNative * economicRateWad * 14 / (1e18 * 365))
```

The declared series is not invented for this comparison. It is the replay's
existing per-vault declared APR, including phi-raised declarations beginning
with the next 12-hour exposure interval. These are controlled fixture values,
not sampled production declarations. The cap result is therefore mechanically
defined but not an estimate of future cap frequency.

Across the 144 selected-window raw rows (four scenarios, six shock offsets,
both phi modes, and the three oracle labels, whose candidate path is the same):

| Implication | Uncapped raw | Obligation-capped | Difference |
|---|---:|---:|---:|
| Mean total live 14-day bridge floor | $189,179.80 | $164,487.36 | **$24,692.44 lower** |
| Cap-binding exposure share | 79.61% | — | 607.27 vault-days per replay |
| Ordinary rank-order disagreement | — | — | **5.85 days** |
| Pairwise rank inversions | — | — | **7.73 pair-days** |
| Avoidance-band disagreement | — | — | **9.50 days** |
| Actual replay-demand placement distance | — | — | **$0 across 0 events** |
| 10%–90% depth-curve placement distance | — | — | **$154,745.04 mean** |

The placement rows deliberately preserve two different results. The actual
replay requests are shallow enough that the reordered vaults are never reached,
so their half-L1 placement distance is exactly zero even though rank differs.
That is a counterexample to treating a changed rank as proof of changed realized
placement. The declared depth curve evaluates 10%, 20%, ..., 90% of the same
live exposure at every scored checkpoint, without routing those probes or
assigning them production-frequency weights. Its largest raw case is
$16.348m at 40% depth on replay step 228 (day 114) in
`missed_chunk_recovery`, 36-hour offset, sticky phi: raw order
`delta > alpha > beta > epsilon > gamma`; capped order
`delta > beta > alpha > epsilon > gamma`.

The largest per-vault coverage counterexample occurs on replay step 86 (day 43)
for `gamma` in `abrupt_drop_recovery`, zero-hour offset. Raw authenticated rate
is 948.930221 bp, its exposure-weighted obligation cap is 800 bp, and the rank
band moves from 940 bp to 800 bp. The exact native bridge floor moves from
$71,666.330082 to $60,418.630137, a $11,247.699945 difference at that
checkpoint.

These are rank, hypothetical placement, and required-coverage consequences.
The replay has no lender index, bridge balance, advance/recovery ledger, or
novation waterfall. It therefore cannot establish lender profit, lender loss,
bridge sufficiency, or an economic winner between capped and uncapped policy.

## How much scenario weighting changes the answer

Equal family weights are not an empirical frequency claim. The CSV therefore
keeps every raw case and adds per-family means. Treat `temporary_dip` as the
sole noisy family. `abrupt_drop_recovery`,
`missed_chunk_recovery`, and the 21-day true-zero `correlated_failure` are the
sustained/genuine-change family. Averaged across oracle horizons, shock offsets,
and both phi modes:

| Metric | Genuine 14d | Genuine 35d | Noisy 14d | Noisy 35d | Noisy share where 35d beats 14d |
|---|---:|---:|---:|---:|---:|
| Misallocated redemption | $9.523m | $14.762m | $5.267m | $2.292m | 63.78% |
| Wrong-rank days | 24.782d | 39.181d | 23.306d | 12.917d | 58.09% |

Thirty-five days beats 14 days on both placement and rank only when the
five-day temporary-dip family receives at least **63.78%** of total family
weight. This is a
decision threshold, not an estimate of production frequency. If production
monitoring later shows a temporary-dip share above that threshold and placement
matters more than shock-response latency, re-open the decision. Above 57.75%
temporary-dip weight, 28 days has the lowest placement error; above 58.09%, 35
days has the lowest rank error. The high-temporary-dip region therefore exposes a
placement-versus-rank trade rather than selecting one longer window.

## Benchmark and outcome metrics

The primary reference is the exact trailing seven-day rate generated by live
venue exposure, including earned but not yet claimed yield. Seven days matches
the inclusive staleness boundary. Instantaneous/one-day and fourteen-day truth
horizons are sensitivity checks, so a single chosen reference cannot silently
select the matching candidate.

The common-reference construction has three layers:

1. **Candidate-conditioned estimator regret.** Candidate and exact generated
   yield use the same candidate world's live exposure at each step and the same
   target-phi state. Routing changes that exposure path, so paths diverge across
   candidates after redemptions; the formula and exogenous inputs remain common.
2. **Fixed no-routing counterfactual.** No exposure retires and phi never
   triggers. Every candidate then shares one exposure path. This isolates pure
   window estimation from downstream routing feedback.
3. **Independent exact-truth routed world.** Exact truth ranks and routes its
   own state with the same persistent cursor and phi mode. Candidate unserved
   demand is compared with this world to measure downstream service regret.

The fixed-path counterfactual agrees with the main finding:

| Window | Fixed-path misallocation | Fixed-path abs. rate error | Fixed-path wrong-rank days |
|---:|---:|---:|---:|
| **14d** | **$8.631m** | **21.869 bp** | **24.701d** |
| 28d | $9.825m | 28.107 bp | 31.014d |
| 35d | $10.342m | 30.150 bp | 30.882d |

Metrics are defined as follows:

| Metric | Definition |
|---|---|
| Signed / absolute rate error | Candidate minus exact generated-yield rate, weighted by live Transmuter exposure-seconds |
| Wrong-rank days | 12-hour periods with at least one pairwise inversion after rates floor into 0.1%-point bands |
| Avoidance-error days | 12-hour periods where candidate and exact cheapest-9% rates differ by at least one band |
| Misallocated redemption | `0.5 * sum(abs(candidate planned allocation - exact planned allocation))` on the same candidate live exposure before service |
| Total unserved | Exogenous demand left after the bounded ascending-band walk; only served value retires exposure |
| Drop / recovery gap | Absolute difference between candidate and exact threshold-crossing times; missed crossings are charged to shock or replay end |
| Cap-binding exposure | Live exposure-seconds where exact raw WAD rate exceeds the exposure-weighted declared-obligation cap |
| Raw/capped rank disagreement | 12-hour periods where `max(raw, phiRankRate)` and `max(capped, phiRankRate)` produce different address-tiebroken orders |
| Actual-demand placement distance | Half-L1 distance between raw and capped planned allocations for the unchanged replay requests |
| Depth-curve placement distance | Mean half-L1 distance over declared 10%–90% live-exposure probes; probes do not route or change state |
| Raw/capped bridge floor | Exact ceil-rounded 14-day requirement using the same live exposure and the respective economic rate; no available bridge balance is modeled |

The metric for this parameter should remain observed-rate error plus the rank
and placement it drives. Redemption volume is still useful as the denominator
and as a stress input; it is not itself evidence that a smoothing window is
healthy. Lender loss and economic profit are omitted because the window does
not change lender entitlement in this model, and no market price, slippage,
liquidation surplus, or bridge waterfall is specified. Assigning dollar profit
or lender loss would invent causality.

## Mechanics held fixed

Scoring begins after 42 days, so every vault has at least the largest 35-day
history. All positions are mature. Five vaults contain ten asynchronous child
venues. Claims target six operational days at different phases. A positive
claim freezes its observation endpoint through exactly seven days; one 12-hour
step later zero-funded exposure enters the window. The separate economic grace
is a fixed seven-day calendar window and cannot reset.

Authenticated chunky receipts are attributed over their earning interval by
historical exposure-seconds. Vault rate is computed as aggregate funded atoms
divided by aggregate historical AUM-seconds across child venues. It is not an
average of child rates weighted by current exposure. The raw telemetry rate is
uncapped; the comparison separately derives the capped economic candidate from
the same history.

The grid includes an abrupt 28-day drop and recovery, a five-day temporary dip,
an 18-day low-yield case with missed chunks, and a 21-day correlated yield and
redemption failure. Shock start moves by 0, 12, 36, 72, 108, or 132 hours
relative to claims.

Only live Transmuter exposure enters redemption membership and weight. Exposure
under $5 stays redeemable but receives zero avoidance weight. Avoidance is the
depth-weighted average of the cheapest 9%, including a partial boundary vault.

The service walk persists its outer bucket/index across external redemptions,
walks at most 32 returned vaults, resumes at the exact next entry, and resets to
the lowest band only after it reaches the end. It is ascending by 0.1%-point
band and pro rata by live exposure within each visited band. Planned allocation
remains a pure-rank metric; actual service and unserved demand use the persistent
cursor in both candidate and exact worlds.

Bucket arrays preserve insertion history and use Registry-style swap-pop. Phi
is recorded and the vault is reindexed before cursor advancement. The cursor
therefore retries the same old-band index when a migration swap-pops an
unvisited tail member into it. Literal `_walk` parity also means the migrated
vault can be encountered again after the walk reaches its newly appended higher
bucket in the same external redemption; the simulator does not deduplicate that
repeat.

An inner failure is keyed to its exact venue address and excludes only that
venue for 12 hours. Two same-timestamp redemption requests exercise the
exclusion: the first records the failing child, while the second skips it and
continues to its sibling. Honest `maxWithdraw == 0` is not a failure.

Target phi triggers only when assigned value exceeds served value and the
vault's **current mutable declared obligation** is below that redemption's
avoidance snapshot. A qualifying incident writes both the declared obligation
and `phiRankRate` to the avoidance snapshot; later rank is
`max(observedFundedRate, phiRankRate)`. Automatic return after 12 hours expires
only the rank override. The raised declared obligation remains for later breach
qualification. Therefore a 500 bp incident followed by a 300 bp snapshot
neither qualifies again nor lowers sticky rank without an explicit curator
action, which this model does not introduce. The main grid runs both automatic
rank return and sticky/manual return because the default remains unsettled.

The economic route grid operates directly in native paired atoms and seeds
whole-dollar demand. It does not execute canonical-CDT-to-native conversion at
each modeled assignment. A separate arithmetic invariant covers
`pairedScale = 10^(18 - pairedDecimals)` for decimals 0 through 18 and proves
exact quotient-plus-remainder conservation. It does not support an outcome
claim about arbitrary sub-native assignments or their frequency. The six- and
eighteen-decimal economic replays agree within one dollar.

## Directly caused events and omitted balances

Service-call, child-failure, and phi-event counts remain informational CSV
columns because routing directly causes them. Across all references and modes,
14 days averages 298.50 service calls and 2.00 phi events, compared with 296.65
and 1.00 for 28 days, and 297.50 and 1.00 for 35 days. No gas dollar value is
attached because execution gas is not simulated.

No unpaid lender-yield amount-times-duration or bridge depletion is reported.
Those require a concrete lender index, bridge funding, and novation waterfall
whose balances are actually changed by the candidate window.

## Reproduction and executable checks

`run_self_tests()` covers integer accrual/remainders across native decimals,
exact raw-WAD floor, exposure-weighted obligation-cap floor and partition
invariance, exact 14-day bridge-floor ceil, exposure-time chunk conservation,
one-time grace, cheapest-9% partial depth, half-L1 allocation,
shallow-demand/deep-placement divergence, inclusive staleness, exact-child 12-hour exclusion on a
second redemption, served-only exposure retirement, persistent cursor carry at
the 32-entry limit and end wrap, three-member phi migration with swap-pop-safe
current-index retry, refreshed same-walk bucket membership, and literal
higher-bucket repeat, aggregate child accounting, mutable declared-obligation
qualification with a 500-then-300 non-regression, phi auto/sticky rank return,
paired-scale remainder conservation, native-decimal stability, and
deterministic replay/serialization.

```bash
python3 -m py_compile tools/simulations/observed_rate_outcomes.py
python3 tools/simulations/observed_rate_outcomes.py --self-test-only
python3 tools/simulations/observed_rate_outcomes.py \
  --output tools/simulations/results/observed_rate_outcomes.csv
```

Observed: **19/19 self-tests passed**, **546 rows** total: 432 raw cases, 72
per-family means, 36 mean/worst aggregates, 3 weighting thresholds, and 3
decision rows. Frozen CSV SHA-256:
`ba97485fdfc0e7bf36cb4a73fb246e070208446e20c50eaebb2c47aa21450398`.

## Limits

These are controlled shocks, not fitted venue frequencies. Liquidity is a fixed
fraction of live exposure per 12-hour step. The main world has five outer
vaults, so the 32-vault limit is verified synthetically rather than activated by
the economic scenarios. The replay does not model market impact, slippage,
curator behavior changes, keeper bidding, reward snapshots, liquidation profit,
principal loss, or a non-$1 paired asset. The family threshold makes the key
frequency assumption explicit and the raw rows allow a production-informed
reweight without changing the simulator. The cap comparison is conditional on
the uncapped candidate world's state path: it does not recursively reroute a
second world under capped policy. That keeps the first-order rank, placement,
and coverage comparison on identical state while leaving behavioral feedback
and balance-sheet outcomes unresolved.
