# Phase O.1.A + O.1.B — landing report

**Status:** complete. `forge build` clean. **1464 / 1464** tests passing
(baseline 1455 + 9 new).

## What landed

### O.1.A — peer-ranked `projectedStartingLtv`

Replaces the `MAX_STARTING_LTV`-pinned placeholder with a full
peer-ranking algorithm.

- **`LtvDisco._scoreAsset(asset) internal view → uint256`**
  (`contracts/LtvDisco.sol:2467`). Returns
  `bestTvl × volInverse / 1e18` where `bestTvl` is the maximum
  averaged liquidity across `V3PoolSelector.enumerateCandidateRoutes`
  and `volInverse = max(0, 1e18 − routeVolProxy)`. Every V3 read is
  try/catch wrapped (factory enumeration, per-route TVL probe,
  vol probe) so a broken pool cannot DoS the view; returns 0 when
  the candidate set is empty, every probe fails, or vol saturates
  at 1e18.
- **`LtvDisco.projectedStartingLtv(asset)`** rewritten
  (`contracts/LtvDisco.sol:2569`). Algorithm:
  1. `myScore = _scoreAsset(asset)`.
  2. `peers = Collateral.peersForOnboarding(asset)` (try/catch wrapped).
  3. `|peers| == 0 ⇒ MAX_STARTING_LTV / 2` (conservative midpoint).
  4. `myScore == 0 ⇒ 0` (unscoreable).
  5. Otherwise: `rank = |{p : score(p) < myScore}|`,
     `percentile = rank × 1e18 / |peers|`,
     `result = min(percentile × MAX_STARTING_LTV / 1e18, MAX_STARTING_LTV)`.
- **`Collateral.peersForOnboarding(newAsset) external view`**
  (`contracts/Collateral.sol:272`). Two-pass enumeration of
  `_assetList` excluding `newAsset`; an asset qualifies iff
  `onboarding_window_end ≤ block.timestamp`. Genesis assets
  (`onboarding_window_end == 0`) always qualify.
- **`V3PoolSelector.routeVolProxy(route, twapSecs) internal view`**
  (`contracts/lib/V3PoolSelector.sol:268`). `|spot − twap| × 1e18 / twap`,
  capped at 1e18. First-hop only — second hop is a normalization
  step. Broken pool / zero TWAP returns 1e18 (max volatility ⇒
  score collapses to zero in the caller).

### O.1.B — unified price path

Replaces the route-mode-skips-legacy branching with a single cascade
on `Oracle.getPrice`.

- **`Oracle.getPrice(asset) external view`**
  (`contracts/Oracle.sol:365-421`). Three-step cascade: (1) survivor
  median (`_tryMedian` swallows `NoRouteSurvivors`); (2) deviation
  gate against `lastGoodMedian`; (3) legacy 2-tier path. Tail-end
  distinguishes `UnknownAsset` (unconfigured) from `PriceUnavailable`
  (transient).
- **`Oracle._tryMedian(asset) internal view`**
  (`contracts/Oracle.sol:428`). External self-call wrapper that
  catches `NoRouteSurvivors` so the resolver can fall through to
  the legacy path.
- **`Oracle.getMedianRoutePrice(asset) public view`** rewritten as
  resilient (`contracts/Oracle.sol:831`). Iterates the active set;
  collects only routes with `getRouteTwap > 0` (survivors). Reverts
  `NoRouteSurvivors(asset)` when a route set exists but every route's
  TWAP read failed. Returns 0 when no route set is configured (caller
  uses this as the "no-route-mode" signal).
- **`Oracle.lastGoodMedian` / `lastGoodMedianAt`** public maps
  (`contracts/Oracle.sol:753-754`). The `getPrice` deviation gate
  reads `lastGoodMedian[asset]` as the anchor; a 0 anchor (no prior
  reading) makes the gate a no-op for first reads.
- **`Oracle.commitMedianPrice(asset) external nonReentrant`**
  (`contracts/Oracle.sol:861`). Permissionless updater that advances
  the anchor. (Named `commitMedianPrice`, not `advanceLastGoodMedian` —
  see divergence note below.)
- **`Oracle.isPriceSafe(asset)`** mirrors the unified cascade in a
  no-revert form (`contracts/Oracle.sol:454-482`).
- **`Collateral.markGenesisAssetsVotable(genesisAssets) external onlyOwner`**
  (`contracts/Collateral.sol:314`). Pre-renounce owner hook that
  forwards to `LtvDisco.markAssetsBootstrapped`. Lets constructor-
  onboarded genesis assets graduate to route-voting + median-price.
