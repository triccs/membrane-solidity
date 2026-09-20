# P5 / G4 — the two-transaction keeper flow on the delay path

> **HISTORICAL — G4a / G4b WERE NOT MERGED (ruling B7, still OPEN).** The
> arm-only entrypoints, the armer fee share and the batch memo this file
> describes are NOT in the tree, and the memo half of it cannot be built at all
> as written: it is founded on the D4-narrow price memo, which was REJECTED
> (ruling B5, 2026-09-20). Read every present-tense sentence below as the past
> tense of the `proposal/liquidation-gas-behavioral` branch, and every
> `Cdp.sol` / `LiquidationEngine.sol` line citation as a coordinate in that
> branch, not in this one. Before G4 can land, its capital-loss row
> (`armer_fee_share` at 10_000 starving the closer) must be written first, per
> the row-before-handler rule — see `specs/CAPITAL_LOSS_SURFACE.md` §GB,
> "NOT MERGED — G4a / G4b".

Branch `proposal/liquidation-gas-behavioral` (isolated PROPOSAL lane — behaviour
changes are allowed here as proposals for the owner, never merged silently).
Baseline for every number below: `gas-audit/results/membrane-isolate-P4-D4n.json`.
Every run uses `ATTR_SUFFIX=-isolate-P5-G4`.

## The defect this addresses

On the delay path the FIRST keeper call is a full `liquidate`. It runs
`_step1_debtAccrue`, `_step1_5_venueRecall` (an unconditional `getDeployedTo`
external call even when the position has no venues), `_step2_collateralAssess`,
writes `_timers[key] = {active, startTime, caller}` and early-exits in
`_runLiquidation` BEFORE `_step9_feeTransfer`.

Two consequences, both verified by reading the code:

1. **The armer is never paid.** The early exit returns before the only function
   that transfers a fee.
2. **`LiquidationTimer.caller` is dead data.** It is written on every arm and
   read nowhere in the repo.

Owner, on the board: "timer-arming obviously needs to get paid, otherwise it'll
never arm and our delay mechanism breaks but we can reduce global payment by
saving this and using the oracle prices to batch arm timers."

## G4a — `armTimer` / `armTimers`

`LiquidationEngine.armTimer(positionId, owner)` and
`armTimers(positionId[], owner[])`, permissionless, mirroring `liquidate` on this
branch (checked: both `liquidate` overloads are `external override nonReentrant`
with no Cdp gate). `Cdp.armTimers` is a thin memo-opening forwarder — see below.

Arg order follows `liquidate(uint256 positionId, address owner_)` rather than the
`(owner, positionId)` in the task text, so two adjacent engine entrypoints cannot
be confused at a call site.

### What the arm path does NOT do

- no venue recall
- no `_lastResult` stash
- no `StatsAppended`
- no `lastLiquidationTimestampForAsset` stamp
- no fee transfer (G4b pays the armer at window close instead)

### Eligibility

Same decision tree as `_step2_collateralAssess`, same two CDP reads
(`accrueAndReadDebt`, `positionCollateral`), same order, including the 2×delay
stale-timer amnesty and its `LiquidationTimerCleared` emit. Every ineligible
state reverts with a named error; the path can never liquidate and never
silently no-ops.

| state | `liquidate` does | `armTimer` does |
|---|---|---|
| in-band, no timer | arms (`TimerStarted`) | arms — identical `LiquidationTimer` |
| `currentLtv > threshold` | `Immediate` / `BrokeWindow` | `ArmAboveWindow` |
| timer armed, expired | `DelayExpired` / `SavedByDelay` | `ArmTimerExpired` |
| timer armed, live | `TimerActive` revert / `SavedByDelay` | `TimerActive` |
| instant mode | `Immediate` or `InstantModeNotLiquidatable` | `InstantModeNotLiquidatable` |
| price-unsafe asset | `AssetFrozen` | `AssetFrozen` |
| **`currentLtv <= avgMaxLtv`, no timer** | **arms** | **`ArmNotAtRisk`** |

The last row is the ONE deliberate divergence. `liquidate`'s classification tree
has no lower bound: with no timer and any LTV below the threshold it falls
through to `TimerStarted` and arms, healthy position or not. The arm entrypoint
refuses. It only ever refuses to write a timer `liquidate` would have written —
it never writes one `liquidate` would not have.

### The batch memo

The prices come back from the CDP's callbacks, so the memo that could share them
has to be the CDP's own D4-narrow price memo (`Cdp.sol` `_liqMemoGate` /
`_memoRead` / `_memoWrite`). `Cdp.armTimers` opens ONE epoch for the whole batch
(`liquidate` opens a fresh epoch per position), calls `engine.armTimers`, closes
it.

What actually shares, and what does not:

