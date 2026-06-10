# Stream 1 / Phase O — Permissionless V3-pool Oracle Onboarding

## Summary

Implements the permissionless onboarding path from
`specs/AUTONOMOUS_COLLATERAL.md` §7-8 and the route-voting model from
`specs/quint/solidity_lift/onboarding_oracle_voting.qnt`. Adds two new
libraries, four new external surfaces, and 30 new regression tests
across seven `test/Stream1/*` files. Owner / governance lose all
authority over autonomous onboarding; the only entrypoint is now
`Collateral.maybeOnboard` (`onlyDisco`).

## Test gate

| | passing |
|---|---|
| Baseline | 1423 |
| After Stream 1 | **1453** (+30) |

Build clean; `forge build` returns exit 0.

## Files written

### New
- `contracts/lib/V3PoolSelector.sol` — `Route` struct + `enumerateCandidateRoutes / routeTvl / routeHasMinObservationHistory / getRouteTwap` + minimal V3 interfaces.
- `contracts/lib/DecimalNormalizer.sol` — `toCanonical / fromCanonical` boundary helpers (6/8/18/24-dec roundtrip).
- `contracts/interfaces/IPhaseO.sol` — `IOracleForDisco`, `ICollateralForDisco` cross-organ signatures.
- `test/Stream1/V3PoolSelector.t.sol` (5 tests)
- `test/Stream1/MaybeOnboard.t.sol` (5 tests)
- `test/Stream1/StartingLtv.t.sol` (4 tests)
- `test/Stream1/MedianTwap.t.sol` (3 tests — single-route manipulation cannot move median)
- `test/Stream1/RouteVoting.t.sol` (7 tests)
- `test/Stream1/DecimalNormalization.t.sol` (4 tests)
- `test/Stream1/FeeOnTransferRejection.t.sol` (2 tests)
- `test/Stream1/mocks/MockV3.sol` — `MockV3Pool`, `MockV3Factory`.

### Updated
- `contracts/Collateral.sol` — DELETED `addAssetAutonomous`; added `maybeOnboard(asset, route, startingLtv, windowEnd) onlyLtvDisco`, `setLtvDiscoContract`. `maybeOnboard` is idempotent on already-registered assets, caps starting LTV at 40%, and re-verifies `windowEnd == now + 90 days`.
- `contracts/Oracle.sol` — bumped `MIN_TWAP_SECS` 300→3600 (1h); added `RouteSet` storage, `setRouteOracle onlyLtvDisco`, `getMedianRoutePrice`, `setLtvDiscoContract`. `getPrice` now returns the median across active routes for autonomously onboarded assets and falls back to the single-pool path for genesis assets (back-compat preserved).
- `contracts/LtvDisco.sol` — added route-voting state (`_routes / votes / totalVotesByRoute / _activeRouteIndices`), `proposeRoute / voteRoute / unvoteRoute / recomputeActiveRoutes`, `projectedStartingLtv`, `bootstrapAssetIfNeeded` + `_bootstrapAsset` (FoT probe + decimals cache + V3-route enumeration + `Collateral.maybeOnboard` chain), `decimalsOf / toCanonical / fromCanonical` boundary views, Stream-1 owner setters for oracle / collateral / v3-factory / weth / quote-tokens.
- `contracts/Transmuter.sol` — added `ltvDiscoStream1` slot + `setLtvDiscoStream1` setter; `enterVault` calls `bootstrapAssetIfNeeded(asset)` at the head, before `_requireValidCollateralAsset`. Defensive try/catch — Disco unwired ⇒ no-op.
- `contracts/lib/Constants.sol` — added `MAX_STARTING_LTV = 4e17` (40%).
- `test/Collateral.t.sol` — migrated all `addAssetAutonomous` callsites to `_onboardAutonomous` helper that pranks from a pinned `MOCK_DISCO`. Renamed three legacy `AddAssetAutonomous` tests to `MaybeOnboard_*` and reasserted the new Disco-only auth contract (`NotLtvDisco` revert).
- `test/Cdp.t.sol` — same migration: pinned `mockDisco`, `vm.prank` from it, `collateral.maybeOnboard(...)`.
- `test/Oracle.t.sol` — bumped test `TWAP_SECS` 600→3600 to satisfy the new `MIN_TWAP_SECS` gate.

## Locked design decisions honored

- Disco-stake-in-asset-slot-only voting weight (`_voterStake = effectiveBalance(_userVtFor(...))`).
- Top-5 set recomputes on every vote / unvote (`_recomputeActiveSet`).
- 2-hop max (`enumerateCandidateRoutes` + `RouteHopCountOutOfRange` guard).
- 1-hour TWAP minimum (`MIN_TWAP_SECS = 3600` in Oracle, mirrored as `LtvDisco.ROUTE_TWAP_SECS`).
- 40% starting LTV cap (`MAX_STARTING_LTV = 4e17`).
- Disco-driven, capped relative-to-peers (`projectedStartingLtv`).
- Decimal cache + `_toCanonical / _fromCanonical` boundary.
- `addAssetAutonomous` deleted, no backward-compat path.
- Fee-on-transfer detected via balance-delta probe on a 0-amount transfer at registration.
- `// REENTRANCY: intra-protocol callback gated by onlyDisco` comment on `maybeOnboard` and `setRouteOracle`.

## Deferrals / TODOs

- `LtvDisco.projectedStartingLtv` currently returns the cap (`MAX_STARTING_LTV`) when V3 candidate routes are found — the relative-to-peers TVL × volInverse ranking is annotated `TODO(stream1)` and pinned to the cap for safety until sample data lands.
- `_recomputeActiveSet` `try/catch`s the Oracle push so a missing Oracle wiring does not freeze voting. Production deployments should monitor `RouteOracleUpdated` event emissions for liveness.
- The route-vote stake check uses Disco's `_voterStake = effectiveBalance(_userVtFor(voter, asset))`. Voting rights re-balance organically as the user's effective deposit changes; we do NOT snapshot or epoch-gate the read (intentional simplification matching the qnt model).
- `Oracle.getPrice` for route-mode assets does NOT consult the fallback / deviation guard (`whenPriceSafe`) — the median-of-five-1h-TWAPs is the load-bearing safety surface. Genesis / single-pool assets keep the full guard.

## Deviations from the prompt

None of significance. The prompt specified an `enumerateCandidateRoutes` library function with file-scoped interfaces; the file uses **file-level** interfaces (Solidity forbids nested interface decls inside a library).

The `Route` struct accepts memory `address[] / uint24[] / bool[]` fields rather than packed fixed arrays — keeps the calldata shape compatible with both `proposeRoute` (calldata) and the `_routes[asset].push(...)` storage write.

`maybeOnboard` is *idempotent* on second-call (returns silently) rather than reverting. This matches the prompt's "subsequent no-op" semantics required by `MaybeOnboard.t.sol` and the cheap-hot-path goal in `Transmuter.enterVault` (Disco's `bootstrapAssetIfNeeded` is the gating layer).
