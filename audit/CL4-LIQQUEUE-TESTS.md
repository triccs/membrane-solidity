# Track CL-4 — LiqQueue regression tests

**Date:** 2026-05-15
**Scope:** Test additions only. `contracts/*.sol` UNCHANGED. The two
`NO REGRESSION TEST` markers that CL-2 catalogued under the LiqQueue
section of `specs/verbose/01-credit-core.md` §5 (rows #16 / #17, i.e.
LQ-D-02 and LQ-D-14) are now backed by named tests. Two additional
named-but-missing citations in the same section (LQ-D-04 and Finding
#5) are also fulfilled.

---

## Gate

- `forge build`: clean (lint warnings only, no errors).
- `forge test`: **1511 passed / 0 failed / 0 skipped** (1507 prior + 4 new).
- `forge test --match-contract LiqQueueTest`: 66 passing (62 prior + 4 new).

---

## Tests added (4 / 4)

| Spec marker (§5 row) | Test name (file: `test/LiqQueue.t.sol`) | What it locks down |
|---|---|---|
| LQ-D-02 / Finding #2 (row 1144) | `test_LiqQueue_RequiresPrefunded` | Registers a queue for a FRESH collateral asset never minted to the queue. With a live bid in slot 1 and `sentAmount = 1 > balanceOf(queue) = 0`, `liquidate(...)` reverts with `ZeroAmount()` from the M1-LE-1 balance-check guard (LiqQueue.sol:633). |
| LQ-D-14 / M1-LE-1 (row 1150) | `test_LiqQueue_DoesNotDoublePull` | Pre-funds queue with exactly `sentAmount = 1e18` of a fresh collateral asset; mints a separate 5e18 to POSITIONS and grants ZERO allowance. `liquidate(...)` succeeds, consuming the pre-funded balance only. Asserts POSITIONS' balance is unchanged AND allowance is still 0 — if the legacy `pull(msg.sender, ...)` were still in place, `safeTransferFrom` would revert. Confirms the queue consumes from its own balance, not the caller's. |
| Finding #5 (row 1152) | `test_ClaimLiquidations_RejectsDuplicates` | Asserts the strictly-increasing-bidIds gate at LiqQueue.sol:767. Duplicate ids `(id1, id1)` revert with `BidIdsNotStrictlyIncreasing()`; out-of-order `(id2, id1)` reverts with the same selector; ascending `(id1, id2)` succeeds. Closes the duplicate-id grief surface. |
| LQ-D-04 (row 1146) | `test_RetractBid_RejectsDustResidue` | Asserts the dust-residue gate at LiqQueue.sol:557. With `minimumBid = 1_000`, a partial retract leaving residue `500 < minimumBid` reverts with `InvalidWithdrawal(500, 1000)`. Boundary case: residue == minimumBid succeeds. |

No tests outside the required four were added. No new helper contracts
were introduced — the tests reuse `MembraneToken` from the existing
imports and the setUp's role-grant scaffolding.

---

## Spec sync (`specs/verbose/01-credit-core.md` §5, LiqQueue.sol)

Four rows updated in the LiqQueue.sol remediation table:

- Row 1144 (LQ-D-02): `NO REGRESSION TEST` → `test_LiqQueue_RequiresPrefunded`.
- Row 1146 (LQ-D-04): bare citation → annotated `(CL-4)`.
- Row 1150 (LQ-D-14): `NO REGRESSION TEST` → `test_LiqQueue_DoesNotDoublePull`.
- Row 1152 (Finding #5): bare citation → annotated `(CL-4)`.

After CL-4, ZERO `NO REGRESSION TEST` markers remain in
`specs/verbose/01-credit-core.md` (confirmed via `grep -n "NO REGRESSION TEST"`).

---

## Mapping of the user's enumerated tests

The task brief enumerated four candidate tests. Two duplicate existing
CL-1 coverage and were skipped per the brief's instructions:

| Brief candidate | Status | Existing test |
|---|---|---|
| `test_LiqQueue_RequiresPrefunded` | written | — |
| `test_LiqQueue_DoesNotDoublePull` | written | — |
| `test_LiqQueue_DrainedClaimsAccrueToBidder` | DUPLICATE — skipped | `test_Liquidate_FullDrainSingleSlot` + `test_ClaimLiquidations_DrainsAccrued` (CL-1) |
| `test_LiqQueue_DrainCyclesDoNotLeakBids` | DUPLICATE — skipped | `test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids` (CL-1) |

The two replacement tests (`test_ClaimLiquidations_RejectsDuplicates`,
`test_RetractBid_RejectsDustResidue`) close named-but-missing citations
in §5 that CL-2's table did not flag (because CL-2 only audited the
`NO REGRESSION TEST` literal) but were silent test gaps.

---

## Key findings

1. **Foundry prank gotcha in setUp pattern.** The first iteration of
   `test_LiqQueue_DoesNotDoublePull` used
   `vm.prank(OWNER); coll2.grantRole(coll2.MINTER_ROLE(), OWNER);`. The
   inline view read of `coll2.MINTER_ROLE()` consumes the next-call
   prank, so `grantRole` ran from the test contract (no admin role) and
   reverted. Hoisting the view read outside the prank fixes it. Worth
   documenting because the same pattern appears in adjacent test files.

2. **The two CL-2 `NO REGRESSION TEST` markers describe the SAME
   underlying behaviour from two angles** — LQ-D-02 is "the queue
   verifies the prefund" and LQ-D-14 is "the queue doesn't double-pull
   from the caller". Both are downstream of the M1-LE-1 fix
   (LiqQueue.sol:617-637). Writing one assertive test for each angle
   (revert path + happy-path-no-pull) gives layered coverage that
   suite-wide existing tests don't isolate.

3. **§5 had silent test gaps beyond the `NO REGRESSION TEST` markers.**
   Four LiqQueue rows (LQ-D-01, LQ-D-03, LQ-D-04, LQ-D-08, Finding #5)
   cite test names that grep returns zero hits for. CL-4 closes two of
   these (LQ-D-04, Finding #5). The remaining three are recommended for
   a follow-up Track CL-5:
     - `test_DrainSlot_PreservesPending` (LQ-D-01) — partially covered by
       `test_Liquidate_FullDrainSingleSlot` (asserts the migration); a
       direct pre-/post-drain pending-collateral assertion is missing.
     - `test_WaitingBids_PromoteOnLiquidate` (LQ-D-03) — the lazy promote
       at LiqQueue.sol:1085 has no direct test.
     - `test_SubmitBid_RejectsBelowMinimum` (LQ-D-08) — the
       `BidTooSmall` revert at LiqQueue.sol:449 has no direct test.

**End of CL-4.**
