# LiquidationEngine sizing: debt-floor dust (A) and recall sizing (B)

Date: 2026-10-05. Branch: `fix/le-debt-floor-and-recall-sizing` (from master `32056e97`).
Status: **fix + tests on the branch, NOT merged.** This is a behaviour change, so the owner
approves it before merge.

## Owner rulings (2026-10-04)

- **(A)** "Leaving below minimum is a bug … that's supposed to be fixed." A liquidation must
  never leave `0 < remaining debt < dMin`. If it would, it repays all.
  `dMin = max(liqDebtMinimum, CHUNK_GAS_MULT × gas stipend)`. The deploy sets `liqDebtMinimum`
  to $2,000.
- **(B)** "Master should only attempt to liquidate and therefore recall from LLTV to borrowable
  LTV." The Step 1.5 venue recall asks only for what moves the position from its liquidation line
  back to the borrow LTV (max LTV − 3 pp, `BORROW_LTV_GAP`). It does not ask for the whole debt.

## Step 1 — search for an existing fix (done before any code)

| Where | What touches it | Fixes (A) or (B)? |
|---|---|---|
| `git log --all -S dMin -- contracts/LiquidationEngine.sol` | `19c9d997` (the original port of rs:485-499), `6039d8c5` (gas-indexed floor), `03a21638` and `e8e80eb8` (merge/fixup commits that re-add the same block) | No. Every version has the same `if (repayValue < dMin)` gate. |
| `git log --all -S liqDebtMinimum` | 30 commits: the ones above, D14 packing (`1bc4d5f4`, `55df59bd`, `d7de22cd`), artifact refreshes, and `claude/laughing-pasteur-lzifki` recall-dataset research | No. None changes the floor logic. |
| All 23 remote branches: `git diff master...<branch> -- contracts/LiquidationEngine.sol` | Only 3 branches change LE relative to their merge base: `claude/sharp-planck-n89k87`, `feat/curator-incentives-integration`, `feat/qracing-gas-ceiling` | No. See the next three rows. |
| `claude/sharp-planck-n89k87` (OQ-12, unmerged) | Removes the protocol `liqFee` (done, tested, unmerged). Proposes the O4 "band switch": target the full debt once the keeper fee reaches the equity, `L ≥ (1 + ref)/(2 + s)`. This was approved 2026-10-04 but is NOT built: the session was blocked from editing LE. | No, but it edits the same function (`_getRepayQuantities`'s `≥ 100%` branch). It composes with this fix (see the merge plan below). |
| `feat/curator-incentives-integration`, `feat/qracing-gas-ceiling` | Carry/stress gate, deploy fee 0 | No. |
| `claude/funny-galileo-feqjae` | `CuratorVault.repayUserDebt` delivery fixes | No. It changes what a recall delivers, not how much is asked. |
| Branch names matching debt/floor/dust/minimum | none | n/a |
| `docs/`, `specs/`, `the-mechanism-library/`, KNOWN-BY-DESIGN, CAPITAL_LOSS_SURFACE | KBD only records the gas-indexed floor (2026-08-14) and the ≥ 100% full-debt target (2026-08-24). CLS GB-D14 records only the `uint96` bound. | No ruling makes the dust or the full-debt recall by design. The 2026-09-17 recall-only-lane entry says outright that Step 1.5 "recalls up to the FULL debt". |
| `AGENT_BOARD.md` (all branches) | no "debt minimum"/"dust"/"remainder" entry. sharp-planck's R19 mentions the restore-to-borrow-LTV sale only. | No. |
| `~/.claude/.../memory/MEMORY.md` | Not reachable. This ran in a cloud container, and the owner's Mac memory directory does not exist here. | Not checked. |
| Related open session "Fix LiquidationEngine partial-recall sale sizing" (branch `fix/le-partial-recall-sale-sizing`, pushed as `c6bf2110` during this work) | Fixes the stale `p.totalDebt` in the Step-2 narrowing after a partial recall | No. It is the third piece of the same sizing patch (below). Coordinated by message: this branch does not touch that block. |

No branch fixes either defect. This branch carries a new fix.

## The defects (measured on master, real Cdp → LE → LiqQueue path)

| | Scenario | Master result | Ruling |
|---|---|---|---|
| **A** | $2,000 floor. 4,600 USDS, 4,000 CDT debt, price $1 → $0.93 (L 93.50 %, line 90 %, borrow 87 %). The restore target is ~2,139.7 ≥ dMin, so the floor never runs. | **1,860.46 CDT of debt left**, below $2,000, at **91.34 % LTV**. That is still past the line, and the loan is too small to be worth a keeper's gas. | repay all → debt 0, about 50 USDS of equity stays with the borrower |
| **B** | 10,000 USDS, 8,600 CDT debt, 3,000 USDC carry leg in a CuratorVault, price $1 → $0.95 (L 90.53 %) | Step 1.5 recalls **2,821.5 CDT** (every unit it can reach) and drags the position to ~61 % LTV | recall **335 CDT** = `8,600 − 0.87 × 9,500`, which restores 87 % |

Side finding (A): the `_getRepayQuantities` comment says the fee legs leave the position
"marginally above B — still below maxLtv". The (A) run measures 91.34 % after a partial that
started at 93.50 %, so that claim is false when the fee ramp is large relative to the remaining
collateral. The comment is left as it is, and the claim is recorded here (N10).

## The fix (`contracts/LiquidationEngine.sol`, net +50 lines)

1. **(A) Remainder guard.** In the shared floor block, lift a small chunk to `dMin` (rs:493-494).
   Then repay ALL whenever `loanValue − repayValue < dMin`. Repay-all returns `p.totalDebt`
   directly, because converting `loanValue` back through a non-1 credit price can floor 1 wei short,
   which would leave the dust this guard exists to stop. This also covers rs:491-492 and rs:496-497,
   so all the old floor cases behave as before.
2. **(B) Recall target.** `_getRepayQuantities(p)` now forwards to `_repayQuantities(p, false)` and
   keeps its 1-arg signature for the other callers and the test harness.
   `_repayQuantities(p, true)` is the recall form, `loan × (L − B) / L`: a recall repays debt and
   moves no collateral, so it omits the sale formula's `/(1 − B)`. The recall form uses the same
   ≥ 100 % full-debt branch and the same floor and guard. `_step1_5_venueRecall` STEP 1b reads the
   PRE-recall `positionCollateral` (it runs only when the position has venues) and caps the venue
   walk at that local target. `p.repayTarget` is not narrowed, so Steps 2-5 see what they saw on
   master.

## One coherent sizing patch: how the pieces fit

| Piece | Site | Owner |
|---|---|---|
| (B) how much to recall | `_step1_5_venueRecall` STEP 1b | this branch |
| (A) never leave dust, for any target | `_repayQuantities` floor block | this branch |
| post-recall sale sizing: size the sale on `td − totalRepaid` at the post-recall LTV, `repayTarget = totalRepaid + saleTarget` | Step-2 narrowing block | `fix/le-partial-recall-sale-sizing` (other session) |
| band switch (O4): full debt when the keeper fee reaches the equity | `_repayQuantities`'s `currentLtv >= D` condition | `claude/sharp-planck-n89k87` (approved, unbuilt) |

They form one design: recall to B, then sell only what is still missing, then round the result
to "nothing left" or "at least dMin". The (A) guarantee holds after a PARTIAL recall only once the
post-recall piece lands, because until then Step 2 measures the remainder against the pre-recall
debt. The (A) guard is written against `loanValue = price × p.totalDebt`, so it composes with that
fix if the fix calls `_getRepayQuantities` on the post-recall debt.

**The post-recall piece as pushed** (`origin/fix/le-partial-recall-sale-sizing` `c6bf2110`, still
"PROPOSED, owner sign-off required") changes the signature to `_getRepayQuantities(p, debt)`:
Step 2 sizes `repayTarget = totalRepaid + target(totalDebt − totalRepaid)`, and the recall-only lane
passes `p.totalDebt`. It conflicts textually with this branch in the same function. The reconciled
form is mechanical:

```solidity
function _repayQuantities(LiquidationPropagation memory p, uint256 debt, bool recall) ...
//   loanValue = creditPrice × debt;  ≥ 100 %  → (loanValue, debt)
//   frac = (L − B)/L;  if (!recall) frac /= (1 − B)
//   floor + remainder guard; repay-all → (loanValue, debt)      // `debt`, not p.totalDebt
// Step 1.5 STEP 1b : _repayQuantities(p, p.totalDebt, true)      // pre-recall snapshot
// Step 2 narrowing : _repayQuantities(p, p.totalDebt - p.totalRepaid, false)
// recall-only lane : _repayQuantities(p, p.totalDebt, false)
```

With that, (A) holds after a partial recall too: the remainder that the guard checks is the
post-recall debt minus the sale.

**Recommended merge order:** this branch → `fix/le-partial-recall-sale-sizing` (resolve to the form
above) → sharp-planck's liqFee removal + O4 (O4 edits only the `currentLtv >= D` condition).
Landing them as one PR is reasonable too. The diffs are small and touch about 80 lines of one
function family. Tag collision to fix at merge: both `claude/sharp-planck-n89k87` and
`fix/le-partial-recall-sale-sizing` call their board entry **R19**. This branch uses R20/R21.

## Decisions for the owner

1. **Recall formula.** This branch recalls `loan × (L − B)/L`, the exact amount that restores B
   when collateral stays put. The other reading, "recall the partial-repay (sale) restore target"
   `loan × (L − B)/(L(1 − B))`, recalls 1/(1 − B) ≈ 7.7× more at B = 87 % (2,577 vs 335 CDT in
   scenario B) and leaves the carry position near 63 %, not 87 %. To pick it, change one argument:
   `_repayQuantities(p, true)` → `false` in STEP 1b. **Recommended: as built.**
2. **L ≥ 100 % keeps the full-debt recall** (KBD 2026-08-24, not re-opened). Consequence: the
   recall size jumps at 100 %, from `debt − B·C` just below to the whole debt at and above. Keep it?
3. **No breach to size ⇒ full-debt cap.** STEP 1b sizes the recall only when the pre-recall
   `ltvPre > avgMaxBorrowLtv`. If the credit-price-scaled L is ≤ B while Cdp's raw-ratio gate
   admitted the call (CDT about 3 % or more below peg), the recall keeps master's full-debt cap.
   Sizing that case would turn the floor into a bare `dMin` recall, and at L = 0 it divides by zero.
   The first full-suite run caught that: 5 `LEIntegration` mocks stage L = 0 and panicked. The
   alternative is to recall nothing.
4. **Keeper pay on the recall-only lane gets smaller.** The lane still bills
   `min(sale target, recalled)`, which is now the recalled amount. In scenario B the fee base drops
   from ~2,577 to at most 335 CDT, and the gas stipend (20 × basefee / 5 gwei) still applies on mainnet.
   Fine?
5. **Repay-all near 100 %.** Inside the guard band (the restore target leaves < dMin, which at
   B = 87 % needs L > ~93 % and a loan under ~2 × dMin / frac), selling the whole debt can exhaust
   the collateral once premium + fees exceed the equity. That position then closes with a small
   bad debt instead of leaving a dust loan. This is what the ruling asks for, and OQ-12's model
   (sharp-planck) found full liquidation in that band leaves the least bad debt. Confirm?
6. **Out of scope, still possible:** the cascade can UNDER-fill its target (thin queue depth,
   sell-wall limits) and leave dust. That is a depth problem, not a sizing one. Should `Cdp`
   enforce the floor on settlement as well?

## Bug-to-hardening (N1)

| Artifact | Where | Status |
|---|---|---|
| Instance regression (real Cdp, Collateral, Debt, LE with real fees, LiqQueue, Escrow, CuratorVault→DeploymentVault chain; doubles only for the price feed, the external 4626, and the Transmuter usage fee) | `test/regression/LeDebtFloorAndRecallSizing.t.sol` `test_A_PartialNeverLeavesSubMinimumDebt`, `test_B_RecallOnlyRestoresToBorrowLtv` | RED on master (output below), GREEN on the fix |
| Class detector (A): any (L, B, debt, dMin) below 100 % leaves 0 or ≥ dMin. Two-sided: no inflation when the formula already leaves ≥ dMin. | `testFuzz_A_TargetNeverLeavesDust` | RED on master, GREEN (257 runs) |
| Class detector (B): recall == min(venue funds, restore target), exactly, on the real engine | `testFuzz_B_RecallIsMinOfFundsAndRestoreTarget` | RED on master, GREEN (257 runs) |
| Wiring | in `test/`, so plain `forge test` and the CI chunked matrix run them | done |

Pre-fix RED output (master `32056e97`, forge 1.5.1, `--skip test/CuratorAprRate.t.sol`):

```
[FAIL: DUST: liquidation left 0 < debt < dMin; debt left (wei) = 1860461538461538496000; LTV after (1e18) = 913360795108328702] test_A_PartialNeverLeavesSubMinimumDebt()
[FAIL: OVER-RECALL: recalled more than LLTV -> borrow LTV needs; recalled (wei) = 2821500000000000000000: 2821500000000000000000 > 335000000000000000001] test_B_RecallOnlyRestoresToBorrowLtv()
[FAIL: DUST: target leaves 0 < remaining < dMin; counterexample: ...] testFuzz_A_TargetNeverLeavesDust(...)
[FAIL: recall != min(venue funds, restore-to-borrow-LTV target): 1000000000000000000003 != 119997765588667790000; counterexample: ...] testFuzz_B_RecallIsMinOfFundsAndRestoreTarget(...)
Ran 2 test suites: 0 tests passed, 4 failed
```

No mutation campaign was run: one via_ir rebuild takes about 30 minutes on this container. The
pre-fix RED run is the negative control for both detectors. Flipping the `recall` flag to `false`
in STEP 1b would recall `T_s`, which fails `test_B_*` and `testFuzz_B_*`. That is inferred from the
formulas and was not run.

Registers updated on the branch: KNOWN-BY-DESIGN "Liquidation sizing" section; SPEC_MAP
`LEP.port.gas_indexed_chunk_floor` (re-based and extended) plus the new
`LEP.port.recall_restore_target`; `specs/verbose/01-credit-core.md` Step 1.5 STEP 1b, the
`liqDebtMinimum` row, the remediation-table row, and V-LE-22 / V-LE-23. No new parameter, so there
is no CAPITAL_LOSS_SURFACE row (N2).
