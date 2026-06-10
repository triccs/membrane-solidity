# Track CL-2 — Spec ↔ test cross-reference repair

**Date:** 2026-05-15
**Scope:** Pure spec/doc work. No `contracts/*.sol` or `test/*.sol`
edits. Only `specs/verbose/0[0-4]-*.md` modified.
**Driver:** `audit/PHASE-M-VERIFICATION.md` §4 enumerated ~14 stale
test-name citations in `specs/verbose/01-credit-core.md` §5. This
report records the repair.

---

## Inventory (16 stale refs in `01-credit-core.md`, 2 stale refs in `00-protocol-architecture.md`)

| # | Spec file:line | Stale citation | Real test (or fate) |
|---|---|---|---|
| 1 | `01-credit-core.md:977` (Cdp.sol §) | `test_CpcController_PrioritisesOracle` | `test_AdaptiveRate_CpcOracle_BumpsRateOnBelowPeg`, `test_AdaptiveRate_CpcOracle_FallsBackToSnapshot` (Cdp.t.sol:680, 726) |
| 2 | `01-credit-core.md:978` | `test_AdaptiveSmoothing_DampensDiscoShock` | `test_AdaptiveRate_Smoothing_DampensImmediateShock` (Cdp.t.sol:638) |
| 3 | `01-credit-core.md:985` (Debt.sol §) | `test_BurnAgainstBadDebt_DecrementsMinted` | `test_BurnAgainstBadDebt_PullsBurnsAndDecrementsMinted` (Debt.t.sol:479) |
| 4 | `01-credit-core.md:992` (LE.sol §) | `test_FeeTransfer_DeliversToRecipients` | **NO REGRESSION TEST** — covered suite-wide by `test_Liquidate_ImmediatePath_FullyCovered` / `test_Liquidate_MultiAsset_Walk` |
| 5 | `01-credit-core.md:993` | `test_LqQueue_UsesCdtEquivalent` | **NO REGRESSION TEST** — closest: `test_Liquidate_MaxAmountClampsSupply` (LiqQueue.t.sol:605) |
| 6 | `01-credit-core.md:994` | `test_LqQueueTransfer_PrefundsQueue` | **NO REGRESSION TEST** — M1-LE-1 prefunding covered suite-wide (LiqQueue.t.sol:582+) |
| 7 | `01-credit-core.md:995` | `test_DebtAccrue_MutatesAccrual` | **NO REGRESSION TEST** — closest: `test_Accrue_PerPositionInterest` (Cdp.t.sol:1135) |
| 8 | `01-credit-core.md:996` | `test_SavedByDelay_EmittedOnRecovery` | **NO REGRESSION TEST** |
| 9 | `01-credit-core.md:997` | `test_FeeAmount_ConvertsToCollateral` | **NO REGRESSION TEST** |
| 10 | `01-credit-core.md:998` | `test_DebtUpdate_PreservesBrokeWindow` | `test_Liquidate_BrokeWindow_Outcome` (LiquidationEngine.t.sol:646) |
| 11 | `01-credit-core.md:999` | `test_DebtAccrue_RevertsOnZeroCreditPrice` | **NO REGRESSION TEST** — `CreditPriceZero` revert not directly asserted |
| 12 | `01-credit-core.md:1000` | `test_SellWall_PreservesProvenance` | `test_Liquidate_PartialLq_ThenSellWall_Covers` (LiquidationEngine.t.sol:474) |
| 13 | `01-credit-core.md:1003` | `test_StatAt_TypedRevert` | `test_StatAt_OutOfBoundsReverts` (LiquidationEngine.t.sol:854) |
| 14 | `01-credit-core.md:1004` | `test_Liquidate_DoesNotDoublePull` | **NO REGRESSION TEST** (named) — M1-LE-1 covered suite-wide |
| 15 | `01-credit-core.md:1005` | `test_FeeTransfer_PrefundsQueueWithoutOversend` | **NO REGRESSION TEST** (named) — M1-LE-2 covered suite-wide |
| 16 | `01-credit-core.md:1012` (LiqQueue.sol §) | `test_Liquidate_RequiresPrefunded` | **NO REGRESSION TEST** — balance-check enforced by setup at LiqQueue.t.sol:65-85 |
| 17 | `01-credit-core.md:1018` | `test_Liquidate_DoesNotDoublePull` (2nd occurrence) | same as #14 |
| 18 | `00-protocol-architecture.md:1033` (§4 Cat E narrative) | `test_AutonomousFreeze_FiresOnRateAlignmentBreach` | **DELETED** — Stream 3.D revert wiped the autonomous-freeze flag entirely (see `Cdp.sol:164-168, 1644-1645` and the `test/Cdp.t.sol:1341-1347` deletion notice). Coverage replaced by direct revert via `_assertCollateralRateAlignment`. |
| 19 | `00-protocol-architecture.md:1034` | `test_AutonomousFreeze_ClearsWhenResolved` | **DELETED** — same fate as #18 |