- **CDT credit price: SHARED.** `accrueAndReadDebt` is non-view and already
  seeds `_PX_MEMO_BASE[cdtDenom]` when the source is `Oracle`. Position 1 pays
  the oracle round; positions 2..N read the memo.
- **Collateral prices: NOT shared.** `positionCollateral` is `external view` and
  therefore cannot `tstore`, so there is no seeding write on that axis and each
  position re-resolves live. Sharing them would need a new non-view seeding
  path in Cdp; not built, so it is not claimed.
- **Safety axis: never memoised**, exactly as D4-narrow. `_isPriceSafeView` is
  still asked live per asset, so a breaker tripping mid-batch still hard-stops
  every later arm in the batch.

Risk of the batch-wide epoch: a shared CDT price across positions within one
transaction. The arm path moves no value — a shared price can only arm, or fail
to arm, a timer, and a timer armed on a position that recovered is cleared by
the next `liquidate` through `SavedByDelay`.

## G4b — pay the armer

New timelocked governance field `le.armer_fee_share` (bps of the CALLER fee),
`MAX_ARMER_FEE_SHARE_BPS = 10_000`, default **0 = today's behaviour**.
`specs/CAPITAL_LOSS_SURFACE.md` row **A7b** was written BEFORE the handler (N2).

Storage: `uint16 _armerFeeShare` packs into `protocolFeeRecipient`'s slot behind
`_liquidationDelay` (20 + 8 + 2 = 30 B). That slot is already read in
`_step9_feeTransfer` for `protocolFeeRecipient`, so the share is a WARM SLOAD.

`_step2_collateralAssess` snapshots `p.armer = t.caller` one line before the
`delete _timers[key]` that destroys it — the `else if (hasTimer)` branch, which
is reached only on `DelayExpired` and `BrokeWindow`.

`_step9_feeTransfer` resolves `armerBps` ONCE outside the asset loop (zero unless
armer != 0, armer != closer, and the outcome is one of those two), then per
asset splits `callerAmt` into a floored armer leg and the exact complement for
the closer, as two `pullFee` legs. `armerAmt + closerAmt == callerAmt` by
construction — no leak, no mint. The protocol leg, the aggregate fee cap and the
borrower's total penalty are untouched at every share value.

## Results

`ATTR_SUFFIX=-isolate-P5-G4 forge test --match-path 'test/gas-audit/*' --skip
CuratorAprRate.t.sol --isolate`, copied to
`gas-audit/results/membrane-isolate-P5-G4.json`. Baseline
`membrane-isolate-P4-D4n.json`. The `--isolate` snapshot is ALREADY net of
refunds.

### G4a — arming

| scenario | gas | vs today |
|---|---:|---:|
| `S9_armViaLiquidate_single` (TODAY: arm via `Cdp.liquidate`) | 364,836 | — |
| `S9_armTimer_single` | 251,815 | **−113,021 (−31.0%)** |
| `S9_armTimersNoMemo_N5` (engine direct) | 893,916 | 178,783 /position |
| `S9_armTimers_N5` (through `Cdp`, memo) | 895,887 | 179,177 /position |
| `S9_armTimersNoMemo_N20` | 3,299,965 | 164,998 /position |
| `S9_armTimers_N20` (memo) | 3,290,420 | **164,521 /position (−54.9% vs today)** |
| `S9_armTimersNoMemo_N20_realOracle` | 3,722,345 | 186,117 /position |
| `S9_armTimers_N20_realOracle` (memo) | 3,584,802 | **179,240 /position** |

**Does the memo pay? Only at scale, and mostly on a real oracle.**

| shape | no memo | memo | memo delta | per position |
|---|---:|---:|---:|---:|
| N5, stub oracle | 893,916 | 895,887 | **+1,971** | +394 |
| N20, stub oracle | 3,299,965 | 3,290,420 | −9,545 | −477 |
| N20, real Chainlink adapter | 3,722,345 | 3,584,802 | **−137,543** | −6,877 |

At N5 on the stub oracle the memo COSTS gas — the epoch bump plus the per-read
TLOADs outweigh four saved reads of a one-SLOAD mock. Break-even on the stub is
between 5 and 20. On the real adapter it pays clearly, which is the regime that
matters. Only the CDT credit price shares, so this is the floor of what a memo
could do here, not the ceiling.

### G4b — paying the armer

| scenario | gas | delta |
|---|---:|---:|
| `S9_brokeWindow_noSplit` (share 0) | 521,632 | — |
| `S9_brokeWindow_withArmerSplit` (share 5000) | 554,917 | **+33,285** |
| `S1_timerExpiry_steady` | 555,976 | — |
| `S9_expiry_withArmerSplit` (share 5000) | 556,096 | +120 |

