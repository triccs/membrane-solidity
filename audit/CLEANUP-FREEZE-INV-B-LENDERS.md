# Cleanup — autonomous-freeze revert, Invariant B, RevDist lender purge

## Summary

**1. Stream 3.D autonomous-freeze flag reverted.** Invariant breaches
now revert the current transaction directly via
`_assertCollateralRateAlignment`; no state persists. Deleted:
`basketFrozenAutonomous` storage, `tryClearBasketFreeze`,
`triggerAutonomousFreeze`, `_tryAutonomousFreezeFromInvariantBreach`,
`_assertCollateralRateAlignmentExternal` self-call shim, the try/catch
wrapper, `BasketFrozen` error, `BasketFrozenChanged` event, `_recordFreeze` /
`_recordUnfreeze`. `notFrozen` kept as a no-op so the externals'
call-site annotations stay valid. `freezeTimer` +
`POST_FREEZE_LIQUIDATION_GRACE_S` retained — they back the per-asset
`bad_debt_freeze` path (separate, behaviour-driven). Deleted tests:
`test_AutonomousFreeze_*`, `test_X_RevertWhenFrozen` (5 callsites).
The 1-hour grace-gate test kept; rewired to stamp `freezeTimer` directly.

**2. Invariant B added.** `_assertPositionSolventPostOp(p)` runs at the
END of every state-mutating position-touching external (`deposit`,
`withdraw`, `increaseDebt`, `repay`, `closePosition` skipped on 100%
close, `liquidate` skipped when the cascade wiped the position,
`accrue` per-position). Re-derives solvency from scratch with LIVE
oracle + LIVE `currentMaxLTV` reads (independent of cached
`max_borrow_LTV` on the position) — catches cap-formula drift in
`increaseDebt`. Reverts `PositionUnsolventPostOp(positionId, debtUsd,
backedUsd)`. Regression test:
`test_InvariantB_PreventsMintWhenSolvencyBreaks`.

**3. RevDist lender-pool concept removed.** The disco-portion always
routes unconditionally to Disco. Deleted: `ILenderCountSource`,
`lendingPool` storage, `lendersFor` view, `LendingPoolUpdated` event,
the 4-arg `initialize` (canonical is now 3-arg
`(cdp, disco, transmuter)`), `routedToLenders` local, the RDP-8 SPEC
DIVERGENCE block, `MockLenderPool` / `HandlerLenderPool` mocks, and
the lender-routing tests.

## Acceptance

- `forge build` clean.
- `forge test`: **1456 passed, 0 failed**, including the new Invariant
  B regression.
- Specs synced: `01-credit-core.md` (Invariant B → §4 + V-CDP-B/V-CDP-RA
  in §9), `02-tranche-disco-revenue.md` (4-way split; lender entries
  removed), `AUTONOMOUS_COLLATERAL.md` §5 (disco-routing
  unconditional).

## Notes

A parallel agent concurrently removed the version-registry /
migrateFromV plumbing. Test fixtures were trimmed where they passed
stale `address(0)` constructor args to organs whose registry slot the
parallel agent stripped; no production version-registry plumbing was
touched.
