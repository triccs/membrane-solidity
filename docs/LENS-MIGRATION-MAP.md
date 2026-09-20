# LENS-MIGRATION-MAP — view-surface classification & lens extraction plan

**Date:** 2026-08-23. **Method:** every `public`/`external` `view`/`pure` function and
every `public` state variable's auto-getter across `contracts/` was classified by
on-chain consumption (grep over production contracts, direct calls AND
interface-mediated calls, each caller verified at the cited line). Off-chain
consumers (the app, indexers) cannot be grepped; anything with no on-chain caller
defaults to OFF-CHAIN-ONLY.

**Why:** views consumed only via `eth_call` are bytecode wasted in a mechanism
contract. Moving them to a stateless lens (pattern:
[FrontendLens.sol](../contracts/lens/FrontendLens.sol)) costs users nothing and
keeps the read surface extensible post-`renounceOwnership`. Mechanism code must
NEVER depend on a lens.

**Verdicts:**
- `ON-CHAIN` — staticcalled by another production contract (or ABI/ERC-mandated). MUST STAY.
- `OFF-CHAIN` — no on-chain caller. Movable to a lens **iff** the move net-shrinks
  (a fat view moving out must not be offset by new minimal getters).
- `TEST-ONLY` — only tests read it. Same treatment as OFF-CHAIN (tests migrate to the lens).
- `KEEP-GETTER` — OFF-CHAIN by callers, but it IS the minimal accessor for
  private/internal state (e.g. a `.length` wrapper, a ring-buffer reader). Removing
  it orphans the state; a lens cannot read another contract's private storage. STAYS.
- `KEEP-SELF` — OFF-CHAIN by external callers, but the same contract's MUTATING code
  calls it (or it exists solely as an `external` self-call for `try/catch`). Logic
  cannot leave; only ~100 B of ABI dispatcher could. STAYS (not worth the churn).

---

## Wave 1 — moves executed in this branch

Every selector below is REMOVED from the core contract's ABI and re-served by a
stateless lens. **App session: migrate these reads to the lens addresses.**

| selector | signature | moved FROM | moved TO | lens replicates via |
|---|---|---|---|---|
| `0x52b1e98d` | `realizedApr(uint256)` | DeploymentVaultBase (all 4 vault variants) | VaultLens.realizedApr(vault,window) | `checkpointHead/checkpointCount/checkpointAt` + `convertToAssets(1e18)` (all public) |
| `0xd1260edd` | `userDeposit(address)` | DeploymentVaultBase (all 4 vault variants) | VaultLens.userDeposit(vault,user) | `balanceOf` + `convertToAssets` |
| `0x24bdd82d` | `pendingProtocolPayment()` | CuratorVault | VaultLens.pendingProtocolPayment(vault) | `totalAssets` − `lastSettledAssets` (public) × `CuratorRegistry.declaredRate` (public) |
| `0x69b0d36d` | `liquidityBands()` | CuratorVault | VaultLens.liquidityBands(vault) | `instantLiquidity()` + per-venue cooling probe over `withdrawQueue` (length getter added, see below) + `totalAssets()` |
| `0x7bef0529` | `pendingUnstake()` | DeploymentVaultUSDe | VaultLens.pendingUnstake(vault) | `coolingAssets/cooldownStartedAt/cooldownDurationSnapshot` (public) + `sUsde.cooldownDuration()` |
| `0x4c854974` | `strandedAssets()` | DeploymentVaultUSDe | VaultLens.strandedAssets(vault) | `sUsde.previewRedeem(sUsde.balanceOf(vault))` |
| `0x45572599` | `saleFloorFor(uint256)` | LqBidderVault | RuleVaultLens.saleFloorFor(vault,tier) | `effectiveTiers()` (public, self-used → stays) + `liqQueue` config |
| `0x87685b96` | `trancheShares()` | LqBidderVault | RuleVaultLens.trancheShares(vault) | `transmuter.userTranches/trancheStates` via public `transmuter/trancheAsset/junior` |
| `0xa5f9392d` | `performance()` | RotationStrategist | RuleVaultLens.performance(strategist) | `inception/inceptionSharePrice/highWaterSharePrice/lastRotate/rotateCount/vault` (all public) + `IERC4626(vault).convertToAssets(1e18)` |

**ABI additions in wave 1** (needed by the lens; tiny):
- `CuratorVault.withdrawQueueLength()` / `supplyQueueLength()` — the queues are
  public arrays with no `.length` accessor; the lens cannot enumerate without them.

**Interface edits in wave 1:** `realizedApr`/`userDeposit` removed from
`IDeploymentVault`; `pendingProtocolPayment` removed from `ICuratorVault`;
`IVenueCooling` (declared in CuratorVault.sol) deleted with its only call site
(`_venuePendingCooling`). Selector-conformance map updated accordingly (no waivers
touched).

