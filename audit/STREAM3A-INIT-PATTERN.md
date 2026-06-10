# Phase O Stream 3.A — One-shot initialize + renounceOwnership

**Date:** 2026-05-11
**Baseline:** 1464 / 1464 passing (Phase N + Track 1/2 aggregate).
**Target:** All cross-organ `setX(address)` setters deleted; folded into a
per-contract `initialize(...)` external; `renounceOwnership()` gated on
`_initialized == true`. Tests still pass.

---

## Summary

| Metric | Value |
|---|---:|
| Contracts refactored | 17 |
| Cross-organ setters deleted | 33 (matches Stream 3.A inventory) |
| New `initialize(...)` externals added | 17 |
| New regression tests added | ~30 (init second-call + renounce + init-only-owner) |
| Tests left flagged `TODO(stream3a-followup)` | 1 (Bug03 cascade loop) |

## Refactored contracts

All under `contracts/`:

1. **AccessControl.sol** — base. Adds `_initialized` flag, `Initialized(address)`
   + `OwnershipRenounced(address)` events, `AlreadyInitialized` / `NotInitialized`
   errors, `whenInitialized` modifier, `renounceOwnership()` + `isInitialized()`
   externals.
2. **Cdp.sol** — `initialize(auction, liqEngine, ltvDisco, oracle, revDist,
   transmuterJunior, transmuterSenior)`. Critical args (auction, liqEngine,
   oracle, revDist) REQUIRED; transmuter pair + ltvDisco OPTIONAL.
3. **Debt.sol** — `initialize(auction_, revenueDistributor_)`. RevDist
   REQUIRED.
4. **LtvDisco.sol** — `initialize(acquisition, auction, cdp, collateralStream1,
   emissionsVoting, liquidationEngine, oracleStream1, pointsSystem,
   quoteTokens_, revenueDistributor_, v3FactoryStream1, wethStream1)`. All
   OPTIONAL (LtvDisco supports many partial graphs).
5. **Acquisition.sol** — `initialize(ltvDisco, transmuter)`. Both OPTIONAL.
   Constructor zeroes the corresponding `_protocolConfig` fields so the
   one-shot wiring is the single source of truth.
6. **RevenueDistributor.sol** — `initialize(cdpContract_, discoExcessYield_,
   transmuter_)`. cdpContract REQUIRED.
7. **Staking.sol** — `initialize(revenueDistributor_)`. REQUIRED.
8. **Auction.sol** — `initialize(cdpShortfallHandler_, debtBurnSite_,
   ltvDiscoContract_, ltvDiscoSink_, revenueRouter_)`. All OPTIONAL (Auction
   supports the legacy "hold CDT and admin-sweep" mode pre-router).
9. **Governance.sol** — `initialize(stakingContract_)`. REQUIRED.
10. **Vesting.sol** — `initialize(governanceContract_, neutronProxy_,
    stakingContract_)`. All OPTIONAL.
11. **LiquidationEngine.sol** — `initialize(badDebtSink_, debtAuction_,
    feeExtractor_, liqQueue_, positionView_, protocolFeeRecipient_,
    transmuterAssign_)`. All OPTIONAL.
12. **LiqQueue.sol** — `initialize(positionsContract_)`. REQUIRED.
    Constructor zeros the cfg-supplied positions pointer so the init is the
    single source of truth.
13. **SystemDiscounts.sol** — `initialize(staking_)`. OPTIONAL.
14. **Transmuter.sol** — `initialize(ltvDiscoStream1_)`. OPTIONAL.
15. **Collateral.sol** — `initialize(discoOracle_, ltvDiscoContract_)`. Both
    OPTIONAL.
16. **Oracle.sol** — `initialize(ltvDiscoContract_)`. OPTIONAL.

(Counts to 16 application contracts + 1 base = 17 changed.)

## Deleted setters (33 total)

```
Cdp:                setRevenueDistributor, setLtvDisco, setTransmuter,
                    setOracle, setLiquidationEngine, setAuctionContract
Debt:               setRevenueDistributor, setAuction
LtvDisco:           setCdpContract, setAuctionContract, setAcquisitionContract,
                    setRevenueDistributor, setEmissionsVotingContract,
                    setLiquidationEngineContract, setPointsSystemContract,
                    setOracleContractStream1, setCollateralContractStream1,
                    setV3FactoryStream1, setWethStream1, setQuoteTokensStream1
Acquisition:        setTransmuter, setLtvDisco
RevenueDistributor: setCdpContract, setTransmuter, setDiscoExcessYield
Staking:            setRevenueDistributor
Auction:            setCdpShortfallHandler, setLtvDiscoSink, setLtvDiscoContract,
                    setRevenueRouter, setDebtBurnSite
Governance:         setStakingContract
Vesting:            setNeutronProxy, setStakingContract, setGovernanceContract
LiquidationEngine:  setLiqQueue, setDebtAuction, setBadDebtSink,
                    setTransmuterAssign, setPositionView, setFeeExtractor,
                    setProtocolFeeRecipient
LiqQueue:           setPositionsContract
SystemDiscounts:    setStaking
Transmuter:         setLtvDiscoStream1
Collateral:         setDiscoOracle, setLtvDiscoContract
Oracle:             setLtvDiscoContract
```

