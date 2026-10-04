# OQ-12: the monotone check locks partial liquidation out of a band below 100% LTV

**Date:** 2026-10-04 · **Branch:** `claude/sharp-planck-n89k87` · **Board:** R19 ·
**Status:** CONFIRMED by a real-wiring test. Open for an owner ruling.
**Found while:** grounding `docs/RESEARCH-RECALL-COVERAGE-DATASET.md` (branch
`claude/laughing-pasteur-lzifki`, not on master), where it is OQ-12 and finding B8.

**Updated 2026-10-04 after owner input:** O3 is rejected. The recommendation is
now O4 WITHOUT a fee cap. See [Owner input](#owner-input-2026-10-04).
**Implementation status (2026-10-04):** the protocol fee is REMOVED from the
code (see [Implementation](#implementation-2026-10-04)). The band switch is
approved by the owner but NOT yet in the code.

**This is a memo only. No contract code was changed.** Every option below is a
PROPOSAL, not applied. The test pins TODAY's behaviour so that a ruling has a
fail-first artifact to flip.

## Verdict

**The lockup is real.** At zero sale discount, with no venue recall, a no-delay
position at max LTV 96% and `liqFee` 1% cannot be partially liquidated anywhere
in **97.51% < L < ~99.69%**. Every `Cdp.liquidate` call in that band reverts
`LiquidationRaisedLtv` and moves nothing. The position leaves the band only by a
borrower action, a price move back under 97.51%, a venue recall, or a slide to
~99.69%, where a full close takes it with **~4.3% of the debt as bad debt**.

The derivation in OQ-12 is right about the lower edge for all three cases, within
the 0.1 pp the tests resolve. It is wrong about the upper edge: the band ends at ~99.69%, not
at 100% (see [Correction](#correction-to-the-oq-12-derivation)).

Two things the derivation did not have:

1. **Zero discount is the normal case, not the best case.** The LiqQueue path
   seizes collateral worth exactly the CDT it consumes at the oracle price
   (`LiquidationEngine._step4_lqQueue` STEP A). The bid premium is not priced
   (archaeology H6, `liqPremium` is dead code). So whenever queue depth covers the
   target, d = 0 and the fee legs alone decide the outcome.
2. **`liqFee` inside its own cap removes the 96% window entirely.** Above
   1/0.96 − 1 = 4.17% the lower edge falls under the 96% line. `MAX_LIQ_FEE_LE` is
   5% (`LiquidationEngine.sol:420`). At 5% every partial liquidation of a 96%
   position reverts, the first tick past the line included. Test-pinned.

## Evidence

> **Dated note (2026-10-04, later the same day).** The run and the tables in
> this section were made at `liqFee` 1%, on commit `92765cf1`. After the
> protocol fee was removed (see [Implementation](#implementation-2026-10-04)),
> the same test file pins the `liqFee` 0 band instead: lower edges 98.0% /
> 94.0% / 94.72%, full-close edge ~99.75% at a 96% line, and the
> `liqFee`-at-cap case is gone. The 1% figures below stay as the record of the
> original confirmation.

Test: `test/integration/MonotoneCheckLockupBand.t.sol`. REAL `Cdp`, `Collateral`,
`Debt`, `LiquidationEngine` (feeExtractor = the Cdp, so fees and seizures are
real token transfers), `LiqQueue`, `LiquidationEscrow`. The only double is the
price feed (`RW_Oracle`). No venue registered (E = 0). `vm.fee(0)` zeroes the gas
stipend. One premium-0 bid of 50,000 CDT per queue, so the queue fills every
target and the sell wall is never reached.

```bash
forge test --offline --skip 'test/CuratorAprRate.t.sol' \
  --match-path test/integration/MonotoneCheckLockupBand.t.sol -vv
```

Run 2026-10-04 on HEAD `32056e97` with forge 1.5.1-stable and solc 0.8.28:
7 passed, 0 failed. `--skip` is needed because `test/CuratorAprRate.t.sol` does not compile on HEAD
`32056e97` (it calls a 3-argument `CuratorRegistry.initialize` and a removed
`setAum`). That is pre-existing and unrelated.

| Test | Listing | L | Expected | Result |
|---|---|---|---|---|
| `test_NoDelay96_L97_8_ZeroDiscount_LockedOut` | no-delay, M 96% | 97.80% | revert, nothing moves, retry reverts identically | PASS |
| `test_NoDelay96_L97_0_ZeroDiscount_PartialCommits` | no-delay, M 96% | 97.00% | partial commits, LTV does not rise, d = 0 | PASS |
| `test_NoDelay96_LowerEdge_MatchesClosedForm` | no-delay, M 96% | 97.46% / 97.56% | commit / revert (L* = 97.512%) | PASS |
| `test_NoDelay96_UpperEdge_FullCloseBelow100` | no-delay, M 96% | 99.64% / 99.74% | revert / full close with bad debt | PASS |
| `test_NoDelay88_LowerEdge_MatchesClosedForm` | no-delay, M 88% (sUSDS bootstrap) | 93.48% / 93.58% | commit / revert (L* = 93.532%) | PASS |
| `test_Delayed86_LowerEdge_MatchesClosedForm` | delayed, M 86%, window 4% | 94.20% / 94.30% | commit / revert (L* = 94.249%) | PASS |
| `test_LiqFeeAtEngineCap_NoPartialWindowAt96` | no-delay, M 96%, `liqFee` 5% | 96.10% / 97.00% | both revert | PASS |

Each "locked out" case asserts the revert selector, then asserts that debt,
position collateral, keeper balance, protocol balance, escrow balance and queue
depth are all unchanged. Each "commits" case asserts balance deltas on every leg
(QA §7.3): queue depth fell by exactly the debt repaid, collateral is conserved
across keeper + protocol + escrow, the seized collateral is worth the repaid CDT
at the oracle price (d = 0), and post-call LTV ≤ pre-call LTV.

A sweep at 0.1 pp steps (scratch, not committed) agreed with the Python model in
the appendix at every step:

| Listing | Partial commits | `LiquidationRaisedLtv` | Full close |
|---|---|---|---|
| no-delay, M 96% | 96.1% – 97.5% | 97.6% – 99.6% | 99.7% and above |
| delayed, M 86%, T 89.44% | 89.5% – 94.1% | 94.3% – 98.3% | 98.5% and above |

**Negative control (QA §7.4).** STEP 6 was disabled in place
(`if (false && p.exists && !frozen && !timerOnlyLane)`), the suite was re-run,
and `Cdp.sol` was restored with `git checkout`. Every lockout assertion went red
and the commit control stayed green:

```
[FAIL: next call did not revert as expected] test_Delayed86_LowerEdge_MatchesClosedForm()
[FAIL: next call did not revert as expected] test_LiqFeeAtEngineCap_NoPartialWindowAt96()
[FAIL: next call did not revert as expected] test_NoDelay88_LowerEdge_MatchesClosedForm()
[PASS] test_NoDelay96_L97_0_ZeroDiscount_PartialCommits()
[FAIL: next call did not revert as expected] test_NoDelay96_L97_8_ZeroDiscount_LockedOut()
[FAIL: next call did not revert as expected] test_NoDelay96_LowerEdge_MatchesClosedForm()
[FAIL: next call did not revert as expected] test_NoDelay96_UpperEdge_FullCloseBelow100()
Suite result: FAILED. 1 passed; 6 failed; 0 skipped
```

So the STEP 6 check is the only cause of each revert. The edge tests also put a
commit and a revert 0.1 pp apart on either side of the closed-form L*. A harness
fault (bad wiring, a missing role, an empty queue) would fail both sides or
neither.

## The mechanism

Pre-call: debt D, collateral value C, L = D/C. The engine runs Step 9 (fees)
before the queue (`LiquidationEngine._runLiquidation`). A partial liquidation
with repay target R:

- removes **R·f** of collateral as fees, with
  `f = ramp + liqFee + s`, `ramp = min((L − ref)/L, 20%)`
  (`LiquidationEngine.sol:1821-1833`), `s` = stipend / R;
- sells **R** of collateral and repays **R·(1 − d)** of debt.

STEP 6 (`Cdp.sol:2474-2500`) requires `(D − R(1−d))/(C − R(1+f)) ≤ D/C`, which
reduces to

```
(1 − d) ≥ L · (1 + f)
```

R cancels. **The test does not depend on how much is sold.** Every partial in
the band fails, whatever its size. Substituting the ramp:

```
L ≤ L* = (1 + ref − d) / (2 + liqFee + s)
```

`ref` is max LTV in instant mode (no-delay listings) and the immediate threshold
`T = M·(1 + window)` for a delayed Immediate / BrokeWindow call.

| Case | ref | L* (d = 0, s = 0) | Band width above the line |
|---|---|---|---|
| no-delay, M 96% | 96% | 97.51% | 1.51 pp before the lockup |
| no-delay, M 88% | 88% | 93.53% | 5.53 pp |
| delayed, M 86%, window 4% | 89.44% | 94.25% | 4.81 pp above T |
| no-delay, M 96%, d = 1% | 96% | 97.01% (model) | 1.01 pp |
| no-delay, M 96%, d = 2% | 96% | 96.52% (model: 96.54%) | ~0.5 pp |
| no-delay, M 96%, `liqFee` 5% | 96% | 95.61% | **none** |

The partial window above the line is `L* − M = (1 − M(1 + liqFee))/(2 + liqFee)`.
It closes completely when `liqFee ≥ 1/M − 1`.

**The upper edge.** Below L = 100% the target is restore-to-borrow-LTV:
`R/C = (L − B)/(1 − B)`, with `B = M − BORROW_LTV_GAP` (`_getRepayQuantities`).
When `R·(1 + f) ≥ C`, the fees plus the sale need more collateral than exists.
The queue takes everything left, the engine reports `fully`, the Cdp runs
`_closePositionFully`, and STEP 6 is skipped because `exists = false`. That
happens at `(L − B)(1 + f) ≥ 1 − B`: about **99.69%** at M = 96% and about
**98.44%** at M = 88% and for the delayed 86% case.

### Why the check is not the bug

In the band, `L(1 + f) > 1` means each repaid dollar costs the position more
than a dollar of collateral **plus** the borrower's whole equity share of that
dollar. The fee legs ask for more than the equity cushion `1/L − 1`. Any partial
sale in the band therefore pushes the position toward insolvency. A model of
repeated calls at a constant price, with STEP 6 removed, shows it:

| Start | Call 1 | Call 2 | Call 3 | Outcome |
|---|---|---|---|---|
| D 9,000 / C 9,202 (L 97.8%) | L → 99.14% | L → 132.8% | collateral gone | **$125 bad debt**, $327 fees, no price move |
| D 9,000 / C 9,091 (L 99.0%) | L → 122.7% | collateral gone | — | **$430 bad debt**, $521 fees |

STEP 6 stops exactly that ratchet. The defect is upstream: the Euler ramp grows
with L while the equity cushion shrinks with L. They cross at
`L = (1 + ref)/2` before `liqFee` (98% at ref 96%). The ramp was shaped for
lending markets where the line sits far below 100%. At a 96% line the crossing is
1.5 pp away.

## Cost today

| Path out of the band | Who pays |
|---|---|
| Borrower repays or adds collateral | Nobody. Needs a borrower who is watching. |
| Price recovers below L* | Nobody. Not in the protocol's control. |
| Venue recall (E > 0) | Relaxes the bound. A recall repays debt with no collateral leaving. Not tested here. |
| Interest accrues, or the price drifts down, to ~99.69% | **The protocol.** At L = 99.74%, D 9,000: fees $412.7 on a restore target of $8,688, the queue repays $8,610.8, and **$389.2 (4.3% of debt) is bad debt** (model; `test_NoDelay96_UpperEdge_FullCloseBelow100` asserts it to 0.1%). At 97.5% the same position would have taken a clean partial. |

A depeg or oracle step larger than 1.5 pp between keeper calls lands a 96%
position inside the band. Stablecoin collateral is the asset class most likely
to move in exactly that kind of single step.

The gas stipend narrows the window further for small positions. It enters as
`s = stipend / R`. At 5 gwei the stipend is 20 CDT
(`LiquidationEngine.sol:447-448`). On a 1,000 CDT repay target, s = 2% and
L* = 1.96 / 2.03 = 96.55%. **Derived, not tested.**

## Options (PROPOSALS — none applied)

| # | Change | Where | In the band | Bad debt | Keeper pay | New parameter |
|---|---|---|---|---|---|---|
| **O1** | Rule the band intended. Keep code. | — | Locked out until ~99.69%. | 4.3% of debt at the close (M 96%) | ramp 3.7% + `liqFee` 1% at the close | No. Needs P1 below and a KNOWN-BY-DESIGN entry. |
| **O2** | Exclude fee legs from the STEP 6 comparison. | `Cdp.sol` STEP 6, plus the engine reporting fee legs | Partials commit and RAISE LTV: 97.8% → 99.1% → 132.8%. | $125 on a $9,000 position with no price move (table above) | full ramp | No. **Not recommended:** converts a lockup into fee-driven bad debt. |
| **O3** | Cap the fee legs at the equity cushion: `ramp + liqFee + s ≤ 1/L − 1`. Squeeze the protocol leg first so the keeper keeps an incentive. | `LiquidationEngine._step9_feeTransfer` STEP 2, beside `_applyFeeCap` | At d = 0 every partial commits with LTV unchanged (equality). The position does not cure but shrinks by the restore-to-B fraction per call (68% of collateral at L 97.8%), until the debt minimum forces a full repay. | None from fees at d = 0 | The cushion: 2.25% at L 97.8%, 1.01% at L 99%, 0.31% at L 99.69% | No. Formula change only. |
| **O4** | Seize-all fallback in the band: when `L(1 + f) > 1`, target the full debt and cap total fees at `C − D`. | `LiquidationEngine._step2_collateralAssess` (target) and Step 9 (fee base) | One call closes the position. STEP 6 is skipped (`exists = false`). | None, if queue depth covers D | The whole cushion `C − D` (2.25% of debt at 97.8%) | No. |
| **P1** | Bound `liqFee` by the no-delay cap: `liqFee ≤ (1 + M)/(M + w_min) − 2`, where `w_min` is the minimum partial window the owner wants at M = 96%. | `MAX_LIQ_FEE_LE` (`LiquidationEngine.sol:420`) | Keeps a window of at least `w_min`. For w_min = 1.0 pp: `liqFee ≤ 2.06%`. For 1.5 pp: `≤ 1.03%`. | unchanged | unchanged | **Yes: a tighter CAP on an existing parameter.** Row LMB-1 in `specs/CAPITAL_LOSS_SURFACE.md`. |

Notes on the options:

- **O3 and O4 both leave STEP 6 as it is.** The owner ruling of 2026-09-17 stays
  intact as a backstop against a faulty engine.
- **O3 makes P1 unnecessary.** Under O3 a high `liqFee` is squeezed by the
  cushion instead of locking the position out.
- **Sale discount.** O3 spends the whole cushion on fees, so a sell-wall fill with
  slippage d > 0 would still revert. The queue path has d = 0 (H6), so this only
  bites when queue depth is short. A variant of O3 could reserve part of the
  cushion for the sell wall. That reserve would be a parameter and would need its
  own CAPITAL_LOSS_SURFACE row.
- **The stipend.** Above `L = 1/(1 + s)` the stipend alone exceeds the cushion.
  O3 then pays the keeper less than the gas stipend. O4 covers that tail.
- **Superseded 2026-10-04 (see Owner input):** O3 + O4. O3 is the root-cause fix with the smallest diff.
  O4 closes the tail where the cushion is smaller than the stipend. Both keep the
  keeper paid on every call, which matches the 2026-09-17 ruling that "the Keeper
  needs to get paid anytime CDP.liquidate is called by them".

## Owner input (2026-10-04)

1. **The protocol `liqFee` is 0 and will stay 0. Remove it from the code.**
   Today the code does not match: both deploy scripts pass 1% to the engine
   and the Cdp (`script/DeployFullSystem.s.sol:198`,
   `script/DeployLiquidationCore.s.sol:57`). The Rust deploy instantiates 0.
   Removing the fee is a PORT-ONLY divergence (Rust keeps `liq_fee`). It
   retires CAPITAL_LOSS_SURFACE rows A7 and LMB-1. Not done yet.
2. **Keeper fees may push a position into bad debt. That is a deliberate
   tradeoff.** If the keeper fee is capped at the borrower's equity, the cap
   goes to 0 as L goes to 100%, nobody liquidates, and the WHOLE position
   becomes bad debt. "Rather partial bad debt than full bad debt." So O3 (cap
   the fees at the equity cushion) is **rejected**.

### What the tradeoff implies for the band

With `liqFee` = 0 and no stipend, the band starts at `L* = (1 + ref)/2`
(98.0% at a 96% line). That is exactly where the keeper fee on a full
liquidation equals the borrower's equity `C − D`. Above L*, every path that
pays the keeper the normal ramp leaves bad debt. The only question is how
much. Model, D = 9,000, max LTV 96%, constant price after entry:

| L at entry | Equity | Full liquidation now: bad debt (keeper fee) | Partials with STEP 6 relaxed (O2): bad debt (fees) | Today: wait for the natural close at ~99.76% |
|---|---|---|---|---|
| 98.1% | 174 | **18** (193) | 54 (229) | 307 |
| 98.5% | 137 | **91** (228) | 159 (296) | 307 |
| 99.0% | 91 | **182** (273) | 310 (401) | 307 |
| 99.5% | 45 | **271** (317) | 320 (366) | 307 |

- **Full liquidation on entry has the least bad debt at every L.** It is zero
  at L* and grows with every tick the position waits.
- **Partials in the band are the worst option.** Fees exceed equity, so the
  restore-to-borrow-LTV target overshoots, the LTV ratchets up, and the keeper
  is paid the ramp again at a higher LTV on each round. STEP 6 is right to
  stop them. O2 stays rejected.
- **Today's lockup is not "no bad debt".** It defers the close to ~99.76%,
  where bad debt is ~307 (3.4% of debt) if the price only drifts there, and
  more if the price gaps past it.

### Revised recommendation: O4 without a fee cap

Move the switch to a full-debt target from `L ≥ 100%` down to the point where
the keeper fee reaches the equity:

```
target the FULL debt when   ramp + s ≥ 1/L − 1     (s = stipend / D)
                            i.e. L ≥ (1 + ref)/(2 + s)
```

- Site: `LiquidationEngine._getRepayQuantities`, which today switches to
  the full debt only at `currentLtv ≥ DECIMAL` (100%). The engine knows L, ref
  and the stipend before any sale, so the test needs no new input.
- The keeper fee is unchanged: the normal ramp on `min(D, C)`.
- STEP 6 is unchanged. In the band, `D + fee > C`, so the full target always
  exhausts the collateral. The engine reports a full close, `exists = false`,
  and STEP 6 is skipped. That holds by construction, not by luck.
- Below L*, partials still restore toward the borrow LTV as today.
- At L* the result is continuous: bad debt 0, the keeper gets the equity.
- No new parameter, so no new CAPITAL_LOSS_SURFACE row.
- The lockout cases in `test/integration/MonotoneCheckLockupBand.t.sol` become
  the fail-first evidence: they must flip from `LiquidationRaisedLtv` to a full
  close.

Residual: if queue depth is short of D, the sell wall fills the rest at a
discount `d`. That discount on the sell-wall part is extra bad debt.

## Implementation (2026-10-04)

**Done — protocol fee removed (owner input item 1).** `LiquidationEngine`:
`_liqFee`, `liqFee()`, `MAX_LIQ_FEE_LE`, `LiqFeeAboveCap`, `LiqFeeUpdated`,
`protocolFeeRecipient`, `ProtocolFeeRecipientUpdated`, `ProtocolFeePaid`, the
`le.liq_fee` field and the protocol leg of Step 9 are gone. The constructor is
`(owner, governance, liquidationDelay, creditDenom)` and `initialize` takes 6
addresses. `_applyFeeCap` is caller-only. Step 9's ramp + stipend now live in
`_callerRate(p, repayValue)`, so the band switch can share the exact formula
(N13). `Cdp`: `liqFee`, `ConstructorParams.liqFee`, `LiqFeeAboveCap` and the
`cdp.liq_fee` field are gone. Both deploy scripts no longer pass a fee. The
invariant libraries keep `Config.liq_fee` (fed 0) and `MAX_LIQ_FEE` stays, as
the Quint mirror. Registered PORT-ONLY in `03-KNOWN-BY-DESIGN.md`. Rows A7 and
LMB-1 are retired.

**Verified 2026-10-04** (forge 1.5.1-stable, solc 0.8.28, full via_ir build):
`scripts/test-chunked.sh --allow-known-oom -- --offline --skip test/CuratorAprRate.t.sol`
ran 182 suites, 13/13 chunks complete: 4,628 passed, 8 failed, 1 skipped. All 8
were this change's own stale expectations — 2 still assumed the 5% protocol leg
(`test_SeizeAll_TargetsFullDebt_MaximizesRecovery`,
`test_LE_LqQueue_UsesCdtEquivalent`) and 6 gas-audit cases wrote a hard-coded
`Cdp.oracle` slot that moved 29 → 28 when `Cdp.liqFee` was deleted. After the
fix all 8 pass: **4,636 passed, 0 failed, 1 skipped.** Both deploy-conformance
sims (`DeployLiquidationCore`, `DeployFullSystem`, CI flags) run successfully.
`test/CuratorAprRate.t.sol` does not compile on master and was skipped.

**The stipend is live.** `_gasStipendValue()` is `20e18 × basefee / 5 gwei`
(`LiquidationEngine.sol` `STIPEND_REF_VALUE`, `STIPEND_REF_BASEFEE`). It is 0
only at basefee 0, which is every test and anvil run. The band switch uses the
same `_callerRate` Step 9 charges, so it is correct with or without it.

**Not done — the band switch (owner input item 2, approved).** The engine edit
was blocked by this session's permission policy. It is a design in this memo
(see "Revised recommendation"), not code. `test/integration/MonotoneCheckLockupBand.t.sol`
pins today's lockout at `liqFee` 0 (lower edge 98.0%, full-close edge ~99.75%
at a 96% line). When the switch lands, every `_LockedOut` case there must flip
to a full close.

## Decisions needed from the owner

Open after the 2026-10-04 input (items on O3, the squeeze order and P1 are
closed by it):

1. ~~Go-ahead to implement O4 without a fee cap~~ — approved 2026-10-04. Pending
   the permission to edit `LiquidationEngine.sol`.
2. ~~Go-ahead to remove the protocol fee~~ — approved and done 2026-10-04.

## Correction to the OQ-12 derivation

| OQ-12 / B8 claim | Status |
|---|---|
| Lower edge `L* = (1 + ref)/(2 + liqFee)`: 97.5%, 93.5%, 94.2% | ✔ Exact. Test-pinned 0.1 pp on each side. |
| "No partial sale can commit, even at zero sale discount" | ✔ Confirmed. Also: zero discount is the queue path's normal case (H6). |
| "Liquidatable again only at L ≥ 100%, where the seize-all close skips the check" | ✘ The full close starts at ~99.69% (M 96%) and ~98.44% (M 88%, delayed 86%). The restore-to-B target plus fees exhausts the collateral before 100%. |
| d = 2% at M = 96% leaves 96% – ~96.5% | ✔ Model: 96.54%. Not tested (needs a sell-wall router double). |
| "Derived from code; not yet test-pinned" | Now test-pinned. |

The dataset doc (on `claude/laughing-pasteur-lzifki`) should take the upper-edge
correction in OQ-12, B8 and §3.2. Its "model as code" instruction is still right:
a `raised_ltv_revert` cell should fire for L in (L*, upper edge).

## Appendix: the model

This reproduces every number above. Exact rational arithmetic, d = 0, s = 0,
`liqFee` 1%, dust $1, queue depth unbounded.

```python
from fractions import Fraction as F

def run(M, w, D, L, phi=F(1, 100), C=F(10000), gap=F(3, 100), d=F(0), dust=F(1)):
    P = D / (C * L)                       # price that sets the LTV
    B = M - gap                           # borrow LTV
    thr = M if w == 0 else M * (1 + w)    # instant vs delayed threshold = ramp ref
    if L <= thr:
        return "not-liq"
    R = D if L >= 1 else D * min(F(1), (L - B) / L / (1 - B))   # _getRepayQuantities
    V = min(R, C * P)                                            # fee-base cap
    fee = (min((L - thr) / L, F(2, 10)) + phi) * V / P           # Step 9, collateral units
    A1 = C - fee
    sale = min(A1 * P * (1 - d), R)                              # CDT repaid
    A2 = A1 - sale / (1 - d) / P
    if A2 * P <= dust:
        return "fullclose"
    return "partial" if (D - sale) * (C * P) <= D * (A2 * P) else "REVERT"
```