The +33,285 is one extra `pullFee` leg to a COLD, zero-balance armer: the
cold-account access plus the zero→non-zero balance SSTORE dominate it. A keeper
that already holds that collateral pays roughly 15,000 less.

**The `S9_expiry_withArmerSplit` +120 is NOT the split's cost — the split never
fires there, and that is the most important finding in this lane.** `--isolate`
runs at basefee 0, so the gas stipend is 0; and on the `DelayExpired` path
`callerRate = (L − refLtv)/L` while the classification itself REQUIRES
`L <= refLtv`. So the caller fee on a pure delay-window close is EXACTLY ZERO
and there is nothing to divide. `BrokeWindow` is the only `--isolate` firing
path that both carries an armer and charges a caller fee, which is why the
`S9_brokeWindow_*` pair exists.

Consequence for the owner: **G4b can only pay an armer on `BrokeWindow`, or on
`DelayExpired` out of the gas stipend — and D16 (owner-ruled 2026-09-17) removes
the stipend.** After D16, a position that sits in the band and is closed
cleanly at expiry pays its closer nothing and therefore its armer nothing.
Arming stays unfunded on exactly the path the delay mechanism is built for.
This is a property of the Euler ramp, not of G4b's implementation, and it has to
be answered before G4b changes anything in practice.

### Cost of carrying G4b at share 0

The requirement was "unchanged with share 0". It is NOT met — every scenario
that reaches Step 9 pays a flat **+918** (S1 `timerExpiry` +848), and the batch
pays it per position (`S6_batch_N20` +18,360 = 918 × 20). Scenarios that never
enter the engine pay **+22** (`C1_ownerView`, the `S8_*` lifecycle set) — that
is the selector-dispatch table growing by the four new public entrypoints.
`C0_noopCall` is 0.

The +918 is not the split arithmetic, which is behind an `armerBps == 0` test on
a memory word. It is via_ir re-allocating a larger `_step9_feeTransfer`: swapping
`MembraneMath.mulRatio` for a plain checked multiply moved size −86 B and gas
+34, in opposite directions, which is the signature of register pressure rather
than of the added instructions. Recovering it would mean duplicating the whole
unsplit transfer under `armerBps == 0`, which costs bytecode the engine no
longer has (below).

### Sizes

| contract | before | G4a | G4a+G4b | EIP-170 headroom |
|---|---:|---:|---:|---:|
| LiquidationEngine | 21,565 | 22,712 | **23,668** | **908 B** |
| Cdp | 54,677 | 55,056 | 55,056 | (already over; known-red trio) |

**+2,103 B on the engine, and 908 B of headroom left.** This is the sharpest
constraint this lane leaves behind: `feat/stable-collateral-no-delay-isolation`
also adds to the engine (a new error plus a ~55-line STEP 2.5 block), so the two
branches may not both fit. If headroom is needed back, the lever is to rewrite
`_arm` to call `_step1_debtAccrue` + `_step2_collateralAssess` and assert the
outcome was `TimerStarted`, instead of hand-rolling the classification: that
gives eligibility parity BY CONSTRUCTION and recovers most of G4a's +1,147 B, at
the cost of the `StatsAppended` emit and a few thousand gas per arm.

### Suites

LiquidationEngine 133, Cdp 64, N1CdpThresholdToDelay 3, W6Stage3 13,
G4ArmTimerAndArmerFee 27, gas-audit 41 + 9, invariants / Stream4 / regression —
all green. Both deploy sims (`DeployLiquidationCore`, `DeployFullSystem`) pass.

TWO PRE-EXISTING FAILURES, reproduced at `fb412a39` with the contracts and the
gas test reverted, so they are not this lane's:
- `R22AllocatorCostBasis::testFuzz_R22_LedgerBoundedOnBothSides` — identical
  counterexample at baseline (already noted in `GAS_DECISIONS.md:82`).
- `CoverageContainmentInvariantTest::test_handlerReachesRealCoverage_andIsBlockedOnTheDV`
  — `0 != 1` at baseline too.

### Trap re-hit, recorded

`foundry-warp-cse-stale-timestamp`. Two G4 tests were green for the wrong
reason until every `vm.warp(block.timestamp + x)` became `skip(x)`: under via_ir
the second warp in a function reused the first's folded `block.timestamp` and
warped BACKWARDS (28,802 from 1,238,403). It bites READS too — a
`block.timestamp` captured before a `skip` evaluated to the post-skip value, so
the one such capture is now `vm.getBlockTimestamp()`.

Second, non-obvious trap: the timelocked-config helper warps 14 DAYS, far past
the 2×delay (16h) stale-timer amnesty. Any test that sets `le.armer_fee_share`
must do so BEFORE arming the timer it measures, or the amnesty silently clears
it and the test measures a different classification.