**Note on LqBidderVault moves:** every byte removed from LqBidderVault's runtime
counts DOUBLE — LqBidderDeployer embeds `type(LqBidderVault).creationCode`
(RuleVaultFactory.sol), so the deployer shrinks by the same amount again.

**Measured results (runtime bytes, wave 1 executed 2026-08-23):**

| contract | before | after | Δ |
|---|---|---|---|
| DeploymentVaultUSDe | 24,486 | 23,481 | **−1,005** (EIP-170 headroom 90 → 1,095) |
| DeploymentVault4626 | 22,192 | 21,444 | −748 |
| DeploymentVaultAaveV3 | 21,882 | 21,134 | −748 |
| DeploymentVaultYearnV2 | 22,444 | 21,716 | −728 |
| CuratorVault | 15,323 | 14,886 | −437 (net of the two added queue-length getters) |
| CuratorVaultFactory | 18,551 | 18,107 | −444 (embedded CuratorVault initcode) |
| LqBidderVault | 15,887 | 15,563 | −324 |
| LqBidderDeployer | 19,834 | 19,489 | −345 (embedded-initcode double-count) |
| RuleVaultFactory | 19,600 | 19,156 | −444 |
| RotationStrategist | 4,841 | 4,268 | −573 |
| VaultLens (new) | — | 3,727 | lens-side |
| RuleVaultLens (new) | — | 2,370 | lens-side |

