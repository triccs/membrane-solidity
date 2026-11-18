# Curator carry payment cadence and bootstrap simulation

**Date:** 2026-09-12 · **Repo:** membrane-solidity
(`feat/curator-incentives-integration`)

**Scope:** Test keeper cadence, observed-rate smoothing, and zero lender-yield
accrual during the first seven days. This deterministic sensitivity model is
not production code or an independent safety proof.

## Verdict

Use a **six-day operational claim target and a seven-day hard deadline**. Six
days leaves 24 hours for inclusion jitter; scheduling at exactly seven days has
zero slack and a one-second delay misses. Daily, six-day, and exact seven-day
claims all keep a rolling seven-day `pendingUserYield` reserve continuously
nonzero under constant positive user yield. Fourteen- and thirty-day claims
leave seven- and twenty-three-day gaps (`tools/simulations/carry_payment_cadence.py:76-85,278-426`).

**Superseded smoothing conclusion:** this cadence-only model could not choose a
window because otherwise-identical 14-, 28-, and 35-day volatility cycles each
favor their matching horizon (`carry_payment_cadence.py:45-64,209-230`). The
common-demand outcome replay subsequently selected **14 days**, confirmed by
the protocol owner on 2026-09-12
(`docs/OBSERVED-RATE-OUTCOME-SIM.md`; `tools/simulations/observed_rate_outcomes.py`).

The economic seven-day holiday is one **fixed, non-resetting calendar window per
canonical source/vault relationship**. Its first draw stamps the common expiry.
All exposure entering before that timestamp is free only for the remaining
calendar time: a day-six top-up gets one free day, while every post-expiry draw
accrues immediately. Retirement/redraw, curator succession, wrapper aliases,
and replacement adapters do not restart the relationship clock
(`carry_payment_cadence.py:125-160,472-577`).

```text
keeper target 6d ──────────────┐
                               ├─ inclusion at or before 7d: on time
hard deadline 7d ──────────────┘
hard deadline + 1 second ───────── missed; zero-funded exposure starts decay

canonical yield source
  └─ first draw stamps expiry = start + 7d
       ├─ day-0 exposure: up to 7 free days
       ├─ day-6 top-up: exactly 1 free day
       └─ retire/redraw/wrapper/successor: same expiry
```

## Observation inputs and unresolved allocation policy

The adapter must authenticate actual terminal-asset balance delta,
`earningStart`, `earningEnd`, and cumulative exposure-time checkpoints at every
observation-bucket boundary and every mint/burn/transfer or other exposure
change inside the interval. Two endpoint values reveal the total exposure but
cannot reconstruct its distribution across a trailing-window boundary. The
main rate grid allocates each received chunk across its recorded checkpoint
segments in proportion to exposure-seconds as a sensitivity comparator. It does
**not** use the simulated true daily yield path, which is unknowable from a lump
receipt. Receipt-time annualization remains the unsafe comparator
(`carry_payment_cadence.py:261-276,278-426`). Neither comparator settles the
production allocation rule.

```text
chunk attribution for day i
    = floor(chunk × exposureSeconds[i] / intervalExposureSeconds)

sum(attributed) + unallocatedRemainder = authenticated chunk
```

The counterexample grid uses one three-atom economic receipt and frozen 1:2
share-time weights. The same native-atom results occur at 0, 6, and 18 asset
decimals (`carry_payment_cadence.py:766-867`):

| Comparator | Aggregated receipt | Split receipt | What changes |
|---|---|---|---|
| Independent per-window floor | Alice 1, Bob 2, unallocated 0 | Alice 0, Bob 0, unallocated 3 | Three native atoms move from allocated balances to residue |
| Naive telescoping prefix | Final Alice 1, Bob 2, unallocated 0 | Final Alice 1, Bob 2, unallocated 0 | One Bob atom is released in receipt lot 1 instead of lot 2 |
| `recognizedAt + 7d` eligibility at day 8 | Three atoms from the day-6 aggregate lot remain eligible | The day-0 one-atom part has matured; only the day-6 two-atom part remains eligible | The eligible fact set and amount differ by one atom |

At 0/6/18 decimals, three atoms are respectively `3`, `0.000003`, and
`0.000000000000000003` asset units. Decimal normalization does not remove the
counterexample because allocation occurs in native atoms. Telescoping therefore
restores final amount additivity only for one frozen weight set. It does not
make atom placement across receipt lots partition-invariant, and that placement
changes maturity and any other recognition-time eligibility
(`carry_payment_cadence.py:678-764,782-847,929-1006`).

These vectors deliberately do not assign residue or the relocated atom to the
source, users, curator, lenders, or protocol. Production needs an owner-approved
rule for economic-receipt identity, atomic aggregation boundaries, recognition
time, fractional carry or clawback, and the rounding owner. Until that ruling,
raw authenticated receipts and exposure history are implementable inputs; the
allocator is not settled. A mark, self-reported receivable, bridge advance, or
later depositor still cannot become authenticated funded yield merely through
an allocation convention. The owner-selected **14-day observed-rate window is
unchanged**; these counterexamples concern allocation into that window, not its
length.

