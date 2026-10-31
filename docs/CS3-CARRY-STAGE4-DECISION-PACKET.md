# CS-3 Carry Stage-4 Cutover — Owner Decision Packet

**Date:** 2026-09-13 · **Repo:** membrane-solidity
(`feat/curator-incentives-integration`)

**Scope:** Collect only the owner choices still needed to cut production Stage 4,
plus one clearly separated downstream Stage-5 lender-allocation dependency.

**This is a memo only. No production Solidity was written.** The implemented
rate index and carry ledger still record policy-neutral inputs; rate publication,
temporal allocation, rounding, maturation, and grace remain dormant
(`/Users/EBmic/AGENT_BOARD.md:17-19`).

## Response key

Reply with one line. A complete Stage-4 answer looks like:

```text
R=1, T=1, K=1-gradual; G=CV, B=1, M=1, C=3, O=1, P=1, H=2-fixed; L=1, LF=1
```

`R=1`, `T=1`, gradual `K=1`, `G=CV`, `B=1`, `M=1`, `C=3`, `O=1`,
and `P=1`, `H=2-fixed` are owner-confirmed. All Stage-4 choices in this packet
are settled. `L/LF` remain optional downstream Stage-5 dependencies and are not
presented as owner decisions.

## Boundaries already settled — do not reopen in this answer

| Boundary | Settled position | Evidence |
|---|---|---|
| Observation window | `observedFundedRate` uses a 14-day trailing window (protocol owner decision 2026-09-12). | `docs/OBSERVED-RATE-OUTCOME-SIM.md:11-23`; `/Users/EBmic/AGENT_BOARD.md:33` |
| First seven days | The fixed seven-day calendar is free of lender-yield cost; it grants no redemption immunity. Full bond and post-draw bridge floors remain immediate. | `/Users/EBmic/AGENT_BOARD.md:33`; `/Users/EBmic/AGENT_BOARD.md:320-322` |
| Lender-facing basis | Redemption uses live Transmuter exposure immediately. Avoidance uses only a matured subset of that same live exposure. `trackedAum` and physical asset location do not create either weight. | `docs/CS3-DISCOVERY-MATURATION-SIM.md:11-34`; `docs/CS3-PHI-APR-IMPLEMENTATION.md:92-106` |
| Provenance | Use automatic factory/immutable-source proof. Do not add a permissioned per-vault or per-venue registry. | `/Users/EBmic/AGENT_BOARD.md:27,46`; `/Users/EBmic/AGENT_BOARD.md:4689` |
| Eligible funded value | Donations, bridge advances, borrower payments, recovered principal, marks, and unauthenticated rewards cannot raise observed performance. | `/Users/EBmic/AGENT_BOARD.md:9,40,44` |

## R — Authenticated economic receipt identity, aggregation, and native-atom rounding

**Exact question:** What authenticated boundary makes several onchain receipt
fragments one economic receipt, when is that receipt recognized, and who owns
native-atom residue after exposure-seconds allocation?