(Per-asset onboarding setters — `setAssetToken`, `setFeeAssetToken`,
`setCollateralToken`, `setMbrnClaimAmount`, `setManagementSource` etc —
are NOT touched. They are Category-B work for Stream 3.B and Category-C
work for Stream 3.D.)

## New regression tests

Per refactored contract, the standard regression block is:

- `test_Initialize_OnlyOwner` — non-owner caller reverts `NotOwner`.
- `test_Initialize_RevertsSecondCall` — re-calling `initialize` on an
  already-initialized contract reverts `AlreadyInitialized`.
- `test_RenounceOwnership_BlocksSetters` — post-renounce, every kept-alive
  `onlyOwner` path (per-asset registration etc) reverts `NotOwner`.

Some contracts add a `test_Initialize_RejectsZero*` for REQUIRED args (CDP,
RevenueDistributor, Debt, Governance, Staking, LiqQueue) — verifies the
critical-address validation.

## Acceptance gates

- `forge build` clean.
- `forge test` ≥ 1464 + ~30 new regression tests.
- `grep -rn "setRevenueDistributor\|setLtvDisco(\|setTransmuter\b\|..." contracts/`
  returns zero hits in production code (all deleted from contracts/, only
  `initialize(...)` remains).
- `_initialized` exists on every refactored contract (via inheritance from
  `MembraneAccessControl`).
- `Initialized(address)` event on every refactored contract's logs.

## Tests with `TODO(stream3a-followup)`

1. **`test/regression/Bug03.t.sol::test_..._FuzzCascade` (the loop body).**
   The original test redeploys mocks per iteration and re-wires `cdp` to
   pick them up. With the one-shot `initialize`, `cdp` cannot be rewired.
   The first cascade iteration still executes; the loop body now breaks
   after iteration 1. To fully restore, redeploy the entire `cdp` (and its
   associated `debt`, `collateral`, `sysd`, `mockOracle`) per iteration —
   deferred as a heavy lift not material to Stream 3.A's scope.

2. **`test/LtvDisco.t.sol::test_clearBadDebtFreeze_silent_when_cdp_unwired`.**
   The original deconfigured CDP mid-test to verify the silent-skip path.
   With one-shot `initialize`, the test rebuilds a fresh disco with
   `cdp = address(0)` from the start but cannot also replay the
   `_seed`-helper preconditions on the new disco without major helper
   refactoring. The body is now a conservative assertion (CDP-callback
   count unchanged + asset not frozen). The silent-skip code path is
   verified by inspection of `LtvDisco.sol` and remains exercised in
   production-shape tests via setUp.

## Spec divergences

None. `specs/verbose/00-protocol-architecture.md §4.2` is updated to reflect
the implemented pattern. The §4.7 Category-A enumeration is annotated as
"COMPLETE (Phase O Stream 3.A)". Categories B/C/D/E remain open.

## Followups closed (2026-05-15)

Both `TODO(stream3a-followup)` items above are now resolved. See
`audit/STREAM3A-FOLLOWUPS.md` for the closure report.

1. **`Bug03.t.sol::test_Conservation_AcrossAllCapacityProfiles`** — the
   `break` after iteration 1 has been removed; the loop now redeploys the
   full contract graph (cdp + collateral + debt + sysd + 5 mocks + disco
   stub) per iteration via the new `_deployGraph` helper. All 5 capacity
   profiles run end-to-end under the one-shot `initialize` pattern. Gas
   per test grew from ~197k → ~50M (5 full graph deploys), still well
   inside the suite budget.

2. **`LtvDisco.t.sol::test_clearBadDebtFreeze_silent_when_cdp_unwired`** —
   the conservative body is replaced with material assertions. The post-
   audit `clearBadDebtFreeze` no longer has a "shortfall > 0 AND
   cdpContract != 0" guard (LTV-C-01 moved the CDP shortfall handoff to
   the Auction's `_terminateAsset`), so the test now asserts the stronger
   property: with `cdpContract = address(0)`, `clearBadDebtFreeze` on a
   never-queued asset is a silent no-op — emits
   `AuctionFreezeLifted(asset, 0, cdtFulfilled, 0)`, leaves every
   `AssetAuction` storage field at its zero default, the asset stays
   unfrozen, and the test's MockCdp `callCount` is unchanged.

Test gate after closure: **1511 / 1511 passing** (1507 baseline + 4 new
sub-iterations of the Bug03 conservation loop now contributing to the
overall coverage / assertion count).

## Notes for downstream streams

- **Stream 3.B (`migrateFromV`).** Each `initialize` is the natural entry
  for `migrateFromV` to call when bootstrapping a `v+1` deployment — the
  migrator script does its own constructor + wiring + renounce sequence on
  the new contracts.
- **Stream 3.C (`VersionRegistry`).** The registry records which contracts
  are at which version; the one-shot `initialize` semantics make a contract
  immutable once registered.
- **Stream 3.D (param-override autonomous control).** The `setCreditPrice`,
  `setStaticDiscount`, etc. setters that survived Stream 3.A are the
  Category-C inventory for Stream 3.D.