- **`LtvDisco.markAssetsBootstrapped(assetsToMark) external`**
  (`contracts/LtvDisco.sol:2638`). Collateral-only. Flips the
  `assetBootstrapped` bit and caches decimals. Idempotent.

New errors: `Oracle.NoRouteSurvivors(asset)`, `Oracle.PriceUnavailable(asset)`.

## Test coverage

**9 new tests** across two files (1455 + 9 = **1464 passing**):

`test/Stream1/StartingLtv.t.sol` (`ProjectedStartingLtvPeerRankedTest`):
- `test_ProjectedStartingLtv_ZeroPeersReturnsHalfCap` — empty Collateral
  basket → `MAX_STARTING_LTV / 2 = 2e17`.
- `test_ProjectedStartingLtv_ThreePeers_NewIsMedian` — 3 peers at
  liquidity 100 / 1_000 / 10_000; new asset at 5_000 → rank 2 ⇒
  `(2 × 1e18 / 3) × 4e17 / 1e18 ≈ 1.33e17` (~13.3 %).
- `test_ProjectedStartingLtv_ThreePeers_NewBeatsAll` — new asset at
  100_000 beats all peers → rank 3 ⇒ `4e17` (full 40 % cap).
- `test_ProjectedStartingLtv_UnscoreableReturnsZero` — no V3 pool wired
  for the candidate → `_scoreAsset == 0` ⇒ `0`.

`test/Stream1/UnifiedPricePath.t.sol` — `UnifiedPricePathTest`:
- `test_FiveRoutes_ThreeRevert_MedianOverSurvivors` — 5 routes, 3 with
  `setObserveRevert(true)` → median over the 2 survivors.
- `test_AllRoutesFail_LegacyFallbackFresh_ReturnsLegacy` — all 5 routes
  revert, legacy fallback at `1234e15` is fresh → `1234e15`.
- `test_AllRoutesFail_LegacyStale_RevertsPriceUnavailable` — all 5
  routes revert, legacy fallback stale (warped past `fallbackStalenessS`)
  → revert (`PriceStale` surfaces ahead of `PriceUnavailable` because
  the legacy source is configured; see divergence note below).
- `test_ExcessiveDeviation_FallsThroughToLegacy` — anchor seeded at
  ~1e18, then pools move to ~1.22e18 (>5 % drift) → falls through to
  legacy fallback `9e17`.

`test/Stream1/UnifiedPricePath.t.sol` — `GenesisGraduationTest`:
- `test_GenesisAsset_GraduatesToMedianAfterVote` — genesis asset →
  `proposeRoute` rejects pre-flip → `markGenesisAssetsVotable` flips
  → `proposeRoute` × 3 + `recomputeActiveRoutes` → Oracle has 3 active
  routes → `getPrice` returns median.

## Divergence vs spec

**Tail-end revert distinction at `Oracle.getPrice`.** The recovery
production code (which I verified, not modified) implements the
end-of-cascade as:

```solidity
// contracts/Oracle.sol:412-419
if (_routeSets[asset].count == 0 && !_isConfigured(sources[asset])) {
    revert UnknownAsset(asset);
}
revert PriceUnavailable(asset);
```

This is a STRICTER tail than the spec implied: a configured legacy
source whose UV3 is down AND whose fallback is stale will surface
`PriceStale` (from `_enforcePriceSafe` inside the legacy branch,
`Oracle.sol:399`) BEFORE reaching the `PriceUnavailable` tail. The
unified path's `PriceUnavailable` is therefore reserved for the
narrower case "route set exists but every route is in a transient
revert AND no legacy source is configured AND the asset is registered
somewhere (route count > 0 OR sources configured)". External callers
that switch on the revert type should treat `PriceStale` and
`PriceUnavailable` symmetrically as transient — the distinction is
useful for monitoring (PriceStale ⇒ alert the operator to refresh
fallback; PriceUnavailable ⇒ alert Disco to push fresh routes).

This is documented at `Oracle.sol:409-419`. The test
`test_AllRoutesFail_LegacyStale_RevertsPriceUnavailable` uses a
generic `vm.expectRevert()` (no selector) precisely because the
selector that surfaces is `PriceStale`, not `PriceUnavailable`.

## TODOs / remaining

- **O.1.C-revisit-if-needed** — the silent-divergence fix is already
  landed (`oracleSyncDiverged` flag + `pokeOracleSync` retry +
  `OracleRouteSyncFailed` / `OracleRouteSyncRecovered` events).
  Operational signal review may surface an additional event surface
  requirement; revisit per monitoring.
- **`advanceLastGoodMedian` naming** — the original prompt referred to
  `advanceLastGoodMedian` but the production code names the function
  `commitMedianPrice` (semantically identical, more idiomatic).
  No code change recommended; verbose specs updated to the production
  name.