**Current settled constraints:** Every positive ordinary authenticated
`realizedYield` receipt is preserved as an exact raw lot with batch coordinates,
its original observation interval, native amount, venue, and receipt hash. The
ledger deliberately performs no proration or rate publication
(`contracts/vaults/CuratorCarryLedger.sol:634-673`;
`docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md:1485-1518`). Allocation must use the
authenticated earning interval and historical exposure-seconds, never
receipt-time annualization (`/Users/EBmic/AGENT_BOARD.md:40`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **R=1 — Raw authenticated fragments** | Treat each `(withdrawalBatchId, batchEntryIndex, receiptHash)` as final when assets actually arrive. Preserve its authenticated earning interval and native amount. For observed-rate math, sum exact eligible native amounts before the final rate division; do not require per-fragment flooring. Each received fragment opens its own seven-day pending-yield clock. | Uses current facts with no new adapter signal and makes recognition follow actual custody. Fragment count can increase bounded checkpoint/keeper work, so processing must remain paginated and liveness-tested. Native-atom residue treatment is a separate decision rather than an inherent consequence of R=1. |
| **R=2 — Sealed economic receipt** | Require the automatically proven adapter/source to commit a stable `economicReceiptId` and an authenticated terminal fragment. Aggregate all fragments for that ID and recognize once when sealed. | Removes fragment count only when the venue exposes an actor-independent canonical payout object. If a curator, keeper, depositor, or adapter can split requests, choose IDs, or delay the terminal action, the same boundary game merely moves from transfers to receipt IDs and recognition timing. Factory proof authenticates adapter code; it does not by itself prove that an event boundary is economically canonical. |
| **R=3 — Fixed source interval** | Aggregate all authenticated fragments for one canonical source and one protocol-defined observation interval, then seal at the interval boundary. Floor once; keep final residue permanently unallocated. | Needs no event-specific terminal signal, but receipts spanning or arriving across an interval boundary can still move atoms or recognition time. The interval becomes a new consensus-sensitive boundary. |

**Owner decision (confirmed 2026-09-13): R=1 for the generic path.** Exact raw fragments already exist, six-decimal division dust is
economically negligible, and the rate consumer can sum exact native amounts
before dividing. R=2 is useful only as an optional adapter specialization when
the underlying venue itself exposes an actor-independent terminal payout object;
it should not be required or treated as generally ungameable. R therefore does
not settle allocation-residue ownership. Receipt-spam/backlog resistance must be
proved separately through bounded pages and liveness tests.

**Terminology correction:** a normal synchronous venue has one productive
keeper crank when its claimable yield makes the configured reward worthwhile.
That one transaction claims/converts the venue yield, measures the actual paired-
asset balance delta, records the raw R=1 receipt, applies the funding waterfall,
and refreshes the rate/index state. The journal and rate write are internal parts
of the crank, not second keeper jobs. Exposure checkpoints on draw/retire and a
possible time-only stale/rank refresh are different bookkeeping operations and
cannot manufacture another keeper reward.

**Unblocks:** the allocation/accumulator consumer of
`contracts/vaults/CuratorCarryLedger.sol`, rate publication through
`contracts/CuratorRateIndex.sol` and `contracts/CuratorRegistry.sol`, and the
partition/rounding cases in `test/CuratorCarryLedger.t.sol` and
`test/CuratorRateIndex.t.sol`.

**Decision evidence:** independent per-window flooring is not partition-additive;
naive telescoping preserves final totals but moves atoms between recognition
lots; `recognizedAt + 7d` then changes which facts remain eligible
(`docs/CARRY-PAYMENT-CADENCE-SIM.md:68-95`;
`tools/simulations/carry_payment_cadence.py:766-867,969-1006`). The reproduced
counterexample run passes **15/15** checks over **10,094** rows and nine 0/6/18
decimal vectors; frozen CSV SHA-256 is
`aca038cc47770185f2bf04d3c3321f0068f6b4acbede8eefac50c16cff7e5a5b`
(`/Users/EBmic/AGENT_BOARD.md:48-52`).

## T — Temporal allocation at the 14-day window cut

**Exact question:** When one sealed economic receipt's authenticated earning
interval overlaps the trailing 14-day observation window only partly, how many
of its native atoms enter the observed-rate numerator at that query time?

**Current settled constraints:** `R` determines one sealed receipt, its exact
native amount, and its authenticated earning interval. The Stage-4 consumer may
prorate that receipt for rate measurement, but must not split or rewrite the
receipt that later remains one `pendingUserYield`/lender ownership lot. The
carry ledger preserves the interval and receipt hash and exposes exact exposure
integrals without assigning atoms to time segments
(`contracts/interfaces/ICuratorCarryLedger.sol:47-70`;
`contracts/vaults/CuratorCarryLedger.sol:430-472,634-673`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **T=1 — Query-time overlap proration** | For query window `W`, include `floor(receiptAtoms * authenticatedOverlapExposureSeconds(W) / fullReceiptExposureSeconds)`. Recompute from the sealed receipt at each query; make no permanent temporal atom assignment. | The 14-day cut is deterministic and does not create recognition sub-lots. The same atom can enter or leave successive query-local numerators as the window moves, so this arithmetic must never become a claim-allocation ledger. |
| **T=2 — Canonical checkpoint-segment allocation** | At seal time, allocate the receipt chronologically across its authenticated exposure checkpoint segments with a carried remainder, then sum the permanently assigned segment atoms that overlap the query window. | Produces durable temporal atoms and can make repeated queries cheap. Segment boundaries and remainder release determine atom timing, add state, and need partition-invariance proof. |
| **T=3 — Fully contained receipts only** | Count a sealed receipt only when its entire earning interval lies inside the trailing window; exclude every partially overlapping receipt. | Simple and atomically conservative. It creates cliffs at both window edges and can ignore most of a large valid receipt for nearly a full interval. |

**Owner decision (confirmed 2026-09-13): T=1.** Query-local exposure-seconds overlap
answers the rate-window question without manufacturing new receipt identity,
maturity, or lender ownership lots. Each raw authenticated receipt remains the sole object
for seven-day pending-yield maturity and later lender allocation.

**Freshness qualification from owner walkthrough:** T=1 is a rule for a receipt
that already exists. It cannot distinguish zero yield from unclaimed yield before
a profitable crank. Under the funded-only rule, the honest interim choices are
therefore bounded use of an explicitly dated prior observation or degradation for
the missing period; indefinite extrapolation and provisional venue marks cannot
raise economic observed rate. The later `K` decision must expose `asOf`/coverage
age and define that bounded transition. A curator that wants fresher ranking for
a small vault may self-keep, choose a higher realized-yield reward, batch cranks,
or fund separate automation. Missing-as-zero lowers both redemption rank and the
ordinary bridge floor, so existing lender liabilities must remain reserved and
cannot disappear merely because the published observed rate degrades.

**Unblocks:** the 14-day accumulator/view consuming
`CuratorCarryLedger.cumulativeExposureAt`, window-edge cases in
`test/CuratorRateIndex.t.sol`, and the rate publication path through
`contracts/CuratorRateIndex.sol` and `contracts/CuratorRegistry.sol`.

**Anchors:** authenticated chunky receipts are already modeled over their
earning intervals (`docs/OBSERVED-RATE-OUTCOME-SIM.md:125-138`), while the
split-receipt counterexample forbids silently converting temporal allocation
into new recognition lots (`docs/CARRY-PAYMENT-CADENCE-SIM.md:68-95`).

## G — One non-resetting CuratorVault bootstrap clock

**Owner-confirmed:** The free-cost window exists to let a new CuratorVault
establish its aggregate observed rate. It therefore belongs to the
CuratorVault, not to each venue/source relationship.

The proposed rule is:

1. `graceStartedAt[vault]` is stamped when that CuratorVault first creates
   positive live Transmuter exposure. Deploying the vault, accepting ordinary
   deposits, or configuring a venue does not start it.
2. `graceEndsAt[vault] = graceStartedAt[vault] + 7 days` is permanent. Every
   top-up during that first window receives only the time still remaining. A
   top-up after it receives no new grace.
3. Retirement, redraw, curator succession, venue addition/removal, wrapper or
   adapter replacement, and a period of zero exposure never reset the clock.
4. The grace waives lender-yield cost accrual only. Full post-draw bridge and
   bond requirements remain immediate, and the vault receives no redemption or
   phi immunity.
5. After grace, new exposure enters the vault-wide exposure denominator at its
   exact draw time while the numerator remains funded receipts only. Adding
   unproductive AUM therefore dilutes the aggregate observed rate instead of
   inheriting the vault's old rate for free.

This removes canonical source identity and vault-wide draw allocation from the
grace decision. Source identity remains necessary for authenticated receipt
intervals, principal/basis retirement, venue-address failure state, adapter
capability proofs, and diagnostics; it does not control another free period.

The remaining economic edge is fresh-CuratorVault cycling. Permissionless
deployment means a new address can obtain its own initial window. The existing
constraints make that window costly and bounded: the full bridge/bond must be
posted immediately, the capital is withdrawal-locked, and the vault remains
redeemable and phi-eligible throughout. No curator identity rule is implied.

**Unblocks:** a vault-keyed grace timestamp in the Stage-4 rate satellite and
draw lifecycle coverage in `test/TransmuterDrawTracker.t.sol` and
`test/CuratorVaultFactory.t.sol`. `test/GraceSourceAttributionHarness.t.sol`
remains useful evidence for why source aliases must not control grace, rather
than a production source-identity requirement for this clock.

### Owner-confirmed automatic initial draw/deployment boundary

The fee-free initial carry conversion remains authenticated by the Cdp mint
path before assets reach the CuratorVault. In that same borrower transaction:

1. retain the CuratorVault's configured post-action CDT buffer slice;
2. convert only the excess through the purpose-bound Transmuter carry draw;
3. credit the paired-asset output to the CuratorVault; and
4. deploy that output through a gas-bounded supply plan before returning.

Only the converted amount creates Transmuter exposure. The retained CDT buffer
does not use Transmuter paired liquidity and therefore does not enter redemption
or avoidance exposure. The curator must not be required to run a follow-up
crank for ordinary initial deployment.

The current code does not yet implement this ingress. `CdpRouter` and
`CuratorAllocator` deposit the CuratorVault's existing ERC-4626 asset, while
`rebalanceBuffer()` reaches `drawForVault()` only later. Its subsequent
`_supplyToQueue()` walk is priority/cap based but forwards unbounded gas through
venue views and delegatecalls. A ten-venue length limit is not a safe gas
ceiling.

The production supply helper must preserve the outer accounting tail, cap each
child call, bound the number of attempted venues, and leave every deferred or
failed amount physically backed in paired-asset idle. It should fill the first
eligible venue to its existing cap before touching another, skip immaterial
headroom, and stop when the final residual is within one draw-scoped tolerance.
The tolerance must be applied once to the final residual rather than once per
venue, which could otherwise strand up to `venueCount * tolerance`. The exact
gas constants and tolerance value remain benchmark parameters; the gas harness
may constrain them but cannot override measured-supply accounting, coverage,
authorization, or solvency correctness.

## B — First-observation bootstrap authority

**Exact question:** Which rate controls ordinary redemption rank and the
immediate post-draw 14-day bridge floor before the first valid observed receipt
seal, and what happens at the exact seven-day boundary if no seal exists?

**Current settled constraints:** The first draw snapshots avoidance as the
temporary bootstrap authority, and every draw must satisfy the bridge floor on
post-draw live Transmuter exposure in the same transaction
(`/Users/EBmic/AGENT_BOARD.md:371-383`). This immediate rank/floor authority is
separate from lender-yield cost accrual: the first fixed seven-day calendar
accrues no lender-yield cost, provides no redemption immunity, and does not
delay bond or bridge backing (`/Users/EBmic/AGENT_BOARD.md:320-324,342-346`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **B=1 — Fixed snapshot through seal or exact day seven** | The first-draw avoidance snapshot controls ordinary rank and the immediate bridge floor until the first valid observed seal or the exact seven-day boundary, whichever comes first. If no valid seal exists at day seven, replace bootstrap with the zero-funded stale ordinary rate; later authenticated observations enter under `R/T/K`. | Gives a bounded bootstrap and deterministic no-observation failure. Rank/floor are immediate while lender-cost accrual remains free for the first seven days. A venue that cannot seal by day seven loses bootstrap support even if yield is merely delayed. |
| **B=2 — Fixed snapshot until first valid seal** | Keep the first-draw avoidance snapshot for rank and bridge floor indefinitely until a valid observed seal exists. | Avoids penalizing slow-but-valid venues. A silent or nonproductive venue can retain stale bootstrap rank/floor forever unless another liveness rule intervenes. |
| **B=3 — Float live avoidance until first valid seal** | Recompute pre-observation rank and bridge floor from current live avoidance at every checkpoint. | Tracks current system pricing, but makes liability and capital requirements pro-cyclical and lets unrelated vault changes move an unobserved vault's rank/floor. |

**Owner-confirmed: B=1.** It preserves the first-draw avoidance snapshot while
bounding how long unauthenticated performance may control production economics.
Exact-day-seven ordering must fold a valid seal first; only a missing seal
transitions to zero-funded stale state.

**Unblocks:** initialization and bootstrap state in the Stage-4 rate satellite,
atomic post-draw bridge checks in `contracts/Transmuter.sol` and
`contracts/CuratorRegistry.sol`, and `first seal at 7d-1s/7d/7d+1s` plus
no-seal cases in `test/CuratorRateIndex.t.sol` and
`test/TransmuterDrawTracker.t.sol`.

**Anchors:** `docs/CARRY-PAYMENT-CADENCE-SIM.md:128-144`;
`docs/OBSERVED-RATE-OUTCOME-SIM.md:125-138`;
`/Users/EBmic/AGENT_BOARD.md:33,344-346,371-383`.

## M — Avoidance maturation horizon and curve

**Exact question:** What exact `H <= 7 days` and curve converts a new live
Transmuter exposure lot from zero avoidance weight to full avoidance weight?

**Current settled constraints:** Redemption weight is immediate and full;
avoidance weight alone matures. No-draw deposits have zero lender-facing weight,
and a fresh draw or redraw starts avoidance age at zero
(`docs/CS3-DISCOVERY-MATURATION-SIM.md:11-34`). Maturation is a delay, not a
hard influence cap: in the modeled system a sufficiently large low-rate draw
already fills the cheapest slice after one day under a seven-day linear ramp
(`docs/CS3-DISCOVERY-MATURATION-SIM.md:94-121`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **M=1 — Seven-day linear** | `eligible = lot * min(age, 7d) / 7d`, with carried arithmetic remainder and full weight at the exact seven-day boundary. | Smooth, monotone, and easy to test; gives the maximum approved delay. A large draw can still dominate the cheapest 9% before day seven. |
| **M=2 — Seven-day cliff** | Weight is zero for `age < 7d` and full for `age >= 7d`. | Strongest same-week barrier and simplest lot math. It creates an abrupt rank/avoidance discontinuity and withholds all legitimate influence until the cliff. |
| **M=3 — One-day linear** | `eligible = lot * min(age, 1d) / 1d`. | Reduces legitimate lag and stays within the owner cap. It preserves only a short anti-flash barrier; the existing sweep shows one-day influence can already saturate the cheapest slice. |

**Owner-confirmed: M=1.** Seven-day linear is the longest approved smooth rule
and the only candidate already exercised by the maturation sweep. It delays
influence but does not bound a large position's eventual effect.

**Unblocks:** the maturation consumer that supplies
`avoidanceEligibleExposure` to `contracts/CuratorRateIndex.sol`, Registry
cutover in `contracts/CuratorRegistry.sol`, and exact-boundary/partition cases
in `test/CuratorRateIndex.t.sol` and the production successor to
`tools/simulations/curator_discovery_maturation.py`.

**Anchors:** `docs/CS3-DISCOVERY-MATURATION-SIM.md:45-60,134-183`;
`/Users/EBmic/AGENT_BOARD.md:43,128`.

## C — Partial-closure order for avoidance age lots

**Exact question:** When live exposure closes only part of several differently
aged lots, which lots lose avoidance weight first?

**Current settled constraints:** Only actual exposure retirement or served
redemption closes exposure; venue/idle/buffer movement does not. The selected
order must conserve live exposure, never leave eligible exposure above live
exposure, and must not restart economic grace
(`docs/CS3-DISCOVERY-MATURATION-SIM.md:22-27`;
`contracts/CuratorRateIndex.sol:11-76`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **C=1 — Matured/oldest first** | Retire the oldest lots first, then progressively younger lots. | Removes the most avoidance weight for a fixed closure. That also maximizes the immediate discovery discontinuity and lets temporary fresh capital replace old maturity after a fungible closure. |
| **C=2 — Proportional across lots** | Reduce every open lot in proportion to its live principal, with exact final-lot residue handling. | Preserves the remaining age mix and gives a neutral default for a closure that cannot be attributed. It needs a scale/index proof so implementation does not touch every historical lot or accumulate rounding loss. |
| **C=3 — Maturing/newest first** | Retire the newest lot that is still inside its seven-day maturation ramp, then work backward through the remaining maturing lots. Once pending exposure is exhausted, debit the fungible fully matured pool. | Minimizes the immediate avoidance-weight change and treats continuously maintained minimum CV-level Transmuter exposure as seasoned. A surviving old atom preserves at most that atom of mature weight; it does not season a later top-up. Fully matured lots are functionally identical because each has eligible weight equal to principal. |
| **C=4 — Authenticated position retirement, proportional fallback** | When protocol state proves that a particular borrower position's Transmuter exposure closed, retire that position's own draw-age lots. For lender redemption or another fungible vault-level closure with no provable position, retire all live age cohorts pro rata. A curator-selected label or route is never attribution evidence. | Tracks a provable exit exactly and avoids choosing maximum or minimum rate movement for fungible closure. It requires position-linked draw facts plus a bounded proportional index, and identical economics must not be allowed to choose between paths. |

**Owner-confirmed: C=3.** The controlling economic identity is continuous
CuratorVault-level Transmuter exposure, not the borrower identity occupying it.
Close the newest still-maturing exposure first. Once exposure is fully mature,
internal age order no longer matters and it is accounted as one fungible pool.
If live exposure reaches zero, all maturity is gone; a later draw starts from
zero. A top-up can never inherit maturity above the continuously maintained
exposure floor.

The earlier C=1 and C=4 recommendations are withdrawn. C=1 overlooked
exit-triggered rate movement; C=4 would reset CV-level maturity merely because
the borrower composition changed. In a constructed replay using the simulator's
baseline, adding one fully mature 1m lot and one one-day-old 1m lot at 1%
produces a 187.005650 bp avoidance rate. Closing 1m moves it to 256.332224 bp
under oldest-first, 225.505051 bp pro rata, or 194.939494 bp under the selected
youngest-maturing-first rule.

The existing simulator implements only a coarse pending-first aggregate debit.
The production harness must add multiple maturing ages, same-transaction
draw/closure cancellation, full mature-pool transition, zero-exposure reset,
and split-draw/split-close partition invariance. Retiring discovery age must
never rewrite the historical exposure-time facts used by `T=1`.

**Unblocks:** the lot-consumption path feeding `contracts/CuratorRateIndex.sol`,
Registry draw/retire/redemption integration, and the pending-first,
matured-first, and proportional comparisons required at
`docs/CS3-DISCOVERY-MATURATION-SIM.md:176-187`.

**Anchors:** `/Users/EBmic/AGENT_BOARD.md:43,289`;
`docs/CS3-DISCOVERY-MATURATION-SIM.md:143-155,170-187`.

## O — Capped or uncapped `observedFundedRate`

**Exact question:** Does authenticated venue performance remain telemetry while
the declared-obligation exposure caps the economic `observedFundedRate`, rank,
and coverage, or does the raw authenticated rate control those economics?

**Current settled constraints:** The declared protocol rate and observed funded
rate are distinct. Only authenticated venue-funded yield enters the numerator,
and the trailing window remains 14 days (`/Users/EBmic/AGENT_BOARD.md:9,33`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **O=1 — Capped economics; raw telemetry** | Publish `rawVenueRate = rawAuthenticatedRate` as telemetry. Set `observedFundedRate = min(rawAuthenticatedRate, obligationRateCap)` and use that capped economic rate for ordinary redemption rank and coverage. | Preserves visibility into actual venue performance while preventing yield above the funded obligation from creating additional lender economics or bridge demand. A curator's obligation remains the economic ceiling, but it cannot hide the raw venue result. |
| **O=2 — Uncapped authenticated economics** | Set `observedFundedRate = rawAuthenticatedRate` and use it for ordinary rank and coverage; keep declaration only as an obligation and phi trigger. | Matches the approved outcome replay. A genuine but short reward spike can increase lender economics, redemption rank, and bridge demand until the 14-day window rolls it out. |
| **O=3 — Split publication** | Publish raw authenticated performance for ranking/avoidance, but use `min(raw, obligationRateCap)` for ordinary lender-coverage sizing. | Prevents declared-rate suppression of rank while bounding bridge demand. It creates two ordinary rate authorities and can make redemption placement disagree with coverage. |

**Owner-confirmed: O=1.** Keep the raw venue result observable, but cap every
economic consumer to the effective obligation actually assigned to lenders for
that exposure interval. This preserves declaration-versus-performance
visibility without turning yield above the obligation into an unmodeled lender
entitlement or bridge requirement. An active phi override changes the effective
obligation cap; the stale curator declaration does not suppress it.

**Parent-reproduced cap materiality evidence:** At the selected 14-day window,
the obligation cap binds **79.614489%** of live exposure. Capped and uncapped
rates produce **5.854167 days** of ordinary rank disagreement and **9.5 days**
of avoidance-band disagreement. The actual shallow replay demand reaches none
of those reordered positions, so realized placement distance is **$0**. The
policy-neutral 10%-through-90% depth curve does reach them: mean placement
distance is **$154,745.04**, with a **$16.348m** maximum at 40% depth
(`docs/OBSERVED-RATE-OUTCOME-SIM.md:54-105`).

| 14-day aggregate bridge-floor comparator | Amount |
|---|---:|
| Uncapped raw authenticated rate | $189,179.80 |
| Obligation-capped economic rate | $164,487.36 |
| Mean difference | **$24,692.44** |

These are rank, hypothetical placement, and required-coverage consequences,
not lender profit/loss or bridge-sufficiency results. The replay has no lender
index, bridge balance, advance/recovery ledger, or vault-level shortfall waterfall
(`docs/OBSERVED-RATE-OUTCOME-SIM.md:87-109`). Parent reproduction passed the
expanded **19/19** checks over **546** rows; frozen CSV SHA-256 is
`ba97485fdfc0e7bf36cb4a73fb246e070208446e20c50eaebb2c47aa21450398`
(`docs/OBSERVED-RATE-OUTCOME-SIM.md:264-289`).

**Unblocks:** the accumulator and published-rate input in
`contracts/CuratorRateIndex.sol`, Registry redemption and avoidance cutover,
the observed-rate input to the live bridge floor, and integration coverage in
`test/CuratorRateIndex.t.sol` and `test/CuratorRegistry.t.sol`.

**Contradiction to resolve:** the design memo currently caps the rate
(`docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md:1520-1539`), while the owner-approved
outcome replay explicitly uses an uncapped rate
(`docs/OBSERVED-RATE-OUTCOME-SIM.md:125-138`). The Board forbids silently
choosing between them (`/Users/EBmic/AGENT_BOARD.md:44,289`). The replay did not
change lender entitlement or model `lenderYieldDue`, bridge depletion, or the
vault-level shortfall waterfall, so it cannot establish conservation for uncapped lender or
coverage economics (`docs/OBSERVED-RATE-OUTCOME-SIM.md:117-123,252-262`).

## K — Confirmed seven-day hold, then gradual blank-time decay

**Owner decision (confirmed 2026-09-13): K=1 gradual.** A fresh R=1/T=1
receipt fixes `lastRealizedAt = receiptTime`. For `now <= lastRealizedAt + 7d`,
keep the last realized 14-day window unchanged and label it with its historical
`asOf = lastRealizedAt`. After the exact boundary, advance the effective window
end one second for each new second:

```text
effectiveAsOf = now <= lastRealizedAt + 7d
    ? lastRealizedAt
    : now - 7d
```

The observed window remains `[effectiveAsOf - 14d, effectiveAsOf]`. Thus the
first seven blank days are a payment-frequency allowance, then one blank day
enters per additional day. A uniform 5% prior history remains 5% through day 7,
is about `5% * 13/14` at day 8, `5% * 7/14` at day 14, and reaches zero at day
21 if no new authenticated receipt arrives. A new receipt is processed before
staleness and immediately recomputes the T=1 overlap.

K=1 changes measured authority only when a permissionless `beginRateRefresh` /
`continueRateRefresh` scan completes and publishes its frozen window. The
scan-free redemption checkpoint reuses the last complete publication while it
refreshes phi expiry, maturity, and index membership; it does not advance a
measured window or make a partial refresh authoritative. Consumers that need
freshness display read `publishedAsOf`, `lastRealizedAt`, and `windowStart` from
the Registry-owned RateIndex `publishedRateState` view and may show the projected
K=1 decay separately from the currently authoritative ranking rate.

Six days is a curator-facing operating suggestion, not a protocol promise or
mandatory paid crank. Daily and weekly realized payers therefore remain on the
same footing. A payer taking up to two weeks receives a gradual second-week
duration penalty because lenders wait longer. Marks, previews, receivables,
bridge capital, and unclaimed paper gains cannot stop the decay or raise the
economic observed rate. Previously created lender claims remain payable.

**Unblocks:** stale accumulator checkpoints and keeper-facing timing in the
Stage-4 rate consumer, `contracts/CuratorRateIndex.sol`, Registry publication,
and exact `7d-1s/7d/7d+1s` cases in `test/CuratorRateIndex.t.sol`.

**Required UI:** show last realized rate, current duration-adjusted ranking
rate, `lastRealizedAt`, effective window `asOf`, observation age, window
coverage, time until decay begins, and the projected decay curve. Label missing
time as unobserved rather than proven zero yield. Curator tools must show
estimated claimable yield, configured keeper percentage, estimated keeper
reward versus gas, a recommended percentage/cadence, self-crank, optional
automation sponsorship, and batch-crank controls. Lender redemption must show
when a selected vault is duration-adjusted, quote any optional bounded refresh
gas and compensation, and notify the caller of actual paid or claimable keeper
compensation. Borrower surfaces must distinguish declared protocol obligation,
last realized venue rate, current ranking rate, avoidance/phi rate, and any
positive-carry limitation caused by depletion of the curator-funded bridge and
the other curator-funded lender backstops ahead of the user: once those rails
are unavailable, rolling pending user yield is more likely to absorb a
lender-yield shortfall before that claim remains payable by the vault. Do not imply that deployed debt
begins accruing borrower interest.

## P — Default phi override return

**Exact question:** Should a new primary carry vault default to automatically
clearing its forced `phiRankRate` after twelve hours, or remain sticky until an
explicit curator action?

**Current settled constraints:** The twelve-hour downward-rate lock survives
curator succession; upward declarations remain available. Auto-return, if
selected, clears only the rank override. It does not roll back the raised
declared obligation, require proof that missed volume was recovered, or change
venue-address failure timers (`docs/OBSERVED-RATE-OUTCOME-SIM.md:164-178`;
`/Users/EBmic/AGENT_BOARD.md:38,46`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **P=1 — Auto-return true** | At the first eligible refresh at or after `phiLockUntil`, clear the override and read ordinary `observedFundedRate`; another later qualifying miss may trip again. | Treats phi as a timed tripwire and avoids indefinite forced rank. The vault can fall back without serving the prior missed volume and may incur another charge after returning. |
| **P=2 — Auto-return false** | Keep `phiRankRate` until an explicit allowed curator declaration/clear action after the lock. | Preserves conservative rank until human action. A recovered vault can remain over-ranked indefinitely, and curator inaction becomes a liveness/UX dependency. |

**Owner-confirmed: P=1.** Automatic return is the default; sticky mode remains
the curator-selectable opt-out. Clearing is lazy at the first eligible yield,
redemption, or rate checkpoint at or after the deadline, so time passing alone
does not spend gas or charge phi. Auto-return clears only the rank override and
does not erase `owedPhi`, lender claims, bridge deficits, or other incident
liabilities.

**Unblocks:** default/configuration and release logic in
`contracts/CuratorPhiFacet.sol` and `contracts/CuratorRegistry.sol`, plus both
auto and sticky lifecycle cases in `test/CuratorPhi.t.sol` and
`test/CuratorPhiIntegration.t.sol`.

**Anchors:** `contracts/CuratorPhiFacet.sol:49-65`;
`docs/OBSERVED-RATE-OUTCOME-SIM.md:169-178`;
`/Users/EBmic/AGENT_BOARD.md:38`.

## H — Higher avoidance during an active twelve-hour phi lock

**Exact question:** If avoidance rises genuinely above the already charged
snapshot while the same vault's twelve-hour phi lock is active, is that rise a
second chargeable incident?

**Current settled constraints:** Retry of the same incident cannot charge
again. A genuine higher breach may update the risk state; the open issue is
whether it charges during the still-active lock. Calendar buckets and a
missed-volume recovery gate are forbidden (`docs/CS3-PHI-APR-IMPLEMENTATION.md:66-82`;
`/Users/EBmic/AGENT_BOARD.md:42,46`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **H=1 — Charge and roll immediately** | A strictly higher authenticated avoidance snapshot is a new incident: charge another 0.05% full-AUM phi, ratchet declared/rank rates, and set a fresh twelve-hour lock. | Prices each worsening state and matches the current incident hash shape. Several genuine increases in twelve hours can debit the full-AUM bond repeatedly. |
| **H=2-fixed — Ratchet now; preserve the original incident deadline** | On each strictly higher rounded avoidance band, ratchet declared/rank rates but leave the incident's original `phiLockUntil` unchanged. Do not debit another phi during that fixed window. | Routing reflects higher risk without a rapid recurring toll or an avoidance-driven unbounded lock extension. At the original deadline, P1 may lazily return ordinary rank; only a later actual failed redemption can begin and charge a new incident. |
| **H=3 — Defer the higher snapshot** | Keep the charged snapshot and original deadline; reassess only after the lock expires. | Simplest latch. Redemption rank and coverage can remain below current avoidance for the rest of the lock. |

**Owner-confirmed: H=2-fixed.** It preserves immediate risk re-ranking and the
tripwire's non-toll character while bounding full-AUM bond debits and the lock
itself to the original twelve-hour incident window. Higher rounded-band
ratchets never extend `phiLockUntil`.

**Unblocks:** incident version/latch semantics in
`contracts/CuratorPhiFacet.sol`, Registry reindexing, and within-lock
higher-snapshot regressions in `test/CuratorPhi.t.sol` and
`test/CuratorPhiIntegration.t.sol`.

**Anchors:** current production staging always rewrites `phiRankRate` and the
lock on a qualifying trip (`contracts/CuratorPhiFacet.sol:73-111`), while the
same-lock recharge policy remains explicitly owner-open
(`/Users/EBmic/AGENT_BOARD.md:42,289`).

## L — Stage-5 dependency only: junior/senior lender-yield allocation

**Exact question:** After Stage 5 computes one aggregate earned
`lenderYieldDue` amount for a closed earning interval, how is that amount split
between Transmuter junior and senior lender ownership?

**This does not block Stage 4.** The dormant `SacrificeLedger` already retains
per-lender ownership and exact share-time separately for `(asset, junior)` and
`(asset, senior)`, but its caller must supply the amount allocated to each
tranche. It chooses no rate, split, source, maturity, grace, custody, or payment
route (`contracts/SacrificeLedger.sol:91-119,381-435,698-720`). After the
tranche-level split under any choice below, each tranche's amount must still be
allocated by historical ownership over the authenticated earning interval, so
an exiting lender retains earned value and a late entrant receives none.

The existing paired-revenue API carries only `amount`: it derives the one paired
asset from Transmuter and provides no source, tranche, or earning-interval
context (`contracts/RevenueDistributor.sol:509-530`;
`contracts/Transmuter.sol:2933-2948`). It currently accumulates custody as
`unallocatedPairedRevenue`. Stage 5 must reclassify exact custody out of that
reserve into the selected junior/senior allocations before any lender payout;
an index entry alone cannot spend or double-count the reserve.

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **L=1 — Fixed 80% junior / 20% senior** | When one closed accrual interval creates liability `D`, split it once as `juniorDue = floor(D * 80 / 100)` and `seniorDue = D - juniorDue`, so senior receives the rounding atom. Persist those claims; never recompute the split for later bridge, pending-yield, or curator-cure installments. Then distribute each tranche claim by that tranche's earning-interval ownership. | Normalizes the launch `64:16` lender ratios after excluding Disco's 20%. It gives junior a fixed premium for bearing first-loss risk and makes the liability independent of later payment fragmentation. It can diverge from the live capital mix. |
| **L=2 — Current-capital pro rata** | When the closed liability is created, split once by the then-current junior versus senior tranche capital; persist the two claims, then distribute within each tranche by earning-interval ownership. | Tracks one capital snapshot, but a pre-close move between tranches can game the split. It pays no explicit junior premium despite junior absorbing bad debt first. The owner already superseded active-claim pro rata as a settled answer. |
| **L=3 — Interval risk-weighted capital-time** | Split by junior and senior capital-seconds over the authenticated earning interval after applying an owner-selected junior risk multiplier; then distribute within each tranche by historical lender ownership. | Aligns the split with both supplied capital-time and junior risk. It requires a new multiplier, aggregate tranche capital-time history, rounding rules, and more integration state before payment can activate. |

**Owner decision (2026-09-14): L=1.** The launch configuration already encodes
`junior_ratio = 64%` and `senior_ratio = 16%`, which normalize to 80/20 across
the two lender tranches (`script/DeployFullSystem.s.sol:358-360`). The ordinary
split gives senior the exact rounding complement
(`contracts/RevenueDistributor.sol:685-693`), junior absorbs bad debt before
senior (`contracts/Transmuter.sol:909-924`), and managed lenders can move toward
junior specifically to chase junior yield
(`contracts/vaults/TrancheVault.sol:496-510`). Fixed 80/20 therefore carries the
existing launch risk/yield shape into paired lender yield without introducing a
new history or multiplier. The owner previously superseded active-claim pro
rata and left this exact tranche seam for a ruling
(`/Users/EBmic/AGENT_BOARD.md:4833-4838`).

This does not reverse tranche seniority. Junior remains first-loss capital and
senior remains protected by the loss waterfall. `L=1` fixes the ownership of
earned Carry yield, while `LF=1` below funds those already-fixed claims without
letting payment fragmentation create a second priority rule.

**Unblocks later Stage 5:** production Transmuter calls to
`SacrificeLedger.recordPaidLenderYield`, custody/claim activation in
`contracts/Transmuter.sol` and `contracts/RevenueDistributor.sol`, and tranche
split/exit-retention cases in `test/LenderShareHistory.t.sol` and
`test/LenderYieldLedger.t.sol`. The Stage-5 payment, bridge,
`pendingUserYield`, and vault-level remainder waterfall must still activate atomically;
the payout path must consume the corresponding
`unallocatedPairedRevenue` custody exactly once, and this answer alone does not
authorize a payment hook (`/Users/EBmic/AGENT_BOARD.md:19,41,336,4838`).

## LF — Stage-5 dependency only: partial funding of fixed tranche claims

**Exact question:** Once `L` has created fixed `juniorDue` and `seniorDue` for
one closed accrual liability, how do bridge, pending-yield, and curator-cure
installments fund those two claims?

**This does not block Stage 4.** Funding order may not change the closed
liability or earning-interval ownership. Each funded amount must be
reclassified exactly once from `unallocatedPairedRevenue` custody before the
corresponding tranche index is credited
(`contracts/RevenueDistributor.sol:509-530`;
`contracts/Transmuter.sol:2933-2948`;
`contracts/SacrificeLedger.sol:381-435`).

| Choice | Coherent rule | Concrete consequence / risk |
|---|---|---|
| **LF=1 — Cumulative targets** | Persist cumulative funded amount `F` against the fixed liability `D`. For `L=1`, target `juniorFunded(F) = min(juniorDue, floor(F * 80 / 100))` and `seniorFunded(F) = F - juniorFunded(F)`; each installment credits only the delta from prior targets. Generalize the same cumulative-target shape for another selected `L`. | A single payment and any partition into installments produce identical tranche funding at every equal cumulative `F`; senior retains the complement atom. Requires persistent per-liability funded totals. |
| **LF=2 — Junior first** | Every installment funds `juniorDue` to completion before funding `seniorDue`. | Rewards the first-loss tranche and is simple. Senior can remain entirely unpaid through a long partial-funding period despite its fixed claim. |
| **LF=3 — Senior first** | Every installment funds `seniorDue` to completion before funding `juniorDue`. | Gives senior payment priority. Junior bears both first-loss risk and delayed yield funding, increasing the premium needed to make `L` coherent. |

**Owner decision (2026-09-14): LF=1.** Cumulative targets are the only listed
rule with an explicit fragmentation invariant:

```text
fund(D once) == fund(D as p1 + p2 + ... + pn)
for every prefix with the same cumulative funded amount F
```

TradFi-style senior-first priority remains appropriate to principal and loss
recovery. It is not reused here for partial funding of an already-earned Carry
yield obligation: each cumulative payment advances junior and senior toward the
fixed 80/20 claims, with senior receiving the indivisible rounding complement.

**Unblocks later Stage 5:** partial bridge/cure consumption, exact custody
reclassification, and payment-partition fuzz cases in
`test/LenderYieldLedger.t.sol` and `test/PairedRevenueRouting.t.sol`.

## AR — Stage-5 lender-allocation residue

**Owner decision (2026-09-14): keep irreducible residue unallocated.** Each
historical lender retains its whole-native claim and `1e36` fractional
remainder through transfer, exit, tranche wipe, and later reentry. Any smaller
global precision residue remains explicitly unallocated: it may not raise
observed rate, become an individual claim, or pass to a later lender. Production
dispatch with no historical lender supply must revert before consuming the
source-keyed paired-revenue credit, rather than silently stranding a whole
allocation. (protocol owner decision 2026-09-14)

This decision governs division of already-authenticated lender yield. It does
not assign the distinct mixed-receipt `roundingUnclassified` atom, which arises
earlier when authenticated and donated receipt value cannot both be represented
exactly in native token units.

## RU — Mixed-receipt classification dust

**Owner decision (2026-09-14): neutral quarantine.** Each
`roundingUnclassified` native atom remains reserved under its originating vault
and venue and is permanently excluded from authenticated principal recovery,
realized yield, observed rate, lender funding, user yield, protocol or curator
fees, bond or bridge credit, and realized loss. It may not be swept to a later
user, lender, curator, or protocol reserve. The owner accepts that this can
strand native-token dust, including a potentially meaningful atom for a
coarse-decimal paired asset. (protocol owner decision 2026-09-14)

Loss accounting continues to avoid charging the curator for an atom whose
ownership cannot be proven, but the atom itself supplies no recovery credit.
Repeated donations, receipt fragmentation, or withdrawal sizing therefore
cannot turn classification ambiguity into funded Carry yield or an economic
claim.

## VN — Vault-level Carry obligations across curator succession

**Owner correction (2026-09-14): no curator novation.** Every lender-yield
liability, bridge requirement and deficit, phi obligation, and applicable
backing requirement stays attached to the CuratorVault. Curator tenure remains
useful for management history, fee ownership, points, and loss attribution, but
it does not transfer a vault obligation into personal curator debt. A direct
renunciation or two-step succession therefore cannot remove or reassign an
existing vault liability. (protocol owner decision 2026-09-14)

The vault-scoped bridge and bond remain usable and subject to their live floors
after the curator leaves; contributor ownership shares remain unchanged. The
permissionless settlement and keeper paths continue operating. Historical
funded curator and affiliate fees remain claimable by their recorded owners.
Any future curator economics are subordinate to the vault's existing
`lenderYieldDue`, `owedPhi`, and `bridgeDeficit` waterfall before new curator or
affiliate claims form. Curator absence alone neither cancels lender claims nor
reduces user principal or vested user yield, and it is not by itself a reason to
disable otherwise fully backed Transmuter usage.

The dormant `CuratorYieldLiabilityLedger` implementation's
`responsibleCurator`, `curatorLenderOwed`, `totalNovatedNative`, and novation
entry points are now a superseded staging model. Production cutover must retain
one vault-level entitlement and remove or repurpose those paths without
double-counting already-recorded liability. This also eliminates the proposed
personal foreclosure and curator-specific collateral-lien design question.

## BD — Prospective fees while the lender bridge is deficient

**Owner decision (2026-09-14): BD=1, block and redirect.** While
`bridgeDeficit > 0`, no new curator or affiliate fee claim forms. The candidate
curator economic slice is intercepted before the affiliate split and restores
the vault's bridge deficit. Historical funded curator and affiliate claims
remain earned and claimable, and the users' ordinary yield share is not reduced
by this restoration. Prospective curator and affiliate fee formation resumes
only after `bridgeDeficit == 0`. (protocol owner decision 2026-09-14)

This decision settles fee eligibility and waterfall priority. It does not yet
choose the bridge-share ownership treatment for value redirected into the
bridge; that accounting must be explicit so a refill cannot create a windfall
for surviving contributors or silently become withdrawable by a later curator.

## BO — Bridge-deficit recovery ownership and withdrawal floors

**Owner decision (2026-09-14): BO=1, preserve historical ownership.** A bridge
debit reduces every bridge owner's physical claim pro rata and creates a
nontransferable recovery entitlement under that same ownership split. Later
source-linked venue recovery and BD1-directed curator economics restore those
historical entitlements proportionately, including after full physical
depletion. Curator succession cannot transfer them to the successor, and the
current implementation's full-depletion share-epoch reset must not erase the
recovery history. The recovery entitlement is a claim against the vault-level
bridge deficit, not personal debt of any current or former curator. (protocol
owner decision 2026-09-14)

Multi-owner accounting never creates owner-specific access to the vault's
required backing. Withdrawal requests snapshot only the owner's shares and the
fourteen-day cooldown; they do not reserve aggregate excess. Every execution
must recompute the current vault-wide floor and apply:

```text
executable = min(
    owner's physical bridge claim,
    matured request value,
    bridgeAvailable - live required bridge floor
)
```

The same shape applies independently to the ordinary phi/loss bond and optional
keeper bucket. Earlier executions, new liabilities, AUM/exposure changes,
pending debits, and floor increases must affect the next execution immediately.
Recovery entitlements are not physical backing and are never withdrawable until
actual paired assets refill the bridge above its current required floor.
Overlapping requests from several owners therefore cannot reserve or withdraw
the same excess.

Production verification must include two or more historical owners opening
cooldowns against the same excess, both execution orders, partial recovery,
full depletion and recovery, a floor increase during cooldown, a lender debit
between executions, and the invariant that every successful withdrawal leaves
each segregated bucket at or above its live minimum.

**Implementation status (2026-09-23):** the factory creates a pinned
`BridgeRecoveryLedger` clone for each new paired CuratorVault and binds its
escrow to that clone. Live bridge-share mints and withdrawal burns journal owner
changes; the escrow's lender-yield debit journals its actual clipped amount
before full-depletion epoch reset. Focused integration tests cover two owners,
succession, a withdrawal burn before debit, zero-debit identity, and rollback
on an inexact paired transfer. The production CuratorVault has no caller for
that lender-yield debit yet. Recovery funding, physical custody, and payout
remain unwired, so BO=1 is not fully activated.

## VC — Voluntary contribution routing after a bridge deficit

**Owner decision (2026-09-14): VC=1, explicit mutually exclusive route.** A
fresh voluntary paired-asset contribution must explicitly choose one of two
routes in the contribution executable:

```text
BRIDGE_REFILL   -> creates new live bridge backing and the corresponding
                   nontransferable shares for the active curator; it may
                   satisfy the physical floor and restore Transmuter usage,
                   but does not reduce historical recovery claims

CLAIM_REPAYMENT -> restores BO1 historical recovery entitlements pro rata and
                   reduces bridgeDeficit; it creates no new bridge shares
```

The route is a required toggle/enum supplied with the contribution, not an
inference from current balances. One received asset unit may take exactly one
route and can never both mint a new share claim and repay an old recovery
claim. Source-linked venue recovery and BD1-directed curator economics continue
to use `CLAIM_REPAYMENT`. Anyone may supply either contribution; ownership of
new `BRIDGE_REFILL` shares is credited to the active curator under the settled
third-party-funding rule, while a `CLAIM_REPAYMENT` contribution is an explicit
no-share donation. (protocol owner decision 2026-09-14)

**Implementation status (2026-09-23):** the existing `contributeBridge(amount)`
entry point now performs only the `BRIDGE_REFILL` effects: exact paired receipt,
new active-curator live shares, and increased `bridgeAvailable`. It leaves
`bridgeDeficit` unchanged. This removes the earlier double use of one receipt,
but the required explicit route parameter, `CLAIM_REPAYMENT` executable, and
BO1 recovery funding and payout are not yet built. Its debit-side ownership
facts are wired for new paired vaults, but that does not complete VC=1.

**Unactivated component candidate (2026-10-30):** The task branch adds an
explicit route overload to `CuratorBondEscrow`. `BRIDGE_REFILL` keeps the old
live-share effects. `CLAIM_REPAYMENT` measures exact incoming paired assets,
funds the ledger's bounded FIFO page up to the remaining deficit, reserves that
amount in a separate escrow custody bucket, and refunds only the excess. It
requires `bridgeDeficit == recoveryDueNative` and escrow historical custody
equal to ledger recovery backing both before and after funding. Previously
counter-funded ledger state cannot be adopted as cash. The one-argument refill
entry remains for compatibility, so route migration and atomic Stage-5
activation are incomplete. Historical payout, bridge-floor treatment, later
advance ownership, source-linked proceeds, and residue spending remain open.
The 32-lot page rejects oversized or underfunded atomic calls; final
installment aggregation and fragmentation remain unsettled.

## E — Ordinary borrower Carry exit

**Owner decision (2026-09-14): E=1, position-linked Carry recall.** Every
Transmuter exposure increment must be attributed to the originating bound
borrower position rather than left as an unassigned vault aggregate. An
ordinary borrower exit identifies the requested shares, allocator principal,
and that position's assigned live exposure before attempting recall. It may
retire exposure, allocator principal, and CV shares only in proportion to value
actually recovered and applied to the same position. No exit may transfer an
unresolved exposure balance to the borrowers remaining in the vault.

Recovered paired value closes only the corresponding live Transmuter exposure
through the authenticated retirement path. Resulting CDT goes directly to Cdp
and repays the position's existing bad-debt obligation before its ordinary debt.
Only value remaining after those obligations may follow the ordinary borrower
surplus path. A partial recall burns only the supported CV shares and preserves
the user's remaining shares, principal, assigned exposure, and source-specific
recovery claim. A failed or zero recall burns nothing and preserves all of
those rights. Curator and affiliate fee shares carry zero allocator principal
and receive no borrower exposure assignment. (protocol owner decision
2026-09-14)

**Current verification versus E1 cutover (2026-09-23):** the seven focused
real-Cdp cases in `test/CarryE1RealCdpExitGap.t.sol` pass by asserting the
*current defect*, not E1 completion. `test/CarryE1ExitGap.t.sol:109`
independently characterizes the same accounting split with a six-decimal
paired asset, but its `RecallCdpSource` is a mock: it proves neither real debt
nor the fresh-mint Carry path (`test/CarryE1ExitGap.t.sol:35-40,109-128`).
The separate real-Cdp decimal fixture now passes at 0, 6, 12, 24, and 36
paired-token decimals. Each exact `100e18` canonical draw delivers the
corresponding native units, and an ordinary quarter exit pays one quarter
while the same E1 exposure gap remains
(`test/CarryE1RealSixDecimal.t.sol:122-222`). Its paired inventory and senior
stake use separate native and canonical units
(`test/CarryE1RealSixDecimal.t.sol:103-119`). These representative precisions
also exercise a one-canonical-wei excess: below 18 decimals the allocator
retains that wei as CDT buffer and converts only the representable draw;
above 18 decimals it converts the full amount. Real Cdp debt and borrower
principal preserve the full borrowed amount in both cases
(`test/CarryE1RealSixDecimal.t.sol:163-198`). This does not prove every
decimal/amount combination or E1 position retirement.

| Current verified behavior | Required before E1 cutover |
|---|---|
| Real `Cdp.increaseDebtAndCarry` mints debt and calls `drawCarryForVault`, which books exposure by **vault**, while allocator finalization binds the borrower position (`contracts/Cdp.sol:1930-1951`; `contracts/Transmuter.sol:2260-2282`). An ordinary full exit clears CV/allocator shares, principal, tracked AUM, and the binding, yet leaves Cdp debt and the original Transmuter/Registry exposure live (`test/CarryE1RealCdpExitGap.t.sol:129-156`). | Authenticate and wire each draw to its originating position in production; make ordinary exit recover and retire that **same position's** exposure, then apply returned CDT to its bad debt before ordinary debt and pay only the authorized surplus. The historical restitution destination remains an open owner decision. |
| Paused venue liquidity makes `maxWithdraw`/`maxRedeem` zero and a failed exit preserves shares, principal, AUM, debt, and exposure; restored venue service permits a later partial payout but still retires no exposure (`test/CarryE1RealCdpExitGap.t.sol:162-256`). Repeated quarters similarly clear shares while exposure survives (`test/CarryE1RealCdpExitGap.t.sol:262-303`). | Implement partial, failed/zero, and delayed recovery against the same position: debit shares/principal/exposure only for authenticated value applied, preserve the unresolved claim, and update these characterization tests to assert the new behavior. |
| Two real borrowers in one vault retain separate share/principal books, but one borrower's exit leaves both draws in aggregate exposure (`test/CarryE1RealCdpExitGap.t.sol:403-463`). Uneven exits can burn all shares while one paired wei stays idle; a later borrower's exit does not absorb that wei (`test/CarryE1RealCdpExitGap.t.sol:310-396`). | Prove after every successful transition that the sum of position-assigned exposure equals `liveVaultExposure(vault)`, including final share/principal/exposure closure and multiple borrowers; preserve source ownership of recovered value. Tiny stranded asset dust is separately accepted by the owner. |
| Today's `CuratorVault._withdraw` calls `CuratorAllocator.onSharesBurned` before burning and paying paired assets; that callback reduces principal/AUM and clears the binding at zero without retiring the draw (`contracts/vaults/CuratorVault.sol:708-725`; `contracts/CuratorAllocator.sol:335-358`). Curator/affiliate economics currently form funded **underlying claims**, paid by asset transfer, rather than minted fee shares (`contracts/vaults/CuratorIncentiveFacet.sol:835-855`). | Replace the ordinary `withdraw`, `redeem`, and allocator unwind paths with position-aware retirement. Keep fee beneficiaries outside borrower-exposure attribution; cover the current underlying-claim model and any future fee-share model in tests. |

Production must replace the current ordinary `withdraw`, `redeem`, and allocator
unwind behavior that can reduce shares/principal/AUM without closing exposure.
Tests must cover full, partial, zero, and delayed recovery; bad-debt-first
application; repeated partial exits; final dust closure; fee shares; and the
invariant that aggregate position exposure equals vault live Transmuter
exposure after every successful state transition.

## PA — Paired-asset transfer policy

**Owner decision (2026-09-14): PA=1, exact-transfer paired assets.** Carry
supports the Transmuter's immutable paired asset at any otherwise-supported
decimal precision only when every accounting transfer produces both the exact
requested sender debit and the exact requested recipient credit in the token's
native units. Ledger state is committed only after both deltas match; a
recipient tax, sender surcharge, transfer burn, or other non-exact behavior
reverts the entire operation.

Tokens whose balances change without a transfer, including positive or
negative rebasing tokens, are unsupported paired assets for Carry accounting.
An unexplained custody delta cannot become principal recovery, realized yield,
observed rate, lender or user funding, fee funding, bond or bridge credit, or
realized loss. It trips the custody invariant and requires an explicitly
designed migration path. This is a capability rule enforced by transfer and
custody invariants, not a permissioned asset registry. (protocol owner decision
2026-09-14)

## OP — Legacy `owedProtocol` replacement

**Owner decision (2026-09-14): OP=1, behavior-preserving prelaunch
consolidation.** Because no production vault or liability state is live, remove
the legacy `owedProtocol` storage balance, mutating path, getter, and terminology
before launch rather than introducing a state migration or compatibility alias.
`lenderYieldDue` becomes the sole vault-level rate-derived lender entitlement,
and every authenticated funding rail reduces that one liability.

This is a source-of-truth consolidation only. It may not change any settled
economic behavior: obligation amounts, rate or gain-cap arithmetic, payment
priority, cancellation, recipient, timing, native-unit rounding/remainders,
shareholder NAV exclusion, or historical lender entitlement must remain the
same. APR and gain checkpoints may authenticate or limit funding but cannot
create a second aggregate claim for the same interval. `owedPhi`,
`bridgeDeficit`, pending user yield, and already funded curator/affiliate claims
remain distinct because they represent different assets or obligations.

All contract views, events, tests, UI labels, and documentation must use the
canonical liability vocabulary. Production equivalence tests must compare the
old and replacement paths over full, partial, delayed, zero-gain, cancellation,
and rounding cases and prove both conservation and the absence of duplicate
accrual. (protocol owner decision 2026-09-14)

## KP — Keeper payment waterfall

**Owner decision (2026-09-14): KP=1, one curator-first waterfall.** Remove the
separate user-first and curator-sponsored payment modes. For every productive
keeper action, calculate the bounded target reward from gross actual realized
yield, then fund it in this order: the current gross curator fee before the
affiliate split, followed by the current user-yield remainder. The optional
curator-funded keeper execution reserve may front or cover the same action's
remaining reward, subject to its separately settled accounting.

Lender entitlement and protocol-priority lender funding are never a keeper
payment source. Keeper compensation also cannot consume user or lender
principal, historical funded curator/affiliate claims, the phi/loss bond, or
the lender-yield bridge. If eligible curator economics and user yield are
insufficient, reduce the keeper's reward; do not invade a senior pool. This is
an intended liveness tradeoff: an uneconomic keeper waits for more claimable
yield to accumulate, self-services for less, or relies on a funded execution
reserve. A productive action has one lifetime reward and reserve advances or
later yield cannot pay it twice. Failed, reverted, stale, or no-op work earns
zero. (protocol owner decision 2026-09-14)

Production must expose enough pre-execution information for a permissionless
keeper to estimate whether the currently available reward covers its execution
cost, while revalidating the quote and minimum accepted reward atomically at
execution. The exact preview interface is subject to the keeper-infrastructure
research following this decision.

### Keeper preflight research and proposed neutral interface

Established keeper systems simulate eligibility and execution before sending a
transaction. Chainlink Automation runs `checkUpkeep` offchain, passes bounded
`performData`, and requires `performUpkeep` to revalidate current state. Keep3r
jobs expose workability and commonly simulate the actual work call before
submission. Gelato Web3 Functions return `canExec` plus calldata and expose the
current gas price to offchain logic. OpenZeppelin Relayer uses RPC gas
estimation with a safety buffer. Sources:

- https://docs.chain.link/chainlink-automation/reference/automation-interfaces
- https://docs.chain.link/chainlink-automation/guides/gas-price-threshold
- https://github.com/keep3r-network/cli-sample-jobs
- https://docs.gelato.cloud/web3-functions/how-to-guides/test-deploy-typescript-functions
- https://docs.openzeppelin.com/relayer/1.3.x/evm

**Owner decision (2026-09-14): KQ=1, provider-neutral keeper preflight.**
Membrane uses a provider-neutral, bounded read-only preflight on an external
keeper coordinator/satellite rather than additional CuratorVault runtime:

```text
previewKeeperWork(vault, cursor, maxWork)
  -> workable
  -> action/work identity and encoded execution data
  -> claimable or conservatively previewable gross yield
  -> target reward and currently fundable reward in paired-asset native units
  -> reward asset/decimals and optional reserve availability
  -> earliest execution time and quote state/version

performKeeperWork(performData, minReward)
  -> revalidate work identity and productive transition
  -> execute bounded work
  -> compute actual realized yield and KP1 reward
  -> revert atomically if actual reward is below caller's minReward
```

The contract should not estimate gas price or translate native gas into the
paired asset. The keeper uses `eth_call`/`eth_estimateGas`, current gas pricing,
and its own paired-asset price source offchain. A work ID/state version prevents
a stale quote from paying for already-completed work; failed, stale, and no-op
calls remain unrewarded. Chainlink, Gelato, Keep3r, or a curator-run bot can wrap
the same neutral interface without receiving exclusive execution authority.
When an adapter cannot preview yield, the quote explicitly marks the estimate
unavailable rather than reporting economic zero; the keeper may still simulate
the execution path. The permissionless execution accepts `minReward`,
revalidates the work identity/version and productive transition, and returns
actual realized yield and actual one-time reward. (protocol owner decision
2026-09-14)

### K2 — Keeper reward ceiling and asynchronous stage budgets

**Owner decision (2026-09-14): K2, corrected asynchronous treatment.** A single
undifferentiated cumulative keeper budget is unsafe for an
asynchronous lifecycle. If initiation consumes or reserves the only reward,
finalization can become uneconomic and the first keeper can indirectly stall the
claim. The 500-bps ceiling applies only to compensation
funded from realized curator/user yield. Curator-owned execution-reserve
bounties are separate, explicit costs and may make an asynchronous venue cost
more than 500 bps without increasing the user-funded ceiling.

Each productive asynchronous transition has a distinct replay-protected budget:

```text
START(lot)          -> initiation bounty
FINALIZE(lot)       -> finalization bounty locked before START is paid
REKICK(lot, cycle)  -> separately funded per-cycle bounty
```

The initiator is paid only its initiation bounty after a successful state
transition and has no precedence claim over the finalizer's budget. Starting a
paid asynchronous lifecycle must lock the configured finalization bounty so it
cannot be withdrawn, disabled, or consumed by initiation. A re-kick can advertise
a paid reward only when its own cycle budget is funded. All transitions remain
permissionless with a caller-selected `minReward`; an unfunded action may still
be executed voluntarily at zero reward. Later realized yield may reimburse an
already-spent curator reserve under KP1, but it pays no keeper twice. Exact
reserve depletion/recovery ownership remains the next owner decision. (protocol
owner decision 2026-09-14)

**Owner decision (2026-09-14): curator-fee reserve routing.** The vault exposes
a curator-controlled toggle that routes newly earned curator fees into the
optional asynchronous execution reserve instead of making those fees
claimable. Routing continues until the configured reserve target is funded;
after that, later curator fees become claimable through the normal fee path.
The funded reserve supports `START`, the `FINALIZE` bounty that must be locked
before a paid start, and separately budgeted `REKICK` cycles. This lets a vault
whose curator later becomes inactive keep funding the calls required to realize
venue yield, provided the toggle was enabled before the reserve ran dry.
Permissionless third-party reserve contributions remain available, because a
vault with the toggle disabled and an empty reserve cannot fund an otherwise
yieldless initiation or re-kick merely from hoped-for future proceeds. This
route never diverts lender entitlement, protocol-priority lender funding, user
yield, or principal.

**Owner decision (2026-09-14): limited keeper-first priority.** When reserve
routing is enabled, the exact bounty funding required to progress the current
asynchronous work may be filled from the current curator-fee slice before that
slice repays `lenderYieldDue`, `owedPhi`, or `bridgeDeficit`. This is an
operating-cost carveout needed to avoid making the recovery action depend on
first recovering the yield it unlocks. It cannot fill the whole discretionary
reserve target ahead of those liabilities; curator fee beyond the currently
required work budget follows the settled liability order. `START` and `REKICK`
precede realized yield and therefore cannot use that unknown yield as their
contemporaneous cap; the owner-set sizing policy below resolves that boundary.
Reserve ownership is settled below; recovery, depletion, and withdrawal rules
remain owner decisions. (protocol owner decision 2026-09-14)

**Settled owner decision — keeper-bounty sizing.** Five percent is a
source-of-funds ceiling, not
an appropriate advertised bounty for every job. A large yield lot could make
five percent vastly exceed the cost of `START`, `FINALIZE`, or `REKICK`, while
those actions may precede the yield they unlock. The selected policy is a
dual cap: every fee-derived reserve unit is charged once against the remaining
500-bps budget of the realized lot that funded it, while each action also has a
precommitted paired-asset maximum. The actual reward would rise from zero toward
that maximum after the action becomes eligible and equal the least of the
time-based quote, the snapshotted action maximum, and the funded stage budget.
Only an objectively productive, replay-protected state transition can collect
it. Voluntary curator/third-party reserve capital remains distinguishable from
fee-derived capital because it was not sourced from user or protocol yield.
The protocol owner accepted this policy on 2026-09-14.

**Stress-test result (2026-09-14): conditionally live, owner accepted.** “Existing
work” must be the whole descendant lifecycle of a protocol-created work root,
starting when authenticated bounded exit demand is committed. `START`,
`FINALIZE`, and each `REKICK` attempt have separate exact-once action IDs, but
none creates a fresh fee-source allowance. Freezing every available maximum is
unsafe when gas rises after an inactive curator's ticket opens. Freeze only the
fee-funded work-root ceiling; allow anyone to add a job-specific voluntary
supplement that has no keeper-first repayment or guaranteed recovery. The actual
reward remains the least of the rising time quote, the stage maximum plus that
supplement, and physically funded stage budget. A monopoly keeper can still wait
for the maximum, so the maximum bounds rent rather than proving cost. Full
analysis, benchmark comparison, numerical sensitivity, thirteen failure cases,
and 29/29 focused dormant-ledger tests are in
`docs/CS3-KEEPER-BOUNTY-STRESS-TEST.md`. Conditional liveness and bounded
curator-controlled keeper rent are explicit accepted properties.

**Astra final review (2026-09-14): ACCEPT WITH REQUIRED REVISIONS; revisions
owner accepted.** The production design includes all five revisions:

1. Keeper-first credits are source-tagged, job-restricted escrow. They create no
   curator withdrawal or recovery entitlement. Fund only the shortfall of the
   current required package after subtracting compatible funding already locked.
   On cancellation or cheap completion, unused credit returns to the vault's
   settled senior-liability waterfall; releasing it never restores the source
   lot's already consumed 500-bps allowance.
2. Lifetime payment identity is stable `(vault, workRootId, stage,
   authenticatedAttemptOrProgressIndex)`. Quote version is validation metadata,
   never identity. Requoting, supplements, succession, beneficiary changes,
   cancellation/reopening, or ticket replacement cannot reopen a paid key or
   reset root/source spending.
3. Each adapter declares its bounded required stages. If partial claims or
   intermediate conversions require work, authenticated progress IDs use an
   independently capped progress budget and cannot consume the protected
   terminal-FINALIZE lock. Receipt fragmentation alone creates no reward.
4. A funded voluntary supplement adds a separate executable bonus without
   resetting the base curve or eligibility clock and without invalidating an
   earlier quote. It stays locked while its action is payable and has no
   keeper-first repayment or automatic recovery entitlement.
5. Assume the curator may control the winning keeper and accept bounded
   self-dealing/monopoly rent. Permissionless sponsorship is a rescue path, not
   guaranteed liveness. Deadline-sensitive auction schedules use the venue's
   objective executable window.

The Astra reviewer distinguished these specification gaps from the dormant
ledgers, which do not yet contain production bounty policy. The parent directly
verified every cited code mechanism. The protocol owner accepted the complete
revised policy on 2026-09-14; implementation remains pending.

**Vocabulary clarification:** a `source yield lot` is the immutable accounting
record of one authenticated realized-yield event and its cumulative keeper
allowance; it is not another funded pool. The keeper reserve is actual paired
asset. Curator fees redirected from a source lot become fee-derived reserve
capital and consume that lot's allowance once. Manual curator or third-party
reserve contributions have no source lot. Keeper-first credit is the narrow
third provenance class: source-tagged job escrow with no curator withdrawal or
recovery right. These may share custody but must remain disjoint accounting
buckets.

**Settled owner decision — curator keeper reserve ownership:** use
curator-tenure ownership. Curator fees routed into the reserve and direct
curator deposits mint nontransferable reserve shares to that curator's tenure.
Any third-party contribution is explicit sponsorship credited to the active
curator's tenure and creates no third-party claim or control right. Ownership
survives curator succession. Productive keeper spending reduces every
outstanding curator-keeper-reserve share pro rata. This does not change keeper-first
job escrow, which remains job-restricted with no curator withdrawal or recovery
right. (protocol owner decision 2026-09-14)

**Settled owner decision — curator keeper reserve withdrawal:** use a
fourteen-day cooldown followed by an exact half-open two-day execution window.
Pending shares remain active reserve capital and stay exposed to pro-rata keeper
spending. At execution, revalue the owner's shares and release only value above
every budget locked for existing work and the configured reserve floor while
reserve-backed automation is enabled. Disabling the automation permits the
remaining unlocked capital to leave after the same cooldown but cannot release
capital committed to existing work. Missing the window cancels the request and
requires a new cooldown. (protocol owner decision 2026-09-14)

**Settled owner decision — curator keeper reserve recovery:** successful
productive keeper spending creates a capped junior `reserveRecoveryDue` claim
for the curator tenures whose reserve shares lost value, in the same pro-rata
amounts. Recovery uses only later eligible curator economics and the relevant
source yield lot's unused cumulative 500-bps allowance. It follows current
keeper work, `lenderYieldDue`, `owedPhi`, and `bridgeDeficit`, and precedes new
curator or affiliate fee claims. It cannot consume user yield, lender
entitlement, protocol funding, principal, either bond pool, or the lender
bridge. Excess execution cost remains curator operating cost. Recovered value
is claimable by the original tenure owner unless that owner's routing toggle
sends it back into the curator keeper reserve. Job-specific voluntary
supplements receive no automatic recovery. Recovery is conditional on later
eligible curator economics. Partial recovery from a source yield lot is divided
pro rata among every recovery claim linked to that source's work; the source
cannot pay unrelated keeper work, and succession does not change priority. A
cumulative recovery index supports bounded funding and pull claims without
enumerating curator tenures. Native-atom division residue remains permanently
neutral and unallocated.
(protocol owner decision 2026-09-14)

## Cutover shape after the owner reply

```text
authenticated receipt fragments ── R ──> sealed funded observations
sealed observations + 14d cut ───── T ──> query-local funded numerator
vault-wide Transmuter draw ─────── G ──> source grace + exposure-age lots
first draw / first seal / day 7 ─── B ──> bootstrap rank + immediate floor
exposure-age lots ─────────── M + C ──> avoidance-eligible exposure
funded observations ───────── O + K ──> 14d observed rate + stale decay
redemption under-service ───── P + H ──> phi rank lifecycle
                                      │
                                      └─ Registry/RateIndex Stage-4 cutover

aggregate lenderYieldDue ───────── L ──> fixed Stage-5 tranche claims (later)
partial paired funding ─────────── LF ──> partition-invariant claim funding
```
