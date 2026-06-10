# Track CL-3 — LiquidationEngine cascade regression tests

**Date:** 2026-05-15
**Scope:** Test additions only. `contracts/*.sol` UNCHANGED. The seven
`NO REGRESSION TEST` markers that CL-2 catalogued in
`specs/verbose/01-credit-core.md` §5 are now backed by named tests.

---

## Gate

- `forge build`: clean (lint warnings only, no errors).
- `forge test`: **1507 passed / 0 failed / 0 skipped** (1500 prior + 7 new).
- `forge test --match-contract LiquidationEngineTest` baseline: 44 passing
  (37 prior + 7 new).

---

## Tests added (7 / 7)

| Spec marker | Test name (file: `test/LiquidationEngine.t.sol`) | What it locks down |
|---|---|---|
| LE-D-04 / Finding #4 | `test_LE_DebtAccrue_MutatesAccrual` | Step 1 calls the non-view `accrueAndReadDebt` exactly once; the mock's `mutated` flag is set, proving the MUTATING accrual body ran (not the `view` shim `positionDebt`). |
| LE-D-10 / Finding #8 | `test_LE_DebtAccrue_RevertsOnZeroCreditPrice` | Step 1 reverts `CreditPriceZero()` when `totalDebt > 0` and `creditPrice == 0`. |
| LE-D-05 | `test_LE_SavedByDelay_EmittedOnRecovery` | After a previously-armed timer, a recovered position (currentLtv ≤ avgMaxLtv) triggers Step 2's SavedByDelay branch: emits `LiquidationSavedByDelay`, clears the timer, short-circuits before Step 3/4/9, and appends a `SavedByDelay` stat with `debtRepaid == 0`. Asserts the LiqQueue is NOT called on the recovery pass. |
| LE-D-01 / Finding #1 | `test_LE_FeeTransfer_DeliversToRecipients` | Step 9 invokes `pullFee` twice (caller leg → `LIQUIDATOR`, protocol leg → `protocolFeeRecipient`) with the expected fee amounts. Verifies both `CallerFeePaid` and `ProtocolFeePaid` events fire. |
| LE-D-08 / Finding #6 | `test_LE_FeeAmount_ConvertsToCollateral` | With `cAssetPrices[i] = 2e18`, the fee amount lands in COLLATERAL UNITS (`callerFeeColl = 6e18`, `protoFeeColl = 1.5e18`) — not the pre-fix value-space amounts (12e18 / 3e18). |
| LE-D-03 / M1-LE-1 / M1-LE-2 | `test_LE_LqQueueTransfer_PrefundsQueue` | Step 3 pre-funds the LiqQueue via `pullFee(..., recipient=address(queue))`. Uses a real ERC20 + auto-approving "lockbox" to observe the actual `balanceOf(queue)` delta. `vm.expectCall` confirms the `pullFee` call signature; the delta equals `collateralAmount - (callerFee + protoFee)` (M1-LE-2 post-fee debit). |
| LE-D-02 / Finding #2 | `test_LE_LqQueue_UsesCdtEquivalent` | At `cAssetPrices[i] = 2e18`, `creditPrice = 1e18`, Step 4 invokes `q.liquidate(asset, maxAmount=185e18, sentAmount=92.5e18, owner)` — `maxAmount` is the CDT-equivalent (`2 × sentAmount`), NOT `collAmount` for both. The pre-fix bug would have `maxAmount == sentAmount`. |

No tests outside the required 7 were added. Three small non-invasive
mocks/fixtures were introduced inside `test/LiquidationEngine.t.sol`:

- `MockFeeExtractor` (implements `ICollateralFeeExtractor`): records every
  `pullFee` call; optionally moves real ERC20 tokens for the prefund delta
  assertion.
- `MintableERC20`: minimal mintable ERC20 used by the prefund test only.
- `MockLiqQueueWithArgs`: extends `MockLiqQueue` to capture
  `(maxAmount, sentAmount)` arguments for the LE-D-02 assertion.
- `MockPositionView` gained `accrueCallCount` + `mutated` instrumentation
  for the LE-D-04 assertion. **Backward-compatible** — all 37 prior LE
  tests still pass without modification.

---

## Spec sync (`specs/verbose/01-credit-core.md` §5, LiquidationEngine.sol)

Eight rows updated (the seven CL-2 markers plus M1-LE-1 / M1-LE-2 which
are jointly covered by `test_LE_LqQueueTransfer_PrefundsQueue`). Lines
1124-1131, 1136-1137 in `specs/verbose/01-credit-core.md`.

Remaining `NO REGRESSION TEST` markers (lines 1144, 1150) live under the
LiqQueue.sol section and are outside CL-3 scope (CL-2 row #16 / row #17).
They remain as recommended follow-ups.

---

## Key finding

The `_feeAmountForAsset` helper documents "clamp to posAmount", but the
implementation actually returns **0** when `feeColl >= posAmount`
(`LiquidationEngine.sol:1524`). The Rust-port comment confirms this is
intentional defensive behaviour. The test asserts the actual converted
amount in the non-overflow case (the expected hot path).

**End of CL-3.**