Verification: full suite 3,267 passed / 0 failed (124 suites);
selector-conformance PASS; check-sizes green for every contract above.
Still red in check-sizes (other sessions' growth, deliberately NOT masked):
Cdp +1,789 over baseline, CuratorRegistry +485 (W3 redemption-engine
build-out, not lens-fixable — see skip table), LiquidationEngine +157,
LtvDisco +40, UniswapV3SellWallRouter +1,017 (feature growth, not views).

## Wave 1 — evaluated and SKIPPED (no net-positive move)

| contract | finding |
|---|---|
| CuratorRegistry | All OFF-CHAIN views (`aumCap` 479, `bondCurveWad` 489, `rampOf` 496, `realizedRate` 562, `bucketOf` 577) are KEEP-SELF — called by `beginUnbond`/`completeUnbond`/`_refreshAvoidanceRate`/`_recomputeBucket` (mutating). `trailingPayments` 704 and `allVaultsLength` 708 are KEEP-GETTER. The bucket-walk surface (`bucketMembers`, `lowestNonEmptyBucket`, `highestSeenBucket`, `noBucketSentinel`, `avoidanceRate`) is ON-CHAIN (RedemptionEngine.sol:228-235, Cdp.sol:4465). Not red in the current gate. |
| UniswapV3SellWallRouter | `expectedCdtFor` 228 is ON-CHAIN (LqBidderVault.sol:740 via `ISellRouterLite`). Everything else is auto-getters (KEEP-GETTER). Its +1,017 B baseline regression is feature growth, not view bloat. |
| CuratorVaultFactory | `isFactoryVault` 75 is ON-CHAIN (CuratorRegistry.sol:392). `predictCuratorVault` 82 is OFF-CHAIN but marginal (~200-400 B; the CREATE2 initcode it hashes is already embedded for `createCuratorVault`) and test-consumed. |
| RuleVaultFactory / LqBidderDeployer | `allLqBidderVaultsLength` is KEEP-GETTER. `LqBidderDeployer.predict` is OFF-CHAIN but a lens CANNOT replicate it without embedding LqBidderVault's full creation code (which would blow up the lens); the marginal saving over the already-embedded `deploy()` initcode is small. The +5,866 B regression is inherited LqBidderVault growth (see above) plus mechanism logic — not lens-fixable. |
| DeploymentVaultFactory | `isFactoryVault` is ON-CHAIN (UniswapV3SellWallRouter.sol:122). Rest is trivial getters. |
| Oracle | `getPrice`/`isPriceSafe`/`quoteHasExogenousPrice`/`routeMeetsLiquidityFloor` all ON-CHAIN (Cdp, SellWallRouter, LtvDisco). `getRawPrices` 455 is dead (zero callers) — deletion candidate for its owner session, not a lens move. |
| PointsSystem | Redemption surface (`redemptionRates`, `rewardTokens*`, `previewRedeem`, `rewardTokenCount`, `redemptionsPaused`) is slated for DELETION per owner ruling 2026-08-19 — no lens work. Rest is TEST-ONLY getters, no pressure at 7,772 B. |
| RedemptionEngine / SystemDiscounts / CapController / LiquidationEscrow / TwalOracle / Collateral / Debt / UsdcCustody | All movable surface is GETTER/TRIVIAL; contracts are small. Notable ON-CHAIN pins: `RedemptionEngine.servedAsset` (CuratorVault.sol:574), `SystemDiscounts.getDiscountFor` (Cdp.sol:3893,4270), `CapController.getCurrentCap` (Transmuter.sol:1316), `Collateral.currentMaxLTV/peersForOnboarding/isAssetInOnboarding/isValidCollateral/require*Allowed` (Cdp, Transmuter, LtvDisco), `Debt.basket/cdt/positionDebtOutstanding` (Cdp). |

---

## Classification for contracts OWNED BY OTHER SESSIONS (do not edit here)

These tables are the hand-off: each owning session (or a wave 2) can apply them.
Full per-item evidence lives in the session report; the rows below are the
movable/deletable surface plus the pins that must not move.

### Cdp.sol (50,177 B deployed — ~25.6 kB OVER EIP-170)

MUST STAY (on-chain consumed): `getDeployedTo` 3121 (LiquidationEngine:970),
`isUsdcCloneBlacklisted` 3221 (Auction:1008,1075; also self-used),
`quoteFrozenAuction` 3243 (Auction:1011), `position` 3657 (CdpRouter:190),
`positionCollateral` 3728 (LiquidationEngine:1125), `sellWallAbsorb` 3824
(LiquidationEngine:1569); getters `supplyCaps`/`supplyCapIndex`
(DiscoCapVoting:425,427), `assetToken` (CdpRouter:133,223),
`globalVenueBannedUntil` (LiquidationEngine:989), `positionOperator`
(CdpRouter:125,194).

Movable / deletable (all TRIVIAL-SMALL — **total ≈1-2 kB; views cannot save Cdp**):
| item | lines | verdict | note |
|---|---|---|---|
| `totalBorrowedAgainst(bytes32)` | 3653 | OFF-CHAIN, **delete** | 100% redundant with public `totalBorrowedAgainstAsset` getter; `ICdpView` decl (IPhaseD.sol:251) has no caller |
| `fixedRateCapsView()` | 3904 | OFF-CHAIN, **delete** | redundant with public `fixedRateCaps` getter (its own doc says so) |
| `positionDebt(uint256,address)` | 3708 | OFF-CHAIN, **delete** | "Legacy shim"; in `ILiquidationPositionView` but the engine calls `accrueAndReadDebt` instead |
| `positionDebt(uint256)` | 3673 | OFF-CHAIN → lens | needs `_loadMemPosition`; lens rebuilds from `position()` + segments accessors |
| `positionCollateralValue(uint256)` | 3677 | OFF-CHAIN → lens | lens re-prices via `oracle.getPrice` per asset |
| `creditMinted()` | 3329 | KEEP-SELF | self-used at 1686, 3967 |
| `borrowRateDiscount(address)` | 3891 | OFF-CHAIN → lens | lens: `SystemDiscounts.getDiscountFor` |
| `affiliationsLength` 2654, `deployedToLength` 3133, `supplyCapsLength` 3896, `pegRateSegmentsLength/At` 3911/3918, `rateSegmentAt` 3929 | | KEEP-GETTER | minimal accessors for internal `_positions`/arrays |
| dead constants `VENUE_CALL_GAS_LIMIT` 203, `VENUE_LIQ_MIN_RESERVE_GAS` 210 | | delete candidates | zero live refs |

**Next lever for Cdp** (views are ≤2 kB of a 25.6 kB overage): see session report —
library extraction / external-contract split of the liquidation+blacklist arm.

### LtvDisco.sol (48,184 B — ~23.6 kB OVER)

MUST STAY: `queryAverageLTV` 1721 (Collateral:341), `depositBalanceOf` 1756 +
`managedDepositKeysAt/Length` 1775/1779 + `backingDeposits` getter (FrontendLens),
`userDepositKeysAt/Length` 1767/1771 + `pendingUnstakeVt` getter
(DiscoCapVoting:274-283), `_enumerateRoutesForExternal`/`_routeProbe`/
`_routeVolProbe` 2998-3018 (external self-calls for try/catch — NOT lens
candidates), `projectedStartingLtv` 3038 logic (self-used by `_bootstrapAsset`:3191).

Movable / deletable:
| item | lines | verdict |
|---|---|---|
| `comparativeSupply` | 1741 | **delete** — Cdp call sites removed (Cdp.sol:4520-4527 comment); `ILtvDiscoRateView` (IPhaseD.sol:63) callerless |
| `isAllowedQuote` 2377, `activeRouteIndexAt` 2911, `routeAt` 2919, `decimalsOf` 3228 | | **delete** — zero callers anywhere (not even tests) |
| `userBalanceOf` 1750, `voterStakeIn` 2553 | | OFF-CHAIN → lens, needs a `_userVtTotal` minimal getter (net-positive only if both move) |
| `affiliateCountOf/affiliateAt` 2181, `activeRouteCountFor` 2907, `routeCountFor` 2915, `toCanonical/fromCanonical` 3232/3237 | | TEST-ONLY; each needs an internal-state getter — mostly KEEP-GETTER territory, marginal |
| 6 dead `public constant` time-periods | 128-143 | **delete** — `UNSTAKE_COOLDOWN_S`, `UNSTAKE_EXECUTION_WINDOW_S`, `LTV_SWITCHING_PERIOD_S`, `LTV_SWITCHING_EXECUTION_WINDOW_S`, `FEE_CHANGE_PERIOD_S`, `FEE_CHANGE_WINDOW_S` — zero refs; runtime uses `cfg.*` fields |

### Transmuter.sol (45,331 B — ~20.8 kB OVER)

Only 10 view FUNCTIONS exist; 6 are ON-CHAIN (`trancheTotalStaked` 904 ←
Cdp:1088; `acquisitionDepositTotal` 1175 ← Acquisition:757; `lqElected` 2117 ←
LqBidderVault:512,1003; `userStakeCdt` 2130 ← LqProfileRegistry:1123;
`vaultInfoForAcquisition` 3089 ← Acquisition:532) and 4 are KEEP-GETTER length
wrappers (`transmuteHistoryLength`/`volumeHistoryLength`/`rateHistoryLength`/
`affiliatesCount` 3556-3570). `currentUtilizationFeeWad` 1992 is TEST-ONLY and
removable (~100-200 B). ON-CHAIN state getters: `userTranches`, `trancheStates`,
`totalOutstandingHole`, `seniorRefillEscrow`, `pairedAsset`,
`cumulativePairedDeposited`, `cumulativePairedSwappedIn`, `lqRegistry`.
**The 20.8 kB overage is mechanism logic — lens extraction cannot save Transmuter.**

### Auction / LiquidationEngine / LiqQueue / LqProfileRegistry (blacklist session)

MUST STAY: `Auction.feeAuctions` (FrontendLens:448,456);
`LiquidationEngine.lastLiquidationResult` 831 (Cdp:2144) and
`getLastLiquidationTimestampForAsset` 864 (LtvDisco:977); `LiqQueue.getQueue` 1609,
`totalBidSupply` 1659 (LiquidationEngine:1480), `virtualBidOf` 1730
(Transmuter:2124), `collateralToken` getter (LqBidderVault:738,875,930); the whole
LqProfileRegistry leg-book read surface consumed by LiqQueue (`potUsable`,
`legSupply`, `legDepthAt`, `biddingPrincipalOf`, `biddingEscrowTotalOf`, `legBidOf`,
`legBidCount`, `legPending`).

NO LONGER MOVABLE — DELETED (2026-09-20): `LiquidationEngine.statsLength` and
`statAt` were listed as movable below. They are GONE: PROPOSAL D1 deleted them
outright together with the `_stats` ring buffer they read
(`contracts/LiquidationEngine.sol:584`, `:1015`), so there is nothing left to
move and they must not be re-added to a lens. The per-liquidation history they
exposed is now event-only.

Movable (each needs minimal getters for internal state — do the byte math per move):
`LiquidationEngine.isTimerActive` (internal `_timers`), pure `applyFeeCap` +
`immediateThreshold` (zero-getter moves); `LiqQueue.getSlot` 1613 / `getActiveBid` / `getWaitingBid` / `getBidLoc` /
`physicalBidSupply` / `escrowedBidSupply` / `virtualBidSupply` / `pendingCollateral`
/ `getActiveBidLive` (internal `slots`/`queues`/`bidIndex` — one packed-slot getter
serves them all); forwarders `biddingPrincipal` 985 / `biddingEscrowTotal` 990
(zero-getter moves); LqProfileRegistry display views (`beliefOf`, `trueContribOf`,
`getProfile`, `getProfileLeg`, `memberCount`, `memberLivePrincipal`,
`memberProfileId`, `legBidAt`, `legSlotTotal`, `legCountOf`, `slotProfileTotalOf`,
`nativeTotalOf`, `slotRegistryLength`, `activeLegCount`, `seedDepthOf`).
Dead interface decls to prune: `ILqVirtualDepth.seedDepthOf` (LiqQueue.sol:25),
`ILiquidationEscrow.queue()` (LiqQueue.sol:174).

### Oracle (onboarding session) — see skip table above. TwalOracle: fully unwired, TEST-ONLY.

---

**Rules honored:** lens wiring is constructor-immutables/per-call-params only; no
owner setters. Mechanism code never reads a lens. Selector-conformance `targets`
entries added for new lens view-interfaces; waiver list untouched.
