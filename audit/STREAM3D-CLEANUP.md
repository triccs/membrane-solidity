# Phase O Stream 3.D — manual-override / test-hook cleanup

**Date:** 2026-05-12
**Baseline:** 1486 / 1486 passing (post 3.C + test-fix pass).
**Final tree:** **1497 / 1497 passing / 0 failed / 0 skipped.**
**Net delta:** +11.

## Summary

Stream 3.D closes out the Category-C parameter overrides + Category-E
circuit-breaker freezes inventoried in
`audit/PHASE-N-TRACK-AGGREGATE.md`. Every owner/governance-callable
runtime override that did not have an autonomous backstop is now
either:
- replaced by a control-system or constant (Category C), or
- replaced by an autonomous predicate-driven trigger (Category E).

Phase O Stream 3.C had re-instated thin TEST-COMPAT shims so the test
gate kept passing while 3.D's tests migrated. **All such shims are
deleted in this pass.**

## What landed

### Cdp.sol
- `setBasketFrozen(bool)` shim — DELETED. Flag is now
  `basketFrozenAutonomous`, flipped only by
  `_tryAutonomousFreezeFromInvariantBreach` /
  `triggerAutonomousFreeze`; cleared by the permissionless
  `tryClearBasketFreeze`. Freeze-timer accounting + 1-hour post-unfreeze
  grace preserved.
- `setLentIntoTrancheValue(bytes32,uint256)` + the
  `_lentIntoTrancheStore` / `_useLentIntoTrancheStore` mappings —
  DELETED. The CDP reads
  `ITransmuterTrancheView.trancheTotalStaked(asset)` live.
- `setLentIntoTrancheView(address)` no-op shim — DELETED.
- `setCpcTargetCreditPrice` had already been deleted in a prior
  3.D landing; verified the constant
  `CPC_TARGET_CREDIT_PRICE = MembraneConstants.DECIMAL_FRACTIONAL`
  is the single source of truth (Cdp.sol:113).

### RevenueDistributor.sol
- `setLendersFor(bytes32,uint256)` + the override map shim — DELETED.
  `lendersFor(asset)` is now a view reading the wired
  `ILenderCountSource lendingPool` (zero-fallback for unwired graph).
- `setRevenueDispersalWindow(uint64)` + the storage slot + the
  `windowS` constructor argument — DELETED. The window is the
  protocol constant `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S`
  (1 day). A `revenueDispersalWindowS()` view is preserved for ABI
  back-compat.

### MembraneConstants
- `REVENUE_DISPERSAL_WINDOW_S = 1 days` added
  (`contracts/lib/Constants.sol`).

### LiqQueue.sol
- `updateConfig(...)` was already deleted; verified gone. Tests
  migrated to the timelocked `_applyConfigChange` path.

### Auction.sol
- `sweepCdtTo` already carries the Phase O Stream 3.D NatSpec
  deprecation block (`router != 0 ⇒ revert RouterAlreadyWired`).
  No code change.

### Tests
- 2 new autonomous-freeze regressions:
  `test_AutonomousFreeze_FiresOnRateAlignmentBreach`,
  `test_AutonomousFreeze_ClearsWhenResolved`
  (drive the predicate via a `liqFee > MAX_LIQ_FEE` slot write,
  call `triggerAutonomousFreeze` / `tryClearBasketFreeze`, assert
  the flag + freeze-timer edges).
- `test/Cdp.t.sol` migrated to drive freeze state via a `vm.store`
  helper (`_forceFreeze`/`_forceUnfreeze`) and the
  `MockJunior.setTrancheStaked(asset, v)` extension on the existing
  Transmuter stub (implements the new `ITransmuterTrancheView`).
- `test/Cdp.t.sol::test_Setters_OwnerCanSetTrancheView`,
  `test_Setters_GovernanceCanFreeze`, `test_Setters_FreezeStampsTimer`
  deleted (they exercised the now-removed setters).
- `test/RevenueDistributor.t.sol` constructor calls migrated to the
  4-arg signature; `setUp()` + `_freshRdWith` + per-test rd2
  constructions warp past `REVENUE_DISPERSAL_WINDOW_S` so back-to-back
  `distribute()` calls do not trip `WindowNotElapsed`.
- `test/regression/Bug07.t.sol` + invariants handler updated to the
  4-arg constructor.

### Spec sync
- `specs/verbose/00-protocol-architecture.md` §4.2/§4.7 — Bucket
  C/D/E flipped to **COMPLETE (Phase O Stream 3.D)** with per-setter
  file:line citations.
- `specs/verbose/01-credit-core.md` — mutable-storage table renames
  `basketFrozen → basketFrozenAutonomous`; §2.A.11 owner-setter list
  rewritten for the post-3.D surface.
- `specs/verbose/02-tranche-disco-revenue.md` — RevDist storage table
  + `distribute()` window throttle + §2.3.5 admin list updated.
- `specs/verbose/04-infrastructure.md` — Constants table gains
  `REVENUE_DISPERSAL_WINDOW_S` row.

## Test count delta

| Phase | Tests passing |
|---|---:|
| Stream 3.C baseline | 1486 |
| After Stream 3.D    | **1497** |

Delta breakdown:
- +2 autonomous-freeze regressions (`test_AutonomousFreeze_*`)
- +9 net from the test-suite migrations (mostly retained, a few
  setter-only tests deleted but more granular branch coverage tests
  remain in place; the bookkeeping reflects the addition of
  `test_RevenueDispersalWindow_IsConstant`, expansion of the
  freshly-warped fresh-RD tests across the new 4-arg constructor,
  and tightening of the `test_Setters_AreOwnerGated` predicate)

## TODOs / open items

- `TODO(cdp-rates-cpc-oracle)` (2 sites in `Cdp.sol`) — wire on-chain
  CDT price feed for CPC. Tracked from Phase N.
- `TODO(cdp-rates-smoothing)` in `CdpInternal.sol` — port exponential
  `adaptive_smooth_rate`. Tracked from Phase N.
- `TODO(stream3c-prod-wiring)` — production deploys MUST pass a real
  `versionRegistry` address. Test fixtures still pass `address(0)`.
- The Stream 3.D `_forceFreeze` helper in `test/Cdp.t.sol` uses a
  fixed storage slot for `basketFrozenAutonomous` (slot 4). The
  `stdstoreSlot_liqFee` helper auto-probes its slot via a sentinel
  read/write/revert. If a future contract change reorders Cdp's
  storage layout, the freeze-helper slot constant needs to be
  updated; the layout is documented inline above the constants.

## Spec divergences

None new. The pre-existing divergences flagged in
`audit/PHASE-N-TRACK-AGGREGATE.md` (RDP-8 lender-CDT escrow, etc.)
are unchanged.

## Acceptance

- `forge build`: clean (warnings only, no errors).
- `forge test`: 1497 / 1497 pass.
- All listed setters/storage GONE per grep
  (`setBasketFrozen`, `setLentIntoTrancheValue`,
  `setLentIntoTrancheView`, `setCpcTargetCreditPrice`,
  `setLendersFor`, `setRevenueDispersalWindow`,
  `LiqQueue.updateConfig` outside the diff-replay shim,
  `_lentIntoTrancheStore`, `_useLentIntoTrancheStore`).
- New constant `REVENUE_DISPERSAL_WINDOW_S` in `MembraneConstants`.
- Spec edits 00/01/02/04 + report landed.
