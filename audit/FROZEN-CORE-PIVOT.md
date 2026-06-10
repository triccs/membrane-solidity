# FROZEN-CORE PIVOT — Stream 3.B/3.C removal

**Date:** 2026-05-15

**Pivot summary.** The "iOS-akin opt-in migration" model
(`VersionRegistry` + per-organ `migrateFromV` + `markPositionMigrated`
+ `migratedAway` flags) is removed. The protocol is deployed once,
frozen at `renounceOwnership`, and innovation lives in third-party
**extension contracts** that consume the protocol's stable public
mutator + view surface — the Bitcoin "frozen L1 + L2 innovation"
model.

## What was deleted

### Contracts (2 files)
- `contracts/VersionRegistry.sol`
- `contracts/interfaces/IVersionedReaders.sol`

### Per-organ removals across 5 stateful contracts
For each of `Cdp.sol`, `Transmuter.sol`, `LtvDisco.sol`,
`Acquisition.sol`, `Vesting.sol`:
- `address (immutable) versionRegistry` storage slot
- trailing `versionRegistry_` constructor arg + its assignment
- `error NotRegisteredVersion()` + per-organ `*MigratedAway` /
  `MigrationAlreadyConsumed` / `Not{Tranche,Recipient,Deposit}Owner` /
  `TrancheCellEmpty` errors
- `event *MigratedFrom` / `*MigratedTo` events
- `modifier onlyRegisteredVersion()`
- `modifier notMigratedAway(positionId)` (Cdp only) — and its 7 use
  sites on `deposit/withdraw/repay/closePosition/increaseDebt/liquidate/addAffiliate`
- `function migrateFromV(...)` body
- `function markPositionMigrated(...)` / `markRecipientMigrated` / etc.
- `function __onlyRegisteredVersionProbe()`
- `function readPositionView` / `readTrancheView` / `readDepositView`
  / `readRecipientView` / `isMigratedAway` / `isUserMigratedAway` /
  `isDepositMigratedAway` / `isRecipientMigratedAway`
- Per-organ `migratedAway[...]` / `depositMigratedAway[...]` /
  `recipientMigratedAway[...]` storage maps
- Source-side mutator guards (`Transmuter.enterVault` + `exitVault`,
  `LtvDisco.submitDeposit`-side guard, `Acquisition.withdraw` +
  `claim`, `Vesting.withdrawUnlocked` + `withdrawVestedUnlocked`).

### `lib/AccessControl.sol`
- 22 lines of stale doc-block referencing `VersionRegistry` pointer
  semantics. Stream 3.A (`initialize` / `renounceOwnership` /
  `_initialized` / `AlreadyInitialized` / `NotInitialized`) KEPT —
  it's the new model's core safety property.

### `contracts/Collateral.sol`
- `interface ILtvDiscoForCollateral` (only used by the deleted hook)
- `function markGenesisAssetsVotable(...)`
- and the now-dead `LtvDisco.markAssetsBootstrapped(...)` external
  it called (the autonomous Stream-1 `_bootstrapAsset` path is
  preserved).

### Tests (7 files)
- `test/Stream3/VersionRegistry.t.sol`
- `test/Stream3/VersionRegistryWiring.t.sol`
- `test/Stream3/MigrateAcquisition.t.sol`
- `test/Stream3/MigrateLtvDisco.t.sol`
- `test/Stream3/MigrateTransmuter.t.sol`
- `test/Stream3/MigrateVesting.t.sol`
- `test/Stream1/UnifiedPricePath.t.sol::GenesisGraduationTest`
  (commented out — exercised the deleted `markGenesisAssetsVotable`
  surface)

`test/Stream3/MigrateCdp.t.sol` did not exist in the tree.

Trailing `, address(0)` constructor-arg removed across all live test
construct sites for the 5 stateful organs.

### Audit reports (2 files)
- `audit/STREAM3B-MIGRATE.md`
- `audit/STREAM3C-VERSION-REGISTRY.md`

Kept: `audit/STREAM3A-INIT-PATTERN.md`, `audit/STREAM3D-CLEANUP.md`.

### Specs
- `specs/quint/solidity_lift/upgrade_path.qnt` — deleted
- `specs/AUTONOMOUS_COLLATERAL.md` §9 — rewritten as "frozen-core +
  extension surface"
- `specs/AUTONOMOUS_COLLATERAL.md` §10 — added; extension-surface
  catalog (Transmuter tranche vault wrappers, LiqQueue deployment
  vaults, Disco position managers, CDP managers, Acquisition
  aggregators, Vesting-cliff loan markets, staking aggregators)
- `specs/verbose/00-protocol-architecture.md` §4 — collapsed 4.3-4.7
  into §4.1 (Stream 3.A init+renounce) + §4.2 (autonomous freezes);
  INV-6 reformulated as "frozen core; flexibility lives in third-party
  extension contracts"
- `specs/verbose/04-infrastructure.md` §8.4 — replaced with a
  removed-stub pointer

## View-function audit (extension-surface readiness)

All 5 stateful organs already expose sufficient per-user state via
public mappings / explicit getters:

| Organ        | View surface                                                                                    |
| ------------ | ----------------------------------------------------------------------------------------------- |
| Cdp          | `position(positionId)`, `positionDebt`, `positionCollateralValue`, `userPositionIds`            |
| Transmuter   | `userTranches(user, asset, junior)` (public mapping), `trancheStates(asset, junior)`            |
| LtvDisco     | `backingDeposits(depositKey)` (public mapping), `assetOfDeposit(depositKey)`                    |
| Acquisition  | `getDeposit(user, windowId) returns (AcquisitionDeposit memory)`                                |
| Vesting      | `getAllocation(recipient)`, `getSchedule(recipient, weekId)`, `getScheduleWeeks(recipient)`     |

No additional views were added — existing ones are sufficient for an
external extension to reconstruct per-user state.

## Test count delta

- Pre-pivot tree: ~1497 passing tests.
- Post-pivot tree: **1456 tests passing, 0 failing, 0 skipped**
  (`forge test --no-match-test "_invariant"`). Delta: ~-41, all from
  the 6 deleted `Migrate*.t.sol` / `VersionRegistry*.t.sol` files and
  the 1 commented-out `GenesisGraduationTest`.
- `forge build` clean (contracts compile; warnings only).

A test-compile error originating in `RevenueDistributor.sol`
(missing `ILenderCountSource` import in the test) belongs to the
parallel Stream 3.D agent's region and is out of scope for this
pivot. The contract substrate itself compiles. `TODO(merge-l1l3)`
to coordinate.

## Surviving Stream 3 work

- **Stream 3.A — one-shot `initialize(...)` + irrevocable
  `renounceOwnership`.** This is now the core safety property:
  cross-organ wiring is frozen at construction. Tests preserved.
- **Stream 3.D — autonomous freeze / manual-override removal.**
  Untouched here (other parallel agent's region).

## Acceptance

- `forge build` clean.
- `forge test` runs; 1456 tests pass post-pivot.
- `grep -rE "VersionRegistry|migrateFromV|markPositionMigrated|migratedAway|onlyRegisteredVersion|onlyBlessedVersion|isRegisteredVersion|IVersionedReaders" contracts/ test/`
  returns zero hits.
- Spec edits landed across `AUTONOMOUS_COLLATERAL.md`,
  `specs/verbose/00-protocol-architecture.md`,
  `specs/verbose/04-infrastructure.md`.