The main grid measures aggregate pending-buffer continuity; the executable
counterexamples separately expose the missing recognition and rounding policy.

## Model grid

| Axis | Values |
|---|---|
| Horizon | 168 daily checkpoints; stop case turns true yield off at day 84 |
| True APR | constant 8%; 14d, 28d, and 35d deterministic cycles, each mean 8% and range 0–16% |
| Claims | daily, 6d target, 7d, 14d, 30d, irregular 2–21d, one missed weekly claim, two missed weekly claims |
| Windows | 7d, 14d, 28d, 35d |
| Exposure | $1m constant; $1m followed by 50% closure on day 56 |
| Rate-grid decimals | 6, 8, 18 |
| Property-test decimals | 0, 1, 2, 6, 8, 12, 18, 24, 36 |
| Counterexample decimals | 0, 6, 18 native-atom vectors |
| Grace economics | $10m, protocol APR 5%, bond 0.05%/5%/20%, capital APR 5%/10%/20%, 14d withdrawal delay |
| Gas | 120k/250k/500k per call; one- and two-call flows; 1/5/20/50 gwei; ETH $2k/$4k |
| Keeper reward | 0.25%, 0.5%, 1%, 2% of authenticated claimed yield |

## Cadence evidence

Constant 8% yield, 28-day observation, zero lender accrual for days 0–7:

| Claim cadence | Rate MAE | Zero days after d7 | Pending buffer continuity | Longest buffer gap |
|---|---:|---:|---:|---:|
| Daily | 0.000000 bp | 0 | 100.000000% | 0d |
| **6d operational** | 0.000000 bp | 0 | 100.000000% | 0d |
| 7d exact | 0.000000 bp | 0 | 100.000000% | 0d |
| 14d | 29.813665 bp | 6 | 48.447205% | 7d |
| 30d | 109.316770 bp | 22 | 21.739130% | 23d |

Timestamp-level boundary results:

| Schedule | Inclusion jitter | Arrival | Deadline result |
|---|---:|---:|---|
| 6d | 12h | 6.5d | on time; 12h slack |
| 6d | 24h | 7d | on time; zero slack |
| 6d | 24h + 1s | 7d + 1s | **missed** |
| 7d | 0 | 7d | on time; zero slack |
| 7d | 1s | 7d + 1s | **missed** |

This is why seven days is a hard maximum rather than the keeper target. A
venue that exposes no authenticated claim by day seven cannot honestly mature
an observed rate at day seven. It needs a weekly claim primitive, or temporary
bootstrap ranking must persist while lender accrual begins on day seven. The
exact-deadline transition processes an authenticated claim atomically before
testing staleness; decay starts only after elapsed time is greater than seven
days.

## Smoothing-window evidence

The table fixes exact seven-day claims and shows MAE in basis points:

| True volatility period | 14d window | 28d window | 35d window | Best modeled fit |
|---|---:|---:|---:|---|
| 14d | **8.076489** | 14.314847 | 82.317111 | 14d |
| 28d | 153.904170 | **12.864245** | 60.532233 | 28d |
| 35d | 164.596273 | 59.099483 | **15.110209** | 35d |

The estimator and comparison truth both use the candidate trailing horizon, so
a cycle matching the window is structurally favored. This result supports
weekly cadence but does not identify one universally correct smoothing window.
At constant stopped yield, the 14/28/35-day windows decay below the stale
threshold in 13/26/32 days respectively. The later common-demand replay closes
this limitation and the protocol owner selected **14 days** on 2026-09-12
(`docs/OBSERVED-RATE-OUTCOME-SIM.md`).

Receipt-time annualization is rejected independently of that choice. A 14-day
8% chunk through a seven-day receipt window overshoots by 800 bp; interval
exposure attribution has no overshoot in the same constant-rate case.

## Bootstrap attack economics

Capital occupation includes the active use plus the full fourteen-day withdrawal
delay. Initial use therefore occupies capital for 21 days. Four sequential
retire/redraw cycles occupy the same capital for 28 active days plus 14 days of
cooldown, or 42 days. Wrapper rows assume four separately backed wrappers, each
active seven days and then locked fourteen days: 84 aggregate capital-days.
Sequential launch changes peak overlap but not aggregate opportunity cost.

The dust/top-up case starts the relationship with $1 at day zero, increases
total exposure to $10m exactly at day six, and exits at the common day-seven
expiry. The calendar policy therefore gives the large exposure one free day and
occupies its full backing for 1 + 14 = 15 days. The rejected reset comparator
gives the day-six draw a fresh seven days and occupies backing for 7 + 14 = 21
days (`carry_payment_cadence.py:472-563`).

At $10m exposure, the settled 0.05% bond floor, and 10% capital APR:

| Strategy | Occupation | Protocol subsidy | Opportunity cost | Subsidy minus cost |
|---|---:|---:|---:|---:|
| One initial 7d grace | 21d | $9,589.041096 | $139.106774 | **+$9,449.934322** |
| $1 start, $10m day-6 top-up; calendar expiry | 15d | $1,369.863836 | $99.361982 | **+$1,270.501854** |
| $1 start, $10m day-6 top-up; per-draw reset | 21d | $9,589.041096 | $139.106774 | **+$9,449.934322** |
| Four retire/redraw cycles; shared calendar | 42d | $9,589.041096 | $278.213549 | **+$9,310.827547** |
| Four retire/redraw cycles; per-draw reset | 42d | $38,356.164384 | $278.213549 | **+$38,077.950835** |
| Four wrappers; canonical relationship calendar | 84 capital-days | $9,589.041096 | $556.427097 | **+$9,032.613999** |
| Four wrappers; resettable identity | 84 capital-days | $38,356.164384 | $556.427097 | **+$37,799.737287** |

Even 20% voluntary backing does not cure repeated grace: at 10% capital APR,
four retire/redraw cycles occupy capital for 42 days, cost about $23.2k, and
still receive $38.4k of subsidy. The bond makes rotation more expensive; it does
not make per-draw zero accrual safe.

Same-template wrappers and curator successors resolve to the same canonical
source/vault relationship. A replacement template pointing at that relationship
inherits its already-stamped expiry. Adapter admission must prevent arbitrary
aliases from manufacturing a fresh relationship identity; the calendar alone
cannot authenticate source identity.

Snapshot-reward capture is reported in a separate `venue_risk` row and is never
added to protocol subsidy. The informational case shows that a one-day $10m
position before a 100 bp venue event could capture $100,000 from that venue.
This is a venue implementation/quality issue, not a carry obligation: it creates
no special lender payment and no protocol anti-sniping charge. Quick arbitrage
or liquidation capital may instead receive little or no venue yield, which is a
product-placement cost for that venue.

## Keeper reward and gas evidence

At 250k gas per call, 20 gwei, $4,000 ETH, a call costs $20. For a six-day
claim at 5% APR, the break-even AUM is:

| Reward share | One call | Two-call async request + claim |
|---:|---:|---:|
| 0.25% | $9.733m | $19.467m |
| 0.50% | $4.867m | $9.733m |
| 1.00% | $2.433m | $4.867m |
| 2.00% | $1.217m | $2.433m |

At $1m AUM, even the 2% reward pays only $16.44 against $20/$40 one-/two-call
cost. Small vaults need curator self-keeping, aggregation, or a productive-call
guard; extending the hard deadline past seven days would break pending-buffer
continuity. `gas_units` is per call, and the two-call case deliberately charges
it twice (`carry_payment_cadence.py:429-465`).

## Executable invariants and reproduction

`run_self_tests()` checks (`carry_payment_cadence.py:870-1098`):

| Invariant / bad case | Result |
|---|---|
| Accrual partition and remainder conservation at nine decimal precisions | PASS |
| All volatility paths have equal mean/range | PASS |
| No late-depositor historical capture | PASS |
| Frozen-weight prefix totals remain deterministic and never favor input order | PASS |
| All owner-order permutations produce identical allocations | PASS |
| Telescoping split/aggregate final totals match, but the release trace moves native atoms between recognition lots | PASS |
| Join/leave/share change cannot be folded into the same frozen-weight prefix | PASS |
| Independent per-window floors differ from aggregate flooring at 0/6/18 decimals | PASS |
| Recognition-time partition changes the day-eight eligible fact set and amount | PASS |
| Chunk allocation uses exposure-seconds and conserves receipt plus unallocated remainder | PASS |
| One calendar expiry; day-six top-up gets one day; exit/redraw/alias cannot reset | PASS |
| Receipt-time overshoot and rolling pending-buffer bad cases reproduce | PASS |
| Exact grace and cadence deadline boundaries | PASS |
| Full CSV output is byte-deterministic | PASS |

```bash
python3 -m py_compile tools/simulations/carry_payment_cadence.py
python3 tools/simulations/carry_payment_cadence.py --self-test-only
python3 tools/simulations/carry_payment_cadence.py \
  --output tools/simulations/results/carry_payment_cadence.csv
```

Observed: **15/15 self-tests passed**, **10,094 total rows**, including
**6,144 rate scenarios**, exit status 0. CSV SHA-256:
`aca038cc47770185f2bf04d3c3321f0068f6b4acbede8eefac50c16cff7e5a5b`.

## Limits

The cycles are controlled equal-mean/equal-range waveforms, not fitted venue
data. Gas excludes conversion slippage, L1 data fees, failed calls, and bidding
competition. Attack rows omit transaction/deployment costs and assume stable
$1 paired assets. Wrapper cost assumes separate full backing per wrapper; shared
capital would require an authenticated cross-wrapper reservation and cannot be
double-counted.

The simulation does not choose temporary redemption rank, a production rounding
owner, receipt aggregation boundaries, or a recognition convention. It
establishes the operational cadence, reproduces the per-draw free-accrual reset,
and preserves the separately owner-selected 14-day smoothing outcome without
silently choosing how raw receipts enter that window.