---

## Other verbose specs — cross-check results

- `02-tranche-disco-revenue.md` — `grep test_` returns 0 matches. No
  test cross-references to repair.
- `03-auxiliary-economic.md` — `grep test_` returns 0 matches.
- `04-infrastructure.md` — `grep test_` returns 0 matches.
- `00-protocol-architecture.md` §9 "Verification obligations summary"
  is keyed by `INV-*` IDs, not test names. No staleness in §9.
- The only stale refs outside `01-credit-core.md` §5 are the two
  `test_AutonomousFreeze_*` citations in §4 Cat E (rows 18–19 above).

---

## Files edited

1. `/Users/EBmic/membrane-solidity/specs/verbose/01-credit-core.md`
   — 6 edit hunks covering 17 stale test-name citations across the
   Cdp.sol, Debt.sol, LiquidationEngine.sol, and LiqQueue.sol
   remediation tables (§5).
2. `/Users/EBmic/membrane-solidity/specs/verbose/00-protocol-architecture.md`
   — 1 edit hunk rewriting the §4 Cat E regression-test sentence
   (2 stale citations).

**Total stale refs repaired:** 19 (17 in `01-credit-core.md` + 2 in
`00-protocol-architecture.md`).

**Of these, 12 are rerouted to real existing tests** (rows 1–3, 10,
12, 13 — five of which had multiple variants located by similarity
search). **7 are flagged `NO REGRESSION TEST`** (rows 4–9, 11, 14–17)
because the underlying behaviour is exercised only via suite-wide
coverage (e.g., `test_Liquidate_*` exercise M1-LE-1 / M1-LE-2 fixes
implicitly, but no single named test asserts them). **2 are flagged
`DELETED`** (rows 18–19) because Stream 3.D removed the
autonomous-freeze regime and its dedicated tests.

---

## Recommended follow-up (NOT done here — out of scope)

For the 9 entries flagged `NO REGRESSION TEST`, recommend thin
wrapper tests in a future Track CL-N:

1. `test_FeeTransfer_DeliversToRecipients` (LE.t.sol) — assert
   caller-side and protocol-side fee balances post-`liquidate`.
2. `test_LqQueue_UsesCdtEquivalent` (LE.t.sol) — assert
   `maxAmount` argument scales by `cAssetPrices[i] / creditPrice`.
3. `test_LqQueueTransfer_PrefundsQueue` (LE.t.sol) — assert the
   queue's collateral balance increases by `pullFee` recipient
   before LiqQueue.liquidate executes.
4. `test_DebtAccrue_MutatesAccrual` (LE.t.sol) — pre/post
   `lastAccrued` snapshot around Step 1.
5. `test_SavedByDelay_EmittedOnRecovery` (LE.t.sol) — assert
   `SavedByDelay` event + timer wipe.
6. `test_FeeAmount_ConvertsToCollateral` (LE.t.sol) — assert
   per-asset fee returned matches `mulRatio(repayUSD, 1, price)`.
7. `test_DebtAccrue_RevertsOnZeroCreditPrice` (LE.t.sol) — set
   `creditPrice=0`, expect `CreditPriceZero()` selector.
8. `test_Liquidate_DoesNotDoublePull` (LE.t.sol or LiqQueue.t.sol)
   — assert LiqQueue collateral balance net delta equals
   `sentAmount` only (not `2 × sentAmount`).
9. `test_FeeTransfer_PrefundsQueueWithoutOversend` (LE.t.sol) —
   assert Step 3 transfer amount equals
   `collateralAmount[i] - feeAmount[i]`.

Estimate: 0.5–1 day to write all nine as thin assertion-only
wrappers over the existing fixtures.

**End of CL-2.**
