# Spec: Credit Core (Cdp + Debt + LiquidationEngine + LiqQueue)

> Status: VERBOSE spec, draft 1. Sources: `contracts/Cdp.sol`,
> `contracts/lib/CdpInternal.sol`, `contracts/Debt.sol`,
> `contracts/LiquidationEngine.sol`, `contracts/LiqQueue.sol`,
> `contracts/invariants/{Cdp,Debt,LiquidationEngine,LiqQueue}Invariants.sol`,
> `specs/AUTONOMOUS_COLLATERAL.md`, `specs/BAD_DEBT_WATERFALL.md`,
> `audit/PHASE-M-AGGREGATE.md`, `audit/PHASE-N-TRACK-AGGREGATE.md`.
> Rust parity citations point at `/Users/EBmic/membrane-core/contracts/cdp/src/`
> (`rates.rs`, `liquidations.rs`, `positions.rs`, `debt_manager.rs`,
> `contract.rs`, `risk_engine.rs`, `reply.rs`).

---

## 0. Scope and assumptions

### 0.1 Scope

This document specifies the credit-and-liquidation core of the Membrane
CDP protocol as four cooperating organs:

- **`Cdp`** (`contracts/Cdp.sol`, 2056 LoC) — position storage, deposit /
  withdraw / borrow / repay / liquidate entrypoints, the per-position
  rate engine, the 5-step bad-debt waterfall router, oracle and supply
  cap enforcement, basket freeze, and the cross-organ wiring.
- **`Debt`** (`contracts/Debt.sol`, 380 LoC) — global CDT principal
  accumulator, daily borrow-flow quota (Amendment 5), system-level
  interest accrual, revenue drain to RevDist, governance circuit
  breaker, and the bad-debt-burn callback from Auction
  (`burnAgainstBadDebt`).
- **`LiquidationEngine`** (`contracts/LiquidationEngine.sol`, 1309 LoC)
  — orchestrates the 9-step liquidation cascade as a single
  synchronous Solidity call; the Cosmos SubMsg-reply pattern is
  collapsed because EVM is synchronous.
- **`LiqQueue`** (`contracts/LiqQueue.sol`, 1193 LoC) — per-asset
  premium-priority bid auction with Liquity-style scalable product/sum
  payout accounting.

This spec excludes (will be specified in companion docs): Collateral
(asset registry + onboarding), Oracle, SystemDiscounts, Tokenfactory,
LtvDisco, Transmuter (junior/senior tranches), Auction, RevenueDistributor.
Their interfaces appear here only via `IPhaseD.sol` typed boundaries:
`ICdpAuctionShortfallHandler`, `IRevDistReserveAbsorber`,
`ILtvDiscoQueueAuction` (`ILtvDiscoRateView` dropped 2026-07-21 — HP-35),
`ITransmuterJuniorAbsorber`, `ITransmuterSeniorAbsorber`,
`ILiquidationEngine`, `ICdpBadDebtSink`, `ILiqQueueLiquidate`,
`ITransmuterAssignBadDebt`, `IDebtAuctionStarter`,
`ICollateralFeeExtractor`, `ILiquidationPositionView`. As of the STEP 7
auto-handoff (owner ruling 2026-08-27, §3.E), `Cdp.liquidate` also calls
`IBlacklistAuctionStarter.startBlacklistAuction` — declared locally at the
top of `Cdp.sol` (not `IPhaseD.sol`) since it is the single-method Auction
boundary for the PORT-ONLY custody subsystem (`specs/FROZEN_COLLATERAL.md`).

### 0.2 Assumptions and global constants

- Solidity ≥ 0.8.24; `via_ir = true`. Default arithmetic is checked
  (revert on overflow); only `unchecked { … }` blocks may wrap.
- All ratios and per-asset prices are in `DECIMAL_FRACTIONAL = 1e18`
  fixed-point. Rate fields are DECIMAL_FRACTIONAL per year.
- `MembraneConstants` (see `lib/Constants.sol`):
  - `DECIMAL_FRACTIONAL = 1e18`
  - `MAX_LIQ_FEE = 1e17` (10%; `LiquidationEngine` further restricts to
    `MAX_LIQ_FEE_LE` — DELETED 2026-11-09 (Q58): no protocol liquidation fee).
  - `MAX_AFFILIATE_FEE`, `MAX_INTEREST_RATE_BPS` (the hard rate cap
    consumed by the rate engine),
    `MAX_DAILY_BORROW_PCT`, `MAX_LTV_HARD_CAP = 9e17` (90%),
    `DAILY_WINDOW_S = 1 day`, `NO_DELAY_LTV_HARD_CAP = 96e16` (96%,
    `Constants.sol:32`, PORT-ONLY, owner-ruled 2026-09-19).
  - `MAX_LTV_HARD_CAP` is now the DEFAULT per-asset `max_ltv_cap` (a listing
    that registers with cap `0`) and the delayed-class boundary — a listing
    may register a HIGHER immutable cap, up to the absolute ceiling
    `NO_DELAY_LTV_HARD_CAP` (96%), which also makes it no-delay class
    (`Collateral.noDelay`, `04-infrastructure.md` §3.4). `Collateral.currentMaxLTV`
    clamps the Disco-voted LTV to the ASSET's own cap, not the global 90%
    (§3.5). The ghost-invariant libraries (`CdpInvariants`,
    `CollateralInvariants`) bind their local `MAX_LTV_HARD_CAP` alias to
    `NO_DELAY_LTV_HARD_CAP` (the absolute ceiling every asset must satisfy)
    rather than restating the literal, so the safety oracle can never be
    looser than the cap `Collateral`/`Cdp` actually enforce; the tighter
    per-asset bound is enforced by `Collateral.currentMaxLTV` itself.
- `MembraneMath` (`lib/Math.sol`):
  - `mulRatio(a, b, c) := floor(a * b / c)` (OZ `Math.mulDiv` default
    floor). Floor is pro-protocol everywhere.
  - `SECONDS_PER_YEAR` (constant) drives `accrueInterest`.
  - `accrueInterest(amount, rate, elapsed) := mulRatio(amount, rate *
    elapsed, DECIMAL_FRACTIONAL * SECONDS_PER_YEAR)` — proven
    sub-additive over disjoint intervals by
    `specs/lean/MembraneSpec/Arithmetic/InterestAccrual.lean`
    (`accrued_additive`).
  - `liqFeeCap(callerFee, protoFee, repayValue, collateralValue)` — the
    capped (callerFee, protoFee) pair used by both `Cdp` and `LE`;
    proven safe by `specs/lean/MembraneSpec/Arithmetic/LiqFeeCap.lean`
    (`liq_fee_cap_safe`).
- Cross-organ wiring is "settable, default `address(0) == no-op`".
  Bootstrap scenarios (mocks, single-organ fixtures) never DoS the
  capital-handling paths because every cross-organ call is guarded
  by an `address(0)` check before the external send.
- "Position" means a per-user record stored in `Cdp._positions[id]`.
  Position IDs are 1-indexed (`Cdp.currentPositionId` seeded to 1;
  the 0 id is the "create-new" sentinel in `deposit`).
- All structs and storage variables here use Solidity-typical
  conventions: `bytes32` denoms (the Tokenfactory denom is opaque),
  `address` ERC20 token references via `IERC20`, `uint64` for
  per-position timestamps, `uint256` for amounts and rates.
- Pre-existing reentrancy posture: every external state-mutating
  function uses `nonReentrant` from
  `@openzeppelin/contracts/utils/ReentrancyGuard.sol` (Phase N-0
  sweep, `audit/PHASE-N0-REENTRANCY.md`). Three intra-protocol
  callbacks are intentionally *not* `nonReentrant` because the
  bad-debt cascade re-enters them: `Cdp.recordPendingBadDebt`,
  `Debt.recordAccruedInterest`, `Debt.settleRevenue`, `Debt.mintBorrow`,
  `Debt.burnAgainstBadDebt`. Each is tagged with a `// REENTRANCY:
  intra-protocol callback ... would deadlock the cascade` comment.

### 0.3 Notational conventions

- "Position p" refers to `Cdp._positions[positionId]` as a
  `StoredPosition`. `mp(p)` is the memory snapshot
  `_loadMemPosition(p)` (Cdp.sol:1576).
- `totalDebt(p) := sum_i p.rate_segments[i].amount +
  sum_i p.peg_rate_segments[i].amount + p.pending_interest`
  (`CdpInternal.totalPositionDebt`, CdpInternal.sol:237).
- `collateralValue(p) := sum_i prices[i] * p.collateral_assets[i].asset_amount / 1e18`
  (`CdpInternal.collateralValue`, CdpInternal.sol:279).
- `avgMaxLTV(p) := sum_i (assetValue_i / cv) * max_LTV_i`
  (`CdpInternal.avgMaxLTV`, CdpInternal.sol:299).
- `avgMaxBorrowLTV(p) := sum_i (assetValue_i / cv) * max_borrow_LTV_i`
  (`CdpInternal.avgLTV(p, prices, true)`, CdpInternal.sol:311), where
  `max_borrow_LTV = max_LTV − BORROW_LTV_GAP` (3pp).
- `insolvent(p) := (cv > 0 ⇒ totalDebt/cv > avgMaxLTV) ∧
  (cv == 0 ⇒ totalDebt > 0)` (CdpInternal.sol:334) — the LIQUIDATION line.
- `borrowInsolvent(p) := (cv > 0 ⇒ totalDebt/cv > avgMaxBorrowLTV) ∧
  (cv == 0 ⇒ totalDebt > 0)` (`CdpInternal.insolvent(p, prices, true)`,
  CdpInternal.sol:345) — the BORROW line. Gates `increaseDebt` and `withdraw`
  (Q41-W1, owner ruling 2026-09-20; Rust `insolvency_check(.., max_borrow =
  true)`, `positions.rs:498-507, 1700-1708` on new-age-cdp). `liquidate` keeps
  `insolvent`.

---

## 1. State variables (per contract)

### 1.1 `Cdp`

#### Constants (CDP.sol:88-99)

| Name | Type | Value | Meaning |
|---|---|---|---|
| `MAX_POSITIONS_AMOUNT` | `uint256` | `9` | Per-user position cap (cdp.qnt:35). |
| `AFFILIATE_LIMIT_PER_POS` | `uint256` | `3` | Per-position affiliate cap (cdp.qnt:36). |
| `BAD_DEBT_CALLER_FEE` | `uint256` | `1e16` | 1% caller-fee multiplier (cdp.qnt:37). |
| `POST_FREEZE_LIQUIDATION_GRACE_S` | `uint256` | `1 hours` | Post-unfreeze liquidation grace (`liquidations.rs:73-82`). |
| `MAX_DEPLOYMENT_VENUES_PER_POSITION` | `uint8` | `3` | REMEDIATION (Stream 4 / DV-1). Per-position cap on `deployedTo[]` so the LE step-1.5 venue-recall scan is O(constant). |
| `VENUE_VIEW_GAS_LIMIT` | `uint32` | `150_000` | REMEDIATION (Stream 4 / DV-5). Gas budget for `IDeployableVenue.retrievableCdt`. |
| `VENUE_CALL_GAS_LIMIT` | `uint32` | `1_200_000` | REMEDIATION (Stream 4 / DV-5). Gas budget for the bounded ten-leaf CuratorVault `IDeployableVenue.repayUserDebt` path. |
| `VENUE_LIQ_MIN_RESERVE_GAS` | `uint32` | `300_000` | REMEDIATION (Stream 4 / DV-5). Minimum gas reserve before each venue call so the remainder of the cascade has headroom. |
| `VENUE_BAN_DURATION` | `uint32` | `12 hours` | REMEDIATION (Stream 4 / DV-2). Operational venue-address cooldown after a failed liquidation recall; it retains the existing binding, recall pointer, and carry coverage. |

PORT-ONLY custody-floor constant (grafted from `feat/custody-phase-b`, owner
ruling 2026-08-27; see KNOWN-BY-DESIGN "Custody value floor + clone
recycling" and `specs/FROZEN_COLLATERAL.md`): read from
`MembraneDeploymentDefaults`, not `Cdp.sol`, so it is not in the table above.
`CUSTODY_VALUE_FLOOR = 5e18` (`contracts/lib/DeploymentDefaults.sol:81`) —
same 1e18-scaled-USD credit-value units as `DEBT_MINIMUM = 100e18`
(`DeploymentDefaults.sol:51`), and deliberately far below it so any
BORROWING position is always custody-isolated. Consumed only by
`Cdp._reconcileCustody` (§2.A.1/§2.A.2/§2.A.6, §3.G). No Rust analogue.

#### Mutable storage

| Name | Type | Initial | Meaning / mutators |
|---|---|---|---|
| `freezeTimer` | `FreezeTimer{startTime,endTime}` | `(0,0)` | Cdp.sol. Stamped by the per-asset bad-debt freeze path; `liquidate` consults `endTime + 1 hour` as the post-unfreeze grace gate. REMEDIATION (Stream 3.D revert): the persistent `basketFrozenAutonomous` flag + `triggerAutonomousFreeze` / `tryClearBasketFreeze` / `_tryAutonomousFreezeFromInvariantBreach` paths are deleted. Invariant breaches now revert the current transaction directly via `_assertCollateralRateAlignment`; nothing persists. The `notFrozen` modifier remains as a no-op annotation on the gated externals. |
| `creditMinted()` | `uint256` (view) | — | REMEDIATION (T3, owner ruling 2026-07-16): NO LONGER a stored field. A view = `Debt.positionDebtOutstanding()` = `Debt.basket.cdt_minted − genesisCdtMinted`, i.e. POSITION-ONLY outstanding (== Rust `total_all_debt()`, == the old field's `Σborrow − Σretire`). `Debt.basket.cdt_minted` is the sole writer; the borrow-time double-write and the repay-decrement bug are eliminated. Same selector as the old public getter. |
| `pendingBadDebt` | `uint256` | `0` | Cdp.sol:163. Accumulator for residual unabsorbed bad debt. Incremented and immediately drained inside `recordPendingBadDebt`. |
| `badDebtRecoveryDue` | `mapping(uint256 ⇒ uint256)` | empty | Position-level cap on principal recovery owed after terminal bad debt was socialized while that position retained measured CuratorVault principal. Each exact collateral-denom sink chunk accumulates on the one position; the mapping is not copied into individual vaults and is not deducted from global vault NAV. Recovery settlement is a later implementation slice. |
| `_recalledDebtThisLiq` | `uint256` (private) | `0` | REMEDIATION (T3 venue-recall double-retire): per-`liquidate` accumulator of CDT recalled via the engine's Step-1.5 `applyVenueRecall`. Reset before the engine call; accumulated in `applyVenueRecall`; netted out of the partial-settlement `rRepaid` so the recalled principal is retired exactly once. `nonReentrant` guards against cross-liquidation contamination. |
| `totalBorrowedAgainstAsset` | `mapping(bytes32 ⇒ uint256)` | empty | Cdp.sol:167. Drives §3 borrow cap. Incremented in `increaseDebt`; decremented in `repay`, `closePosition`, `liquidate` post-cascade. |
| `supplyCaps` | `SupplyCap[]` | empty | Cdp.sol:171. One entry per asset (denom, cap, current, debt_total). `current`/`debt_total` accumulate RAW native units; an absolute `cap` (> 1e18) is CANONICAL 18-dec units (2026-08-14 decimals fix). |
| `supplyCapIndex` | `mapping(bytes32 ⇒ uint256)` | empty | 1-based index; 0 == absent. |
| `assetDecimals` | `mapping(bytes32 ⇒ uint8)` | empty | Per-denom native ERC20 decimals, captured in `setAssetToken` via duck-typed `IERC20DecimalsMin.decimals()` try/catch (default 18). `0` = never captured ⇒ treated as 18. Consumed only by `_enforceSupplyCap` / `_canonicalCapUnits` (PORT-ONLY: Cosmos denoms are uniform-decimal). |
| `currentPositionId` | `uint256` | `1` (constructor) | Cdp.sol:175. Post-increment counter. |
| `userPositionIds` | `mapping(address ⇒ uint256[])` | empty | Cdp.sol:178. Per-user position id list. |
| `_positions` | `mapping(uint256 ⇒ StoredPosition)` | empty | Cdp.sol:202. Position storage. |
| `_affiliations` | `mapping(uint256 ⇒ AffiliateData[])` | empty | Cdp.sol:205, struct at :246-251 (`affiliate`, `fee`, `label`, `timeAffiliated`). Per-position affiliate list; PAID + POINTED per interest-forward (owner ruling 2026-08-20 — see §2.A.4/§2.A.8), not dead bookkeeping. |
| ~~`repayPropagation`~~ | ~~`LiquidationPropagation`~~ | — | **REMOVED by PROPOSAL D2** (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`). It was a WRITE-ONLY snapshot: set at the top of `liquidate` and cleared at the end, 5 storage slots per liquidation, and no contract, lens, script or test ever read the auto-getter. The public getter `repayPropagation()` therefore disappears from the ABI (the membrane-app ABI file lists it, with no functional use). The cascade is synchronous on EVM (Translation Rule 4), so `active` was never observable as `true` from outside the call frame; the target owner / position id / caller are already carried by the `liquidationEngine.liquidate(positionId, positionOwner, msg.sender)` arguments and the `PositionLiquidated` event. **PORT DIVERGENCE (ruling landed 2026-09-20; two-repo Quint follow-up open):** `cdp.qnt:144-156` still models `liquidation_propagation`. |
| `collateralRateAssurance` | `mapping(bytes32 ⇒ uint256)` | empty | Cdp.sol:213. Per-asset accounting used by rate-assurance invariants. |
| `affiliateFeeMax` | `uint256` | constructor | Cdp.sol:217. ≤ `MAX_AFFILIATE_FEE`. |
| ~~`liqFee`~~ | — | — | DELETED 2026-11-09 (Q58, owner: no protocol liquidation fee). Invariant mirror fed `liq_fee = 0`. |
| `liquidationStatLimit` | `uint256` | constructor | Cdp.sol:223. Ring-buffer cap. |
| `liquidationStatsLength` | `uint256` | `0` | Cdp.sol:227. Ring-buffered counter (Parity M-9). |
| `debtMinimum` | `uint256` | constructor | Cdp.sol:230. Minimum non-zero per-position debt. |
| `collateral` | `Collateral` | constructor | Cdp.sol:236. Source of `currentMaxLTV(denom)` and onboarding-window gates. |
| `debtContract` | `Debt` | constructor | Cdp.sol:237. Sole CDT minter; consumed via `mintBorrow`, `recordAccruedInterest`, `settleRevenue`, `decreaseOutstanding`, `basket()`. |
| `systemDiscounts` | `SystemDiscounts` | constructor | Cdp.sol:238. Per-user discount curve. |
| `revenueDistributor` | `IRevDistReserveAbsorber` | `address(0)` | Cdp.sol:239. Reserve absorber (waterfall §1). |
| `ltvDisco` | `ILtvDiscoQueueAuction` | `address(0)` | Cdp.sol:240. Auction queue (waterfall §2). |
| `transmuterJunior` | `ITransmuterJuniorAbsorber` | `address(0)` | Cdp.sol:241. Junior tranche (§3). |
| `transmuterSenior` | `ITransmuterSeniorAbsorber` | `address(0)` | Cdp.sol:242. Senior tranche (§4) + haircut claim (§5). |
| `liquidationEngine` | `ILiquidationEngine` | `address(0)` | Cdp.sol:243. The 9-step orchestrator. |
| `auctionContract` | `address` | `address(0)` | Cdp.sol:244. Auctioneer; only `handleAuctionShortfall` caller. |
| `oracle` | `IOracleMin` | constructor | Cdp.sol:252. Trusted price feed. |
| `assetToken` | `mapping(bytes32 ⇒ IERC20)` | empty | Cdp.sol:259. Per-denom ERC20. |
| `denomOfSegment` | `mapping(bytes32 ⇒ bytes32)` | empty | Cdp.sol:479 (2026-09-17; re-keyed by SEGMENT 2026-09-19). Reverse of `assetToken`, keyed by `segmentKey(token, ltvCap)` (Cdp.sol:1093-1095) — the ONE denom listed for that `(token, ltvCap)` pair. Written only by `setAssetToken`: for every wired denom `d`, `denomOfSegment[segmentOf(d)]==d` (Cdp.sol:1122-1124) — the injectivity guard behind `TokenAlreadyWired`. `ltvCap` is read TOLERANT via `_ltvCapOf` (Cdp.sol:1126-1136, staticcall `collateral.ltvCap(bytes32)`, folds to 0 on revert/no-code/unregistered denom). |
| `firstDenomOfToken` | `mapping(address ⇒ bytes32)` | empty | Cdp.sol:489 (2026-09-19). The FIRST denom ever wired for a token, set once on that token's first wire and never cleared or overwritten. Read only by `setAssetToken` and gates the AUTONOMOUS caller (`msg.sender==ltvDisco`) alone: if already non-zero, the call reverts `AutonomousSegmentNotAllowed(token, existingDenom)` (Cdp.sol:817, checked Cdp.sol:1089-1092) BEFORE the segment check — BA-7 may list a token only while it has NO segment at all; adding a segment to an already-listed token is OWNER-only (or, once built, a Disco cap vote; see `specs/AUTONOMOUS_COLLATERAL.md` §12.1). |
| `ratesConfig` | `CdpInternal.RatesConfig` | constructor | Cdp.sol:263. Rate engine config: `baseInterestRate`, `maxAdaptiveRate`, `minAdaptiveRate`, `adjustmentSpeed`. (`cpcMultiplier` / `cpcMarginOfError` removed 2026-07-21; `acquisitionBumpRate` removed 2026-07-21 — HP-22.) |
| `avoidanceRateSource` | `address` | `address(0)` | Cdp.sol. SET-ONCE seam feeding the adaptive-rate destination (avoidance rate, HP-35). Unwired ⇒ destination falls back to `baseInterestRate`. |
| `currentAdaptiveRate` | `uint256` | `0` | [changed 2026-11-13 — Q85 / R58] The ONE smoothed floating borrow rate (WAD/yr), written by `_refreshAdaptiveRate` at the start of every accrual. Was `mapping(bytes32 ⇒ uint256)` (one entry per collateral asset; every entry read the same destination). Every floating position pays this rate from one refresh until the next. |
| `rateIndex` | `uint192` | `0` | [new 2026-11-13 — Q85 / R58] Cumulative floating-rate index `∫ currentAdaptiveRate dt` in (annual-rate WAD × seconds). `_refreshAdaptiveRate` adds `old rate × elapsed` BEFORE it moves the rate. Monotone, no division. Packed with `rateLastAccruedAt`. |
| `adaptiveRateAnchored` | `bool` | `false` | [changed 2026-11-13] Q58-B launch latch, one value (was per asset). |
| `fixedRateModule` | `address` | `address(0)` | [new 2026-11-13 — Q85, PORT-ONLY] SET-ONCE fixed-rate (floor-loan) module: sole caller of `increaseDebtFixed` / `convertFixedToVariable`, receiver of the fixed-over-floating interest excess. Zero ⇒ both mutators revert. |
| `_fixedRateGap` | `mapping(uint256 ⇒ FixedRateGap{uint128 fixedAccrued, uint128 floatingAccrued, uint128 excessPaid})` | empty | [new 2026-11-13 — Q85] Per-position cumulative fixed-versus-floating ledger. Read through `fixedRateGapOf`. |
| `creditPriceSnapshot` | `uint256` | `1e18` (constructor) | Cdp.sol:286. Governance fallback for CPC controller. |
| `cpcTargetCreditPrice` | `uint256` | `1e18` (constructor) | Cdp.sol:289. CPC peg target. |
| `cdtDenom` | `bytes32` | `0` | Cdp.sol:296. Key under which CDT price is registered in `oracle`. NOT a constructor param and NOT set by `initialize` — `setCdtDenom` is the only writer and MUST be called post-deploy, or the credit price silently pins to the peg (§7.5.2, D7). Deploy-gated by `DeployFullSystem._assertConformance`. |
| `rateLastAccruedAt` | `uint64` | `0` | [changed 2026-11-13 — Q85 / R58] The ONE rate clock: last `_refreshAdaptiveRate` timestamp (was per asset). |
| `globalVenueBannedUntil` | `mapping(address ⇒ uint64)` | empty | REMEDIATION (Stream 4 / DV-2). Venue-address cooldown stamped to `now + 12 hours` by `markVenueLiquidationFailed`. LiquidationEngine skips active bans; allocator binding rejects new/increased allocation. Existing pointer, binding, and measured coverage remain. |
| `venueCoverageClaimedBy` | `mapping(address ⇒ mapping(address ⇒ uint256))` | empty | Per-owner/per-vault single-position binding. Written only by allocator-authenticated `bindCuratorAllocation`; released only by `syncCuratorPrincipal` when allocator principal reaches zero. Recall failure retains it. |
| `_trancheViewExternal` | `address` | `0` | Cdp.sol:558. Optional external view for §3 borrow cap; unused in current tests. |
| `_lentIntoTrancheStore` | `mapping(bytes32 ⇒ uint256)` | empty | Cdp.sol:559. Stub for `lent_into_tranche(asset)`. |

#### Per-position storage (`StoredPosition`, Cdp.sol:182-200)

| Field | Type | Meaning |
|---|---|---|
| `position_id` | `uint256` | Stable id. |
| `owner` | `address` | Position owner. |
| `collateral_assets` | `CdpInternal.CAsset[]` | Per-position collateral entries (denom, amount, max_LTV, max_borrow_LTV, …). |
| `rate_segments` | `CdpInternal.RateSegment[]` | [changed 2026-11-13 — Q85 / R58] Regular-pool principal. `RateSegment = {amount, fixedRate}`. At most ONE floating segment (`fixedRate == 0`, accrues from `rateIndex`) plus one segment per distinct fixed rate (Q85 hook). Bounded by `MAX_RATE_SEGMENTS_PER_POSITION = 64`. |
| `peg_rate_segments` | `CdpInternal.RateSegment[]` | Peg-pool principal (§7.8). At most one floating segment; never a fixed segment. |
| `pending_interest` | `uint256` | Discounted interest, accrued but not yet repaid. |
| `total_interest_accrued` | `uint256` | Lifetime accumulator. |
| `exists` | `bool` | Flipped to `false` by `liquidate` post-cascade (B-1 fix) so replay liquidations revert. |
| `borrowAsset` | `bytes32` | The single asset borrowed against (Class A; M-7). |
| `lastAccrued` | `uint64` | Last `_accruePosition` stamp. |
| `rateIndexAtLastAccrual` | `uint192` | [new 2026-11-13 — Q85 / R58] `rateIndex` at the last accrual (also written on the no-debt branch, so new debt is never charged for earlier time). Packs with `lastAccrued`. |
| `deployedTo` | `DeploymentVenue[]` | Bounded list (max 3) of allocator-authenticated CuratorVault recall pointers. Inserted/refreshed by allocator callbacks; final principal burn removes the pointer. `deployedAmount` is telemetry synchronized to allocator principal. A 12-hour recall ban retains the pointer. |
| `coveredAtLastAccrual` | `uint256` | Cdp.sol:382. Carry-spine (CS-1, PORT-ONLY N4). Coverage (CDT-value of deployed principal in canonical venues) observed at the LAST accrual boundary. `_accruePosition` STEP 1b charges the uncovered fraction against `min(coverage now, this snapshot)`, so a deposit made mid-window can never retro-zero-rate the elapsed undeployed time (anti-retro-gaming clamp; errors land on the charge side). |

Participates in invariants: `inv_credit_minted_nonneg`,
`inv_pending_bad_debt_nonneg`, `inv_supply_caps_respected`,
`inv_max_ltv_capped`, `inv_liq_fee_capped`,
`inv_liquidation_stats_capped`, `inv_owner_governance_distinct`,
`inv_no_unilateral_capital_loss_path_CDP` (composite).

### 1.2 `Debt`

| Field | Type | Initial | Meaning |
|---|---|---|---|
| `basket.cdt_minted` | `uint256` | constructor | Debt.sol:31. Outstanding CDT principal (system-wide, genesis-inclusive) — the SOLE debt counter (T3). Incremented ONLY in `mintBorrow`; decremented ONLY in `decreaseOutstanding` (the `onlyCdp` retirement entrypoint). `burnAgainstBadDebt` NO LONGER decrements it (retire-at-absorption ruling — see BAD_DEBT_WATERFALL §2.5). |
| `genesisCdtMinted` | `uint256` (immutable) | `initial.cdt_minted` | REMEDIATION (T3): deploy-time `cdt_minted` baseline not backed by any live position (migration/seed). Netted out by `positionDebtOutstanding()` so the differential `credit_minted` view stays POSITION-ONLY / Rust-parity-correct. Production seeds `0`. |
| `basket.pending_revenue` | `uint256` | constructor | Debt.sol:32. Booked per-position interest (`== Σ pending_interest`), added by `recordAccruedInterest`, drawn down by `settleRevenue`. |
| `basket.debt_cap` | `uint256` | constructor | Governance ceiling on `cdt_minted`. |
| `basket.base_interest_rate` | `uint256` | constructor | DECIMAL_FRACTIONAL/yr; ≤ MAX_INTEREST_RATE_BPS. |
| `basket.last_accrued` | `uint64` | `0` | Last `recordAccruedInterest` stamp. |
| `basket.circuit_breaker` | `bool` | `false` | Governance trip; blocks `mintBorrow`. |
| `borrowWindow.window_start` | `uint64` | `block.timestamp` | Start of the 24h flow window. |
| `borrowWindow.minted_at_window_start` | `uint256` | `initial.cdt_minted` | Snapshot at window roll. |
| `borrowWindow.minted_in_window` | `uint256` | `0` | R92 (2026-11-19): NET growth of `cdt_minted` since the roll, as of the last mint. It was the gross sum of mints. Live value: `windowNetMinted()`. |
| `borrow_limit_pct` | `uint256` | constructor | ≤ `MAX_DAILY_BORROW_PCT`. |
| `cdpContract` | `address` (immutable) | constructor | Sole authorised caller of state-mutating entrypoints. |
| `cdt` | `IERC20` (immutable) | constructor | The CDT ERC20 token. |
| `revenueDistributor` | `address` | `0` | Set via `setRevenueDistributor`. Receives drained CDT. |
| `auctionContract` | `address` | `0` | Set via `setAuction`. Sole caller of `burnAgainstBadDebt`. |

Participates in invariants: `inv_debt_under_cap`,
`inv_interest_rate_capped`, `inv_borrow_limit_pct_capped`,
`inv_minted_in_window_under_quota`, `inv_window_wellformed`,
`inv_no_unilateral_capital_loss_path_DBT` (composite).

### 1.3 `LiquidationEngine`

Constants: `DEFAULT_LIQUIDATION_DELAY_S = 28800` (LiquidationEngine.sol:248),
`MAX_LIQ_FEE_LE = 5e16` (l.256,
stricter than the protocol-wide cap), `ONE_PERCENT_RAW = 1e16` (l.259),
`MAX_SELL_WALL_SPREAD = 9e17` (l.262).

PORT-ONLY caller-fee-ramp + gas constants (liquidation fee + modes rework,
owner rulings 2026-08-12..14; see KNOWN-BY-DESIGN "Liquidation fee + modes
rework"): `FEE_RAMP_CAP = 2e17` (LiquidationEngine.sol:352, hard cap on the
caller rate), `STIPEND_REF_VALUE = 20e18` (l.359, credit-value gas stipend at
the reference basefee), `STIPEND_REF_BASEFEE = 5 gwei` (l.360),
`CHUNK_GAS_MULT = 50` (l.366, gas-indexed chunk-floor multiplier). None have a
Rust analogue.

| Field | Type | Initial | Meaning |
|---|---|---|---|
| `liqQueue` | `ILiqQueueLiquidate` | `0` | Settable; default no-op.  **PROPOSAL D14** (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`): the backing store now shares this slot with `_residualDustValue` (`uint96`). |
| `debtAuction` | `IDebtAuctionStarter` | `0` | Optional MBRN-sale starter. |
| `badDebtSink` | `ICdpBadDebtSink` | `0` | CDP's `recordPendingBadDebt`. |
| `transmuterAssign` | `ITransmuterAssignBadDebt` | `0` | Legacy direct-slash hook. |
| `positionView` | `ILiquidationPositionView` | `0` | Settable; supplies position data each call.  **PROPOSAL D14** (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`): shares this slot with `_liqDebtMinimum` (`uint96`). |
| `collateralToken` | `mapping(bytes32 ⇒ IERC20)` | empty | Per-asset ERC20. Create-once via `setCollateralToken` (`CollateralTokenAlreadyWired`, AAW-R3). |
| `ltvDiscoContract` | `address` | `0` | PORT-ONLY (autonomous adapter-wiring, AAW-R3; `LiquidationEngine.sol:412`). The wired LtvDisco identity — the ONLY non-owner allowed to `setCollateralToken` (STEP BA-7 self-wire). Owner-set via `setLtvDiscoContract` (`onlyOwner`, launch-window only — dies at renounce). See `specs/AUTONOMOUS_COLLATERAL.md` §12. |
| `feeExtractor` | `ICollateralFeeExtractor` | `0` | LE-D-01: pulls fee tokens from lockbox. |
| ~~`protocolFeeRecipient`~~ | — | — | DELETED 2026-11-09 (Q58); `initialize` lost the argument. |
| ~~`liqFee`~~ | — | — | DELETED 2026-11-09 (Q58); constructor is `(owner, governance, liquidationDelay, creditDenom)`. |
| `liqDebtMinimum` | `uint256` | `DEBT_MINIMUM = 100e18` | F1: engine mirror of `Cdp.debtMinimum` (credit-value units) flooring the partial repay target in `_getRepayQuantities`. 0 = no floor. Constructor seeds `MembraneDeploymentDefaults.DEBT_MINIMUM = 100e18` (LiquidationEngine.sol:574, unchanged for test compatibility); `DeployFullSystem` overrides to `2000e18` post-deploy (`setLiqDebtMinimum`, script:347). The effective chunk floor is `max(liqDebtMinimum, CHUNK_GAS_MULT × gasStipend)` (see `_getRepayQuantities`). PORT-ONLY gas-indexing (rulings 2026-08-12..14). `setLiqDebtMinimum`.  **PROPOSAL D14** (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`): stored as `uint96 _liqDebtMinimum` packed beside `positionView`, behind an ABI-identical `liqDebtMinimum()` getter. `setLiqDebtMinimum` gains a NEW upper bound at `type(uint96).max` (~7.9e28) and reverts `ConfigValueAboveCap(value, cap)` above it — before D14 the setter accepted any `uint256`. |
| `residualDustValue` | `uint256` | `0` | F1: post-cascade dust threshold; a position whose remaining collateral value ≤ this is treated as fully liquidated (closed + uncovered debt → bad debt). Wires LE-D-12's "$1 residual". `setResidualDustValue`.  **PROPOSAL D14** (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`): stored as `uint96 _residualDustValue` packed beside `liqQueue`, behind an ABI-identical `residualDustValue()` getter. `setResidualDustValue` gains the same NEW `type(uint96).max` bound and `ConfigValueAboveCap` revert. |
| `_lastResult` | `LiquidationResult` | empty | F1: per-call settlement result (remaining per-asset collateral, `debtRepaid`, `fullyLiquidated`, `valid`) read by CDP after `liquidate()` returns via `lastLiquidationResult()`. `valid=false` on early-exit.  **PROPOSAL D3** (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`): the struct is gone; the record lives in EIP-1153 TRANSIENT storage as `_lrPositionId / _lrOwner / _lrDebtRepaid / _lrFullyLiquidated / _lrValid / _lrTimerOnly / _lrRemLen` plus the two element arrays at the keccak-derived bases `_LR_DENOM_BASE` / `_LR_AMOUNT_BASE`. `lastLiquidationResult()`'s 8-tuple signature and its in-transaction values are UNCHANGED, and the CDP readback (`Cdp.sol:2122`, same transaction) is unaffected. Observable change: read in a LATER transaction the getter now returns the empty tuple (`valid == false`) instead of the last liquidation's record. Removing the 6 persistent slots shifts every engine storage variable declared after it down by six (`liqQueue` 10→4 … `lastLiquidationTimestampForAsset` 23→17); no proxy or upgrade path exists. |
| `creditDenom` | `bytes32` | constructor | CDT denom; `bytes32(0)` is the "default `\"cdt\"`" sentinel. |
| `liquidationDelay` | `uint256` | constructor | Per-position delay-window seconds; > 0.  **PROPOSAL D14** (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`): stored as `uint64 _liquidationDelay` packed beside `cdtToken` (it was packed beside `protocolFeeRecipient` until Q58 deleted that field; Q89 merge 2026-11-15), behind an ABI-identical `liquidationDelay()` getter. BOTH write paths — the constructor and `_applyConfigChange("le.liquidation_delay")` — gain a NEW upper bound at `type(uint64).max` (~5.8e11 years) on top of the existing `> 0` floor, reverting `ConfigValueAboveCap`. Packing removes 3 cold config SLOADs per liquidation (measured below). |
| `_timers` | `mapping(bytes32 ⇒ LiquidationTimer)` | empty | Key = `keccak256(owner, positionId)`. Tracks Step-2 delay-window timer. |
| `_instantMode` | `mapping(bytes32 ⇒ bool)` | empty | PORT-ONLY (liquidation fee + modes rework, rulings 2026-08-12..14). Key = `_timerKey(owner, positionId)`. Per-position instant-liquidation opt-out: when set, Step 2 uses `threshold = avgMaxLtv` (no delay window, no timer ever arms) and the caller-fee ramp references `avgMaxLtv`. Set only by the position owner via `setInstantLiquidationMode(positionId, bool)` (self-keyed to `msg.sender`, LiquidationEngine.sol:675-686), which reverts `ModeChangeWhileAtRisk` while a timer is armed or `currentLtv > avgMaxLtv`. Read via `instantLiquidationMode(owner, positionId)`. No Cdp surface change, no Rust analogue. **Owner-ruled 2026-09-17 (PORT-ONLY, SCI-A3), cap model 2026-09-19:** Step 2's actual instant-mode flag is now `p.instantMode = _instantMode[key] \|\| (address(v) != address(0) && p.avgMaxThresholdToDelay == 0)` (`LiquidationEngine.sol:1358`, logic UNCHANGED by the 09-19 edit) — a no-delay-only position (every asset whose immutable `max_ltv_cap` is above the 90% default registers with `max_threshold_to_delay == 0`, and `Collateral.requireSameCollateralClass` forbids mixing it with delayed collateral, so the value-weighted average is exactly 0, never a blend) rides this SAME branch without ever touching `_instantMode` storage. `instantLiquidationMode(owner, positionId)` still reports only the borrower opt-in flag — it does NOT reflect a zero-window-derived instant mode; callers who need "is this position in instant mode right now" must derive it from `avgMaxThresholdToDelay == 0 \|\| instantLiquidationMode(...)`, not the view alone. |
**PROPOSAL D1 (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`).** The engine's liquidation-stat RING BUFFER is
removed: `_stats` (`LiquidationEvent[]`, qnt:110 `liquidation_stats`),
`_statsHead` (qnt:39), the `LIQUIDATION_STATS_CAP = 500` bound and the
`statsLength()` / `statAt(uint256)` views are all gone, together with the
`StatOutOfBounds(uint256,uint256)` error that only `statAt` threw. Nothing
on-chain read any of them (`contracts/`, `contracts/lens/`, `script/` sweep
clean); `_appendStat` still emits `StatsAppended(positionId, owner, outcome,
debtRepaid)` with the identical arguments at the identical point in the
cascade, so history lives in logs and is now UNBOUNDED rather than capped at
500. `LiquidationEvent.blockTime` and `.timerStartedAt` are not part of the
event and are therefore no longer observable on-chain (the log's own block
timestamp replaces the former). Measured: −96,556 gas per steady liquidation
while the ring is below cap (≈−26,000 once it would have wrapped),
LiquidationEngine 22,251 → 21,538 B.
**PORT DIVERGENCE (ruling landed 2026-09-20; two-repo Quint follow-up open):** `specs/quint` still models
`liquidation_stats` (qnt:110) and `inv_stats_capped` (qnt:805); the Quint
model must drop the ring if this proposal is accepted. On the Solidity side the
lifted predicate is already gone — `LiquidationEngineInvariants.inv_stats_capped`
and `Config.stats_cap` were deleted with the ring, because the only thing left
that could feed them was a literal written by a test.
`Cdp.liquidationStatsLength` / `liquidationStatLimit` are a SEPARATE counter
and are untouched, as is `lastLiquidationTimestampForAsset` (read on-chain by
`LtvDisco.completeUnstake`).

Participates in invariants: `inv_only_one_in_flight`,
`inv_outcome_well_formed`, `inv_timer_window_wellformed`,
`inv_liq_fee_capped`,
`inv_liquidation_delay_positive`, `inv_owner_governance_distinct`,
`inv_fee_cap_safety`, `inv_chain_complete_structural`,
`inv_no_unilateral_capital_loss_path_LE`.

### 1.4 `LiqQueue`

Constants: `MIN_PREMIUM = 1`, `MAX_PREMIUM = 59` (slot index; 50 %), `FINE_SLOTS = 10`,
`MIN_BID_THRESHOLD = 1_000_000`, `MAX_BID_THRESHOLD = 10_000_000`.
Q68 (2026-11-12, PORT-ONLY): `WALK_WORK_BUDGET = 5700`, `W_SLOT = 90`, `W_BID = 50`, `DRAIN_MAX = 8`,
`PROMOTE_MAX = 2`.

**Q68 — premium grid, bitmap, work cap, and the H6 price (2026-11-12).**

- **Grid.** Every "premium" argument, field and event value is a SLOT INDEX. `premiumOf(slot)` (pure, WAD):
  slots 0..9 are 0, 10, .. 90 bp; slot `10 + k` is `(1 + k)` %. 30 % is slot 39. `PremiumSlot.liqPremium` is
  written from `premiumOf` in `addQueue` / `updateQueue`.
- **Bitmap.** `slotMask: mapping(bytes32 ⇒ uint256)` (public). Bit `p` is set while slot `p` holds a bid record
  (active or waiting). Set in `submitBid`. Cleared by `_syncSlotBit` when the last record leaves (`retractBid`,
  a full drain, any walk that finds the slot empty). The promotion loop, `_totalBidSupply`, `_reach` and the
  `liquidate` walk visit set bits only, lowest first. The registry keeps `legMask` the same way for leg bids.
- **Work cap (R55).** `_slotPlan(slot)` gives the escrowed depth a slot offers and its work:
  `W_SLOT + W_BID × min(active + waiting records, DRAIN_MAX)`. A slot with more than `DRAIN_MAX` active records
  offers `total − 1`, so it always takes the O(1) `_partialDraw`. `LqProfileRegistry.legConsume(.., work)` fills
  only the leading leg bids that fit (`_legChunk`: leg slot 190, VIRT leg 180 + 80 per other leg of its
  principal, PHY leg 116 + 76) and returns `more`. When a slot does not fit, or `more` is set, the walk STOPS.
  No cursor is stored. `_processWaitingBids` promotes at most `PROMOTE_MAX` bids per call.
- **`liquidationReach(asset, maxAmount, maxGross, work)` (view)** returns `(cdt, gross, used, capped)`: the plan
  `liquidate` executes. `gross = Σ consumed / (1 − premiumOf(slot))`. The fill stops at `maxAmount` CDT, at
  `maxGross` collateral value, or at the work cap (`capped`).
- **H6 — price.** `liquidate` plans first (`_reach`) and allocates
  `slotCollateral = sent × (consume / (1 − premiumOf(p))) / gross`, floored and capped at what is left of `sent`.
  The P/S attribution inside a slot is unchanged. Rust: `bid.rs:607-608`.
- **Engine.** `_queueReach` (between Step 2 and Step 9) reads the reach of every collateral asset under one
  `QUEUE_WORK_BUDGET` (5,700; 400 points per further queue call). If the cap stops it, `repayTarget` is narrowed
  to what this call repays, `queueCapped` is set, Step 5 (sell wall) is skipped, and after Step 8 a
  CONTINUATION timer is armed (`LiquidationTimer.continuation = true`, event `LiquidationContinues`). The same
  timer is armed when a call met its target through the queue and the position is still above max LTV (the
  premium took collateral the target did not plan for). Step 2 treats a continuation timer as expired at once;
  `isTimerActive` returns false for it. Step 4 seizes collateral worth `gross` and debits the in-memory ledger by
  `sentColl` (what left the position), not by `amountSold`.
- **Cdp.** `Cdp.liquidate` STEP 6 skips `_assertPositionSolventPostOp` when `liquidationEngine.hasArmedTimer`
  is true after the cascade.

| Field | Type | Initial | Meaning |
|---|---|---|---|
| `config` | `Config` (positionsContract, osmosisProxyContract, waitingPeriod, bidAsset, minimumBid, maximumWaitingBids) | constructor | CDT ERC20 (immutable in practice — `updateConfig` preserves `bidAsset`). |
| `queues` | `mapping(bytes32 ⇒ Queue)` | empty | Per-asset queue (max_premium, current_bid_id, bid_threshold, exists). |
| `slots` | `mapping(bytes32 ⇒ mapping(uint256 ⇒ PremiumSlot))` | empty | Per-(asset, premium) Liquity-style bid pool. |
| `epochScaleSum` | `mapping(bytes32 ⇒ uint256)` | empty | Key = `keccak256(asset, premium, epoch, scale)`. Written by `_partialDraw` (Rust `store_epoch_scale_sum`, bid.rs:651-658) AND `_drainSlot` on every consumption. Read by `_calculateLiquidatedCollateral` (two-portion math) and indirectly by `_calculateRemainingBid` for compute-on-read. Closes CL-5 / LQ-D-12. **PROPOSAL D15:** written by `_foldPending` instead, once per fold rather than once per draw, and always at the PRE-fold `(epoch, scale)` — the single entry a fold can move, which is why `_slotView` carries exactly one override key. |
| `bidIndex` | `mapping(bytes32 ⇒ mapping(uint256 ⇒ BidLoc))` | empty | O(1) `bidId → (premium, idx, waiting)` lookup. Cleared by `_drainSlot` when a bid is fully consumed (REMEDIATION M1-LQ-1). |
| `collateralToken` | `mapping(bytes32 ⇒ IERC20)` | empty | Per-asset ERC20 paid out on retract/claim. Set at `addQueue`; already create-once (`DuplicateQueue`). |
| `ltvDiscoContract` | `address` | `0` | PORT-ONLY (autonomous adapter-wiring, AAW-R3; `LiqQueue.sol:452`). Third `addQueue` authoriser alongside owner/positions — the LtvDisco identity performing the STEP BA-7 self-wire. Owner-set via `setLtvDiscoContract` (`onlyOwner`, launch-window only — dies at renounce). See `specs/AUTONOMOUS_COLLATERAL.md` §12. |
| `claimableCollateral` | `mapping(bytes32 ⇒ mapping(address ⇒ uint256))` | empty | Per-asset, per-bidder aggregate of liquidation collateral that has been moved out of `bids[]` storage by `_drainSlot` (REMEDIATION M1-LQ-1). Drained by `claimLiquidations` for `msg.sender`. **PROPOSAL D15: WRITE-NEVER.** The drain no longer walks the tier, so the collateral stays on the bid's own `pendingLiquidatedCollateral`. Mapping + getter kept for ABI stability. |
| `activeTierMask` | `mapping(bytes32 ⇒ uint256)` | empty | PORT-ONLY tier-occupancy index (R1). Bit `p` set ⇔ `slots[asset][p].bids.length > 0 ‖ slots[asset][p].totalBidAmount > 0` (an OR — see “tier-occupancy index” below). |
| `waitingTierMask` | `mapping(bytes32 ⇒ uint256)` | empty | PORT-ONLY tier-occupancy index (R1). Bit `p` set ⇔ `slots[asset][p].waitingBids` is non-empty. See “tier-occupancy index” below. |

Per-slot state (`PremiumSlot`, LiqQueue.sol:116-128): `bids[]`,
`waitingBids[]`, `liqPremium`, `sumSnapshot`, `productSnapshot`
(initialised to 1e18 on slot creation), `totalBidAmount`, `lastTotal`,
`currentEpoch`, `currentScale`, `residueCollateral`, `residueBid`.

Per-bid state (`Bid`, LiqQueue.sol:101-113): `user`, `id`, `amount`,
`liqPremium`, `productSnapshot`, `sumSnapshot`,
`pendingLiquidatedCollateral`, `waitEnd`, `waiting`, `epochSnapshot`,
`scaleSnapshot`.

**Tier-occupancy index (PORT-ONLY; no Rust counterpart).** `activeTierMask`
and `waitingTierMask` are two per-asset `uint256` bitmaps over the premium
index:

- bit `p` of `activeTierMask[asset]` is set ⇔
  `slots[asset][p].bids.length > 0 ‖ slots[asset][p].totalBidAmount > 0`;
- bit `p` of `waitingTierMask[asset]` is set ⇔
  `slots[asset][p].waitingBids.length > 0`.

The active side is an **OR over both pieces of a tier's escrowed state, not
just the array**, because `totalBidAmount` can outlive the last bid as DUST:
`_accrueBid`/`_calculateRemainingBid` materialise a bid's live principal with
a FLOORING `mulDiv`, and `retractBid` debits only that floored amount from
`totalBidAmount` (`LiqQueue.sol:1343`) before `_removeBid` pops the bid
(`:1348`) — so after a partial draw, a full retract of a tier's last bid can
leave `bids.length == 0` with `totalBidAmount == 1 wei`. That residue is
PRE-EXISTING behaviour (the naive supply sum counts it, and the next bid
pushed into the tier inherits it); nothing in R1 zeroes it. Defining the bit
as the OR is what makes the masked `_totalBidSupply` equal the naive Σ in
every reachable state, and keeps the STEP-4 skip exact — a dust-only tier
keeps its bit, is visited, and `_consumeSlotLegs` zeroes its `slotTotal`
exactly as before. (PROPOSAL D15 restates both the bit's predicate and that
`slotTotal` gate on `PremiumSlot.liveBids` rather than `bids.length`, because
the deferred drain no longer pops the array; the two numbers are the same
except for the dead records it leaves behind, so the behaviour is unchanged.)

The invariant is bit-set ⇔ that predicate for EVERY `p ∈ [0, MAX_PREMIUM]` —
the masks track real storage and are deliberately independent of the queue's
current `maxPremium`, because `updateQueue` may shrink that window without
touching the slots. Out-of-range tiers keep their bits and are excluded from
every walk by a range mask (`bits 0..maxPremium`), exactly as the old
`p <= q.maxPremium` loop bound excluded them; a shrink-then-grow therefore
restores the tier untouched. The bits are maintained at every write site
(`submitBid` both branches, `_processWaitingBids` promotion, `_removeBid`
swap-and-pop, `_drainSlot`), and read by exactly three walks: `liquidate`
STEP 3 (waiting-bid promotion — `_processWaitingBids` on an empty waiting
list is a no-op, so skipping is exact), `_totalBidSupply` (exact by
construction: `totalBidAmount` only becomes non-zero at the two push sites,
which both set the bit, and `_drainSlot` zeroes it before the sync), and
`liquidate` STEP 4 (the consume walk) **only while the `LqProfileRegistry`
is unwired**. With the registry wired the consume walk stays FULL: a tier
with zero escrowed bids can still carry VIRT/PHY legs
(`LqProfileRegistry`: `slotDepth = escrowedTotal + vDepth + pDepth`), so
gating it on escrowed occupancy would silently drop that depth. This is a
pure gas index — no change to fill order, amounts consumed, promotions, view
results or reverts. Fuzz-guarded by `LQ.inv_active_mask_matches_bids`,
`LQ.inv_waiting_mask_matches_waiting_bids` and
`invariant_escrowed_supply_matches_naive_sum` (whose handler fuzzes
full retracts and `maxPremium` shrink/grow); unit- and differential-tested
by `test_TierMask_*`, `test_TierMask_DustAfterLastRetract_KeepsBitAndSupply`
and `test_TierMask_WalkEquivalence` in `test/LiqQueue.t.sol`. Exposed
read-only via `tierMasks(asset)`.

**PROPOSAL D15 note on the bitmap.** The active bit's predicate is unchanged in
MEANING but restated on `PremiumSlot.liveBids` — the count of bids in `bids[]`
that are still members of the tier's live set, which is exactly what
`bids.length` meant before D15. The deferred drain no longer pops the array, so
`bids.length` additionally counts dead old-epoch records; `liveBids` does not.
`_recordDraw` retires the live set on a full drain and clears the bit right
there, at the point `_drainSlot` used to clear it, so `tierMasks()` is bit-equal
to the eager path. The same counter gates `_consumeSlotLegs` — without it a
DUST-ONLY tier (F3) would become consumable the moment a dead record sat in its
array, and the pro-rata split would allocate a wei-scale "fill" the whole
`sentAmount`. The live count is exposed as `liveBidCount(asset, premium)`;
`getSlot(...).activeBids` is the raw array length.

**Compute-on-read model (Rust-parity; CL-5 / LQ-D-12 closure).**
Per the Rust reference (bid.rs:591-684 `execute_pool_liquidation`, 862-891 `calculate_remaining_bid`), `_partialDraw` is
O(1) — it updates the slot's `(productSnapshot, sumSnapshot,
totalBidAmount)` and writes `epochScaleSum[(epoch, scale)] =
sumSnapshot`, but does NOT iterate or mutate `bids[i].amount`. After a
partial draw a bid's stored `amount` is the LAST-snapshotted principal,
not the live one. Live values are recovered on demand via:

| Helper | Rust source | Returns |
|---|---|---|
| `_calculateRemainingBid(b, s)` | `bid.rs:862-913` `calculate_remaining_bid` | Live principal: same-scale = `b.amount * P_now / P_snap`; scale_diff = 1 divides by `SCALE_FACTOR (1e9)`; scale_diff > 1 or epoch_diff > 0 → 0. |
| `_calculateLiquidatedCollateral(asset, premium, b, s)` | `bid.rs:779-834` `calculate_liquidated_collateral` | Two-portion accrued collateral: `first_portion = referenceSum - b.sumSnapshot`; `second_portion = (nextScaleSum - referenceSum) / SCALE_FACTOR`; `liquidated = b.amount * (first + second) / P_snapshot`. |
| `getActiveBidLive(asset, premium, idx)` | view wrapper | Live principal of an active bid (calls `_calculateRemainingBid`). |
| `pendingCollateral(asset, bidId)` | view wrapper | `b.pendingLiquidatedCollateral + _calculateLiquidatedCollateral(...)`. |
| `_accrueBid(b, asset, premium, s)` | settle path, mirrors `claim_liquidations` write block `bid.rs:554-566` | Adds the period's `liquidated` to `b.pendingLiquidatedCollateral`, then writes `b.amount = remaining`, rolls all snapshots forward. |

**Stress-test coverage (Stream5 addendum).** The Rust product-stress
suite (`contracts/liq-queue/src/testing/product_stress_tests.rs`)
exercises the Liquity-style product/sum/scale arithmetic over 100
iterations of (submitBid → liquidate) across 8 regimes, asserting that
the recovered collateral aggregate drifts from physical collateral
consumed by less than 0.001%. The Solidity port reproduces every regime
verbatim in `test/LiqQueue.t.sol` (10 tests, 1519 → 1529 passing):

| Test | Iters | Bid (CDT) | Asset price | Liq pattern | Tolerance |
|---|---|---|---|---|---|
| `test_StressRegime1_1MBids_20Price_TightAlt` | 100 | 1e12 | 20.00 | tight alt | 0.001% |
| `test_StressRegime2_10Bids_20Price_TightFlat` | 100 | 1e7 | 20.00 | tight flat | 0.001% |
| `test_StressRegime3_1MBids_10kPrice_HighFlat` | 100 | 1e12 | 10 000.00 | high flat | 0.001% |
| `test_StressRegime4_10kBids_10kPrice_HighFlat` | 100 | 10 001 USD | 10 000.00 | high flat | 0.001% |
| `test_StressRegime5_1MBids_50Price_TwoScaleAlt` | 100 | 1e12 | 50.00 | two-scale alt | 0.001% |
| `test_StressRegime6_100Bids_50Price_TwoScaleAlt` | 100 | 1e8 | 50.00 | two-scale alt | 0.001% |
| `test_StressRegime7_100kBids_100Price_TightFlat` | 100 | 1e11 | 100.00 | tight flat | 0.001% |
| `test_StressRegime8_100kBids_lowPrice_VeryTight` | 100 | 1e11 | 0.10 | very tight | 0.001% |
| `test_StressMega_1000Iters_1MBids_TightAlt` | 1 000 | 1e12 | 20.00 | tight alt | 0.001% |
| `test_StressUltra_10000Iters_1MBids_TightAlt` | 10 000 | 1e12 | 20.00 | tight alt | 0.001% |

The mega + ultra regimes extend coverage past the Rust ceiling of 100
iterations; per-call `liquidate` gas is asserted ≤ 600k inside the
mega/ultra helper, confirming the Stream5 compute-on-read flow is
genuinely O(1) at production scale. Cumulative wall budget for the
10k regime is ~2.9e9 gas; `foundry.toml` lifts `block_gas_limit` to
accommodate. Documented in `audit/STREAM5-STRESS-PORT.md`.

The 8 Rust-mirror regimes face one Solidity-port-specific quirk: the
contract caps `MAX_BID_THRESHOLD = 1e7` (LiqQueue.sol:100), so for
regimes 1, 3, 4, 5, 7, 8 the per-iteration bid exceeds the active
threshold and lands waiting. The lazy promotion path (LQ-D-03,
`_processWaitingBids`) at the head of each subsequent `liquidate`
activates it — by induction the test produces the same active-bid
trajectory as the Rust version with the much higher 1e13 threshold.
Confirmed empirically: drift < 0.001% in all 10 regimes.

Participates in invariants: `inv_max_premium_within_bounds`,
`inv_bid_threshold_within_bounds`, `inv_owner_governance_distinct`,
`inv_consumption_lowest_premium_first`, `inv_no_reply_handlers`,
`inv_no_stability_pool`, `inv_only_positions_liquidates`,
`inv_no_unilateral_capital_loss_path_LQ`.

---

## 2. Entry points (per contract)

### 2.A `Cdp`

#### 2.A.1 `deposit(uint256 positionId, address positionOwner, CdpInternal.Fund[] funds) → finalPositionId`

(Cdp.sol:579-673; cdp.qnt:550-601; Rust `positions.rs:142`.)

- **Auth:** any address; the deposit is credited to `positionOwner`,
  but the asset is pulled FROM `msg.sender`. `nonReentrant`,
  `notFrozen`.
- **Preconditions:**
  - `funds.length > 0` → else `EmptyFunds()`.
  - `positionOwner != address(0)` → else `ZeroAddress()`.
  - `CdpInternal.assertNoDuplicateFunds(funds)` → mirror of Rust
    `duplicate_asset_check`; reverts `AssetNotInBasket(d)` on a dupe.
  - `positionId == 0` is the "create-new" sentinel. If new and
    `userPositionIds[positionOwner].length >= MAX_POSITIONS_AMOUNT`,
    revert `TooManyPositions()`.
  - For each `f` in `funds`: `f.amount > 0` (else `ZeroAmount()`).
  - **Delayed/no-delay isolation** (owner-ruled 2026-09-17/19, PORT-ONLY;
    CAPITAL_LOSS_SURFACE SCI-A2): on the new-denom push branch only (a fund
    whose denom is not yet in `p.collateral_assets` — `_findStoredCassetIdx`
    returns `type(uint256).max`), if the position already has ≥1 entry AND
    `collateral` is wired, `Collateral.requireSameCollateralClass(
    p.collateral_assets[0].asset_denom, f.denom)` must succeed — else
    `MixedDelayClassCollateral(existing, added)` (reverts inside
    `Collateral`, `Cdp.sol:1470-1472`). A position holds delayed collateral
    (asset `max_ltv_cap` ≤ the 90% default) OR no-delay collateral (cap above
    it), never both; comparing against entry 0 is sufficient by induction
    because caps are immutable (`04-infrastructure.md` §3.4) and every
    existing entry already passed the same check. Not checked on a top-up of
    an already-held denom (every other path only reduces the list,
    `Cdp.sol:1454-1483` (the `idx == type(uint256).max` branch, push call at
    :1473-1483) is the ONLY `collateral_assets.push` site in the codebase).
- **State writes:**
  - New position: bumps `currentPositionId++`, pushes id into
    `userPositionIds[positionOwner]`, initialises `StoredPosition`
    with `exists=true`, `lastAccrued = now`.
  - For each fund: increments `p.collateral_assets[i].asset_amount`
    (or appends a fresh `CAsset` if absent — reading `max_LTV` via
    `Collateral.currentMaxLTV(denom)` per AUTONOMOUS_COLLATERAL.md §1;
    bootstrap path uses `MAX_LTV_HARD_CAP`); updates
    `max_LTV` and `max_borrow_LTV` on existing entries. PORT-ONLY
    (owner-ruled 2026-08-12; see KNOWN-BY-DESIGN "Liquidation fee + modes
    rework"): `max_borrow_LTV = max_LTV − MembraneConstants.BORROW_LTV_GAP`
    (`3e16`, floored at 0), where Rust keeps the two fields equal. The gap is
    the partial-liquidation restore hysteresis. Applied at the deposit site
    (Cdp.sol:1235-1256), the top-up site, and `_refreshLtvFromCollateral`
    (Cdp.sol:4155-4158); constant at `lib/Constants.sol:30`.
  - `collateralRateAssurance[denom] += amount`.
  - If `supplyCapIndex[denom] != 0`:
    `supplyCaps[idx].current += amount` (raw native units);
    `_enforceSupplyCap` — comparisons in canonical 18-dec units via
    `_canonicalCapUnits(denom, amount)` =
    `DecimalNormalizer.toCanonical(amount, assetDecimals[denom] or 18)`.
    Absolute caps (`cap > 1e18`) are canonical-unit ceilings; ratio caps
    (`cap ≤ 1e18`) compare the canonical current against the
    canonical-normalized basket total (mixed-decimal safe).
  - **STEP 2 custody routing — THE USER ONLY EVER APPROVES THE CDP** (owner
    ruling 2026-09-19, PORT-ONLY N4; Cdp.sol:1442). Every fund is pulled from
    `msg.sender` to THIS CONTRACT under the ordinary `approve(cdp)` flow,
    pooled or custodied, first deposit or fiftieth. If the position is ALREADY
    isolated (`isCustodiedDenom(f.denom) && custodyOf[finalPositionId] != 0`)
    the credited amount is then moved into the clone INTERNALLY —
    `Tokenfactory.send(token, clone, credited)` followed by
    `IPositionCustody(clone).syncIn(token)`, the same raw-transfer + `syncIn`
    pattern `_reconcileCustody`'s PROMOTE branch uses, because the funds come
    from the CDP's own pool where no allowance exists or should be needed.
    **What this replaces:** the previous shape called
    `IPositionCustody(clone).pullIn(token, msg.sender, amount)`, and `pullIn`
    does `safeTransferFrom(from, THE CLONE)` — demanding an allowance against
    a PER-POSITION address that does not exist until the position does and is
    discoverable only via `custodyOf`. That integration break is why custody
    registration was originally deferred (commit `74b0c183`); under default-on
    custody it would have hit every depositor on every top-up.
    `PositionCustody.pullIn` still exists but the CDP no longer calls it.
    **Fee-on-transfer:** `credited` remains the balance DELTA this contract
    actually received (audit fix F4), never nominal `f.amount`, and `syncIn`
    credits the clone's own landed delta; a token that skims a SECOND time on
    the internal hop leaves the clone fractionally short of recorded
    collateral — the pre-existing FEE-ON-TRANSFER CAVEAT on
    `_reconcileCustody`'s promote branch, inherited here, not newly
    introduced. A custodied denom on a NOT-yet-isolated position stays pooled;
    STEP 2.5 promotes and migrates it once it is worth isolating.
  - **STEP 2.5 (custody reconciliation, 2026-08-27)** —
    `_reconcileCustody(finalPositionId, p)` (Cdp.sol:1423-1428). Promotes the
    position into its own `PositionCustody` clone once collateral value
    crosses `CUSTODY_VALUE_FLOOR`; a no-op below the floor. See
    `specs/FROZEN_COLLATERAL.md` "Custody value floor + clone recycling" and
    §3.G below for the full mechanics.
- **External calls:**
  - `Tokenfactory.pull(assetToken[f.denom], msg.sender, this, f.amount)`
    iff `assetToken[denom] != address(0)`.
  - `Tokenfactory.send(token, clone, credited)` + `IPositionCustody(clone)
    .syncIn(token)` iff the denom is custodied AND the position is already
    isolated (2026-09-19 routing above). Never `pullIn`.
  - `Collateral.pokeLtv(denom)` for every denom already on the position, at
    STEP 1.5 (before the pre-op Invariant-B reading) and again for every
    position denom at STEP 2.4 via `_refreshLtvFromCollateral`. Permissionless
    and idempotent; one poke fixes the line for the whole transaction
    (owner ruling 2026-09-22, `04-infrastructure.md` §3.5bis).
  - `Collateral.currentMaxLTV(f.denom)` iff `collateral != address(0)`.
  - `_refreshLtvFromCollateral(p)` at STEP 2.4 — refreshes `max_LTV`,
    `max_borrow_LTV` and `max_threshold_to_delay` for ALL of the position's
    denoms, not only the deposited ones. Before 2026-09-22 a mixed-collateral
    position carried a stale line on every entry it did not deposit into
    (`docs/LTV-CHANGE-PARITY-AUDIT.md` §3 row 5c).
  - `Collateral.requireSameCollateralClass(existingDenom0, f.denom)` iff the
    fund is a new-denom push AND the position already has ≥1 entry AND
    `collateral != address(0)` (owner-ruled 2026-09-17/19, PORT-ONLY).
  - `_reconcileCustody` → `Collateral.acquireClone` (recycled or freshly
    minted) + `IPositionCustody.syncIn` per custodied denom, on promote only.
- **Events:** `Deposit(positionOwner, finalPositionId, f.denom, f.amount)` per fund.
- **Postconditions:**
  - `_assertCollateralRateAlignment()` succeeds (Cdp.sol:1478).
  - `p.collateral_assets` has no duplicate denoms.
  - For every touched denom `d`,
    `collateralRateAssurance[d] = sum over positions of asset_amount(d)`.
- **Failure modes / recovery:**
  - Duplicate fund denom → revert; caller retries with deduplicated
    funds.
  - Supply-cap breach → revert `SupplyCapExceeded`; caller waits for
    other positions to repay/close, or governance raises the cap.
  - Tokenfactory pull revert (insufficient allowance / balance) →
    revert; caller approves the token.
  - Mixed delay-class new-denom deposit → revert
    `MixedDelayClassCollateral(existing, added)` (owner-ruled 2026-09-17/19,
    PORT-ONLY); caller opens a fresh position for the mismatched class, or
    withdraws the position down to zero collateral first (an empty position
    accepts either class on its next deposit).

#### 2.A.2 `withdraw(uint256 positionId, CdpInternal.Fund[] funds)`

(Cdp.sol:684-763; cdp.qnt:643-687; Rust `positions.rs:413`.)

- **Auth:** owner-of-position; `nonReentrant`, `notFrozen`.
- **Preconditions:**
  - `funds.length > 0`; deduplicated; position exists and owner matches.
  - Per asset: `Collateral.requireWithdrawAllowed(denom)` enforces the
    AUTONOMOUS_COLLATERAL.md §2 hard no-withdraw lock during the 90-day
    onboarding window.
  - Per asset: `_requirePriceSafe(denom)` — Parity C-5.
  - Per fund: `_findStoredCassetIdx(p, denom) != type(uint256).max` and
    `p.collateral_assets[idx].asset_amount >= funds[i].amount`.
- **State writes:**
  - `_accruePosition(p)` first (so the post-action solvency check uses
    fresh debt).
  - Per fund: decrement `asset_amount`; if drained to zero,
    `_spliceCollateralEntry` (audit M-6).
  - `collateralRateAssurance[denom] -= amount` (saturating).
  - `supplyCaps[idx].current -= amount` (saturating); re-run
    `_enforceSupplyCap`.
  - `Tokenfactory.send(token, msg.sender, amount)` per fund — HYBRID
    ROUTING (custody floor): a custodied denom with a live clone exits via
    `IPositionCustody(custodyOf[positionId]).pushOut(...)` instead
    (Cdp.sol:1523-1531); the shared-pool `Tokenfactory.send` runs only when
    the denom is uncustodied or the position has no clone (below the floor).
  - `_refreshLtvFromCollateral(p)` on remaining entries.
  - **STEP 3.5 (custody reconciliation, 2026-08-27)** —
    `_reconcileCustody(positionId, p)` (Cdp.sol:1546-1551). Demotes the
    position out of its clone once collateral value falls below
    `CUSTODY_VALUE_FLOOR`, sweeping the clone's balances back into the pool
    and returning it to `Collateral`'s free-list — SKIPPED if the clone is
    frozen for any custodied denom (left for the blacklist-auction path
    instead). No-op if the oracle is unset (bails out rather than reading a
    zeroed price as "$0" and demoting everything). See
    `specs/FROZEN_COLLATERAL.md` and §3.G.
  - Post-mutation solvency check on the in-memory snapshot using
    oracle-resolved prices.
- **External calls:** `Collateral`, `oracle.isPriceSafe`,
  `oracle.getPrice` (via `_resolvePrices`), `Tokenfactory.send`,
  `IPositionCustody.pushOut` (custodied payout), `_reconcileCustody` →
  `IPositionCustody.sweepTo` + `Collateral.releaseClone` (on demote).
- **Events:** `Withdraw(owner, positionId, denom, amount)` per fund.
- **Postconditions:**
  - `!CdpInternal.insolvent(mp(p), prices, true)` (BORROW line, Q41-W1) →
    else `InsolventAfterAction()`.
  - `_assertCollateralRateAlignment` holds.
- **Failure modes:**
  - Asset frozen by §2 onboarding window → revert.
  - Oracle unsafe → revert `PriceUnsafe(denom)`.
  - Post-withdraw insolvency → revert; caller withdraws less.

#### 2.A.3 `increaseDebt(uint256 positionId, bytes32 borrowAsset, uint256 amount)`

(Cdp.sol:772-865; cdp.qnt:603-641; Rust `positions.rs:1465`.)

- **Auth:** owner-of-position; `nonReentrant`, `notFrozen`.
- **Preconditions:**
  - `amount > 0`; position exists; caller is owner.
  - Per-position single-borrow-asset (M-7): if `p.borrowAsset == 0`
    it is set to `borrowAsset`; otherwise must match exactly.
  - `Collateral.requireBorrowAllowed(borrowAsset,
    totalBorrowedAgainstAsset[borrowAsset], amount,
    _lentIntoTranche(borrowAsset))` (AUTONOMOUS_COLLATERAL.md §3).
  - For each asset in `p.collateral_assets`: `_requirePriceSafe(denom)`.
- **State writes:**
  - [changed 2026-11-13 — Q85 / R58] `_accruePositionAt(p,
    _refreshAdaptiveRate(true))` first: STRICT refresh of the floating
    rate (a wired source that cannot be read reverts
    `AvoidanceRateSourceUnavailable`), then accrual from the index.
  - `_addPrincipal(pool, amount, 0)`: the amount is added to the pool's
    single FLOATING segment (pushed if absent). NO rate is stored. The
    former `segmentRate = _positionEffectiveRate(p)` snapshot and the
    equal-rate tail-merge are deleted (defect R58: a loan kept its
    draw-day rate for life).
  - (T3: NO `creditMinted +=` — `Debt.mintBorrow` is the sole counter writer),
    `totalBorrowedAgainstAsset[borrowAsset] += amount`,
    `supplyCaps[idx].debt_total += amount`.
  - `Debt.mintBorrow(msg.sender, amount)` mints CDT.
- **External calls:** `Collateral`, `oracle.isPriceSafe`, `Debt.mintBorrow`,
  and transitively `IAvoidanceRateSource.avoidanceRate` (low-level
  `staticcall`) via `_refreshAdaptiveRate` (when a source is wired). [changed 2026-07-21 —
  the prior `ltvDisco.comparativeSupply` / `queryAverageLTV` /
  `oracle.getPrice` destination reads were deleted, HP-35.]
- **Events:** `DebtIncreased(owner, positionId, borrowAsset, amount)`.
- **Postconditions:**
  - `!CdpInternal.insolvent(mp(p), prices, true)` — the BORROW line
    (avg `max_borrow_LTV`), not the liquidation line (Q41-W1).
  - `totalDebt(p) >= debtMinimum`.
- **Failure modes:**
  - Wrong borrow asset → `WrongBorrowAsset`; caller closes existing
    position first or switches.
  - Insolvency / below-minimum → revert; caller deposits more or
    borrows less.
  - `Debt.mintBorrow` revert (cap, quota, circuit breaker) → revert.

#### 2.A.3a Fixed-rate hook (Q85, PORT-ONLY) — `increaseDebtFixed`, `convertFixedToVariable`, `fixedRateGapOf`, `setFixedRateModule`

[new 2026-11-13 — Q85. Owner rulings 2026-11-12 (register G12, G13) and
2026-11-13. Interface: `contracts/interfaces/IFixedRateDebt.sol` (Cdp
inherits it). Design: `docs/Q85-FLOATING-DEBT-DESIGN.md` §5. Capital-loss
row Q85.FD-2. No floor-loan module logic lives in the Cdp.]

- **`setFixedRateModule(address module)`** — `onlyOwner`, SET-ONCE.
  Reverts `ZeroAddress`, `FixedRateModuleAlreadyWired`. Event
  `FixedRateModuleSet`.
- **`increaseDebtFixed(positionId, borrowAsset, amount, fixedRate)`** —
  `nonReentrant`, `notFrozen`.
  - **Auth:** `msg.sender == fixedRateModule` else `NotFixedRateModule`
    (fails closed while unwired); AND the module is the position owner or
    an approved `positionOperator` (`_authorizedFor`, else
    `PositionNotFound`).
  - **Preconditions:** `0 < fixedRate ≤ MAX_INTEREST_RATE_BPS` else
    `FixedRateOutOfBounds`; every `increaseDebt` precondition (single
    borrow asset, borrow cap, price safety, solvency, debt minimum).
  - **State writes:** as `increaseDebt`, except
    `_addPrincipal(p.rate_segments, amount, fixedRate)`: the amount joins
    the segment that already carries `fixedRate`, else a new segment is
    pushed; more than 64 segments reverts `TooManyRateSegments`. Regular
    pool only. CDT is minted to the position OWNER.
  - **Events:** `DebtIncreased`, `FixedRateDebtIncreased(positionId,
    amount, fixedRate)`.
- **`convertFixedToVariable(positionId)`** — `nonReentrant`, `notFrozen`.
  Module only (NOT conditional on the operator approval). Accrues, then
  folds every fixed-rate segment into the floating segment. Total debt is
  unchanged. Event `FixedRateConverted(positionId, movedPrincipal)`; a
  position with no fixed segment emits `moved = 0`.
- **`fixedRateGapOf(positionId) → (fixedPrincipal, fixedAccrued,
  floatingAccrued, excessPaid)`** — view, as of the last accrual.
  Excess entitlement so far `max(fixedAccrued − floatingAccrued, 0)`;
  pool shortfall so far `max(floatingAccrued − fixedAccrued, 0)` (open
  consequence, board Q81).

#### 2.A.4 `repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset)`

(Cdp.sol:1904-2046; cdp.qnt:689-725; Rust `positions.rs:898-916`.)

- **Auth:** anyone may repay (`positionOwner` is the target); the CDT
  is pulled from `msg.sender`. `nonReentrant`, `notFrozen`.
- **Preconditions:** `amount > 0`; position exists; matches owner.
- **State writes:**
  - `_accruePosition(p)`; snapshot `currentDebt = totalDebt(mp(p))`.
  - Clamp `effectiveAmount = min(amount, currentDebt)`; `excess =
    amount - effectiveAmount` (Parity M-6). Pull `amount`; refund `excess`.
  - **COLLECT-on-repay split (2026-08-10).** The LIFO drain
    (`pending_interest` first, then `rate_segments`, then
    `peg_rate_segments`, popping drained segments) partitions
    `effectiveAmount` into `interestPaid` and `principalPaid =
    effectiveAmount − interestPaid`. The two halves are routed
    DIFFERENTLY: principal is **burned** (retired), the interest slice is
    **forwarded as protocol income** — no longer both burned.
  - **STEP 3.5 prelude — fixed-rate excess** [new 2026-11-13 — Q85]
    (`_collectInterestRevenue` STEP CIR-0 → `_takeFixedRateExcess`). On a
    position with a fixed-rate history, the part of `interestPaid` that is
    fixed-over-floating excess (§7.7, pool first, cumulative) is sent to
    `fixedRateModule` as a plain CDT transfer (no callback) and recorded
    in `excessPaid`; `FixedRateExcessPaid(positionId, amount)`. The steps
    below then run on the remainder. `Debt.settleRevenue` is called with
    the WHOLE interest payment. A position with no fixed-rate history
    reads one slot and takes the unchanged path.
  - **STEP 3.5 — interest forward** (`_collectInterestRevenue`,
    Cdp.sol:3358-3401; only when `interestPaid > 0`). Runs AFTER every
    mutation to `p` settles (CEI). If `basket.distribute_revenue == true`
    and the RevenueDistributor is wired, the slice is delivered as REAL
    CDT through the self-call `forwardInterestRevenue` (Cdp.sol:3450-3496,
    `onlySelf`).
    - **Affiliate carve (owner ruling 2026-08-20, "no dormant flows":
      borrower affiliates are PAID + POINTED)**, Cdp.sol:3455-3492. Runs
      FIRST, inside `forwardInterestRevenue`'s own try/catch, so a failed
      affiliate leg falls back to the whole-slice burn path exactly like
      any other sink failure — liveness unchanged. Each row of
      `_affiliations[positionId]` takes its own `fee` rate of
      `interestPaid` FOR THE TIME IT WAS THE NEWEST AFFILIATE in the period
      `[max(first row's time, affiliatePaidAt[positionId]), now]` (R77,
      Q93 2026-11-18: Rust's time split, `split_affiliate_fee`,
      `positions.rs:3823-3849`; the port used to pay every row its full
      rate on every payment, clamped in registration order). The running
      total stays clamped to `affiliateFeeMax`. A period of zero length
      pays the newest row. `setAffiliate` no longer rewrites
      `timeAffiliated` of an existing row. Each cut is sent directly in CDT
      (`Tokenfactory.send`, `AffiliateFeePaid(positionId, affiliate,
      amount)` emitted per row) and best-effort pointed
      `Class.Borrower` via `IPointsAwardable.awardAffiliateFee`
      (`try/catch`, never blocks the forward).
      **Fee-sacrifice (owner design 2026-08-20)**, `Cdp.sol:3489-3499`:
      each affiliate row reads its OWN `sacrificeRatioWad(aff,
      Class.Borrower)` and its `payout` is `(1 − r)` of `cut`; the
      forgone `r` share is simply never carved out of `residual` — the
      accumulator only ever subtracts `payout`, not `cut`, so an
      un-carved share rides straight through to the RevenueDistributor
      instead of being separately re-added. Protocol revenue is the
      "boost others" leg here (§6.4bis in `03-auxiliary-economic.md`):
      a sacrificing affiliate raises what every collateral denom's
      revenue attribution receives that same call. The points award is
      unaffected by the sacrifice: `awardAffiliateFee` is still passed
      the FULL `cut`, and `PointsSystem` applies `(1 + r)` internally
      off the same election state, so the fee actually forgone and the
      points boost actually collected can never diverge (same
      atomic-consistency argument as every other sacrifice site).
      A configured but code-less PointsSystem is treated as a broken mandatory
      election source: `forwardInterestRevenue` reverts before paying the
      unsacrificed affiliate amount, and the outer self-call catch burns the
      whole interest slice (`Cdp.sol:3816-3874`).
      **DIVERGENCE from Rust**:
      Rust paid CDP affiliates through the `RevenuePromise`/distributor
      reply pipeline and never awarded them emission weight; the
      Solidity port pays inline and ALSO points — the points leg is a
      deliberate addition per the owner ruling, not a parity gap.
    - `residual = interestPaid − Σ payout` (payout, not cut — so any
      sacrificed share rides the residual per the note above);
      `Tokenfactory.send`s it to the
      distributor and attributes it per collateral denom by oracle-value
      weight (`_attributeRevenueByCollateral`, Cdp.sol:3508-onward; last
      asset takes the rounding remainder; a zero-collateral position —
      reachable via `extractFrozenCollateral` (any-denom since Phase B; see
      `specs/FROZEN_COLLATERAL.md`), NOT `liquidate` which asserts
      solvency — falls back to `p.borrowAsset`).
    - The affiliate carve + send + attribution together are wrapped in
      `try/catch` at the `_collectInterestRevenue` call site: a failing
      sink BURNS the FULL slice (affiliates included — there is no
      partial-forward state) and emits
      `InterestRevenueForwardFailed(positionId, interestPaid)` — it NEVER
      blocks the repayment. When `distribute_revenue == false` the slice is
      burned outright (Rust `!distribute_revenue`), so affiliates earn
      nothing that epoch — same rule as before this change. Either way,
      STEP CIR-3 calls `Debt.settleRevenue(interestPaid)` to draw the
      booked ledger down to match what was collected.
  - T3: STEP 4 `_retireDebt(principalPaid)` → `Debt.decreaseOutstanding`
    (principal only, saturating).
  - `totalBorrowedAgainstAsset[borrowAsset] -= principalPaid` and
    `supplyCaps[idx].debt_total -= principalPaid` (saturating).
- **External calls:** `Tokenfactory.pull/burn/send` on the CDT token
  (read via `debtContract.cdt()`); `Debt.settleRevenue`;
  `Debt.decreaseOutstanding`; self-call `forwardInterestRevenue` →
  `RevenueDistributor.recordRevenue` (per attributed denom) and, per
  registered affiliate, `Tokenfactory.send` + best-effort
  `PointsSystem.awardAffiliateFee(affiliate, cut, Class.Borrower)`.
- **Events:** `Repaid(positionOwner, positionId, effectiveAmount)`;
  `AffiliateFeePaid(positionId, affiliate, amount)` per affiliate row
  paid inside `forwardInterestRevenue`; `InterestRevenueForwardFailed`
  on a sink failure (affiliate cuts included — the whole slice burns
  together).
- **Postconditions:**
  - If `remainingDebt > 0`, then `remainingDebt >= debtMinimum`
    (audit M-5, post-decrement).
- **Failure modes:** `AmountAboveDebt(amount, currentDebt)` if
  `effectiveAmount == 0`; `DebtBelowMinimum` if a partial repay would
  leave a dust position. A reverting revenue sink is caught, NOT a
  failure mode of `repay`.

#### 2.A.5 `liquidate(uint256 positionId, address positionOwner)`

(Cdp.sol:2200-2439; cdp.qnt:727-772; Rust `liquidations.rs:73-82`.)

> **NOTE:** this entry predates the F1 partial-liquidation settlement and the
> Phase B custody/freeze pipeline; §3.E is the current, accurate account of
> post-cascade settlement (including frozen-position handling) and
> supersedes the bullet list below wherever they conflict. `specs/FROZEN_COLLATERAL.md`
> is the canonical design doc for everything frozen-related.

- **Auth:** any caller (a permissionless keeper path); `nonReentrant`,
  `notFrozen`.
- **Preconditions:**
  - Position exists; owner matches.
  - Post-unfreeze grace: if `freezeTimer.endTime != 0` and `now <
    freezeTimer.endTime + 1h`, revert `LiquidationGraceActive`.
  - `_accruePosition(p)`.
  - **STEP 2.3 (LTV refresh before the gate — owner ruling 2026-09-22):**
    `_refreshLtvFromCollateral(p)` pokes every denom's glide and rewrites the
    position's `max_LTV` / `max_borrow_LTV` / `max_threshold_to_delay`.
    Before this, `liquidate` gated on a STORED snapshot refreshed only by
    `deposit`/`withdraw`, and the staleness moved real value in BOTH
    directions (`CAPITAL_LOSS_SURFACE` COL-G2): a stale HIGH line let an
    insolvent position dodge liquidation until someone touched it — bad debt
    the protocol eats — and a stale LOW line liquidated a SOLVENT borrower on
    a line the protocol no longer applied. The gate below, the engine's
    `avgMaxLtv` (read from these same stored fields) and the post-op asserts
    now all see ONE line. Safe on this hot path because the glide bounds the
    refresh to at most one window's 5 pp, and `pokeLtv` writes nothing when
    the asset is stable (`04-infrastructure.md` §3.5bis).
  - `(bool frozen,) = _frozenCollateralIdx(positionId)`
    (STEP 2.5) snapshots the freeze verdict BEFORE the engine runs — used to
    pick `_liquidationPrices` (frozen entries priced 0) vs `_resolvePrices`,
    and threaded through the whole call as the `frozen` local. `CdpInternal.insolvent(mp(p), prices)`
    (else `InsolventAfterAction()`).
  - For each position asset: `_requirePriceSafe(denom)` (Parity C-5).
- **State writes (B-1 fix; Track 1.C):**
  1. ~~`repayPropagation = LiquidationPropagation(positionOwner,
     positionId, msg.sender, 0, true)`~~ — REMOVED by PROPOSAL D2.
  2. `liquidationEngine.liquidate(positionId, positionOwner, msg.sender)`
     runs the 9-step cascade. The Cdp is the ONLY address the engine accepts
     (§2.C.1, N12) — this function is the user-facing liquidation surface and
     its STEP 1–3 preconditions are the engine's preconditions.
  3. AFTER the engine returns, the CDP wipes per-position state to
     prevent replay (Cdp.sol:1030-1090):
     - Capture `prevDebt = totalDebt(mp(p))` and `borrowAssetCached`.
     - `delete p.rate_segments`; `p.pending_interest = 0`.
     - `totalBorrowedAgainstAsset[borrowAssetCached] -= prevDebt`
       (saturating); `supplyCaps[idx].debt_total -=` same.
     - T3: `_retireDebt(principal)` → `Debt.decreaseOutstanding` (saturating); the partial branch first nets out `_recalledDebtThisLiq` (venue-recall double-retire guard).
     - For each collateral entry: decrement
       `collateralRateAssurance[d]` and `supplyCaps[d].current`
       (saturating).
     - `delete p.collateral_assets`; `delete _affiliations[pid]`;
       `p.exists = false`.
  4. `liquidationStatsLength = (liquidationStatsLength + 1) %
     (liquidationStatLimit + 1)` (ring-buffer; M-9).
  5. ~~`repayPropagation.active = false`~~ — REMOVED by PROPOSAL D2.
  - **STEP 4.4 (mid-cascade freeze re-read, 2026-08-27):** immediately after
    the engine call returns, `if (!frozen) (frozen,) = _frozenCollateralIdx(positionId)`.
    The STEP 2.5 snapshot cannot see a freeze the engine only discovers AT the
    seizure transfer itself (the unknown-freeze-ABI case `observedFrozen`
    exists for); without the refresh, the STEP 4.5 `fully && !frozen` /
    `!settled && !frozen` branches and the STEP 6 solvency assert all read a
    stale `false`. Only ever promotes `false → true`. See §3.E.
  - **STEP 6 (LTV must not increase — owner-ruled 2026-09-17, replaces the
    full-solvency assert ON THE LIQUIDATE PATH ONLY):** `debtPre` / `cvPre`
    are captured at STEP 2b (post-accrual, pre-engine, same `prices`); after
    settlement the CDP re-reads prices and reverts
    `LiquidationRaisedLtv(positionId)` iff `debtPost × cvPre > debtPre ×
    cvPost` (cross-multiplied — an emptied collateral side cannot divide by
    zero). WHY: liquidation is the one op whose input is an insolvent
    position; demanding a full cure in one tx turned partial progress (thin
    LiqQueue depth, a price tick, a fee leg tipping a just-cured position)
    into NO progress, discarding the repayment and any completed venue
    recall. Strictly weaker than the old assert for any liquidatable input
    (`ltvPre > maxLtv`), so nothing that passed before can fail now. Attacker
    direction bounded: more collateral out per unit of debt repaid IS an LTV
    increase. NOT bounded (neither was it before): over-liquidation beyond the
    restore target. Every borrower-driven op still runs
    `_assertPositionSolventPostOp`. **Skips (unchanged):** the check runs only
    when `p.exists && !frozen && !timerOnlyLane` — a frozen position is left
    open above `maxLtv` on purpose (the frozen entry is unseizable and priced
    0), so asserting live-price solvency there would revert the very call
    that made progress.
    **Q94 (owner ruling 2026-11-19, board Q89 decision D1, option B — "can't
    have liquidations waiting for better bids"):** a liquidation MAY raise the
    LTV when the fill comes from the liquidation queue. When the whole-call
    check above fails, the CDP reads
    `LiquidationEngine.lastLiquidationFills() → (queueRepaid, wallRepaid,
    wallSoldValue)`. With `queueRepaid == 0` the call reverts as before. With a
    queue fill, the queue's leg and the caller fee are NOT judged. Only the
    sell wall's own leg is: the call reverts iff
    `wallRepaid × cvPre < debtPre × wallSoldValue` (the wall sold collateral
    for less CDT per unit of value than the LTV at the start of the call). So
    one small bid cannot switch the check off for a sandwiched wall. The engine
    is asked only on the failing path. What bounds the rise: the queue's
    premium grid (`LiqQueue.MAX_PREMIUM`, 50 %) and the collateral on the
    position. No rule stops a queue fill at 100 % LTV.
  - **STEP 7 (auto-handoff, owner ruling 2026-08-27):** `if (frozen && p.exists
    && auctionContract.code.length != 0)`, `try IBlacklistAuctionStarter(auctionContract).startBlacklistAuction(positionId) {} catch {}`.
    Opens the blacklist auction in the SAME transaction that discovered (or
    already knew of) the freeze, rather than depending on a second
    permissionless call that no keeper is incentivized to make (an all-frozen
    position prices collateral at 0, so the gas-indexed caller stipend caps
    to 0 too). `try/catch` — and the `code.length` check ahead of it, since
    Solidity's `extcodesize` guard on a high-level call to a non-contract
    address reverts BEFORE `catch` can see it — are both load-bearing:
    `liquidate` must never revert because the auction organ is unwired,
    mid-upgrade, or already holds a live auction for this position. The
    permissionless `Auction.startBlacklistAuction` entrypoint remains the
    retry path on failure.
- **External calls:** `ILiquidationEngine.liquidate` (which in turn
  drives every Phase-D organ — see §3.B); `IBlacklistAuctionStarter.startBlacklistAuction`
  (STEP 7, try/catch, only when frozen).
- **Events:** `PositionLiquidated(owner, positionId)`.
- **Postconditions:**
  - `!_positions[positionId].exists` UNLESS the position is left open by a
    partial liquidation or a frozen residual (§3.E).
  - `_assertCollateralRateAlignment()` holds.
  - Any unabsorbed bad debt is routed through `_absorbBadDebt` via
    `LE → Cdp.recordPendingBadDebt`.
- **Failure modes:** Replay liquidations on a fully-closed id revert at
  `PositionNotFound` (because `exists=false`). A frozen position is NEVER
  fully closed regardless of what the engine reports (§3.E) — the entry must
  survive for the blacklist auction.

#### 2.A.6 `closePosition(uint256 positionId, uint256 closePercentage, bytes32 borrowAsset)`

(Cdp.sol:2401-2565; cdp.qnt:795-847.) `nonReentrant`, `notFrozen`,
owner-only.

- **Preconditions:** `closePercentage > 0`; clamped to
  `DECIMAL_FRACTIONAL` (Parity Min-1); `borrowAsset` matches
  `p.borrowAsset` if set.
- **State writes:** `_accruePosition`; `closeAmount = clamped *
  totalDebt / 1e18`; pull CDT; LIFO drain. Like `repay`, the drained
  amount splits into principal (burned + `_retireDebt` →
  `Debt.decreaseOutstanding`) and an interest slice routed through the
  same STEP 3.5 collect path (`_collectInterestRevenue`): forwarded to
  the RevenueDistributor as real CDT when `basket.distribute_revenue`,
  else burned, with `Debt.settleRevenue` reconciling the ledger.
  Decrement global ledgers; for each collateral asset, payout =
  `entry.asset_amount * clamped / 1e18`; push back via
  `Tokenfactory.send`; splice drained entries. On full close (`clamped
  == 1e18`), `delete _affiliations[positionId]`.
  - **STEP 6 custody-routing fix (2026-08-27).** The payout loop now mirrors
    `withdraw`'s custody branch (Cdp.sol:2823-2831): a custodied denom with a
    live clone pays out via `IPositionCustody(custodyOf[positionId]).pushOut(...)`;
    otherwise `Tokenfactory.send` from the shared pool, as before. **Prior
    bug:** the payout was unconditional `Tokenfactory.send`, so closing an
    ISOLATED position either reverted (pool short) or paid the closer out of
    OTHER USERS' pooled funds — invisible under Phase A because custody
    required the explicit `ensureUsdcCustody` opt-in; the automatic
    `CUSTODY_VALUE_FLOOR` promotion (§1.1, §3.G) made isolation
    default-reachable and the bug live. Regression:
    `test_Custody_ClosePosition_PaysFromCloneNotSharedPool`
    (`test/CustodyFloorRecycling.t.sol:298`); captured pre-fix RED:
    `ERC20InsufficientBalance(cdp, 4e18, 6e18)`.
  - **STEP 6.5 (custody reconciliation, 2026-08-27)** —
    `_reconcileCustody(positionId, p)` (Cdp.sol:2844-2851), same demote
    semantics as `withdraw` STEP 3.5 above (a close only ever shrinks
    collateral value, so this site never promotes).
- **Postconditions:** `remainingDebt == 0 ∨ remainingDebt >= debtMinimum`.
- **Events:** `PositionClosed(owner, positionId)`; per-asset
  `Withdraw` events for the payout.

#### 2.A.7 `accrue(address positionOwner, uint256[] positionIds)`

(Cdp.sol:2578-2609.) `nonReentrant`, `notFrozen`. Drives
`_accruePosition` over every id, pushing each position's discounted
per-position interest figure into `Debt.recordAccruedInterest(amount)`.
[changed 2026-11-13 — Q85 / R58] The call does ONE tolerant
`_refreshAdaptiveRate(false)` first and accrues every id against the
returned index. With an empty `positionIds` it is the permissionless POKE
that advances the rate clock and the index and books nothing on any
position.
Audit C-4: the server-derived `elapsed` parameter is REMOVED from the
public surface. **`accrueGlobal()` was DELETED** (Cdp.sol:2611-2615)
alongside the aggregate `Debt.accrueInterest(elapsed)` tick it drove:
there is no system-wide interest tick any more — interest is per-position
and collected on repay (MINT-on-pull → COLLECT-on-repay).

#### 2.A.8 `setAffiliate(uint256 positionId, address affiliate, uint256 fee, bytes32 label)`

(Cdp.sol:2664-onward.) `nonReentrant`, position-owner-only. Parity M-2/M-3:
`fee == 0` is allowed; existing affiliate may self-update; cap of
`AFFILIATE_LIMIT_PER_POS`; `fee > affiliateFeeMax` reverts
`AffiliateFeeAboveMax`. **A row registered here is now a LIVE payment
instruction, not dead bookkeeping**: every `repay`/`closePosition`
interest-forward runs the affiliate carve in `forwardInterestRevenue`
(§2.A.4) that pays each row its `fee` share of the interest slice, in
registration order, capped by `affiliateFeeMax` in total, and points
the payee `Class.Borrower` (owner ruling 2026-08-20). Rows are cleared
on full close (`delete _affiliations[positionId]`, Audit M-8) and on
liquidation (Cdp.sol:553).

#### 2.A.9 `recordPendingBadDebt(bytes32 asset, uint256 amount)`

(Cdp.sol:1352-1357.) `onlyEngine` (Parity M-3) — intentionally NOT
`nonReentrant` because this is an intra-protocol callback from inside
`liquidate()`. During an active liquidation whose bounded deployment list still
contains nonzero measured principal, first adds the exact sink chunk to the
single `badDebtRecoveryDue[positionId]` cap and emits
`BadDebtRecoveryDueRecorded`. Out-of-band engine callbacks and positions with no
surviving deployment principal create no recovery cap. It then sets
`pendingBadDebt += amount` and immediately drains it through
`_absorbBadDebt(asset, head)`.

The unsold frozen-collateral terminal writes the same position cap before it
closes the position. `_routeFrozenToBadDebtInternal` splits the exact terminal
debt across the position's collateral denoms (remainder to the first), records
each nonzero chunk through `_recordBadDebtRecoveryDue`, and then sends the same
chunk through `_absorbBadDebt(asset, chunk)`. This keeps recovery attribution
exact when the blacklist-auction path is the terminal write-off source.

R125 (2026-11-23): the chunk takes the WHOLE waterfall, exactly as a
liquidation's bad debt does (reserve, Disco revenue, Disco auction, junior,
senior; every sink in a `try`). Until then this path called
`ltvDisco.queueAuction(asset, chunk)` directly, with no `try`, and ignored the
answer. On the real contracts that meant: with no MBRN staked under the asset
the debt left the books and no sink took it; with ANY stake the call reverted,
because the Disco opens its sale through `Auction.startMBRNSale` while the
Auction is still inside `concludeUnsoldBlacklistAuction` (see
`02-tranche-disco-revenue.md` 2.4.4); and with a sale already open it reverted
`AuctionAlreadyActive`.

#### 2.A.10 `handleAuctionShortfall(bytes32 asset, uint256 shortfall)`

(Cdp.sol:1403-1423.) `onlyAuction`, `nonReentrant`,
`override ICdpAuctionShortfallHandler`. Re-enters the waterfall at
step 3 (junior → senior → haircut) — BAD_DEBT_WATERFALL §2.3.

#### 2.A.11 Owner-only setters (post Phase O Stream 3.D)

`setAssetToken`, `setCreditPrice`, `setCdtDenom`, `registerSupplyCap`.
Constraints: `onlyOwner` — **EXCEPT `setAssetToken`** (`Cdp.sol:1083`),
which is PORT-ONLY autonomous adapter-wiring (AAW-R3): auth is *owner OR the
wired `ltvDisco` identity* (`else revert NotOwner`, `Cdp.sol:1084`), and it is now **create-once**
— a second write for a denom reverts `AssetTokenAlreadyWired(denom)`
(`Cdp.sol:806`, reverted `:1085`), losing the prior overwrite-ability (a zero
`token` reverts `ZeroAddress` first, `Cdp.sol:1088`, so it can never claim a
segment key). Since 2026-09-19 the AUTONOMOUS caller (`msg.sender==ltvDisco`)
is additionally gated by an ANCHOR check, evaluated BEFORE the segment check:
`setAssetToken` reads `firstDenomOfToken[token]` (`Cdp.sol:489`, read
`:1089`) — the FIRST denom ever wired for `token`, set once and never
cleared — and reverts `AutonomousSegmentNotAllowed(token, existingDenom)`
(`Cdp.sol:817`, checked `:1090-1092`) if it is already non-zero, so BA-7's
self-wire may only list a token that has NO segment yet AT ALL, at any
`ltvCap`; adding a segment to an already-listed token is OWNER-only (or, once
built, a Disco cap VOTE — see `specs/AUTONOMOUS_COLLATERAL.md` §12.1), never
available to the autonomous caller. Since 2026-09-17 (re-keyed by SEGMENT per
owner ruling 2026-09-19: a listing IS a `(token, ltvCap)` pair) it is
additionally **INJECTIVE PER SEGMENT**: `setAssetToken` computes
`segmentKey(token, _ltvCapOf(denom))` (`Cdp.sol:1093`, `segmentKey` defined
`:1113-1115`) and checks the reverse map `denomOfSegment[seg]` (`Cdp.sol:479`,
read `:1094`), reverting `TokenAlreadyWired(token, existingDenom)`
(`Cdp.sol:814`, reverted `:1095`) if the ERC20 is already wired under a
different denom AT THE SAME `(token, ltvCap)` segment, writing
`denomOfSegment[seg] = denom` (`Cdp.sol:1096`) and, on the token's
first-ever wire, `firstDenomOfToken[token] = denom` (`Cdp.sol:1097`) — so
`denomOfSegment[segmentOf(d)] == d` (`segmentOf` at `Cdp.sol:1122-1124`)
holds for every wired denom `d`, and no token can be double-listed AT THE
SAME CAP (e.g. once under an owner string denom and again under BA-7's
autonomous address-cast alias at that cap). A DIFFERENT-cap segment of the
same token is allowed ONLY for the owner — segment evolution, owner ruling
2026-09-19; the autonomous caller never reaches this check because the
anchor check above already blocked it. `ltvCap` is read
TOLERANT via `_ltvCapOf` (`Cdp.sol:1126-1136`; staticcall
`collateral.ltvCap(bytes32)`, folds to 0 on revert/no-code/unregistered denom),
so `denom` must be registered on `collateral` BEFORE its token is wired here —
else the cap reads 0 at wire time (deploy script and LtvDisco STEP BA-5→BA-7
both register-then-wire; the deploy conformance leg
`cdp.denomOfSegment(cdp.segmentOf(d))==d` at `DeployFullSystem.s.sol:1475-1478`
catches a violation). It reuses the existing
`ltvDisco` field (§1.1) as the non-owner authoriser; the disco calls it as one
leg of the STEP BA-7 self-wire (see `specs/AUTONOMOUS_COLLATERAL.md` §12 and
`specs/verbose/02-tranche-disco-revenue.md`). The event now always emits
`AssetTokenUpdated(denom, address(0), token)` (`Cdp.sol:1109`).
`setAssetToken` additionally captures the
token's native decimals into `assetDecimals[denom]` (duck-typed
`decimals()` try/catch, default 18) for supply-cap unit normalization.
`registerSupplyCap` absolute caps (`cap > 1e18`) are expressed in
CANONICAL 18-dec units regardless of native decimals (10M of a 6-dec
token = `10_000_000e18`); the same convention applies to
`setVotedSupplyCap` targets voted through `DiscoCapVoting`.

[R64, Q93 2026-11-18] An asset onboarded after launch has no `supplyCaps`
entry until its first voted cap lands (owner, 2026-11-15: "no minimum cap;
the first vote sets it"). `_writeSupplyCap` starts a NEW entry at
`current = collateralRateAssurance[denom]` and
`debt_total = totalBorrowedAgainstAsset[denom]`, the two ledgers the Cdp
writes for every asset beside `current` and `debt_total`. It used to start
both at zero, so collateral and debt booked before the vote were never
counted.

The Stream 3.A cross-organ setters
(`setOracle`, `setLiquidationEngine`, `setAuctionContract`,
`setRevenueDistributor`, `setLtvDisco`, `setTransmuter`) were folded
into a single one-shot `initialize(...)` and are no longer
individually owner-gated. The Stream 3.D Category-C/E setters
(`setBasketFrozen`, `setCpcTargetCreditPrice`,
`setLentIntoTrancheView`, `setLentIntoTrancheValue`) were deleted:
the freeze flag is now autonomous (`basketFrozenAutonomous` flipped
only by `triggerAutonomousFreeze` / `tryClearBasketFreeze`); the CPC
target is the compile-time constant
`Cdp.CPC_TARGET_CREDIT_PRICE = MembraneConstants.DECIMAL_FRACTIONAL`;
and the per-asset "lent into tranche" figure is read live from the
wired Transmuter via `ITransmuterTrancheView.trancheTotalStaked`.

#### 2.A.12 [removed] factory-authored coverage authority

The `setDeploymentVaultFactory`, `deploymentVaultFactory`, and
`ICanonicalVenueSource` coverage path was removed. Cdp now has a set-once
`CuratorAllocator` wire; `_positionCoverage` reads its gas-capped
`principalOf(owner, vault)` ledger for allocator-authenticated bindings. Factory
registration remains template provenance and is not a per-vault permission gate.

`CoverageApplied(uint256 indexed positionId, uint256 coverage, uint256 principalDebt)`
remains per-accrual telemetry for non-zero clamped allocator coverage.

#### 2.A.13 `probeFrozen(uint256 positionId, bytes32 denom) → bool frozen`

(Cdp.sol:3690-3740.) PORT-ONLY (owner ruling 2026-08-27, custody subsystem —
`specs/FROZEN_COLLATERAL.md`). `nonReentrant`; PERMISSIONLESS.

- **Auth:** any caller (a permissionless keeper lever) — safe by
  CONSTRUCTION, not by an access check; see the guard stack below.
- **Preconditions:**
  - Position exists (`PositionNotFound`).
  - `denom` is one of `p.collateral_assets[i].asset_denom` (`DenomNotPositionCollateral`).
  - `assetToken[denom] != address(0)` (`DenomNotPositionCollateral`).
  - **CLONE REQUIRED FOR A CUSTODIED DENOM** — `isCustodiedDenom(denom)` with
    `custodyOf[positionId] == address(0)` reverts
    `NoProbeHolder(positionId, denom)` (declaration `Cdp.sol:741`, revert
    `Cdp.sol:3722`). **RESTORED 2026-09-19 (owner ruling, PORT-ONLY N4),
    inverting the 2026-09-18 note this replaces.** That note said the gate had
    been REMOVED and `NoProbeHolder` DELETED, on the reasoning that under
    default-on custody it would refuse EVERY sub-floor position and so
    contradict the 2026-08-27 ruling the pooled leg exists for. The owner
    reverted it: probing the shared pool is a SHARED verdict standing in for a
    per-position one, and `observedFrozen` is a sticky per-position flag, so
    ONE issuer action against the CDP's own address would have let a keeper
    mark every sub-floor position it cared to name — flipping them all to
    auctionable at up to 99% off. Refusing costs nothing real:
    `CUSTODY_VALUE_FLOOR` ($5, `5e18`) sits deliberately BELOW `DEBT_MINIMUM`
    ($100, `100e18`) — `contracts/lib/DeploymentDefaults.sol:51,81`, dev note
    `:77-80` — so any position carrying debt is always isolated in its own
    clone, only never-borrowed dust is ever pooled, and dust with no debt is
    not liquidatable in the first place. If that state ever did become
    reachable it belongs in ordinary individual liquidation. Pinned by
    `test_Custody_SubFloorStaysPooled_BlacklistNoOp`
    (`test/CustodyFloorRecycling.t.sol`) and
    `test_PoolBlacklist_DoesNotFreezeASubFloorPosition`
    (`test/UsdcBlacklistAuction.t.sol`).
- **State writes:**
  - Holder derivation, and it must stay in LOCKSTEP with `_isFrozenFor`
    (§`_isFrozenFor`): `clone = isCustodiedDenom(denom) ? custodyOf[positionId]
    : address(0)`, then branch on `clone != address(0)`.
  - Clone present: `frozen = IPositionCustody(clone).probeSelfFrozen(token)`
    → `PositionCustody.probeSelfFrozen` (`onlyCdp`) → `SeizureTransfer.probeSelf(token)`.
  - POOLED denom (not custodied): `frozen = SeizureTransfer.probeSelf(token)`
    runs inline against `address(this)`. Since 2026-09-19 this leg is
    reachable only for a denom with no wired ERC20 — which the
    `assetToken == 0` precondition already rejects — so it is effectively
    dead; it is kept because `isCustodiedDenom` is a predicate, not a
    constant, and this function must not encode an assumption about its
    value. A custodied denom on a sub-floor position does NOT fall through
    here; it reverts `NoProbeHolder` (precondition above).
  - `frozen == true`: `_markObservedFrozen(positionId, denom, 0)` — the SAME
    single writer the engine's seizure path uses, so the flag means the same
    thing however it was earned.
  - `frozen == false` and `observedFrozen[positionId][denom]` was set:
    SYMMETRIC clear — `delete observedFrozen[positionId][denom]`, emit
    `CollateralFreezeCleared`. Narrows auctionability only, so it needs no
    gate.
- **What this breaks:** the chicken-and-egg where `observedFrozen` could
  previously ONLY be planted by a real seizure inside `LiquidationEngine`,
  reachable only through `liquidate`, which first demands insolvency at FULL
  oracle price — so an unknown-freeze-ABI position could never be liquidated
  early, because the freeze could never be recorded early. `probeFrozen`
  breaks the cycle at the DETECTION end only. **Deliberately NOT a
  liquidation-gate bypass**: `insolvent` in `liquidate` is untouched; this
  only writes the flag, and the pre-existing zeroed-price path
  (`_liquidationPrices`) makes the position insolvent on its own.
- **Theft-safety guard stack** (`SeizureTransfer.probeSelf`, inherited in
  full since the destination is fixed at `address(this)`): (a) NO RECIPIENT
  ARGUMENT exists by construction — there is nowhere to put one, deleting the
  recipient-discrimination attack class rather than checking for it; (b) gas
  floor `SEIZE_GAS_FLOOR = 400_000`, checked BEFORE the call and re-checked
  (`floor/64`, EIP-150) AFTER a failed call, so underfunding the outer call
  cannot manufacture an inner OOG read as a freeze; (c) non-zero balance
  REQUIRED (`ProbeRequiresBalance` otherwise) and the probe moves EXACTLY 1
  wei to itself — a zero-balance or zero-value probe would false-positive on
  every honest token, so the probe fails toward NOT-FROZEN in every
  ambiguous case; (d) position must exist and must actually hold `denom`
  (gates E and F above); (e) the holder is DERIVED from state
  (`custodyOf[positionId]` or `this`), never caller-supplied.
- **Residual, accepted:** a token that forbids `to == msg.sender` reads as
  frozen. Not new surface — `SeizureTransfer.attempt`'s self-transfer retry
  leg already classifies such a token identically — so the prober inherits
  the subsystem's existing self-transfer assumption. `observedFrozen` stays
  recoverable (a later successful probe, or a successful withdraw of the
  denom), never terminal.
- **Cross-reference:** `specs/CAPITAL_LOSS_SURFACE.md` row CU-4 (full
  adversarial writeup); `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`
  "Custody / issuer-freeze / blacklist auction".
- **Failure modes:** `PositionNotFound`, `DenomNotPositionCollateral`,
  `ProbeRequiresBalance` (unknown-ABI leg only), `InsufficientSeizureGas`
  (bubbled, never classified as frozen), `NoProbeHolder` (custodied denom,
  no clone — RESTORED 2026-09-19 after a one-day removal; see the
  precondition note above).

#### 2.A.14 `ensureUsdcCustody(uint256 positionId) → address clone`

Owner ruling 2026-09-08: permissionless, `nonReentrant`, requires an existing
position. Runs `_reconcileCustody` against the same $5 floor as deposit and
withdraw. Returns `custodyOf[positionId]`, including zero below the floor.
Promotion migrates existing pooled custody-denom balances; it never creates
an empty clone for a position with no custodied collateral. Custody valuation
requires every component's price read and safety read to succeed and report
safe; unset/reverting/unsafe oracle data leaves custody and recycler state
unchanged. Legitimate safe below-floor values still allow demotion once reads
recover. Rate helpers retain their existing tolerant fallback semantics.
First deposits approve the CDP; subsequent deposits
into an attached clone approve that clone. Price drift alone does not move custody.

For engine extraction, `pullFee` and `sellCollateralViaWall` select the clone
only when the denom is custodied **and** a clone exists. Otherwise tokens are
held and seized from the CDP pool. Every unskipped funded extraction must
match recipient and holder balance deltas; covered by
`testFuzz_Custody_ExtractionConservesTokens` in `CustodyFloorRecycling.t.sol`.

### 2.B `Debt`

> **Formal-model note (2026-08-10).** `specs/quint/organs/debt.qnt` is the
> byte-identical membrane-core baseline mirror (CI-enforced by drift.yml's
> quint-parity step) and still models the Rust `AccrueInterest(elapsed)` /
> `TakeRevenue` flow — Rust retains `take_revenue`. The PORT's
> collect-on-repay delta (`RecordAccruedInterest`, `SettleRevenue`,
> `distribute_revenue`, the no-mint property) is modeled in
> `specs/quint/solidity_lift/revenue_collection.qnt`; read §2.B.1/§2.B.3
> below against that file, not the organs baseline.

#### 2.B.1 `recordAccruedInterest(uint256 amount)`

(Debt.sol:217-231.) `onlyCdp`. Books an ALREADY-COMPUTED per-position
interest `amount` (the discounted figure the CDP pushes) into
`basket.pending_revenue`; stamps `basket.last_accrued = now`; emits
`InterestAccrued(amount, pending_revenue)`. `amount == 0` is a **NO-OP,
not a revert** — the CDP calls this once per position inside
`accrue(owner, ids[])` and a zero-rate/fully-discounted position must
not revert the sweep. Deliberately does **not** call `_checkInvariants()`:
no Debt invariant reads `pending_revenue`.

REPLACES the deleted aggregate `accrueInterest(uint256 elapsed)`, which
recomputed `cdt_minted * base_interest_rate * elapsed` here as a SECOND,
independent interest ledger unrelated to the per-position `pending_interest`
borrowers actually repay. Rust books both sides off the same per-position
figure in one loop (membrane-core contracts/cdp/src/rates.rs:1280
`total_pending += new_interest`, :1282 `position.pending_interest +=
new_interest`), so with the CDP pushing exactly that figure,
`pending_revenue == Σ pending_interest` now holds by construction.

#### 2.B.2 `mintBorrow(address recipient, uint256 amount)`

(Debt.sol:177-204.) `onlyCdp`. Preconditions: `amount > 0`,
`!basket.circuit_breaker`. Rolls the window when
`now >= window_start + DAILY_WINDOW_S`. Enforces
`cdt_minted + amount <= minted_at_window_start + _windowQuota()` (R92: the
window is NET — it was `minted_in_window + amount <= _windowQuota()` on a gross
counter, so a borrow that was repaid still used the quota) and
`basket.cdt_minted + amount <= basket.debt_cap`. Mints CDT via
`Tokenfactory.mint(cdt, recipient, amount)`. Invariant guard at end.

#### 2.B.3 `settleRevenue(uint256 amount) → uint256 settled`

(Debt.sol:248-256.) `onlyCdp`. **Saturating draw-DOWN** of
`basket.pending_revenue` by `amount` (`CdpInternal.satSub`); returns
`settled`, the amount actually taken off the ledger; emits
`RevenueSettled`. Called by the CDP when a repayment's interest slice is
actually collected — forwarded to the RevenueDistributor as REAL CDT, or
burned when `basket.distribute_revenue == false` — and when bad-debt
writeoff cancels `pending_interest` that can never be collected. `amount
== 0` returns 0. Saturating because a repay racing a writeoff may both
drain the same booked interest. No `_checkInvariants()` (pending_revenue
is not an invariant input). Mirrors Rust `credit_burn_rev_msg`
(membrane-core contracts/cdp/src/positions.rs:3683-3812, decrement at
:3783) and the bad-debt cancellation at contract.rs:909-919.

REPLACES the deleted `takeRevenue()`, which MINTED fresh CDT to the
RevenueDistributor against the notional accumulator — a mint the Rust
reference never performs (`take_revenue` there is a plain send of
already-held funds, contract.rs:441-452). Revenue now reaches the
distributor as real repaid CDT via the `Cdp.repay` STEP 3.5 forward;
`settleRevenue` only reconciles the ledger. The RevenueDistributor no
longer calls Debt at all (its old auto-pull `_pullBasketRevenue` is gone;
see 02-tranche-disco-revenue.md §2.3).

#### 2.B.4 `burnAgainstBadDebt(uint256 amount)`

(Debt.sol.) `onlyAuction` (REMEDIATION A-D-09). Pulls `amount` of CDT from the
auction and burns it via `Tokenfactory.burn(cdt, this, amount)`. REMEDIATION
(T3, owner ruling 2026-07-16): this is now a **pure circulating-supply burn** —
it does NOT decrement `basket.cdt_minted`. Bad-debt principal retires at
ABSORPTION time (via `Cdp.decreaseOutstanding` at position close), so the
auction recovery here would double-count against that close-time retirement.
See BAD_DEBT_WATERFALL §2.5.

#### 2.B.4a `decreaseOutstanding(uint256 amount)`  — T3 sole decrementer

(Debt.sol.) `onlyCdp`. `basket.cdt_minted = satSub(basket.cdt_minted, amount)`;
emits `DebtRetired(amount, cdt_minted)`. ~~invariant guard at end~~ —
**PROPOSAL D10** (owner-ruled 2026-09-20, MERGED on `merge/gas-behavioral`) removes the `_checkInvariants()` call from this
decrease-only path, the same treatment `recordAccruedInterest` and
`settleRevenue` already have. The function mutates exactly one field,
`cdt_minted`, and only downwards, so: `inv_debt_under_cap` moves towards
satisfaction; `inv_interest_rate_capped` and `inv_borrow_limit_pct_capped` are
config-only; `inv_minted_in_window_under_quota` reads the net growth
`max(0, cdt_minted − minted_at_window_start)` (R92) and `_windowQuota()`
(`minted_at_window_start`, `borrow_limit_pct`, and `debt_cap` on the zero-start
carve-out) — a decrease of `cdt_minted` moves the left side towards
satisfaction and is not an input to the right side;
`inv_window_wellformed` depends only on `window_start`; and
`inv_no_unilateral_capital_loss_path_DBT` is the conjunction of the first
three. What is lost is a defence-in-depth tripwire on a path that cannot trip
it: measured −11,741 gas per steady liquidation (the check snapshotted 8 config
slots on every call). Mint-side checks are untouched. The ONLY
decrementer of the debt counter — Cdp calls it (via `_retireDebt`) for every
debt reduction it orchestrates: `repay`, `closePosition`, `applyVenueRecall`,
`extractFrozenCollateral`, liquidation settlement (`_applyPartialLiquidation` /
`_closePositionFully`), and bad-debt writeoff. Does NOT touch the daily mint
window. `positionDebtOutstanding()` (view) returns `cdt_minted − genesisCdtMinted`
(position-only == Rust `total_all_debt()`); `Cdp.creditMinted()` is a view over it.

#### 2.B.5 Admin

`setRevenueDistributor`, `setAuction`, `tripCircuitBreaker`,
`_applyConfigChange(fieldId, newValue)` with fields
`debt.debt_cap`, `debt.base_interest_rate`, `debt.borrow_limit_pct`,
`debt.distribute_revenue`. The last flips `basket.distribute_revenue`
(Debt.sol:44) — a `bool` forced TRUE at construction; when FALSE the CDP
BURNS a repayment's interest slice instead of forwarding it to the
RevenueDistributor (Rust `!distribute_revenue`, positions.rs:3683-3812).
Each writes invariants at end.

### 2.C `LiquidationEngine`

#### 2.C.1 `liquidate(uint256 positionId, address owner_, address caller_)`

`onlyCdp` then `nonReentrant` (LE-D-14). Reverts on `owner_ == 0`. Runs the
9-step cascade (see §6). `caller_` is the keeper-fee recipient (Min-2).

**Auth — Cdp-only (change-control N12, owner ruling 2026-09-17).** `onlyCdp`
reverts `NotCdp()` unless `msg.sender == address(positionView)` — the wired Cdp,
set once in `initialize`; it FAILS CLOSED while `positionView == address(0)`.
The gate is declared AHEAD of `nonReentrant` so a static probe
(`_assertConformance`) reads `NotCdp` rather than a state-write failure.

- *Why.* In Rust `liquidate` is a CDP entrypoint with the solvency check in
  front (`liquidations.rs:128-130`) and the steps are reply handlers — internal.
  The port made the engine its own contract and left the gate on
  `Cdp.liquidate` (§2.A.5 STEP 2b). While the engine entry was permissionless,
  anyone could call it on a HEALTHY position: Step 1.5 recalled the borrower's
  venue CDT against their debt, and Step 2 classified `TimerStarted`, arming the
  8h delay timer early — the first band entry ≥ 8h later then classified
  `DelayExpired` and seized with no window. `Cdp`'s `onlyEngine` callbacks and
  the vaults' `onlyLiquidationEngine` did not help: they authenticate the
  engine, which is what the attacker drove.
- *The 2-arg overload `liquidate(positionId, owner_)` is DELETED* (engine and
  `ILiquidationEngine`). Once Cdp-only it could only bind the keeper fee to
  `msg.sender` = the Cdp — the Min-2 bug. Keepers call `Cdp.liquidate`, which
  forwards `msg.sender` as `caller_`.
- *Still permissionless by design* (registered in
  `scripts/unguarded-mutators.json`): `setInstantLiquidationMode` — self-keyed
  under `_timerKey(msg.sender, positionId)`, and the engine only ever reads the
  key of the Cdp-verified owner; `clearRecoveredTimer` — requires an armed timer
  and `currentLtv <= avgMaxLtv` (residual: reads un-accrued debt; see
  `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md` SCA-L3).
- *Tests.* `test/regression/N12EngineCallerGate.t.sol` (real wiring);
  unit suites drive the engine pranked as the wired `positionView`.
- *Deploy gate.* Both deploy scripts' conformance blocks staticcall
  `engine.liquidate` from a non-Cdp address and require the `NotCdp` selector.

#### 2.C.2 Owner-only setters

`setLiqQueue`, `setDebtAuction`, `setBadDebtSink`,
`setTransmuterAssign`, `setPositionView`, `setFeeExtractor`,
`setCollateralToken`, `setProtocolFeeRecipient`, `setLtvDiscoContract`. Plus
`_applyConfigChange` (`le.liq_fee` DELETED 2026-11-09, Q58),
`le.liquidation_delay` (> 0), `le.credit_denom` (`bytes32`).

**PORT-ONLY autonomous adapter-wiring (AAW-R3).**
`setCollateralToken(asset, token)` (`LiquidationEngine.sol:660`) is NO LONGER
`onlyOwner`: auth is *owner OR the wired `ltvDiscoContract`* (`else revert
NotOwner`), and it is **create-once** — a re-wire reverts
`CollateralTokenAlreadyWired(asset)` (`:495`). `setLtvDiscoContract(ltvDisco_)`
(`:670`) is `onlyOwner`, launch-window only (dies at renounce), and grants the
STEP BA-7 self-wire identity (event `LtvDiscoContractUpdated`). See
`specs/AUTONOMOUS_COLLATERAL.md` §12.

#### 2.C.3 `sweep(IERC20 token, address to, uint256 amount)`

(LiquidationEngine.sol:1305-1308.) `onlyOwner`, `nonReentrant`.
Admin escape hatch for tokens stranded on the engine (Q58: the protocol
fee that used to pool here is deleted).

### 2.D `LiqQueue`

#### 2.D.1 `addQueue(bytes32 bidFor, uint256 maxPremium_, uint256 bidThreshold_, IERC20 collateral)`

(LiqQueue.sol:1057.) Auth: owner OR `config.positionsContract` OR the wired
`ltvDiscoContract` (PORT-ONLY autonomous adapter-wiring third authoriser,
AAW-R3; `else revert NotOwnerOrPositions`). Validates premium and threshold;
already create-once per asset (`DuplicateQueue`, `:682`); initialises
`maxPremium + 1` slots with `productSnapshot = 1e18` (qnt:275); writes
`collateralToken[bidFor]`. The disco calls this with the launch-default band
(`maxPremium = 30`, `bidThreshold = 1e24`) as one leg of the STEP BA-7 self-wire
(see `specs/AUTONOMOUS_COLLATERAL.md` §12).

#### 2.D.2 `updateQueue(bidFor, maxPremiumSet, maxPremium_, bidThresholdSet, bidThreshold_)`

(LiqQueue.sol:362-398.) `onlyOwner`, `nonReentrant`. Initialises any
newly-exposed slots so `productSnapshot > 0`. Mutates
`q.maxPremium` and `q.bidThreshold` per setter flags.

VIRGIN-TIER GUARD. On a GROW the initialisation loop walks
`(oldMax, newMax]` but writes only tiers whose `productSnapshot == 0`.
A tier in that range is not necessarily new: `updateQueue` never
touches the slot arrays, so a prior SHRINK leaves the tiers above the
window holding their `bids[]`, their `totalBidAmount` and their
drawn-down `productSnapshot`, and a later grow walks back over them.
Re-initialising `P` to `DECIMAL_FRACTIONAL` on such a tier while its
bids keep an older `b.productSnapshot` makes `_calculateRemainingBid`
(`mulDiv(b.amount, s.P, b.P)`) materialise MORE principal than the tier
escrows, breaking `Σ live bids ≤ s.totalBidAmount`
(V-LQ-20; Foundry `invariant_total_bid_amount_matches_active_sum`) and
letting a bidder retract more CDT than the tier holds. `P == 0` is the
exact virginity test: no write site can leave a live tier at zero —
`addQueue` and this loop set `DECIMAL_FRACTIONAL`, `_drainSlot` RESETS
to `DECIMAL_FRACTIONAL`, and `_partialDraw` clamps a scale-bumped
product at 1 rather than flooring to 0. `liqPremium` and `lastTotal`
are left alone on a live tier for the same reason; both are unread
port-parity fields and `liqPremium` is a pure function of `p`, so
skipping them is value-identical.

#### 2.D.3 `submitBid(bytes32 bidFor, uint256 liqPremium_, uint256 bidAmount, address bidOwner) → bidId`

(LiqQueue.sol:411-478.) `nonReentrant`. Preconditions:
`bidAmount > 0`, `bidAmount >= config.minimumBid` (LQ-D-08),
queue exists, `liqPremium_ <= q.maxPremium`. Either appends to
`bids[]` (active path) if
`s.totalBidAmount + bidAmount < q.bidThreshold + config.minimumBid`,
else to `waitingBids[]` (waiting path) capped by
`config.maximumWaitingBids`. Pulls CDT via `Tokenfactory.pull`.
Increments `q.currentBidId`. Indexes via `bidIndex[asset][bidId]`.

#### 2.D.4 `retractBid(bytes32 bidFor, uint256 bidId, uint256 amount) → retracted`

(LiqQueue.sol:491-561.) `nonReentrant`. Owner-of-bid only. Accrues
pending collateral on active bids, then refunds CDT and pays out
pending collateral. Rejects partial retract leaving residue
`0 < r < config.minimumBid` (LQ-D-04). On full retract, removes
bid via swap-and-pop and clears `bidIndex` entry.

**PROPOSAL D15 — dead records and LAZY COMPACTION (owner ruling
2026-09-17: "Do the lazy compaction on claim/retract").** A deferred
drain no longer walks the tier, so the record of a fully-consumed bid
SURVIVES the liquidation as a dead old-epoch entry (`epochSnapshot`
behind `slot.currentEpoch`). Retracting such a record:

- folds the tier, then `_accrueBid` pays out its
  `pendingLiquidatedCollateral` IN FULL and sets `b.amount = 0`;
- therefore returns `retracted == 0` and moves NO CDT — where the eager
  path reverted `BidNotFound(bidId)`. RULED: returning 0 rather than
  reverting, because compaction is now the point of the call (a revert
  would strand the record in `bids[]` forever) and because
  `BidNotFound` is a false statement about a record that demonstrably
  exists. Nothing is lost: the collateral is paid in the same call;
- swap-pops the record and deletes its `bidIndex` entry, re-keying the
  moved tail, WITHOUT decrementing `slot.liveBids` (`_recordDraw`
  already counted a retired record out of the live set at drain time);
- leaves live records untouched — the same compaction runs in
  `claimLiquidations`, so after a drain cycle in which every owner
  settles, `bids.length == liveBids` again. That restores the bounded-
  array property REMEDIATION M1-LQ-1 gave, which D15's first cut traded
  away. Tests: `test_LiqQueue_D15_Compaction_*` and
  `test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids` in
  `test/LiqQueue.t.sol`.

#### 2.D.5 `liquidate(bytes32 asset, uint256 maxAmount, uint256 sentAmount, address /* owner_ */) → (amountSold, amountReceived)`

(LiqQueue.sol:577-693.) `nonReentrant`. Auth: `msg.sender ==
config.positionsContract`. Preconditions: `maxAmount > 0`,
`sentAmount > 0`, queue exists, `collToken.balanceOf(this) >=
sentAmount` (defense-in-depth confirming the engine's Step 3
pre-funded the queue; M1-LE-1).

Algorithm:
1. Lazy-promote waiting bids via `_processWaitingBids` over every
   premium ∈ [0, q.maxPremium].
2. Walk slots ascending. For each non-empty slot:
   - `cdtToConsume = min(slotTotal, cdtBudget)`.
   - `slotCollateral = mulDiv(sentAmount, cdtToConsume, wantTotal)` (floor).
   - **PROPOSAL D15 (deferred settlement, on `proposal/liquidation-gas-behavioral`,
     owner ruling pending).** `_drainSlot` and `_partialDraw` are replaced by
     `_recordDraw`, which does exactly two things: debit the tier's live
     `totalBidAmount` and add `(cdtToConsume, slotCollateral)` to the tier's
     cumulative `{cumCdt, cumColl}` counters. No index write, no
     `epochScaleSum` write and — the big one — **no walk over the tier's
     `bids[]` on a full drain**. The Liquity indexes are folded in ONCE by
     `_foldPending`, before the tier's next bid-set change (`submitBid`,
     `retractBid`, `claimLiquidations`, waiting-bid promotion inside
     `liquidate`); views fold on read through `_slotView`.

     A tier is fully consumed exactly when `totalBidAmount == 0` with pending
     > 0. Its fold resets `P = 1e18`, `S = 0`, `epoch += 1`, `scale = 0` and
     writes `epochScaleSum[(closing epoch, closing scale)]`, but LEAVES the bid
     records in place as dead old-epoch entries:
     `_calculateRemainingBid` already returns 0 on an epoch mismatch and
     `_calculateLiquidatedCollateral` already reconstructs a cross-epoch share
     from that one map entry, so a dead bid reads back as worth zero principal
     and exactly the collateral the eager drain would have credited. It is
     popped when its owner next acts. Consequently `claimableCollateral` and
     `DrainedClaimAccrued` are never written / emitted on a fresh deploy, and a
     drained bidder claims with their bid ids rather than an empty array.

     EXACTNESS: within a tier consumption is pro-rata, so while the bid set is
     fixed sequential draws compose into their aggregate — `S + ΣK·P/T`,
     `P·(T−ΣC)/T`, `T−ΣC` — and the differences are wei-level only (the fold
     floors once where the eager path floored per draw; `mulDiv`'s floor is
     superadditive, so for a run with a FIXED bid set the deferred side is
     never below the eager side for a bidder and never above what the tier
     received). A RETRACT mid-run breaks the fixed-bid-set premise (it debits
     the FLOORED live principal), so the direction is a MEASURED BOUND, not a
     guarantee, once that happens: worst case 486 wei on retractable CDT / 30
     wei on collateral received-or-owed, either direction, gated by a
     5,000-wei regression tripwire (`BIDDER_SHORTFALL_TRIPWIRE` in
     `test/LiqQueueDeferredDifferential.t.sol`); the missing wei is stranded
     as escrow dust, not lost. `_recordDraw` carries a guard that forces a
     settle whenever an aggregated fold would cross a `SCALE_FACTOR` bump, so
     scale bumps land on exactly the draw the eager chain bumped on.

     **PORT-ONLY divergence pending the ruling:** the Rust reference
     (`bid.rs:591-684` `execute_pool_liquidation`, `bid.rs:687-752`
     `set_slot_total`) settles EAGERLY inside the walk, so accepting D15 is a
     two-repo change on the RUST side. The Quint model
     (`organs/liq_queue.qnt`) is NOT a second site to change: it declares
     `epoch_scale_sum` (`liq_queue.qnt:96`), initialises it empty
     (`liq_queue.qnt:102`) and then only ever carries it forward unchanged as a
     frame condition (`:294, :339, :352, :447, :480, :525, :543, :676`) — it
     never WRITES the map, so it does not model the Liquity index at all and
     has nothing to defer. (VERIFIED 2026-09-17; the earlier note here named
     Quint as an eager settler, which it is not.)

   - *(pre-D15, for reference)* If `cdtToConsume == slotTotal`: `_drainSlot`
     (REMEDIATION (M1-LQ-1) supersedes LQ-D-01: pre-accrues each bid, migrates
     its pending collateral into `claimableCollateral[asset][bidder]`,
     swap-and-pop deletes the bid from `s.bids[]` + `bidIndex`, bumps
     epoch; leaves `s.bids[]` empty so subsequent drain cycles cannot
     accumulate stale records).
   - *(pre-D15)* Else: `_partialDraw` — O(1) Rust-parity path (Stream5 / CL-5 /
     LQ-D-12 closure). Updates only the slot's
     `(productSnapshot, sumSnapshot, totalBidAmount)` and writes
     `epochScaleSum[(epoch, scale)] = sumSnapshot`. Implements the
     1e9 scale-bump (`bid.rs:672-680`) when the post-draw product
     would truncate below `SCALE_FACTOR`. Per-bid live values are
     resolved on read via `_calculateRemainingBid` /
     `_calculateLiquidatedCollateral` and settled at claim/retract
     time by `_accrueBid`.
3. Burn `cdtConsumed` of CDT via `Tokenfactory.burn`.
4. Refund un-allocated collateral if `collateralAllocated < sentAmount`.

#### 2.D.6 `claimLiquidations(bytes32 asset, uint256[] bidIds) → total`

(LiqQueue.sol.) `nonReentrant`. Owner-of-bid only on each non-empty
`bidIds` entry. Requires strictly-increasing `bidIds` (Finding #5)
when the array is non-empty.

REMEDIATION (M1-LQ-1): `bidIds` may be empty when the caller's only
outstanding payout is the per-bidder aggregate
`claimableCollateral[asset][msg.sender]` populated by `_drainSlot`.
Otherwise empty `bidIds` reverts `ZeroAmount`.

**PROPOSAL D15:** with deferred settlement nothing ever writes
`claimableCollateral` on a fresh deploy, because the drain no longer walks the
tier's bids. A drained bidder's collateral stays on their own bid record, so
they claim with `claimLiquidations(asset, [bidId, ...])`; the empty-`bidIds`
form now reverts `ZeroAmount` for them (it still serves the HP-50 leg
aggregate, which `lqRegistry.legClaim` supplies). The mapping and its public
getter are retained for ABI stability. `claimLiquidations` also folds each
touched tier's pending draws before `_accrueBid` (idempotent, so several bids
in one tier fold once).

For each active bid in `bidIds`: `_accrueBid`, then zero
`pendingLiquidatedCollateral`. At the end of the loop, the
per-bidder `claimableCollateral[asset][msg.sender]` aggregate is also
drained (zeroed + added to `total`). Sends `total` collateral via
`Tokenfactory.send`.

#### 2.D.7 Admin

`setPositionsContract` (`onlyOwner`), `setLtvDiscoContract` (`onlyOwner`,
launch-window only — grants the STEP BA-7 self-wire identity, AAW-R3;
`LiqQueue.sol:802`, event `LtvDiscoContractUpdated`), `updateConfig`
(`onlyOwner`, `nonReentrant`), `_applyConfigChange` for
`liqqueue.waiting_period`, `liqqueue.minimum_bid`,
`liqqueue.maximum_waiting_bids`, `liqqueue.positions_contract`,
`liqqueue.osmosis_proxy`.

---

## 3. Cross-organ interactions

### 3.A `Cdp.liquidate` → `LiquidationEngine.liquidate` (9-step cascade)

```
caller ─keeper──▶ Cdp.liquidate(positionId, owner)
       │
       │  [STEP 1] post-unfreeze grace check + accrue
       │  [STEP 2.5] frozen = _frozenCollateralIdx(pid)   // PRE-cascade snapshot
       │  [STEP 2]   insolvency check (frozen-aware prices)
       │  [STEP 3]   _requirePriceSafe per asset
       │  [STEP 4]   (PROPOSAL D2: the repayPropagation stage is removed)
       │
       └────────▶ LiquidationEngine.liquidate(pid, owner, caller)
                        │
                        │  Build memory propagation `p`.
                        │  Step 1 → 1.5 → 2 → (early-exit?) → 9 → 3 → 4 → 5 → 6 → 7 → 8
                        ▼
                  (see §6 full step-by-step; a seizure that hits a real
                  freeze mid-cascade writes Cdp.observedFrozen and masks
                  the asset — never reverts the cascade)

       ◀────── returns
       │
       │  [STEP 4.4] if (!frozen) frozen = _frozenCollateralIdx(pid)  // RE-READ,
       │             only promotes false→true — catches a freeze the engine
       │             discovered mid-cascade that STEP 2.5 could not see.
       │  [STEP 4.5 — F1 + B-1] read engine's LiquidationResult:
       │             fully && !frozen  -> _closePositionFully (replay guard)
       │             valid && !fully   -> _applyPartialLiquidation (stays open)
       │             !settled && !frozen -> legacy/mock fallback full-close
       │             (a FROZEN position is NEVER fully closed — the frozen
       │              entry must survive for the blacklist auction)
       │  [STEP 5] liquidationStatsLength ring-buffer
       │  [STEP 6] _assertCollateralRateAlignment, then
       │           LTV-must-not-increase check IFF p.exists && !frozen && !timerOnlyLane
       │  [STEP 7] AUTO-HANDOFF (owner ruling 2026-08-27): if frozen && p.exists
       │           && auctionContract is a contract, try/catch
       │           IBlacklistAuctionStarter.startBlacklistAuction(pid) — never
       │           reverts the liquidation on failure.
       │  (PROPOSAL D2: repayPropagation.active = false is removed)
       ▼
   PositionLiquidated event.
```

### 3.B `LiquidationEngine` → `LiqQueue.liquidate` (post-Track-1 pre-funded queue)

The pre-Track-1 path had Step 3 emit a `pullFee` to the queue's
address **and** LiqQueue.liquidate then pulled `sentAmount` from
`msg.sender` (the engine). M1-LE-1 closed the double-pull by removing
the queue's pull and replacing it with a balance-check (defense-in-depth):

```
LE._step3_lqQueueTransfer(p):
    for each collateral asset i:
        feeExtractor.pullFee(pid, owner, asset, collateralAmounts[i],
                             recipient = address(liqQueue))
            // physically moves tokens from CDP/Collateral lockbox → LiqQueue

LE._step4_lqQueue(p):
    for each asset i (until totalRepaid >= totalDebt):
        maxAmount = mulRatio(collAmount, cAssetPrices[i], creditPrice)   // CDT-equiv
        (amountSold, amountReceived) = liqQueue.liquidate(
            asset, maxAmount, collAmount, owner)
        p.totalRepaid += amountReceived

LiqQueue.liquidate(asset, maxAmount, sentAmount, _owner):
    require msg.sender == positionsContract        // = LiquidationEngine
    if collateralToken[asset] != 0:
        require collToken.balanceOf(this) >= sentAmount  // M1-LE-1 check
    _processWaitingBids(asset, every premium)
    walk slots ascending, drain or partialDraw each
    burn cdtConsumed of CDT
    refund (sentAmount - collateralAllocated) via collToken.send
```

### 3.C Bad-debt waterfall cascade

```
LE._step7_claimUpdate(p):
    badDebt = totalRepaid >= totalDebt ? 0 : totalDebt - totalRepaid
    if badDebt > 0:
        # LE-D-16: keyed by the position's OWN collateral denoms, split by
        # cAssetRatios. NOT creditDenom — the sink keys collateral-denom state.
        for (denom, share) in _badDebtAttribution(p, badDebt):
            badDebtSink.recordPendingBadDebt(denom, share)
        ─────────────────────────▶ Cdp.recordPendingBadDebt(asset, amount)
                                          (onlyEngine; not nonReentrant)
                                          │
                                          │  if active liquidation and
                                          │  surviving deployment principal:
                                          │    badDebtRecoveryDue[positionId]
                                          │      += amount
                                          │
                                          │  pendingBadDebt += amount
                                          │  head = pendingBadDebt
                                          │  pendingBadDebt = 0
                                          ▼
                                   _absorbBadDebt(asset, head):
                                      // §1 Reserve drain
                                      reserveAbsorbed =
                                         revenueDistributor.absorbFromReserve(residual)
                                      residual -= reserveAbsorbed

                                      // §2 Disco auction reservation
                                      discoReserved =
                                         ltvDisco.queueAuction(asset, residual)
                                      residual -= discoReserved

                                      // §3 Junior tranche slash
                                      juniorAbsorbed =
                                         transmuterJunior.absorbFromJunior(asset,
                                                                           residual)
                                      residual -= juniorAbsorbed

                                      // §4 Senior tranche slash
                                      (seniorAbsorbed, haircut) =
                                         transmuterSenior.absorbFromSenior(asset,
                                                                           residual)

                                      emit BadDebtAbsorbed(asset, amount,
                                            reserveAbsorbed, discoReserved,
                                            juniorAbsorbed, seniorAbsorbed,
                                            haircut)
```

Notes:
- Disco's auction termination shortfall re-enters via
  `Auction → Cdp.handleAuctionShortfall(asset, shortfall)`, which runs
  steps 3+4+haircut again on the shortfall (Cdp.sol:1403-1423).
- The senior haircut claim is recorded inside the Senior Transmuter
  (§5 of the waterfall) and refilled by RevenueDistributor; the CDP
  does not see it directly.
- Each step has `address(0)` guards so a partially-wired bootstrap
  cascade gracefully forwards the residual to the next step. The
  invariant `pending_bad_debt_nonneg` (CdpInvariants) is preserved
  because each absorber returns `≤ residual`.

### 3.D `Cdp._refreshAdaptiveRate` reads the avoidance-rate seam

[removed 2026-07-21 — avoidance-rate seam, HP-35] The prior destination
computation — `_discoSupplyAggregates` / `_basketTvlAggregates` /
`_safeDiscoLtv` feeding `insuranceRatio` + `lendingPoolComparativeRate` +
`discoComparativeRate` + `averageInducedRate` (the §4 Disco/lending-pool
comparative-rate averaging) — was DELETED. The destination is now the
avoidance-rate seam (W1 Stage 3):

[changed 2026-11-13 — Q85 / R58: one rate, one clock, one cumulative
index; refreshed on EVERY accrual, not only on a draw.]

```
Cdp._refreshAdaptiveRate(strict) → index:
    current = currentAdaptiveRate
    elapsed = rateLastAccruedAt == 0 ? 0 : now - rateLastAccruedAt
    // STEP 0 — integrate the OLD rate first: a refresh never re-prices
    // time that already passed. No division.
    index = rateIndex + current * elapsed
    rateIndex = index ; rateLastAccruedAt = now
    src = avoidanceRateSource
    if src == 0: destination = ratesConfig.baseInterestRate   // config fallback
    else:
        (ok, destination, discovered) = staticcall src.avoidanceRate()
                                        [+ avoidanceRateDiscovered() while unanchored]
        if !ok:
            if strict: revert AvoidanceRateSourceUnavailable   // draw path
            emit AdaptiveRateHeld(current) ; return index      // every other path
    clamp destination into [minAdaptiveRate, maxAdaptiveRate]
    anchorNow = discovered && !adaptiveRateAnchored            // Q58-B
    smoothed = CdpInternal.adaptiveSmoothRate(
        anchorNow ? 0 : current, destination, elapsed,
        minAdaptiveRate, maxAdaptiveRate, adjustmentSpeed)
    currentAdaptiveRate = smoothed
    if anchorNow: adaptiveRateAnchored = true ; emit AdaptiveRateAnchored(smoothed)
```

Callers: `_increaseDebt` (strict), `_accruePosition` (tolerant; repay,
close, liquidate, withdraw, settlement, engine step 1), `accrue` (tolerant,
once per call).

The destination is the avoidance rate — the floor-rounded weighted declared
APR over the cheapest 9% of redemption-exposed tracked AUM, including a
partial boundary vault (HP-35b) — wired SET-ONCE via
`setAvoidanceRateSource`. An unwired source uses the config fallback
(`baseInterestRate`). The smoothing and clamp math is unchanged (PR #35
semantics). The read is a low-level `staticcall`, so a code-less source
reads as `ok == false` instead of reverting in the caller's frame.

### 3.E `Cdp.liquidate` post-cascade position settlement (B-1 + F1 partial liquidation)

The engine runs the cascade against an in-memory snapshot, debiting that
snapshot's `collateralAmounts` by everything it consumes (fees, queue sales,
sell-wall), and stashes a `LiquidationResult { debtRepaid, fullyLiquidated,
remainingDenoms[], remainingAmounts[], valid }`. After `engine.liquidate()`
RETURNS, `Cdp` reads that result (`ILiquidationEngineResult.lastLiquidationResult`,
read-after-return — no reentrant callback into the `nonReentrant` frame) and
settles the stored position accordingly (Cdp STEP 4.5):

- **`valid && !fullyLiquidated` → `_applyPartialLiquidation` (reduce-not-zero).**
  The position STAYS OPEN. (a) LIFO-drain `debtRepaid` from `pending_interest`,
  then `rate_segments`, then `peg_rate_segments` (Rust default order). (b)
  Decrement `creditMinted` / `totalBorrowedAgainstAsset` / `supplyCaps.debt_total`
  by `debtRepaid`. (c) Set each collateral asset to its engine-reported REMAINING
  amount, decrement `collateralRateAssurance[d]` / `supplyCaps[d].current` by the
  seized delta, splice fully-drained entries. The residual collateral + debt stay
  with the borrower; the position is liquidatable again only if still insolvent
  (normal solvency gate). Post-op `_assertPositionSolventPostOp` runs (p.exists).
- **`valid && fullyLiquidated` → `_closePositionFully`.** Collateral exhausted
  (engine: remaining value ≤ `residualDustValue`); the uncovered debt was already
  routed as bad debt. Zero debt + collateral, decrement every ledger by the FULL
  stored amount, `delete _affiliations`, `p.exists = false`.
- **`!valid` (mock / legacy engine with no result) → `_closePositionFully`** as a
  fallback, preserving pre-F1 full-close behavior for non-result engines.

The full-close path remains the safety-critical replay guard (without it, a
liquidation could be replayed, double-paying caller fees / double-routing bad
debt). The partial path is the F1 parity fix: an over-collateralised position
liquidated on a blip keeps its residual instead of being zeroed.

Min-2: `Cdp` calls the 3-arg `engine.liquidate(positionId, owner, msg.sender)`,
forwarding the real liquidator so the caller/keeper fee routes to them rather
than to the CDP.

**Frozen-position interaction (PORT-ONLY, `specs/FROZEN_COLLATERAL.md`, owner
rulings 2026-08-25 / 2026-08-27).** `liquidate` tracks a local `frozen` flag
threaded through the whole call:

- **STEP 2.5** snapshots it BEFORE the engine runs, via
  `_frozenCollateralIdx(positionId)` — the union of the live issuer-freeze
  probe and the recorded `observedFrozen` flag. A known-frozen entry is
  priced 0 for the pre-cascade solvency check, so the engine never asks to
  seize it either (`positionCollateral` prices it 0 too): the cascade
  liquidates the SEIZABLE remainder and leaves the frozen entry physically
  in place.
- **STEP 4.4 (2026-08-27 fix)** re-reads the flag immediately after the
  engine returns: `if (!frozen) (frozen,) = _frozenCollateralIdx(positionId)`.
  This closes a gap the STEP 2.5 snapshot cannot: a freeze the engine only
  discovers AT the seizure transfer itself (`SeizureTransfer.attempt` failing
  on an unknown-freeze-ABI token, which is the entire reason
  `Cdp.observedFrozen` exists). Before this fix, all three downstream
  consumers of `frozen` read the STEP-2.5-stale `false`:
  - the STEP 4.5 `fully && !frozen` branch would run `_closePositionFully`,
    WIPING the position's collateral accounting and orphaning a custody
    clone that still physically held the frozen funds — the auction's
    `quoteFrozenAuction` would then see an empty collateral list and the lot
    would be unauctionable forever;
  - the `!settled && !frozen` legacy-fallback branch wiped the same way;
  - the STEP 6 `_assertPositionSolventPostOp` — which ALWAYS values every
    entry at LIVE oracle price, ignoring `observedFrozen` — would revert the
    whole transaction, rolling back the `observedFrozen` write the seizure
    path had just earned.
  The re-read only ever promotes `false → true`; a position frozen at STEP
  2.5 stays frozen. See `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`
  "Custody / issuer-freeze / blacklist auction" for the by-design framing
  (do not "optimize away" the double read).
- **STEP 4.5** additionally gates on the refreshed `frozen`: `fully &&
  !frozen` is required for `_closePositionFully`, and `!settled && !frozen`
  for the legacy fallback — a FROZEN position is NEVER fully closed
  regardless of what the engine reports, because the frozen entry must
  survive (open position, residual debt) for the blacklist auction.
- **STEP 6** skips `_assertPositionSolventPostOp` when `frozen` (in addition
  to the pre-existing `!p.exists` and `timerOnlyLane` skips) — the frozen
  entry is intentionally left backing residual debt above `maxLtv` at live
  price pending the auction; asserting solvency there would revert progress
  the cascade already made.
- **STEP 7 (auto-handoff, owner ruling 2026-08-27):** `if (frozen && p.exists
  && auctionContract.code.length != 0)`, `try IBlacklistAuctionStarter(auctionContract).startBlacklistAuction(positionId) {} catch {}`.
  Before this, `Auction.startBlacklistAuction` had no deadline and no caller
  incentive and nothing in the codebase invoked it — the keeper who would
  have to call it separately earns NOTHING on an all-frozen position, since
  collateral value is 0 and the gas-indexed caller stipend (§6 Step 9) caps
  to 0 with it. A fee-less second transaction is a step that, empirically,
  never happens (the same class of problem the retired
  `hasGoneThroughUSDCAuction` flag had — the fix is always to make the flow
  SHORTER). Folding the start into the SAME transaction that ran the cascade
  closes that gap. `try/catch`, PLUS the `auctionContract.code.length != 0`
  guard ahead of it, are both load-bearing: Solidity emits an `extcodesize`
  check before a high-level external call that reverts in the CALLER's frame
  (a bare `!= address(0)` check does not cover a non-contract address), and
  a failure inside the call itself (unwired organ, an already-live auction
  for this position) must cost the auction one block, never the liquidation.
  The permissionless `Auction.startBlacklistAuction(positionId)` entrypoint
  remains the retry path.

### 3.F Allocator-bound venue recall (Stream 4)

A borrower deploys through `CuratorAllocator.allocate(positionId, vault, amount)`.
The allocator validates DeploymentVaultFactory template provenance and immutable
CuratorVault wiring, measures deposited principal, then atomically calls
`Cdp.bindCuratorAllocation`. Borrower manual register/deregister selectors do not
exist. Cdp enforces position ownership/operator authority, positive allocator
principal, the active venue-address ban, a maximum of three pointers, and one
position binding per `(owner, vault)`.

`deployedTo[]` is a bounded liquidation-recall pointer list.
`CuratorAllocator.principalOf` is the interest amount authority; tuple
`deployedAmount` is synchronized telemetry. Allocator burns call
`syncCuratorPrincipal`; partial burns refresh telemetry and the final principal
burn releases the binding and pointer.

LiquidationEngine probes each non-banned pointer with fixed gas budgets, calls
`repayUserDebt`, and uses only its observed CDT balance delta.
`applyVenueRecall` retires debt and burns the same CDT amount; allocator share-burn
synchronization already updated principal telemetry, so the callback does not
debit it again.

A revert or zero-delta recall calls `markVenueLiquidationFailed`, setting a
protocol-wide **12-hour operational ban keyed by venue address**. The ban pauses
recall and new/increased allocation. It deliberately retains the existing
pointer, single-position binding, and allocator-measured 0%-interest coverage,
because the principal remains deployed. Expiry automatically re-enables recall;
the binding is released only when measured principal reaches zero.

Verification requires debt retirement to equal observed CDT, the pointer count to
remain at most three, a unique binding for every positive principal balance, and
failed recall to preserve pointer/binding/coverage throughout the 12-hour ban.

### 3.G `Cdp` ↔ `Collateral` custody-floor reconciliation (2026-08-27, grafted from `feat/custody-phase-b`)

PORT-ONLY. Canonical design doc: `specs/FROZEN_COLLATERAL.md` "Custody value
floor + clone recycling"; this section covers only the cross-organ call
shape. `Collateral` itself (the clone free-list: `wireCustody`,
`acquireClone`, `releaseClone`, `custodyFreeListLength`) is out of this
document's scope (§0.1 excludes `Collateral`) and is specified there.

`Cdp._reconcileCustody(positionId, p)` (Cdp.sol:3611-3664) is called from
three sites, always AFTER the site's own primary state mutation, never on
price drift alone (§1.1 constants note above):

| Call site | Cdp.sol | Direction possible |
|---|---|---|
| `deposit` STEP 2.5 | 1423-1428 | promote only (deposit only grows value) |
| `withdraw` STEP 3.5 | 1546-1551 | demote only (withdraw only shrinks value) |
| `closePosition` STEP 6.5 | 2844-2851 | demote only (close only shrinks value) |

Cross-organ calls made by `_reconcileCustody`:

- **Promote**: `Collateral.acquireClone(positionId)` (`onlyCustodyCdp`;
  reused off the free-list when a valid candidate exists, else freshly
  minted via `Clones.clone`), then per custodied denom held: a raw
  `Tokenfactory.send` (pool → clone) followed by
  `IPositionCustody(clone).syncIn(token)` (`onlyCdp`) to credit the balance
  delta.
- **Demote**: `IPositionCustody(clone).sweepTo(address(this))` (`onlyCdp`;
  reverts `SweepIncomplete` if any token fails to fully drain), then
  `Collateral.releaseClone(positionId, clone)` (`onlyCustodyCdp`) to return
  the clone to the free-list.
- **Skip condition (demote only)**: `_isCloneFrozenAnyCustodied(positionId)`
  — a frozen clone cannot be swept, so demote is skipped outright and the
  clone is left for the blacklist-auction path.
- **Fail-safe on unset oracle**: `_reconcileCustody` returns immediately
  when `address(oracle) == address(0)`, rather than let
  `_resolvePricesView`'s revert-safe all-zero-price fallback read as "$0"
  and demote every isolated position. A deliberate divergence from
  `feat/custody-phase-b`, which would demote in that case.

Two sources of truth for the clone implementation address —
`Cdp.usdcCustodyImpl` (Cdp.sol:457, authoritative setter, legacy name kept
for ABI stability) and `Collateral.custodyImpl` (recycler's own copy) — are
independent storage slots by design; the CDP mints locally when `Collateral`
is unwired and routes through the recycler when wired. Pinned equal at
deploy time only: `script/DeployFullSystem.s.sol:1002-1005`
(`_assertConformance`). Cross-reference: `specs/CAPITAL_LOSS_SURFACE.md` row
CU-5; `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` "Custody value floor +
clone recycling".

---

## 4. Invariants

### 4.A Per-contract invariants

#### 4.A.1 `Cdp` (CdpInvariants.sol)

| Name | Predicate | Proof obligation | Cost | Runtime |
|---|---|---|---|---|
| `inv_position_solvent_before_mint` | Pre-condition: for every position `p` after `increaseDebt` (and `withdraw`), `¬borrowInsolvent(p)` — debt/cv ≤ avg `max_borrow_LTV` (Q41-W1, owner ruling 2026-09-20) | `increaseDebt` STEP 7 / `withdraw` STEP 5 revert if `insolvent(mp(p), prices, true)`; detector `testFuzz_Q41W1_NoLtvRaisingActionEndsAboveBorrowLine` (`test/regression/Q41W1BorrowLtvGate.t.sol`) | structural | no-op |
| **Invariant B** — `inv_position_solvent_post_op` | **NO-WORSE FORM (owner approval 2026-09-22).** For every position `p` at the END of `deposit`, `withdraw`, `increaseDebt`, `repay` and a partial `closePosition` (NOT `liquidate` — see V-CDP-B2; NOT `accrue` — assert removed 2026-09-22): the transaction reverts iff `debtValueUSD > collateralBackedUSD` **AND** the operation RAISED the ratio `debtValueUSD / collateralBackedUSD` versus the pre-op reading. Both readings use the same helper `_solvencyPair` — LIVE oracle + LIVE `currentMaxLTV`, independent of cached `max_borrow_LTV` — and the pre reading is taken on the paths that crank (`deposit`, `withdraw`, `increaseDebt`) AFTER that crank, so both readings see the SAME line; `repay` and `closePosition` deliberately do NOT crank because nothing between their two readings pokes the glide, so they see the same line anyway (refuter M-1). On `repay`/`closePosition` the pre reading is taken after `_accruePosition` so pre-existing interest is not charged to the repayer. Comparison is by cross-multiplication (`postDebt × preColl > preDebt × postColl`), no division. | `_assertPositionSolventPostOp(p, preDebt, preColl)` reverts with `PositionUnsolventPostOp(positionId, debtUsd, backedUsd)`; `_ratioWorsened` handles the zero-collateral cases explicitly. Cost: O(`p.collateral_assets.length`) paid TWICE (pre and post), typically 1–3 each. | structural | revert |
| **Invariant B — why it is no longer absolute** | The ABSOLUTE form reverted on any under-collateralized result whatever the operation did. Combined with master's `liquidate` gating on the STORED `CAsset.max_LTV` snapshot, a live LTV drop BRICKED the position: partial repay reverted, `accrue` reverted, `withdraw` reverted, and `liquidate` still called it solvent — neither curable nor liquidatable. Only a 100% repay passed, via the `debtValueUSD == 0` early return. `increaseDebt`/`withdraw` worsen by construction so their behaviour is UNCHANGED; `deposit`/`repay`/partial `closePosition` improve the ratio and are the CURE path, now always open. `accrue` drops the assert outright: interest accruing past the line is the expected pre-liquidation state, and solvency is enforced at `liquidate`, which since 2026-09-22 refreshes the line (STEP 2.3) before its gate. Provenance: `docs/LTV-CHANGE-PARITY-AUDIT.md` §3 row 5b + §7; `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`. | — | structural | — |
| `inv_credit_minted_nonneg` | `creditMinted ≥ 0` | All decrements (`repay`, `closePosition`, `liquidate`) use `satSub` | cheap | revert |
| `inv_pending_revenue_nonneg` | `Debt.basket.pending_revenue ≥ 0` | mutators are `recordAccruedInterest` (additive) and `settleRevenue` (saturating draw-down) | cheap | revert |
| `inv_pending_bad_debt_nonneg` | `pendingBadDebt ≥ 0` | `recordPendingBadDebt` adds then zeroes; cascade is residual-non-negative by construction | cheap | revert |
| `inv_max_positions_per_user` | `forall u: count(userPositionIds[u]) ≤ MAX_POSITIONS_AMOUNT` | `deposit` rejects new id when count == max | ghost | log (write-site enforced) |
| `inv_affiliate_limit` | `forall pid: |_affiliations[pid]| ≤ AFFILIATE_LIMIT_PER_POS` | `setAffiliate` rejects on cap | ghost | log |
| `inv_affiliate_fees_capped` | `forall a in _affiliations: a.fee ≤ affiliateFeeMax` | `setAffiliate` rejects if fee > max | ghost | log |
| `inv_liq_fee_capped` | `liq_fee ≤ MAX_LIQ_FEE`; Cdp feeds `liq_fee = 0` since Q58 (field deleted) | structural (Q58) | cheap | revert |
| `inv_max_ltv_capped` | `forall sc in supplyCaps: collateral.currentMaxLTV(sc.asset_denom) ≤ MAX_LTV_HARD_CAP` — this library's local `MAX_LTV_HARD_CAP` alias is bound to `MembraneConstants.NO_DELAY_LTV_HARD_CAP` (96e16, the absolute ceiling every asset must satisfy, owner-ruled 2026-09-19), NOT the 90% default; the tighter per-asset bound (`≤` the listing's own `max_ltv_cap`) is enforced by `Collateral.currentMaxLTV` itself | governance of `Collateral`; bound to `MembraneConstants.NO_DELAY_LTV_HARD_CAP` (`CdpInvariants.sol:74`) | expensive | revert |
| `inv_position_debt_at_minimum_or_zero` | `forall p: totalDebt(p) == 0 ∨ totalDebt(p) ≥ debtMinimum` | enforced by `repay`, `increaseDebt`, `closePosition` | structural | no-op |
| `inv_supply_caps_respected` | `forall sc: toCanonical(sc.current, decimals) ≤ sc.cap` (when cap is absolute) | `_enforceSupplyCap` on every increment (canonical 18-dec units) | expensive | circuit-breaker |
| `inv_liquidation_stats_capped` | `liquidationStatsLength ≤ liquidationStatLimit` | ring-buffer modulo | cheap | log |
| `inv_owner_governance_distinct` | `owner ≠ governance` | `AccessControl._initAccessControl` rejects equality | cheap | revert |
| `inv_no_unilateral_capital_loss_path_CDP` | `inv_liq_fee_capped ∧ inv_max_ltv_capped ∧ inv_owner_governance_distinct` | composite | cheap | revert |
| `inv_rate_index_integrates_published_rate` (Q85 / R58) | Projected to now, `rateIndex + currentAdaptiveRate × (now − rateLastAccruedAt)` equals the observer's integral of the rate published after each refresh (two-sided) | `_refreshAdaptiveRate` STEP 0 adds `old rate × elapsed` before the rate moves; no other writer | ghost | log |
| `inv_floating_rate_bounded` (Q85 / R58) | once refreshed, `minAdaptiveRate ≤ currentAdaptiveRate ≤ maxAdaptiveRate` | `adaptiveSmoothRate` clamps every return path | cheap | revert |
| `inv_floating_segments_single` (Q85 / R58) | `forall p`: at most one segment with `fixedRate == 0` in `rate_segments` and in `peg_rate_segments` | `_addPrincipal` adds to the existing floating segment; rate churn pushes nothing | ghost | log |
| `inv_interest_ledger_conserved` (Q85) | `Σ_p p.pending_interest == Debt.basket.pending_revenue` (two-sided) | one figure is added to both in `_accruePositionAt` STEP 3; every drain calls `settleRevenue` with the drained amount | ghost | log |
| `inv_fixed_excess_bounded` (Q85) | `excessPaid ≤` the largest `fixedAccrued − floatingAccrued` seen at a cash payment, `excessPaid ≤ fixedAccrued`, and once all interest is paid in cash `excessPaid ≥ max(fixedAccrued − floatingAccrued, 0)` | `_takeFixedRateExcess` (pool first, cumulative, no claw-back) | ghost | log |
| `inv_deployment_venues_bounded` (Stream 4 / DV-1) | `forall pid: |_positions[pid].deployedTo| ≤ 3` | allocator-authenticated binding enforces the cap; final allocator principal burn removes pointers | cheap | revert |
| `inv_venue_recall_credit_minted_lockstep` (Stream 4 / DV-3) | After every successful `applyVenueRecall(p, v, a)`: outstanding decremented by exactly `min(a, debtPre(p))` (via `Debt.decreaseOutstanding`) AND the matching CDT burn succeeds. A missing role, token shortfall, or burn failure reverts the whole recall, leaving debt, supply, venue assets and borrower shares unchanged. | `applyVenueRecall` retires via `_retireDebt` and performs an uncaught exact burn from its own balance | structural | revert |
| `inv_venue_recall_no_double_retire` (T3) | On a venue-recall + PARTIAL liquidation, the recalled principal is retired EXACTLY ONCE: the engine's `debtRepaid` (which includes the recall) is netted by `_recalledDebtThisLiq` before `_applyPartialLiquidation` drains/retires, so `cdt_minted` falls by `recall + cascade`, never `2·recall + cascade`. | `liquidate` resets the accumulator; `applyVenueRecall` accumulates the engine's `applied`; the partial branch subtracts it. Regression: `test_F1_VenueRecall_PartialLiq_RetiresRecallOnce` (fail-on-bug verified). | structural | revert |
| `inv_venue_global_ban_monotone` (Stream 4 / DV-2) | `globalVenueBannedUntil[v]` is only written by `markVenueLiquidationFailed` to `block.timestamp + VENUE_BAN_DURATION`; the value only goes up before the natural-time expiry. | only-engine modifier on the sole mutator | cheap | log |
| `inv_asset_token_segment_injective` (2026-09-17; re-keyed by SEGMENT 2026-09-19) | `forall d1, d2: assetToken[d1] == assetToken[d2] ∧ ltvCap(d1) == ltvCap(d2) ⟹ d1 == d2` — equivalently `denomOfSegment[segmentOf(d)] == d` for every wired denom `d`, where `ltvCap(d)` is `_ltvCapOf(d)`, a TOLERANT read of `collateral.ltvCap(denom)` that folds to 0 on revert/no-code/unregistered denom | `setAssetToken` reads `denomOfSegment[segmentKey(token, _ltvCapOf(denom))]` before writing either map and reverts `TokenAlreadyWired(token, existingDenom)` if non-zero, so no wiring transaction can ever create a second denom for an already-wired `(token, ltvCap)` segment; a second denom for the SAME token at a DIFFERENT cap is allowed (segment evolution, owner ruling 2026-09-19) | structural | revert |
| `inv_autonomous_segment_anchor` (2026-09-19) | A denom wired by `ltvDisco` (the autonomous BA-7 caller) is ALWAYS the token's FIRST-ever denom: `forall t: (ltvDisco wired denom d for token t) ⟹ firstDenomOfToken[t] == d` — equivalently, once any denom exists for `t` (owner- or autonomous-wired), no FURTHER autonomous wire for `t` can ever succeed, at any `ltvCap` | `setAssetToken` reads `firstDenomOfToken[token]` and, when `msg.sender==ltvDisco` and it is already non-zero, reverts `AutonomousSegmentNotAllowed(token, existingDenom)` BEFORE the segment check runs, so the autonomous path can only ever write a token's FIRST denom; only the owner path (or, once built, a Disco cap vote) may add a later segment (refuter F1, 2026-09-19) | structural | revert |

#### 4.A.2 `Debt` (DebtInvariants.sol)

| Name | Predicate | Proof obligation | Cost | Runtime |
|---|---|---|---|---|
| `inv_accrued_interest_formula` | `pending_revenue == Σ position.pending_interest` (booked per-position, no independent aggregate ledger) | `recordAccruedInterest` (add) / `settleRevenue` (draw-down) are the only writers | expensive | log |
| `inv_debt_under_cap` | `basket.cdt_minted ≤ basket.debt_cap` | `mintBorrow` reverts if violated; config change rejects shrink below current | cheap | revert |
| `inv_interest_rate_capped` | `basket.base_interest_rate ≤ MAX_INTEREST_RATE` (1e18) | constructor + config change | cheap | revert |
| `inv_borrow_limit_pct_capped` | `borrow_limit_pct ≤ MAX_BORROW_LIMIT_PCT` (1e18) | constructor + config change | cheap | revert |
| `inv_minted_in_window_under_quota` | `max(0, cdt_minted − minted_at_window_start) ≤ window_quota` (R92: net, live) | `mintBorrow` reverts on `newWindow > quota` | cheap | revert |
| `inv_window_wellformed` | `window_start ≤ window_end` (= window_start + DAILY_WINDOW_S) | trivial; window rolls forward | cheap | revert |
| `inv_no_unilateral_capital_loss_path_DBT` | composite of `inv_debt_under_cap ∧ inv_interest_rate_capped ∧ inv_borrow_limit_pct_capped` | composite | cheap | revert |

Linked Lean theorem: `InterestAccrual.accrued_additive` proves that
the discretized per-position accrual (`MembraneMath.accrueInterest`,
still the math primitive computing each position's slice) is sub-additive
over disjoint intervals, so `settleRevenue` can never draw down more than
the integrated interest that was booked.

#### 4.A.3 `LiquidationEngine` (LiquidationEngineInvariants.sol)

| Name | Predicate | Cost | Runtime |
|---|---|---|---|
| `inv_only_one_in_flight` | `¬(f1.active ∧ f2.active ∧ f1.pid ≠ f2.pid)` | cheap | revert |
| `inv_outcome_well_formed` | `finalized ⇒ totalDebt > 0 ∨ totalCollateral > 0` (stub `|| true` in current code) | cheap | revert (effectively log) |
| `inv_timer_window_wellformed` | `windowStart ≤ windowEnd` | cheap | revert |
| ~~`inv_stats_capped`~~ | ~~`_stats.length ≤ LIQUIDATION_STATS_CAP (500)`~~ | — | — | *(PROPOSAL D1: DELETED. `_stats` is gone, so there was no live length to feed the predicate; the Foundry `invariant_stats_capped`, the library function `LiquidationEngineInvariants.inv_stats_capped` and its `Config.stats_cap` field are all removed. Quint still models it — PORT-ONLY divergence pending the D1 ruling.)* |
| `inv_liq_fee_capped` | `liq_fee ≤ MAX_LIQ_FEE`; fed 0 since Q58 | cheap | revert |
| `inv_liquidation_delay_positive` | `liquidationDelay > 0` | cheap | revert |
| `inv_owner_governance_distinct` | `owner ≠ governance` | cheap | revert |
| `inv_fee_cap_safety` | alias of above; fed 0 since Q58 | cheap | revert |
| `inv_chain_complete_structural` | every entry to `liquidate` reaches Step 8 (timer-only path included) | structural | no-op |
| `inv_no_unilateral_capital_loss_path_LE` | composite | cheap | revert |

Linked Lean theorem: `LiqFeeCap.liq_fee_cap_safe` proves
`_applyFeeCap` returns `(callerFee', protocolFee')` such that
`(callerFee' + protocolFee') * repayValue ≤ collateralValue`.

#### 4.A.4 `LiqQueue` (LiqQueueInvariants.sol)

| Name | Predicate | Cost | Runtime |
|---|---|---|---|
| `inv_max_premium_within_bounds` | `q.maxPremium ≤ MAX_PREMIUM_HARD_CAP (1e18)` | cheap | revert |
| `inv_bid_threshold_within_bounds` | `q.bidThreshold ≤ MAX_BID_THRESHOLD (1e30 in library; 1e7 at queue add)` | cheap | revert |
| `inv_slots_match_max_premium` | `max_slots > 0` (stub) | cheap | revert |
| `inv_bid_id_monotone` | `curr ≥ prev` after every `submitBid` | cheap | revert |
| `inv_total_bid_amount_matches_active_sum` | `s.totalBidAmount == sum of s.bids[i].amount` (ghost) | ghost | log |
| `inv_waiting_bids_capped` | `|s.waitingBids| ≤ config.maximumWaitingBids` (write-site enforced) | cheap | log |
| `inv_active_bid_no_wait_end` | for every `b ∈ s.bids`, `b.waitEnd == 0 ∧ ¬b.waiting` | ghost | log |
| `inv_waiting_bid_has_wait_end` | for every `b ∈ s.waitingBids`, `b.waitEnd > 0 ∧ b.waiting` | ghost | log |
| `inv_product_snapshot_positive` | for every initialised slot, `s.productSnapshot > 0` (floor-clamped to 1 in `_partialDraw`) | ghost | log |
| `inv_consumption_lowest_premium_first` | structural; the `for p in 0..maxPremium` loop in `liquidate` | structural | revert (constant true) |
| `inv_no_reply_handlers` | structural | structural | revert |
| `inv_no_stability_pool` | structural | structural | revert |
| `inv_only_positions_liquidates` | `msg.sender == config.positionsContract` enforced at write site (`NotPositionsContract`) | structural | revert |
| `inv_owner_governance_distinct` | cheap | revert |
| `inv_no_unilateral_capital_loss_path_LQ` | composite | cheap | revert |

### 4.B Cross-contract invariants

| Name | Statement | Maintainers |
|---|---|---|
| `inv_cdt_supply_conservation` | T3: `cdt_minted == genesisCdtMinted + Σ mintBorrow − Σ decreaseOutstanding`, i.e. NET position-backed debt. Physical `IERC20(cdt).totalSupply()` diverges from `cdt_minted` by the bad-debt supply burns (`burnAgainstBadDebt`, reserve/revenue absorbs) that no longer retire principal — by design (retire-at-absorption). | `Debt.mintBorrow` (+), `Debt.decreaseOutstanding` (−, sole decrementer). `burnAgainstBadDebt` and the reserve/revenue absorb burns reduce supply only. |
| `inv_credit_minted_alignment` (T3) | `Cdp.creditMinted() == Debt.positionDebtOutstanding() == Debt.basket.cdt_minted − genesisCdtMinted` — exact equality (single writer, view), not just `≤`. Genesis-netting keeps it position-only (== Rust `total_all_debt()`). Verified by `invariant_creditMinted_tracks_cdt_minted` in the Cdp fuzz handler. | `Cdp.creditMinted()` is a pure view; `Debt.mintBorrow` / `Debt.decreaseOutstanding` are the only writers of `cdt_minted`; `genesisCdtMinted` is immutable. |
| `inv_bad_debt_conservation` | At cascade settle: `amount_recorded_at_T0 == reserve_drained + disco_cdt_fulfilled + junior_slashed_total + senior_slashed_total + senior_haircut_claim` (BAD_DEBT_WATERFALL.md "Conservation invariant") | `_absorbBadDebt` emits one `BadDebtAbsorbed` event with all five legs; downstream invariants live in RevDist, LtvDisco, Transmuter. |
| `inv_position_state_eradicated_after_liquidation` | After `Cdp.liquidate` returns, `_positions[pid].exists == false`, `_affiliations[pid] == []`, and the totals decrement to zero | Cdp.sol:1030-1090 (B-1 fix). |
| `inv_collateral_rate_alignment` | For every `denom`, `collateralRateAssurance[denom] == sum over p of asset_amount(denom)` | Every deposit/withdraw/closePosition increments/decrements identically. Liquidate's post-cascade wipe also decrements. |
| `inv_total_borrowed_alignment` | For every `denom`, `totalBorrowedAgainstAsset[denom] == sum over p with p.borrowAsset == denom of totalDebt(p) - excess_already_repaid` (modulo bookkeeping race during cascade) | Every increment/decrement is paired. |
| `inv_supply_cap_alignment` | `supplyCaps[i].current == collateralRateAssurance[supplyCaps[i].asset_denom]` and `supplyCaps[i].debt_total == sum of position rate_segments amounts for borrows against asset_denom` | Each mutator updates both maps in lockstep. |
| `inv_queue_cdt_balance_alignment` | `IERC20(cdt).balanceOf(LiqQueue) ≥ sum over (asset, premium) of slots[asset][premium].totalBidAmount` | `submitBid` pulls equal; `retractBid` sends equal; `liquidate` burns equal. |
| `inv_queue_collateral_balance_alignment` | For every `asset`, `collateralToken[asset].balanceOf(LiqQueue) ≥ sum over active bids of b.pendingLiquidatedCollateral` | `liquidate` pre-funded; refunds preserve residual; claim/retract send out. |
| `inv_liquidation_engine_collateral_zero_balance` | The LE holds NO collateral between liquidations | every Step-9 / Step-3 transfer pushes to caller / queue / fee recipient |

---

## 5. Critical bug-fixes — REMEDIATION reference

(Compact map of `REMEDIATION (...)` and `Parity ...` and `Audit ...`
markers visible in the four source files. Tests under `test/`.)

### Cdp.sol

| Marker | Bug | Fix | Regression test |
|---|---|---|---|
| Audit C-1 | `repay` did not pull/burn CDT; CDT could be repaid notionally | `repay` now `Tokenfactory.pull/burn/send` (Cdp.sol:908-920) | `test_Repay_PullsAndBurnsCDT` |
| Audit C-2 | `deposit` did not move collateral tokens | `Tokenfactory.pull` per fund (Cdp.sol:632) | `test_Deposit_PullsCollateral` |
| Audit C-3 | Caller-supplied prices to `withdraw / increaseDebt / liquidate` | All paths use `_resolvePrices(p)` driven by the on-chain `oracle` (`IOracleMin`) | `test_Withdraw_UsesOracle` |
| Audit C-4 | `accrue(elapsed)` was caller-supplied → time inflation attack | `elapsed` derived internally from `basket.last_accrued` (Cdp.sol:1278) | `test_Accrue_RejectsCallerElapsed` |
| Audit C-5 | `closePosition` dropped the collateral payout and skipped CDT pull/burn | Pulls/burns CDT and pushes pro-rata collateral via `Tokenfactory.send` | `test_ClosePosition_PaysOutCollateral` |
| Audit C-6 | every state-changing entrypoint missing `nonReentrant` | `nonReentrant` applied to deposit/withdraw/increaseDebt/repay/liquidate/closePosition/accrue/setAffiliate/handleAuctionShortfall/sweep | covered by Phase N-0 |
| Audit C-7 | composite of C-1 to C-6 | composite | composite |
| Parity C-2/C-3 | `repay` and `accrue` missed `notFrozen` | Modifier applied (Cdp.sol:887, 1253) | `test_Repay_RejectedWhenFrozen` |
| Parity C-4 | post-unfreeze 1h grace not enforced | `freezeTimer.endTime + 1h` guard in `liquidate` | `test_Liquidate_RespectsPostUnfreezeGrace` |
| Parity C-5 | per-asset `oracle.isPriceSafe` check missing | `_requirePriceSafe` in withdraw / increaseDebt / liquidate | `test_Withdraw_RevertsOnUnsafePrice` |
| Parity C-6 | supply-cap not enforced post-mutation | `_enforceSupplyCap` after every increment (canonical 18-dec units since the 2026-08-14 decimals fix) | `test_SupplyCap_Absolute18Dec_OverCapReverts`, `test_SupplyCap_Absolute6Dec_OverCapReverts`, `test_SupplyCap_MixedDecimals_RatioEnforced` (SupplyCapDecimals.t.sol) |
| Parity D | `rates.rs` rate engine not ported | Live `_refreshAdaptiveRate` + `_accruePosition` + smoothing | `test_AdaptiveRate_RespondsToDiscoLenderTally` |
| Audit M-1 | `_assertCollateralRateAlignment` read dead `pendingRevenue` storage | Reads `Debt.basket().pending_revenue` via `_readDebtBasket` | invariant assertion in handler |
| Audit M-3 | `recordPendingBadDebt` callable by `address(this)` self-call | Tightened to `onlyEngine` | `test_RecordPendingBadDebt_RejectsCdp` |
| Audit M-5 | `debtMinimum` enforced pre-decrement (could brick during repay) | Post-decrement assertion | `test_Repay_RejectsBelowMinimum` |
| Audit M-6 | zero-amount collateral entries unbounded | `_spliceCollateralEntry` on drain | `test_Withdraw_SplicesEmptyEntries` |
| Audit M-7 | `closePosition` missed per-asset borrow ledger updates | `borrowAsset` parameter added; ledgers decremented | `test_ClosePosition_DecrementsBorrowLedger` |
| Audit M-8 | `_affiliations[pid]` never cleared on full close | `delete _affiliations[positionId]` when `clamped == 1e18` | `test_ClosePosition_ClearsAffiliations` |
| Parity M-9 | `liquidationStatsLength` froze at limit | Ring-buffered modulo | `test_Liquidate_RingBuffersStats` |
| Parity Min-1 | `closePercentage > 1e18` revert | Clamp to 1e18 | `test_ClosePosition_ClampsPercentage` |
| Parity Min-2 (FIXED) | keeper/caller fee routed to the CDP, not the real liquidator | `ILiquidationEngine` gained a 3-arg `liquidate(positionId, owner, caller)`; CDP forwards `msg.sender` so the caller fee reaches the liquidator | `test_LE_Min2_CallerFeeRoutesToPassedCaller` |
| Parity Min-3 | freeze timer not written | `setBasketFrozen` writes startTime/endTime per edge | `test_FreezeTimer_Stamped` |
| REMEDIATION (Major-C-1) | adaptive rate map statically anchored at base | [destination swapped 2026-07-21 — avoidance-rate seam, HP-35] `_refreshAdaptiveRate` reads the `IAvoidanceRateSource` seam (config fallback until W3); the Disco lender-tally + TVL-insurance destination math was deleted | `test_AvoidanceRateSource_DestinationFollowsSourceAndHardReverts` |
| REMEDIATION (Major-M-8) | `rate_segments[]` linear-growth DoS | [changed 2026-11-13 — Q85] floating debt is ONE segment per pool (`_addPrincipal`); the same-rate tail-merge is gone with the stored rate | `test_IncreaseDebt_MergesSegmentsAtSameRate`, `test_R58_RateChurnDoesNotGrowSegments` |
| REMEDIATION (Q85 / R58) | every loan kept its draw-day rate for life: `_increaseDebt` stored `_positionEffectiveRate(p)` in the segment and `_accrueSegments` charged it for ever; the smoothed rate reached new draws only; rate churn walked a position to the 64-segment cap. Owner 2026-11-13: "All debt is supposed to float except fixed rates" | one cumulative index `rateIndex` of the one smoothed rate; `_accruePositionAt` charges `principal × Δindex`; refresh on every accrual; `RateSegment.rate` renamed `fixedRate` (0 = floating) | `test/regression/R58FloatingDebt.t.sol` (5 tests, red on `ec2aac0`), `test/FloatingDebt.t.sol`, class detector `test/invariants/FloatingDebtInvariants.t.sol` |
| REMEDIATION (Q85 revert-vs-hold) | with a refresh on every accrual, a reverting rate source would stall repay / close / liquidate | STRICT on the draw (`AvoidanceRateSourceUnavailable`), HELD rate elsewhere (`AdaptiveRateHeld`); low-level `staticcall` | `test_Q85_SourceDown_HoldsRate_ExitsStillWork`, `test_Q85_SourceDown_DrawReverts`, `test_Q85_CodelessSource_HoldsOnAccrue_RevertsOnDraw` |
| REMEDIATION (CDP-rates-cpc-oracle) | [deprecated 2026-07-21 — under-peg bump removed] CPC silently failed open | Oracle path + safety fallback + governance hook (bump surface deleted; `_creditPriceForController` survives for debt valuation) | `test_AdaptiveRate_CpcOracle_FallsBackToSnapshot` |
| REMEDIATION (CDP-rates-smoothing) | rate destination applied without smoothing | `adaptiveSmoothRate` Taylor-exp port + `rateLastAccruedAt` | `test_AdaptiveRate_Smoothing_DampensImmediateShock`, `test_Q85_OneBlockSpikeIsBoundedBySmoothing` |
| REMEDIATION (Q58-A) | `adjustmentSpeed = 0` froze the rate, contrary to the documented "jump to destination" | `adaptiveSmoothRate` STEP 2a | `test_Q58_AdjustmentSpeedZero_JumpsToDestination` |
| REMEDIATION (Q58-B) | launch rate smoothed up from the 1 % genesis seed (Q53: > 100 bp low for 149 days at k = 1/yr) | `adaptiveRateAnchored` latch + `IAvoidanceRateSource.avoidanceRateDiscovered()` | `test_Q58_FirstDiscoveredRate_AnchorsAdaptiveRate`, `test_Q58_RealRegistry_FirstDiscoveryAnchorsCdpRate` |
| REMEDIATION (B-1 / Track 1.C) | replay-liquidation vulnerability | Cdp STEP 4.5 settles from the engine's `LiquidationResult`: `_closePositionFully` on full liquidation (replay guard) | `test_Liquidate_PositionClosedAfterCascade_BlocksReplay`, `test_F1_FullyLiquidated_ClosesViaResult` |
| F1 (partial-liquidation parity) | engine zeroed the whole position even when only part was needed → borrower lost residual collateral | Engine targets the Rust `get_repay_quantities` partial amount; bad debt decided post-cascade from remaining collateral; CDP `_applyPartialLiquidation` reduces-not-zeroes and keeps the position open (Cdp STEP 4.5 + LiquidationEngine `_runLiquidation`/`_stashLiquidationResult`) | `test_F1_PartialLiquidation_ReducesAndStaysOpen`, `PartialLiquidation.t.sol` (8) |
| F2 | `withdraw` price-safety checked only withdrawn denoms; solvency reads ALL collateral | `withdraw` now `_requirePriceSafe` over every `collateral_assets[i]` before the solvency check | `test_F2_Withdraw_RevertsWhenOtherAssetPriceUnsafe` |
| F3 | `deposit` credited unregistered denoms with no token movement (phantom collateral) | `deposit` reverts `UnregisteredCollateral(denom)` when `assetToken[denom] == 0` | `test_F3_Deposit_RevertsOnUnregisteredCollateral` |
| F4 | `deposit` credited nominal `f.amount`, not the received amount (fee-on-transfer over-credit) | `deposit` credits the `balanceOf` delta across the pull | `test_F4_Deposit_CreditsReceivedNotNominal` |
| Peg-debt (Critical) | `peg_rate_segments` was minted but NEVER drained → peg debt unrepayable, counted forever | LIFO drain extended to `peg_rate_segments` (Rust default order) in repay / closePosition / applyVenueRecall / `_applyPartialLiquidation`; deleted in `_closePositionFully` | `test_PegDebt_CanBeRepaid` |
| STEP 4.4 (custody, 2026-08-27) | mid-cascade freeze discovery read a STEP-2.5-stale `frozen == false`: `_closePositionFully` wiped the collateral accounting and orphaned a still-funded custody clone (unauctionable forever), and STEP 6's live-price solvency assert reverted the tx and rolled back the just-earned `observedFrozen` write | `liquidate` STEP 4.4 re-reads `_frozenCollateralIdx(positionId)` after the engine returns whenever the STEP 2.5 snapshot was `false`; only ever promotes `false → true` (Cdp.sol:2316) | `test_Liquidate_MidCascadeFreeze_FullyReport_DoesNotWipePosition`, `test_Liquidate_MidCascadeFreeze_PartialAboveMaxLtv_DoesNotRevert` (`test/UsdcBlacklistAuction.t.sol`) |
| STEP 7 auto-handoff (owner ruling 2026-08-27) | `Auction.startBlacklistAuction` had no deadline and no caller incentive — nothing in the codebase ever called it, so a frozen residual could sit unauctioned indefinitely | `liquidate` STEP 7 try/catches `IBlacklistAuctionStarter(auctionContract).startBlacklistAuction(positionId)` when `frozen && p.exists && auctionContract.code.length != 0` (Cdp.sol:2434) | `test_Liquidate_AutoStartsBlacklistAuction`, `test_Liquidate_SucceedsWhenAutoStartReverts` (`test/UsdcBlacklistAuction.t.sol`) |
| `routeFrozenToBadDebt` clone relaxation (owner ruling 2026-08-27, "zero-face-value escape") | requiring a custody clone left two real states with NO write-off path: an issuer-DESTROYED balance (clone exists, holds 0) and a POOLED sub-floor position (no clone at all) — `routeFrozenToBadDebt` is `onlyAuction` and the only caller (`concludeUnsoldBlacklistAuction`) requires an existing auction, so both cases were permanently stranded | clone optional (`_routeFrozenToBadDebtInternal` already no-ops the detach at `clone == address(0)`); per-entry predicate loosened from "custodied AND frozen" to "FROZEN" (custodied or pooled) — `FrozenRoutingRequiresAllFrozen` still reverts if any entry is un-frozen/seizable (Cdp.sol:3958-3973) | `test_RouteFrozenToBadDebt_PooledPositionWithNoClone`, `test_Auction_DestroyedBalance_StartsUnsettleableAndRoutesToBadDebt`, `test_Auction_ZeroFaceValue_CanNeverBeSettled` (`test/UsdcBlacklistAuction.t.sol`) |
| `probeFrozen` early-detection lever (owner ruling 2026-08-27) | an unknown-freeze-ABI position could never be liquidated early: `observedFrozen` could only be planted by a seizure inside a real liquidation, which first demands insolvency at FULL oracle price — chicken-and-egg | new permissionless `Cdp.probeFrozen(positionId, denom)` (§2.A.12) runs the same probe outside a liquidation and writes the same flag through the same `_markObservedFrozen` setter; NOT a bypass of the `insolvent` precondition | 3 positive + 5 adversarial `test_ProbeFrozen_*` (`test/UsdcBlacklistAuction.t.sol`) per `specs/CAPITAL_LOSS_SURFACE.md` row CU-4 |
| `closePosition` custody-routing fix (2026-08-27, grafted from `feat/custody-phase-b`) | STEP 6 payout was unconditional `Tokenfactory.send` from the shared pool, ignoring custody clones — `withdraw` had always branched on `isCustodiedDenom`, `closePosition` did not, so closing an ISOLATED position either reverted or paid the closer out of OTHER USERS' pooled funds. Invisible under Phase A (custody required the explicit `ensureUsdcCustody` opt-in); the automatic `CUSTODY_VALUE_FLOOR` promotion (§1.1, §3.G) made it default-reachable | STEP 6 now branches on `isCustodiedDenom(d) && custodyOf[positionId] != address(0)` to `IPositionCustody(clone).pushOut(...)`, mirroring `withdraw` (Cdp.sol:2823-2831) | `test_Custody_ClosePosition_PaysFromCloneNotSharedPool` (`test/CustodyFloorRecycling.t.sol:298`); captured pre-fix RED: `ERC20InsufficientBalance(cdp, 4e18, 6e18)` |
| DEFAULT-ON CUSTODY (owner ruling 2026-09-18, PORT-ONLY N4) | `isCustodiedDenom` was a written mapping whose ONLY writer was `Cdp.setCustodiedDenom` — `onlyOwner`, and deliberately NOT a timelocked config field, so it froze at `renounceOwnership`. An asset onboarded autonomously after renounce could therefore NEVER be custodied by anyone: "all collateral custodied" held for whatever the owner flagged in the launch window and was false forever after. `LtvDisco`/`Collateral` contain zero custody references, so nothing on the autonomous path could compensate. Owner: "we cannot trust depositors or curators to flag an asset as blacklistable, and they may not even know — so detection stays abstract and we custody everything." | The mapping became the DERIVED predicate `isCustodiedDenom(bytes32) = (assetToken[denom] != address(0))` — identical signature, so the external ABI and all 14 internal read sites are unchanged. **TWO RULINGS, SAME DAY:** the inversion first replaced the opt-IN `setCustodiedDenom` with an opt-OUT (`isCustodyExempt` + `setCustodyExempt(bytes32,bool)`, `onlyOwner`), and the owner then ruled exemptions unnecessary — "there is no need for exemptions" — so the mapping, the setter and the event are ALL deleted (`CustodiedDenomUpdated` and its successor `CustodyExemptUpdated` alike) and the predicate is a SINGLE conjunct. Custody therefore has ZERO configuration surface: nothing to set before `renounceOwnership`, nothing settable after. **That removal closed a loss path, not just a knob:** `withdraw` STEP 3 (`Cdp.sol:1665`) and `closePosition` STEP 6 (`:2641`) pick the payout SOURCE from `isCustodiedDenom` BEFORE `_reconcileCustody` runs (STEP 3.5 `:1688` / STEP 6.5 `:2659`), so a true→false flip on a denom positions still held in clones paid the withdrawer from the SHARED POOL while the funds sat in the CLONE. `setCustodyExempt` was the only thing that could produce that flip; with it gone and `setAssetToken` create-once (`AssetTokenAlreadyWired`, `Cdp.sol:1081`, the sole writer of the sole input at `:1082`), `isCustodiedDenom` is MONOTONIC and the hazard is unreachable by construction — see `specs/CAPITAL_LOSS_SURFACE.md` CU-1. Distinct from the still-live per-POSITION demote, which is safe because it sweeps the clone BEFORE clearing `custodyOf`. `CustodyConfigInvalid` deleted — its precondition is now the `assetToken != 0` conjunct, which is ALSO what makes BA-7 assets custodied for free (`LtvDisco.sol:3151` wires `setAssetToken`). `custodiedDenoms` / `_custodiedDenomIdx` / `custodiedDenomCount()` deleted (no external reader existed); the removal helper now walks the position's own `collateral_assets` back-to-front instead of the global list — and since 2026-09-19 it is named `_removeFrozenCustodiedCollateral` (`Cdp.sol:4041`, one call site) and additionally filters on `_isFrozenFor(positionId, d)`, so only the entries that actually leave with the clone are removed. **THREE COMPANION CHANGES WERE CLAIMED HERE; ONE SURVIVED.** As written 2026-09-18 they were: (a) the `_custodyMintable()` gate on the promote branch (`REMEDIATION (custody-unmintable)` — no clone source ⇒ stay pooled, never revert `CustodyImplUnset`); (b) an `address(0) → address(this)` holder fallback in `_isFrozenFor`; (c) `probeFrozen` probing the pool when the position owns no clone, with `NoProbeHolder` deleted as unreachable. **(b) and (c) were REVERTED the next day (owner ruling 2026-09-19, PORT-ONLY N4)** and `NoProbeHolder` is RESTORED (`Cdp.sol:745,3768`): both widenings made a POOLED verdict stand in for a per-position one, so ONE issuer action against the CDP's own address would have flipped EVERY sub-floor position to frozen — and therefore auctionable at up to 99% off — in a single transaction, with (c) additionally planting the sticky `observedFrozen` flag on each. The gap they closed does not matter, because `CUSTODY_VALUE_FLOOR` ($5, `5e18`) sits deliberately BELOW `DEBT_MINIMUM` (library default `100e18`; SHIPPED deploy wires `debtMinimum = 20e18`, `script/DeployFullSystem.s.sol:192,394`) (`contracts/lib/DeploymentDefaults.sol:51,81`, dev note `:77-80`), so any position carrying debt is always isolated in its own clone and only never-borrowed, non-liquidatable dust is ever pooled; if the case ever became reachable it belongs in ordinary individual liquidation. A pooled position can now read frozen ONLY via `observedFrozen` planted by a real engine-gated seizure failure — per-position evidence, not a shared verdict. **(a) SURVIVES, with a hard edge added:** `setUsdcCustodyImpl` now reverts `ZeroAddress` on `address(0)` (`Cdp.sol:1113`), since unsetting the impl was the only way to reach `_custodyMintable() == false` on a correctly-deployed system and thereby let a LIVE misconfiguration hide behind (a)'s early return. **Two further 2026-09-19 rulings on the default-on fallout:** the auction lot is now the FROZEN ENTRIES ONLY (`quoteFrozenAuction` prices only `_isFrozenFor` entries; `extractFrozenCollateral` evacuates healthy custodied balances back to the pool via `pushOut` before `detach`, leaving the position POOLED with its healthy entries intact — closes the SCA-L6 amplifier, option (2) of `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md`); and DEPOSITS ALWAYS ROUTE THROUGH THE CDP (`Cdp.sol:1442` — `approve(cdp)` only, then an internal `send` + `syncIn` into the clone, replacing the `IPositionCustody(clone).pullIn` call that demanded a per-position allowance; see §2.A.1). | `UsdcBlacklistAuction_DefaultOnCustodyTest` (3 cases — wired-denom default-on, the structural `CustodyConfigInvalid` invariant, and `test_DefaultOn_CustodyPredicateIsMonotonic` which pins the create-once guard as the thing that closes CU-1; `test/UsdcBlacklistAuction.t.sol`); `test_AutonomousBootstrap_AssetIsCustodiedWithNoOwnerCall` + `test_DefaultOnCustody_NoCloneSource_StaysPooledInsteadOfReverting` (`test/AutonomousCollateralWiring.t.sol`, on a REAL post-renounce bootstrap). 2026-09-19: `test_FrozenOnlyLot_HealthyCustodiedEntryStaysWithThePosition`, `test_Deposit_SecondDepositNeedsOnlyACdpApproval`, `test_PoolBlacklist_DoesNotFreezeASubFloorPosition` (`test/UsdcBlacklistAuction.t.sol`) + `test_Custody_SubFloorStaysPooled_BlacklistNoOp` (`test/CustodyFloorRecycling.t.sol`) |
| Custody value floor + clone recycling (2026-08-27, grafted from `feat/custody-phase-b`) | Phase A cloned every custodied-denom position unconditionally — permanent EIP-1167 clones for dust deposits, with EIP-6780 (Cancun) preventing `SELFDESTRUCT` reclaim of a clone created in an earlier tx | `CUSTODY_VALUE_FLOOR = 5e18` (`DeploymentDefaults.sol:81`) gates promote/demote via `Cdp._reconcileCustody` (§3.G); `Collateral`'s free-list recycles released clones instead of abandoning them | `test/CustodyFloorRecycling.t.sol` (4 tests: promote-migrates-pooled, recycle-reuse, sub-floor-stays-pooled, close-pays-from-clone) |

### Debt.sol

| Marker | Bug | Fix | Regression test |
|---|---|---|---|
| REMEDIATION (A-D-09) | applied CDT stayed in Auction after `fulfillBadDebt` | New `burnAgainstBadDebt(amount)` callable only by Auction; pulls + burns + decrements `cdt_minted` | `test_BurnAgainstBadDebt_PullsBurnsAndDecrementsMinted` |
| Phase N-1 | `_checkInvariants` missing | Invariant assertion at end of every state-changing path | suite-wide |

### LiquidationEngine.sol

| Marker | Bug | Fix | Regression test |
|---|---|---|---|
| LE-D-01 / Finding #1 | Step 9 was `view`, no actual ERC20 transfer | `ICollateralFeeExtractor.pullFee` per (asset, amount) for caller and protocol legs | `test_LE_FeeTransfer_DeliversToRecipients` |
| LE-D-02 / Finding #2 | Step 4 passed `collAmount` for both `maxAmount` and `sentAmount` | `maxAmount = mulRatio(collAmount, cAssetPrices[i], creditPrice)` | `test_LE_LqQueue_UsesCdtEquivalent` |
| LE-D-03 / Finding #3 | LiqQueue had IOUs not actual collateral | Step 3 does `pullFee(..., recipient=address(liqQueue))` before Step 4 | `test_LE_LqQueueTransfer_PrefundsQueue` |
| LE-D-04 / Finding #4 | Step 1 was `view`, no accrual happened | `accrueAndReadDebt` non-view path | `test_LE_DebtAccrue_MutatesAccrual` |
| LE-D-05 | No `SavedByDelay` branch | Step 2 emits and clears the timer | `test_LE_SavedByDelay_EmittedOnRecovery` |
| LE-D-06 / Finding #6 / LE-D-08 | static `callerRate` ignored insolvency depth + units mixed | ~~`callerRate = max(0, currentLtv - avgMaxLtv)`~~ **SUPERSEDED** (PORT-ONLY, rulings 2026-08-12..14, KNOWN-BY-DESIGN "Liquidation fee + modes rework") by the rebased Euler-v1 ramp `callerRate = min((currentLtv − refLtv)/currentLtv, FEE_RAMP_CAP)` + basefee-linear gas stipend — see Step 9 below. LE-D-08's `_feeAmountForAsset` collateral-unit conversion is UNCHANGED. | `test_LE_FeeAmount_ConvertsToCollateral` |
| LE-D-07 / Finding #5 | Step 6 always stamped Immediate | Only upgrade if prior outcome was Pending | `test_Liquidate_BrokeWindow_Outcome` |
| LE-D-10 / Finding #8 | totalDebt > 0 with creditPrice == 0 silently routed | `revert CreditPriceZero()` | `test_LE_DebtAccrue_RevertsOnZeroCreditPrice` |
| LE-D-11 / Finding #9 | Sell-wall absorption lost per-asset provenance | Proportional split via `cAssetRatios` + dust residue | `test_Liquidate_PartialLq_ThenSellWall_Covers` |
| LE-D-12 / Finding #8 (addressed via F1) | `< $1 residual` threshold not wired | Bad debt is non-zero only when collateral is exhausted (remaining value ≤ `residualDustValue`); positions retaining collateral above the dust floor settle as partials and never reach the MBRN sale | `PartialLiquidation.t.sol` |
| F1 (engine) | engine liquidated the FULL debt and reported nothing back to CDP | Ported `get_repay_quantities` (`_getRepayQuantities`); threaded `repayTarget` through the cascade (capped each source); post-cascade `collateralExhausted` bad-debt; `_stashLiquidationResult` exposes remaining collateral + debtRepaid + fullyLiquidated to CDP. At LTV ≥ 100% the target is the FULL debt, not collateral value — intentional divergence from Rust rs:472-473 (venue recall recovers deployed capital beyond collateral value; a collateral-value cap stranded it as bad debt). See SOLIDITY_PORT_GUIDE §CDP/LE Phase B | `PartialLiquidation.t.sol`, `VenueRecall.t.sol` (`test_Insolvent_*`) |
| Min-2 (engine) | caller fee bound to `msg.sender` (= the CDP) | 3-arg `liquidate(positionId, owner, caller)` overload sets `p.caller = caller` (the forwarded liquidator) | `test_LE_Min2_CallerFeeRoutesToPassedCaller` |
| LE-D-14 / Finding #4 | reentrancy via collateral hooks | `nonReentrant` on `liquidate` | covered by Phase N-0 |
| Finding #12 | `statAt` used `require("...")` | Typed `StatOutOfBounds(idx, len)` | ~~`test_StatAt_OutOfBoundsReverts`~~ — MOOT under PROPOSAL D1: `statAt` and `StatOutOfBounds` are removed, so the finding has no surface left and the test is deleted |
| M1-LE-1 (Track 1) | LE Step 3 + LiqQueue.liquidate double-pulled collateral | LiqQueue removes its `pull`, adds balance-check instead | `test_LE_LqQueueTransfer_PrefundsQueue` (asserts queue balance delta == post-fee collateral; `vm.expectCall` proves the pre-funded Step-3 transfer) |
| M1-LE-2 (Track 1) | Step 9 → Step 3 ordering inverted | Step 9 debits the in-memory `collateralAmounts[i]` by the fee, Step 3 reads post-fee | `test_LE_LqQueueTransfer_PrefundsQueue` (prefund amount asserted equal to `collateralAmount - (callerFee + protoFee)`) |
| Fee-base cap (owner ruling 2026-08-27) | `baa080a` made `p.repayTarget` the FULL debt at insolvency; `fe7c4908`'s Euler-v1 caller-fee ramp (rulings 2026-08-12..14) then billed its percentage against that full-debt `repayValue`, and once the ramp rate fell below `collateralValue/repayValue` the pre-existing `_applyFeeCap` (which used to fire unconditionally at insolvency) silently stopped compensating — insolvency caller fee reached 20% of debt = 50% of collateral. On the pinned `PartialLiquidation.t.sol` fixture (debt 1000, collateral 400, LTV 1.1) recovery silently fell 390 → 150 | `_step9_feeTransfer` clamps the FEE BASE only: `if (repayValue > collateralValue) repayValue = collateralValue` (LiquidationEngine.sol:1487); `p.repayTarget` stays untouched at full debt, so venue recall and the cascade still chase the whole hole | `test_SeizeAll_TargetsFullDebt_MaximizesRecovery` (retuned, 390→300), `test_InsolvencyFees_NeverExceedSeizableCollateral` (new N1 class detector) — both `PartialLiquidation.t.sol` |

### LiqQueue.sol

| Marker | Bug | Fix | Regression test |
|---|---|---|---|
| LQ-D-01 / Finding #1 | `_drainSlot` deleted bids + indices; bidders lost collateral | Pre-accrue each bid before epoch bump; zero principal only; keep `bidIndex` | `test_DrainSlot_PreservesPending` (CL-5) |
| LQ-D-02 / Finding #2 | LiqQueue did not pull collateral on `liquidate` | Pre-funded by engine Step 3 (M1-LE-1) + balance check | `test_LiqQueue_RequiresPrefunded` |
| LQ-D-03 | Waiting bids never promoted | `_processWaitingBids` at head of every liquidate | `test_WaitingBids_PromoteOnLiquidate` (CL-5) |
| LQ-D-04 | partial retract could leave dust below minimum | `InvalidWithdrawal(residue, minimumBid)` | `test_RetractBid_RejectsDustResidue` (CL-4) |
| LQ-D-06 (deferred) | Liquity scale-bump not wired | TODO; floor-at-1 clamp prevents division by zero | n/a |
| LQ-D-08 / Finding #16 | dust-bid spam DoS | `BidTooSmall(amount, minimumBid)` | `test_SubmitBid_RejectsBelowMinimum` (CL-5) |
| LQ-D-12 | cross-epoch / cross-scale two-portion claim recovery | CLOSED (Stream5 Rust-parity pass): `_calculateLiquidatedCollateral` ports `bid.rs:779-834`; `epochScaleSum` is written on every consumption (`_partialDraw` + `_drainSlot`) and read at claim/retract time; second-portion path consults `(epoch, scale+1)` and divides by `SCALE_FACTOR`. | `test_LQ_D_12_TwoPortionClaim_AcrossEpoch`, `test_LQ_D_12_ScaleBumpDuringPartialDraw` |
| LQ-D-14 (Track 1 / M1-LE-1) | inbound double-pull | balance-check-only path | `test_LiqQueue_DoesNotDoublePull` |
| R55 (Q68, 2026-11-12) | one `liquidate` could cost more gas than the EIP-7825 per-tx cap (18.3M end to end; one slot at the leg caps 32.8M) | work budget per call + `DRAIN_MAX` near-drain + bounded promotions + registry leg chunks + engine continuation | `test/regression/R55QueueWorkCap.t.sol`, `test/LiqQueueWorkCap.t.sol`, `test/gas/LiquidationGasSnapshot.t.sol` |
| H6 (2026-11-12) | `liqPremium` written, never read: every bid bought at the oracle price | `_reach` + `slotCollateral = sent × (consume/(1−premium)) / gross`; engine seizes `gross` | `test/regression/H6QueuePremiumSetsPrice.t.sol`, `testFuzz_H6_slotPricedByPremium` |
| Q68 ledger = custody (2026-11-12) | engine debited the collateral ledger by `amountSold` while `sentColl` left custody; dust drift made a later seize-all fail and read as a FREEZE | debit `sentColl` | `test/gas/Q68LiquidationGas.t.sol` (multi-call sequences end in a seize-all) |
| Finding #3, #4 | non-reentrant external surface | `ReentrancyGuard` on every external | N-0 |
| Finding #5 | duplicate-id grief in `claimLiquidations` | strictly-increasing `bidIds` | `test_ClaimLiquidations_RejectsDuplicates` (CL-4) |
| CL-5 / Phase O backlog | `_partialDraw` walks `s.bids[]` O(num_active_bids) | CLOSED (Stream5 Rust-parity pass): `_partialDraw` is now O(1) — ports Rust `execute_pool_liquidation` (bid.rs:591-684). The slot snapshots are the source of truth; per-bid live principal is computed on read via `_calculateRemainingBid` (bid.rs:862-913) and settled at claim/retract time by `_accrueBid`. | `test_PartialDraw_O1_NoIterationCost`, `test_PartialDraw_LiveAmountsMatchEagerScaling`, `test_PartialDraw_EpochAdvanceOnFullEmpty` |

---

## 6. The 9-step liquidation cascade (full unrolled spec)

The cascade runs synchronously inside `LiquidationEngine.liquidate`,
collapsing the Cosmos SubMsg-reply chain that Rust's `reply.rs`
implements over multiple message dispatches. Step order matches Quint
`reply.rs:74` execution sequence **1→2→9→3→4→5→6→7→8**, identical to
the Rust dispatch order in `liquidations.rs`.

The struct `LiquidationPropagation p` (defined at
LiquidationEngine.sol:192-221) is memory-only and threads through each
step. It carries every per-position fact the chain needs.

### Step 1 — DebtAccrue

(LiquidationEngine.sol:589-611; Rust `liquidations.rs:60-78`.)

- **Inputs:** `p.positionId`, `p.positionOwner`.
- **Action:** `positionView.accrueAndReadDebt(positionId, owner)`.
  Implementations route this through `Cdp._accruePosition` and
  `Debt.recordAccruedInterest(amount)` so the read reflects up-to-date
  accruals. Returns `(totalDebt, creditPrice, venueRecallAmount)`, with the
  compatibility-only third field now zero: the old preliminary venue sweep
  was unused and Step 1.5 is the authoritative measured path.
- **State writes:** `p.totalDebt = td`, `p.creditPrice = cp`.
- **Error paths:** `revert CreditPriceZero()` when `td > 0 ∧ cp == 0`
  (LE-D-10).
- **Output:** updated `p`.

### Step 1.5 — VenueRecall (Stream 4)

(LiquidationEngine.sol `_step1_5_venueRecall`; Rust
`liquidations.rs:600-689`.)

REMEDIATION (Stream 4 / DV-3..DV-7). Inserted between Step 1 and Step 2
to recall CDT from a position's registered deployment venues BEFORE
collateral seizure. The step is additive: when the position has no
deployed-to entries, or wiring is partial, it is a pure no-op.

- **Inputs:** `p` (with `totalDebt`, `totalRepaid=0`), wired
  `positionView` (must also implement `ICdpDeploymentVenueView`),
  wired `cdtToken`.
- **Action:**
  1. Bail on `positionView == 0` / `cdtToken == 0` / `totalDebt == 0`
     / `totalRepaid >= totalDebt`.
  2. `venues = cdp.getDeployedTo(positionId)` (try/catch — bail on
     failure).
  3. For each `(venue, _)`:
     - Skip if `cdp.globalVenueBannedUntil(venue) > now`.
     - Break if `gasleft() < VENUE_VIEW_GAS_LIMIT +
       VENUE_LIQ_MIN_RESERVE_GAS`.
     - Gas-metered `venue.retrievableCdt{gas: VENUE_VIEW_GAS_LIMIT}(owner)`.
       Revert → `markVenueLiquidationFailed` and continue. Zero →
       skip (legitimate empty).
     - `sendAmount = min(retrievable, p.totalDebt - p.totalRepaid)`.
     - Break if `gasleft() < VENUE_CALL_GAS_LIMIT +
       VENUE_LIQ_MIN_RESERVE_GAS`.
     - Measure `pre = cdt.balanceOf(self)`,
       `venue.repayUserDebt{gas: VENUE_CALL_GAS_LIMIT}(owner, sendAmount)`,
       `post = cdt.balanceOf(self)`, `delta = post - pre`.
     - Revert → `markVenueLiquidationFailed`. Zero-delta →
       `markVenueLiquidationFailed`. Else `cdt.safeTransfer(cdp,
       delta)` + `cdp.applyVenueRecall(positionId, venue,
       min(delta, outstanding))`; `p.totalRepaid += applied`.
     - Break when `p.totalRepaid >= p.totalDebt`.
- **State writes:** none on LE storage; mutations land on the CDP via
  `applyVenueRecall` / `markVenueLiquidationFailed`. Emits
  `VenueRecalled` per successful recall and `VenueRecallSkipped` per
  banned / gas-starved / failure path.
- **Error paths:** venue probes/calls degrade through `try/catch`; a failed
  `cdp.applyVenueRecall` (including its mandatory CDT burn) reverts the whole
  transaction so debt retirement cannot separate from supply retirement.
- **Output:** updated `p` (possibly with `totalRepaid > 0`).

Gas-griefing bound: at most
`3 × (VENUE_VIEW_GAS_LIMIT + VENUE_CALL_GAS_LIMIT) ≈ 4.05M` per call.

### Step 2 — CollateralAssess

> **PORT-ONLY stale-timer amnesty (owner-ruled 2026-08-15).** Before the timer
> flags are computed, a timer aged `>= 2 x liquidationDelay` is deleted
> (`LiquidationTimerCleared`) and the call reclassifies fresh: in-band ->
> `TimerStarted` (fresh window), above the window -> `Immediate`. Rationale:
> solvent liquidate calls revert and pay no fee, so an intervening recovery is
> never observed; a live expired episode is keeper-serviced within
> `[delay, 2 x delay)`. See KNOWN-BY-DESIGN "Liquidation fee + modes rework".

(LiquidationEngine.sol:1187-1331; Rust `reply.rs:228-266`.)

- **Inputs:** `p`, the wired `positionView`.
- **Action:**
  1. Load `(collateralAssets, collateralAmounts, cAssetRatios,
     cAssetPrices, avgMaxLtv, avgMaxBorrowLtv, avgMaxThresholdToDelay,
     currentLtv, anyAssetFrozen)` via
     `positionView.positionCollateral(...)`.
  2. If `anyAssetFrozen`, revert `AssetFrozen()`.
  3. Read `p.instantMode = _instantMode[_timerKey(owner, pid)] ||
     avgMaxThresholdToDelay == 0` (PORT-ONLY; the opt-in flag from rulings
     2026-08-12..14 OR'd with the zero-window derivation added by the owner
     ruling 2026-09-17, PORT-ONLY, SCI-A3, re-ruled to the cap model
     2026-09-19 — `LiquidationEngine.sol:1346-1358`, logic UNCHANGED by the
     09-19 edit). A no-delay-only position always contributes
     `avgMaxThresholdToDelay == 0` (every asset with `max_ltv_cap` above the
     90% default registers with `max_threshold_to_delay == 0`, §3.2/§3.4 of
     `04-infrastructure.md`, and `Collateral.requireSameCollateralClass`
     forbids mixing delayed and no-delay collateral in one position, so the
     value-weighted average is exact, never a blend) and so ALWAYS rides
     this branch — no new outcome class, no new timer lane: a no-delay-only
     position gets the same instant-mode treatment as a borrower who opted
     in via `setInstantLiquidationMode`. **Recall-only lane** (STEP 2.5, owner-ruled
     2026-09-17, PORT-ONLY, BOTH delay regimes; evaluated BEFORE the
     SavedByDelay branch): if Step 1.5 recalled venue CDT in this call
     (`totalRepaid > 0`) AND the post-recall position is healthy
     (`currentLtv <= avgMaxLtv`), the engine clears any armed timer (never
     arms one), sets `recallOnly`, `repayTarget = totalRepaid`,
     `currentLtv` = the pre-recall LTV (`creditPrice × totalDebt /
     collateralValue`), fee reference = max LTV, outcome `Immediate`, and
     proceeds to Step 9 so the caller is paid on exactly the recalled
     amount; Steps 3–5 are skipped, the result is stashed as an ordinary
     settleable result, and the Disco liquidation clock is NOT stamped. A
     delayed position the recall leaves IN-BAND still arms its timer; an
     instant-lane call with `totalRepaid == 0` still reverts
     `InstantModeNotLiquidatable`. **Threshold**: in instant mode
     `threshold = avgMaxLtv` (no delay window, no timer ever arms); otherwise
     `threshold = _immediateThreshold(avgMaxLtv, avgMaxThresholdToDelay) :=
     avgMaxLtv + mulRatio(avgMaxThresholdToDelay, avgMaxLtv, 1e18)` (Quint
     qnt:129-132).
  4. Read the per-position timer
     `t = _timers[keccak256(owner, pid)]`.
  4b. **Stale-timer amnesty** (PORT-ONLY, ruling 2026-08-15): if the timer's
     age is `≥ 2 × liquidationDelay`, clear it (emit
     `LiquidationTimerCleared`) and continue as if no timer existed — an
     expired timer untouched for a further full delay period evidences an
     unobserved intervening recovery (solvent calls revert, carry no fee).
     In-band the call then re-arms a FRESH timer (step 7 `TimerStarted`);
     above the window it classifies `Immediate` (deep breaches gain no
     delay). The live keeper window `[delay, 2×delay)` still classifies
     `DelayExpired`. Regression: `test_N1_StaleTimerAmnesty_RestartsWindow`.
  5. **SavedByDelay branch** (LE-D-05): if `hasTimer ∧ ¬aboveThreshold ∧
     currentLtv ≤ avgMaxLtv`, append a `SavedByDelay` stat, clear the
     timer, return early.
  6. **Timer-active gate** (qnt:545): if `timerActive ∧ ¬aboveThreshold
     ∧ ¬timerExpired`, revert `TimerActive()`.
  7. Classify outcome:
     - `aboveThreshold ∧ hasTimer` → `BrokeWindow`
     - `aboveThreshold` → `Immediate`
     - `timerExpired` → `DelayExpired`
     - else → `TimerStarted`
  8. **Instant-mode guard** (PORT-ONLY): if `p.instantMode ∧ outcome ==
     TimerStarted`, revert `InstantModeNotLiquidatable()` — no timer ever
     arms in instant mode (`threshold = avgMaxLtv`, so `L > avgMaxLtv`
     resolves directly to `Immediate`; a `TimerStarted` classification means
     the position is not yet liquidatable and there is no window to open).
  9. If `TimerStarted` (delayed mode), write the timer and short-circuit
     (return `earlyExit = true`); else clear any existing timer.
- **State writes:** writes to `_timers`; emits a `StatsAppended` record on
  `TimerStarted` / `SavedByDelay` (pre-PROPOSAL-D1 this also appended to the
  `_stats` ring).
- **Output:** `(p, earlyExit)`.

### Step 9 — FeeTransfer (run before Step 3, per Quint dispatch order)

(LiquidationEngine.sol:1465-1637; Rust `liquidations.rs:134-138`.)

**PORT-ONLY caller-fee divergence** (liquidation fee + modes rework, owner
rulings 2026-08-12..14; KNOWN-BY-DESIGN "Liquidation fee + modes rework").
This supersedes LE-D-06's Rust-parity formula (`currentLtv − avgMaxLtv`, Rust
`liquidations.rs:134-138`). Parity audits MUST NOT flag it as drift.

- **Inputs:** `p` post-Step 2.
- **Action:**
  1. **Caller rate (rebased Euler-v1 ramp):**
     `refLtv = p.instantMode ? avgMaxLtv : _immediateThreshold(avgMaxLtv,
     avgMaxThresholdToDelay)` — the LTV at which the position became
     LIQUIDATABLE (immediate threshold in delayed mode, `avgMaxLtv` in instant
     mode). Then `callerRate = currentLtv > refLtv ?
     min(mulRatio(currentLtv − refLtv, 1e18, currentLtv), FEE_RAMP_CAP) : 0`
     — normalised by `currentLtv` (self-bounds at 100%) and hard-capped at
     `FEE_RAMP_CAP = 2e17`. Measuring from the immediate threshold (not
     `avgMaxLtv`) prevents the delay window from minting a hidden base rate.
     **Gas stipend** rides on top as an equivalent rate: when
     `stipend = _gasStipendValue() = STIPEND_REF_VALUE × block.basefee /
     STIPEND_REF_BASEFEE ≠ 0 ∧ repayValue ≠ 0`,
     `callerRate += mulRatio(stipend, 1e18, repayValue)` (credit value, no
     oracle; 0 at basefee 0 so tests/anvil are unaffected).
  2. No protocol rate (Q58, 2026-11-09). `_applyFeeCap` is caller-only.
  3. `repayValue = mulRatio(creditPrice, p.repayTarget, 1e18)` — F1 threads
     `repayTarget` (the FULL debt at insolvency, `baa080a`) through the fee
     base, not raw `totalDebt`.
  4. `collateralValue = _collateralValueTotal(p) = Σ mulRatio(cAssetPrices[i],
     collateralAmounts[i], 1e18)`.
  4.5. **FEE-BASE CAP (owner ruling 2026-08-27, LiquidationEngine.sol:1487):**
     `if (repayValue > collateralValue) repayValue = collateralValue` — only
     the local `repayValue` used for THIS step's fee math is clamped;
     `p.repayTarget` itself is untouched, so venue recall and the cascade
     still target the full debt. Without this clamp the Euler-v1 ramp (item
     1) bills its percentage against full debt at insolvency (up to 2× the
     seizable collateral), and once the ramp rate falls below
     `collateralValue/repayValue`, step 5's `_applyFeeCap` — which fired
     unconditionally in the pre-Euler world — no longer trips to compensate.
     On the pinned `PartialLiquidation.t.sol` fixture (debt 1000, collateral
     400, LTV 1.1) recovery had silently fallen 390 → 150; the cap restores
     it to 300 (`test_SeizeAll_TargetsFullDebt_MaximizesRecovery`, retuned;
     `test_InsolvencyFees_NeverExceedSeizableCollateral`, new N1 class
     detector sweeping 4 insolvent LTV bands).
  5. Apply `_applyFeeCap(callerRate, protocolRate, repayValue,
     collateralValue)` (using the now-capped `repayValue`): when
     `(callerRate + protocolRate) * repayValue > collateralValue`,
     collapse to `(min(1%, collateralValue/repayValue), 0)` (qnt:140-151).
  6. For each asset i:
     - `callerAmt = _feeAmountForAsset(p, i, callerRate, repayValue)`
       (collateral-units, qnt:313-321 / LE-D-08).
     - `protoAmt = _feeAmountForAsset(p, i, protocolRate, repayValue)`.
     - **Debit `p.collateralAmounts[i]` by `callerAmt + protoAmt`**
       (M1-LE-2). Clamp to zero on overflow.
  7. Settlement loop: for each non-zero leg call
     `feeExtractor.pullFee(pid, owner, asset, amount, recipient)`
     with `recipient = p.caller` for caller fees and
     (Q58: the protocol leg is deleted; caller leg only)
     fees.
- **Events:** `FeeCapHit` (if cap clamped), `CallerFeePaid`,
  (`ProtocolFeePaid` deleted, Q58).

### Step 3 — LqQueueTransfer

(LiquidationEngine.sol:887-913; Rust `reply.rs:1132-1147`.)

- **Inputs:** `p` with post-fee `collateralAmounts[i]`.
- **Action:** for each non-zero collateral asset, call
  `feeExtractor.pullFee(pid, owner, asset, collAmount,
  recipient = address(liqQueue))`. Physically moves tokens from the
  CDP/Collateral lockbox INTO the LiqQueue contract.
- **Pre-Track-1 bug:** the inbound `LiqQueue.liquidate` also pulled,
  double-sourcing. Closed by M1-LE-1.

### Step 4 — LqQueue (premium walk)

(LiquidationEngine.sol:929-995; Rust `reply.rs:?`.)

- **Inputs:** `p` after Step 3.
- **Action:** for each collateral asset (early-exit when
  `p.totalRepaid >= p.totalDebt`):
  1. `maxAmount = mulRatio(collAmount, cAssetPrices[i], creditPrice)`
     (CDT-equivalent of the offered collateral; LE-D-02).
  2. `(amountSold, amountReceived) = liqQueue.liquidate(asset,
     maxAmount, collAmount, owner)`.
  3. `p.liqQueueRepayment += amountReceived;
     p.totalRepaid += amountReceived`.
  4. Record `(asset, amountReceived)` into `perAssetRepay*`.
- **Output:** `p` with `perAssetRepayDenoms / perAssetRepayAmounts`
  populated.

### Step 5 — SellWall

(LiquidationEngine.sol:1010-1085; Rust `reply.rs:?`.)

- **Inputs:** `p` after Step 4.
- **Action:**
  1. Skip if `p.totalRepaid >= p.totalDebt`.
  2. `additional = positionView.sellWallAbsorb(positionId, owner)`.
  3. `p.totalRepaid += additional`.
  4. Expand `additional` proportionally over `cAssetRatios` (LE-D-11);
     dust residue attaches to the first written slot.
- **Output:** `p` with `sellWallDenoms / sellWallAmounts` populated.
- **R124 (2026-11-23), the real path.** With a fee extractor wired (the CDP),
  Step 5 is `_executeSellWall`: it sends collateral to
  `Cdp.sellCollateralViaWall`, credits the CDT that came back and takes the
  sent collateral off `p.collateralAmounts`. Before it runs, the engine reads
  `positionView.sellWallAbsorb(positionId, owner)`. The CDP returns 0 there
  when it has no sell-wall router. On 0 the step is SKIPPED: nothing is sold
  and nothing is debited. (It used to debit the position for collateral the
  CDP never sent: an underwater position with no bids was closed with its
  collateral left in the CDP and its whole debt written off.) After the fix
  such a call reverts `LiquidationRaisedLtv`, and a thin bid lands.

### Step 6 — DebtUpdate (finalize_outcome)

(LiquidationEngine.sol:1100-1114; Rust `reply.rs:967-975`.)

- **Inputs:** `p` after Step 5.
- **Action:** if `p.outcome == Pending ∧ p.totalRepaid >= p.totalDebt`,
  stamp `p.outcome = Immediate`. Otherwise preserve the Step 2
  classification (LE-D-07).

### Step 7 — ClaimUpdate

(LiquidationEngine.sol:1125-1157.)

- **Inputs:** `p` after Step 6.
- **Action:**
  1. `badDebt = p.totalRepaid >= p.totalDebt ? 0 : p.totalDebt − p.totalRepaid`.
  2. `cd = creditDenom == 0 ? bytes32("cdt") : creditDenom` — retained ONLY as
     the degraded-graph fallback (see 5).
  3. `_appendStat(LiquidationEvent{blockTime, pid, owner, outcome,
     debtRepaid = totalRepaid, timerStartedAt})` — under PROPOSAL D1 this
     emits `StatsAppended(pid, owner, outcome, totalRepaid)` and stores
     nothing.
  4. Emit `LiquidationOutcomeFinalized`.
  5. If `badDebt > 0`, split it across the position's OWN collateral denoms via
     `_badDebtAttribution(p, badDebt, cd)` — weighted by `p.cAssetRatios`, with
     rounding dust on the last weighted asset so the split sums to EXACTLY
     `badDebt` — and call `badDebtSink.recordPendingBadDebt(denom, share)` once
     per denom (CDP enters the waterfall). Falls back to a single `cd`-keyed
     call only when the position view returned no collateral snapshot. Routes to
     `transmuterAssign.assignBadDebt` instead when no primary sink is wired (M2:
     exactly one sink, never both).
- **Cross-organ:** triggers the §3.C waterfall on the CDP side.

> **LE-D-16 (2026-08-26) — denom mis-key.** This step previously passed `cd` (the
> CREDIT denom, `bytes32("CDT")` in both deploy scripts) as the sink's `asset`.
> That argument keys collateral-denom state — `trancheStates[asset][junior]`,
> `assetTotalMbrn[asset]`, `epochRevenueAccumulation[asset]` — and
> `Transmuter.enterVault` gates on `_requireValidCollateralAsset`
> (`Transmuter.sol:3291-3299`), so those slots are provably empty under `"CDT"`.
> Waterfall steps 2-7 therefore absorbed ZERO on every insolvency and the full
> loss fell to the step-8 haircut. Nothing reverted: the absorbers clamp to
> `min(amount, total_staked)` and every step is `try/catch`-wrapped (H5).
> Regression `test/regression/BadDebtDenomMiskey.t.sol`; class detector
> `scripts/check-denom-key-conformance.py` (CI, `foundry.yml`). Denom contract:
> `contracts/interfaces/IPhaseD.sol:134-136`.

### Step 8 — BadDebtCheck (terminal)

(LiquidationEngine.sol:1174-1188.)

- **Inputs:** `p` after Step 7.
- **Action:**
  1. Skip if `p.timerStartOnly` (timer-only short-circuit path).
  2. Recompute `badDebt`. If zero, return.
  3. If `debtAuction` wired, `debtAuction.startMBRNSale(cd, badDebt)`.
- **TODO (LE-D-12):** the `< $1 residual collateral` threshold from
  Rust is not yet wired; ALL residual currently routes to the MBRN
  sale.

---

## 7. Adaptive rate engine (§4 of AUTONOMOUS_COLLATERAL.md)

The engine lives in `CdpInternal.sol` as `internal pure` math
primitives and `Cdp.sol` as the storage-bound driver
`_refreshAdaptiveRate(strict)`. [changed 2026-11-13 — Q85 / R58] There
is ONE smoothed floating rate. It is refreshed at the start of every
accrual of any position (and by the permissionless `accrue` poke), and
all floating debt accrues from its cumulative index (§7.7).

### 7.1–7.4 Destination rate — avoidance-rate seam

[removed 2026-07-21 — avoidance-rate seam, HP-35] The prior §4 destination
math — the TVL-standardized insurance ratio (`insuranceRatio`), the
lending-pool comparative rate (`lendingPoolComparativeRate`), the Disco
comparative rate (`discoComparativeRate`), and their averaging
(`averageInducedRate`) — was DELETED from `CdpInternal.sol`, along with
the Cdp-side readers (`_discoSupplyAggregates`, `_basketTvlAggregates`,
`_safeDiscoSupply`, `_safeDiscoLtv`).

The destination is now the **avoidance rate** read through the
`IAvoidanceRateSource` seam:

```
destination = avoidanceRateSource != 0
                ? IAvoidanceRateSource(avoidanceRateSource).avoidanceRate()
                : ratesConfig.baseInterestRate        // config fallback
destination = clamp(destination, minAdaptiveRate, maxAdaptiveRate)
```

The avoidance rate is the floor-rounded tracked-AUM-weighted declared APR over
the cheapest 9% of redemption-exposed curator AUM, including a partial boundary
vault (HP-35b). The source is wired SET-ONCE via
`setAvoidanceRateSource`; a wired source that reverts HARD-REVERTS the
refresh (no silent fallback). An unwired source uses the config fallback.
LtvDisco's `comparativeSupply` / `queryAverageLTV` views are now dead on
the Cdp side (Stage-4 cleanup, out of scope).

### 7.5 Credit-price-rate controller (CPC) — [removed 2026-07-21]

[removed 2026-07-21 — the under-peg rate-bump controller
(`CdpInternal.applyCreditPriceController`, its `cpcMultiplier` /
`cpcMarginOfError` config fields, and the STEP-5 call in
`_refreshAdaptiveRate`) was deleted. Peg defense is repay-remint
arbitrage + inventory bounds, not a rate bump. The former bump logic
(bump UP below peg / DOWN above peg by `multiplier * (|delta| − margin)
/ target`) no longer runs; the adaptive-rate destination is no longer a
function of the CDT credit price. `_creditPriceForController` and its
oracle/snapshot fallback (§7.5.1) survive only for debt-valuation and
solvency reads.]

#### 7.5.1 Oracle priority and snapshot fallback (`_creditPriceWithSource`)

```
1. configured := (oracle != 0 AND cdtDenom != 0)
   If configured:
       try oracle.isPriceSafe(cdtDenom)        // try/catch — never DoS
       if safe: try oracle.getPrice(cdtDenom) → px
            if px > 0: return (px, Oracle)
2. fallback := creditPriceSnapshot != 0 ? creditPriceSnapshot
                                        : CPC_TARGET_CREDIT_PRICE
3. return (fallback, configured ? OracleDegraded : Unconfigured)
```

Both `try` wrappers catch any revert so a broken oracle cannot block
the borrow path.

#### 7.5.2 Credit-price source signal — `creditPriceSource()` [added 2026-08-15, D7]

The ladder above degrades SILENTLY: with `cdtDenom == 0` it never
consults the oracle and returns `creditPriceSnapshot` (constructor
default `1e18`), which is byte-identical to a healthy feed reading
exactly peg. Nothing reverts and nothing is emitted, so a system whose
CDT feed was never wired is indistinguishable — on-chain and to every
off-chain probe — from one running on a live market price.

`creditPriceSource()` (`external view returns (CreditPriceSource, uint256)`)
resolves the same ladder and additionally reports WHICH RUNG produced the
number:

| Tier | Meaning |
| --- | --- |
| `Unconfigured` | `cdtDenom` and/or `oracle` unset — the feed was never wired. The price is a default, NOT an observation. |
| `Oracle` | Live, price-safe, non-zero reading. The only tier that is a real market price. |
| `OracleDegraded` | Feed IS wired but currently unusable (circuit-breaker tripped, reverting, or zero) — served from the snapshot, or the peg when that is zero too. |

Prices are unchanged by tier: this is a signal, not a behaviour change,
and nothing in the protocol branches on it. The ladder stays
non-reverting deliberately — a broken oracle must not DoS borrow-rate
refresh — so the loud failure is moved to DEPLOY TIME instead:
`DeployFullSystem._assertConformance` requires both
`cdp.cdtDenom() != 0` and `source != Unconfigured`. `OracleDegraded` is
deliberately distinct from `Unconfigured` so the gate does not fire on a
healthy system whose feed is merely circuit-broken.

**Deploy wiring (D7).** `cdtDenom` is NOT a `ConstructorParams` field and
is NOT set by `initialize(...)`; `setCdtDenom` is its only writer. It
must be called explicitly post-deploy — `DeployFullSystem._wire` does so
alongside `setAssetToken`. Regressions: `test_D7_CreditPrice_*` in
`test/Cdp.t.sol`.

### 7.6 Exponential smoothing (Taylor approximation of exp)

The destination rate is the TARGET; the smoothing function converges
`currentAdaptiveRate` toward it over time. Rust ref:
`rates.rs:60-109`.

```
errAbs = |destination − current| / current        (DECIMAL_FRACTIONAL)
errNegative = destination < current
dt = elapsed / SECONDS_PER_YEAR
exponent = min(adjustmentSpeed * errAbs * dt, 1e18)   // cap at 1.0 → ≤2% Taylor error
multiplier = signedTaylorExp(exponent, errNegative)
new = current * multiplier
// Never overshoot:
if !errNegative: new = min(new, destination)
else            : new = max(new, destination)
new = clamp(new, minAdaptiveRate, maxAdaptiveRate)
```

`taylorExp(x) ≈ 1 + x + x²/2 + x³/6`
(CdpInternal.sol:680-688; Rust `rates.rs:32-43`).
`signedTaylorExp(absX, neg)` returns `exp(x)` when `¬neg` else
`1 / exp(|x|) ≈ 1e36 / exp(|x|)` (CdpInternal.sol:695-702).

Bootstrap (Rust `rates.rs:71-75`): when `current == 0`, jump directly
to `destination` (clamped to bounds).

### 7.7 Floating index accrual (Q85 / R58)

[changed 2026-11-13. `_positionEffectiveRate` / `_positionEffectiveRateView`
(the collateral-value-weighted mean of per-asset rates, stored in the
segment at the draw) and `_accrueSegments` (which charged that stored rate)
are DELETED. Owner 2026-11-13: "All debt is supposed to float except fixed
rates; the rate smoothing was the added predictability." Rust anchors
(membrane-core @ c87c2ff): `rates.rs:345-456` (`update_rate_indices`),
`:765-844` (index ratio per position), `types.rs:534-537` (a variable
`RateSegment` stores no rate). Design: `docs/Q85-FLOATING-DEBT-DESIGN.md`.]

`_accruePositionAt(p, index)`:

1. No debt: `lastAccrued = now`, `rateIndexAtLastAccrual = index`, move the
   stress snapshot, return.
2. `elapsed = now − lastAccrued`; return when zero.
3. `dIndex = index − p.rateIndexAtLastAccrual`; snapshot `= index`.
4. `gross = mulRatio(floatingPrincipal, dIndex, 1e18 × SECONDS_PER_YEAR)
   + Σ_fixed segmentInterest(amount_i, fixedRate_i, elapsed)`.
   `floatingPrincipal` is all principal of both pools minus the fixed
   principal. For a window in which the rate did not move the first term
   equals `floor(P × r × t / (1e18 × YEAR))`, the pre-Q85 figure.
5. Coverage share, stress surcharge (floating share of uncovered principal
   only — Q85 decision D4), `SystemDiscounts`, then one figure is added to
   `pending_interest`, `total_interest_accrued` and
   `Debt.basket.pending_revenue`.
6. When fixed principal exists: `fixedAccrued` and `floatingAccrued` of
   `_fixedRateGap[p]` grow by the fixed interest and by
   `fixedPrincipal × dIndex` (both after the same coverage share and
   discount).

PORT DIVERGENCES from Rust (deliberate): ONE additive index, not one
multiplicative index per asset (the port reads one destination for every
asset, HP-35); the OLD rate is integrated over the elapsed window (Rust
applies the new rate, `rates.rs:386`, `:427-430`); interest is simple.

**Cash routing of fixed-rate interest** (`_collectInterestRevenue` STEP
CIR-0, `_takeFixedRateExcess`; owner 2026-11-13 "guarantors don't pay the
difference… if fixed is ever under floating, it all goes to the normal
revenue distributor; if it's ever over, the excess goes to the
guarantors"):

```
owed   = max(max(fixedAccrued − floatingAccrued, 0) − excessPaid, 0)
excess = the part of the payment that reaches into the LAST `owed` wei
         of the position's pending interest          // pool first
excess → plain CDT transfer to fixedRateModule ; excessPaid += excess
rest   → the unchanged revenue path (affiliates, RevenueDistributor)
Debt.settleRevenue(whole payment)
```

No claw-back. No interest is forwarded in a liquidation or a write-off, so
no excess is paid there either.

`segmentInterest(amount, rate, elapsed) = MembraneMath.accrueInterest(...)`
(CdpInternal.sol:457-463); `applyDiscount(gross, discount) = gross *
(1e18 − discount) / 1e18` (CdpInternal.sol:469-478).

### 7.8 Peg-debt (variable-rate)

> **REMOVED 2026-08-17 — fixed-rate borrowing.** The 1/3/6-month
> fixed-rate feature (the former Stream 3 `CdpFixedRate` port:
> `FixedRate` / `FixedRateCap` / `FixedRateCaps` / `DebtSplit` types, the
> 1.1×/1.3×/1.7× term multipliers, the 20% aggregate cap, rollover, and
> the `RateSegment.fixedRate` field) was pruned. Rationale + provenance:
> `specs/SOLIDITY_PORT_GUIDE.md` (PORT ADJUDICATION) and
> `the-mechanism-library/fixed-rate-borrowing/README.md`. All debt is now
> variable-rate. **Peg-debt borrowing survives** and is described below.

**Peg debt** (`Cdp.increaseDebt(positionId, borrowAsset, amount, pegDebt=true)`):
the function mints CDT to itself, then calls
`Transmuter.transmute(true, amount, owner)`, which delivers the paired
asset (USDC) to the position owner. The peg path requires a wired
Transmuter (`setTransmuterForPeg`); an unwired call reverts
`TransmuterNotWired()`. The debt is booked in the position's
`peg_rate_segments` array. `Cdp.sol:_increaseDebt` (shared by both
`increaseDebt` overloads); Rust `positions.rs:1413-1801`.

**Peg rates = regular rates** (Rust `rates.rs:433-447`): peg principal
accrues from the SAME `rateIndex` as the regular pool. No separate rate
path — `_accruePositionAt` sums both lists and charges one index delta.

#### 7.8.1 Storage

- `Cdp.transmuterForPeg: ITransmuterPegSwap` — owner-set via
  `setTransmuterForPeg`. Zero-address disables the peg path.
- `StoredPosition.peg_rate_segments: RateSegment[]` — parallel array
  consumed by the peg path.
- `RateSegment = { amount, fixedRate }` — [changed 2026-11-13 — Q85]
  `fixedRate == 0` is floating (Rust `fixed_rate: None`); non-zero is a
  borrower rate set through the Q85 fixed-rate hook. The peg pool never
  holds a fixed segment. (The protocol-priced 1/3/6-month feature stays
  removed.)

#### 7.8.2 Invariants

1. `pegVariableMirrorsRegularVariable` — floating principal in both pools
   accrues from the same index (Rust:433-447 invariant).
2. `MAX_RATE_SEGMENTS_PER_POSITION` (64, H2) — per-list segment cap,
   enforced in `_addPrincipal` so the O(segments) permissionless
   `liquidate()` can never be pushed past the block gas limit.
   [changed 2026-11-13 — Q85] Floating debt is one segment whatever the
   rate history, so only fixed-rate draws (one segment per distinct fixed
   rate) can approach the cap.

### 7.9 Carry-spine coverage discount (CS-1/CS-2, PORT-ONLY N4)

For each accrual window Cdp measures coverage as the sum of
`CuratorAllocator.principalOf(owner, vault)` over the position's at-most-three
allocator-bound `deployedTo` pointers. The allocator is the sole amount authority;
vault `coverageOf` marks and factory/registry allowlists are not consulted. A
missing, reverting, or gas-exhausted allocator read contributes zero and therefore
lands on the charge side.

The applied coverage is `min(coverage_now, coveredAtLastAccrual, principalDebt)`.
This prevents new allocation from retroactively covering an elapsed window and
charges a decrease for the whole window. `CoverageApplied` records non-zero
coverage telemetry.

### 7.10 CS-3 allocator containment and recall pointers (PORT-ONLY N4)

Only `CuratorAllocator` may call `bindCuratorAllocation` and
`syncCuratorPrincipal`. Before binding, the allocator requires factory template
provenance and validates the CuratorVault's immutable asset/CDT/allocator wiring;
Cdp then requires positive measured principal, valid position authority, an
unbanned venue address, the three-pointer cap, and the single-position stamp.
Factory listing is template identity, not permissioned per-vault approval.

Borrower `registerDeploymentVenue` / `deregisterDeploymentVenue`,
`canonicalCoverageVault`, `canonicalTarget` coverage authority, and
`ICanonicalVenueSource` are removed. `deployedTo` remains the bounded
LiquidationEngine recall list. Partial allocator burns synchronize its informational
amount; the final burn releases the pointer and stamp.

`markVenueLiquidationFailed` imposes a 12-hour operational ban keyed by venue
address. It does not remove the pointer, binding, or allocator principal from
0%-interest coverage. Stateful `CoverageContainmentInvariants` checks measured
principal conservation, unique binding, bounded pointers, burn cleanup, ban
retention, and rebind only after principal reaches zero.

---

## 8. Open follow-ups

- **CDP M-8 closed**. LiqQueue `_partialDraw` scale-bump is now WIRED
  (LQ-D-06 + LQ-D-12 closure; Stream5 Rust-parity pass): when post-draw
  `productSnapshot < SCALE_FACTOR (1e9)` the slot's `currentScale`
  bumps and the product is re-scaled by `SCALE_FACTOR` before
  re-applying `(1 - expense_per_bid)`. The matching claim path
  (`_calculateLiquidatedCollateral`'s second-portion read at
  `(epoch, scale+1)`) recovers collateral accrued across the scale
  boundary. Floor-on-floor safety: if a pathological mulDiv chain
  underflows the re-scaled product to 0, we clamp at 1 to keep the
  compute-on-read division well-defined (Rust's Decimal256 doesn't need
  the clamp because of higher internal precision).
- **CDP C-1 partial** — `_refreshAdaptiveRate` is live. The Rust
  `get_credit_rate_of_change` controller (rates.rs:1057-1112) is
  intentionally NOT ported: its under-peg rate-bump surface
  (`applyCreditPriceController`) was removed 2026-07-21 — peg defense is
  repay-remint arbitrage + inventory bounds, not a rate bump. The
  `negative_rates` toggle in the Rust `RatesConfig` is not exposed
  in Solidity (intentional, since the port collapses to non-negative
  rates).
- **LE-D-12 / Finding #8 (deferred)** — the `< $1 residual collateral`
  threshold from Rust is not wired; ALL residual currently routes to
  the MBRN sale. Awaits a `positionView.residualCollateralValue`
  extension.
- **Parity Min-2 — CLOSED.** `ILiquidationEngine.liquidate(positionId, owner,
  caller)` carries the real liquidator; the 2-arg form that bound the fee to
  `msg.sender` (= the CDP) was deleted with the N12 caller gate (2026-09-17).
- **LQ-D-12 — CLOSED (Stream5 Rust-parity pass).** Cross-epoch /
  cross-scale claim recovery via the Liquity two-portion formula is now
  the canonical claim path. `_calculateLiquidatedCollateral` ports
  Rust `calculate_liquidated_collateral` (bid.rs:779-834): reads the
  closing sum at `(bid.epoch, bid.scale)`, computes
  `first_portion = referenceSum - bid.sumSnapshot`, fetches
  `nextScaleSum` at `(bid.epoch, bid.scale + 1)`, and adds
  `second_portion = (nextScaleSum - referenceSum) / SCALE_FACTOR`. Both
  `_partialDraw` and `_drainSlot` write to `epochScaleSum` on every
  consumption so the closing sum is always recoverable.

---

## 9. Verification obligations summary

A flat list of every property the verifier (Tama / Certora / Halmos /
Apalache) must prove. ID `V-ORG-N` where `ORG` ∈ {C, D, LE, LQ, X} and
`N` is the index.

| ID | Statement | Affected functions | Difficulty |
|---|---|---|---|
| V-C-01 | `creditMinted` is non-negative at every reachable state | every `Cdp` external | trivial |
| V-C-02 | `pendingBadDebt` is non-negative at every reachable state | `recordPendingBadDebt`, cascade | trivial |
| V-C-03 | After `increaseDebt(pid, …, amount)`, `!insolvent(_positions[pid], true)` — at or below the BORROW line (or the call reverts) | `increaseDebt` | structural |
| V-C-04 | After `withdraw(pid, funds)`, `!insolvent(_positions[pid], true)` — at or below the BORROW line (or the call reverts) | `withdraw` | structural |
| V-C-05 | If `liquidate(pid, owner)` reverts with `LiquidationGraceActive`, then `now < freezeTimer.endTime + 1h` | `liquidate` | trivial |
| V-C-06 | If `liquidate(pid, owner)` returns successfully, `_positions[pid].exists == false` | `liquidate` | structural (B-1 fix) |
| V-C-07 | `liquidationStatsLength ≤ liquidationStatLimit` is invariant | `liquidate`, `_applyConfigChange` | trivial |
| V-C-08 | For every position p, `totalDebt(p) == 0 ∨ totalDebt(p) ≥ debtMinimum` | `repay`, `closePosition`, `increaseDebt` | structural |
| V-C-09 | [changed 2026-08-14 — decimals fix] For every supply cap entry sc with absolute cap (`cap > 1e18`, canonical 18-dec units), `toCanonical(sc.current, assetDecimals[sc.asset_denom] or 18) ≤ sc.cap` | `deposit`, `withdraw`, `setSupplyCap` | structural |
| V-C-10 | [changed 2026-08-14 — decimals fix] For every supply cap entry sc with ratio cap (`cap ≤ 1e18`, WAD fraction), `toCanonical(sc.current) / Σᵢ toCanonical(supplyCaps[i].current) ≤ sc.cap` — basket total normalized per-asset so mixed-decimal baskets compare like-for-like | `_enforceSupplyCap` | arithmetic |
| V-C-26 | [new 2026-08-14] Supply-cap enforcement is decimals-invariant: for any native decimals d ∈ [6, 24] and canonical cap C, a deposit stream trips `SupplyCapExceeded` at the same whole-token boundary as an 18-dec asset with cap C (`testFuzz_SupplyCap_CanonicalCapDecimalsInvariance`) | `_enforceSupplyCap`, `setAssetToken` | arithmetic |
| V-C-11 | The 5-step waterfall preserves `pending_bad_debt_input == reserveAbsorbed + discoReserved + juniorAbsorbed + seniorAbsorbed + haircut` | `_absorbBadDebt`, `handleAuctionShortfall` | cross-organ |
| V-C-12 | [changed 2026-11-13 — Q85] When `avoidanceRateSource == 0` the destination is `baseInterestRate` and `_refreshAdaptiveRate` cannot revert. When a source IS wired and cannot be read: `_refreshAdaptiveRate(true)` (the draw) reverts `AvoidanceRateSourceUnavailable`; `_refreshAdaptiveRate(false)` (every other accrual) holds the rate, still advances the index at it, and emits `AdaptiveRateHeld`. | `_refreshAdaptiveRate` | structural (`test_Q85_SourceDown_*`, `test_Q85_CodelessSource_*`) |
| V-C-13 | `adaptiveSmoothRate(curr, dest, dt, lo, hi, speed) ∈ [lo, hi]` for all inputs | `CdpInternal.adaptiveSmoothRate` | arithmetic |
| V-C-14 | `adaptiveSmoothRate` never overshoots destination | same | arithmetic |
| V-C-15 | `adaptiveSmoothRate(·, dest, ·, lo, hi, 0) == clamp(dest, lo, hi)` (k = 0 disables smoothing; Q58-A, owner 2026-11-09) | same | arithmetic (fuzz `testFuzz_Q58_AdaptiveSmoothRate_DocumentedBranches`) |
| V-C-16 | [changed 2026-11-13 — one latch] the first `_refreshAdaptiveRate` after the wired source reports `avoidanceRateDiscovered() == true` sets `currentAdaptiveRate` to the clamped discovered rate and latches `adaptiveRateAnchored` (Q58-B launch anchor) | `Cdp._refreshAdaptiveRate` | state (`test_Q58_*Anchor*`) |
| V-C-15 | [deprecated 2026-07-21 — under-peg bump removed] `applyCreditPriceController` returns `r ≤ MAX_INTEREST_RATE_BPS` | `CdpInternal.applyCreditPriceController` | arithmetic |
| V-C-16 | `taylorExp(x) ≤ exp(x) * (1 + ε)` for `x ≤ 1e18` and `ε ≤ 2%` (truncation bound) | `CdpInternal.taylorExp` | arithmetic |
| V-C-17 | `collateralValue(p, prices) == Σ_i mulRatio(prices[i], p.collateral_assets[i].asset_amount, 1e18)` | `CdpInternal.collateralValue` | arithmetic |
| V-C-18 | `avgMaxLTV(p, prices)` is a value-weighted average bounded by `[0, NO_DELAY_LTV_HARD_CAP]` (96%, the absolute ceiling — each `p.collateral_assets[i].max_LTV` is itself bounded by that entry's own `max_ltv_cap`, ≤ 90% default or ≤ 96% for a no-delay listing, owner-ruled 2026-09-19) | `CdpInternal.avgMaxLTV` | arithmetic |
| V-C-19 | `repay` clamps `effectiveAmount = min(amount, currentDebt)` and refunds the excess (no token loss) | `repay` | trivial |
| V-C-20 | `setBasketFrozen(true → false)` stamps `freezeTimer.endTime = now` exactly once per flip | `setBasketFrozen` | trivial |
| V-C-21 | `recordPendingBadDebt` is callable only by the wired LiquidationEngine | `recordPendingBadDebt` modifier | trivial |
| V-C-22 | After any state-changing external, `_assertCollateralRateAlignment` predicates hold | every CDP external | structural |
| V-C-23 | After `liquidate(pid, _)`, `_affiliations[pid].length == 0` | `liquidate` | trivial |
| V-C-24 | `assertNoDuplicateFunds(funds)` reverts iff `∃ i ≠ j: funds[i].denom == funds[j].denom` | `CdpInternal.assertNoDuplicateFunds` | trivial |
| V-C-25 | `cdt_minted` in Debt tracks position debt exactly: incremented only by `mintBorrow`, decremented only by `decreaseOutstanding` (T3 sole decrementer). `settleRevenue` and `burnAgainstBadDebt` do NOT touch `cdt_minted`. | Debt mutators | trivial |
| V-C-27 | [deprecated 2026-09 — factory coverage authority removed] `setDeploymentVaultFactory`, the Cdp factory field, and canonical coverage predicates no longer exist; Cdp uses its set-once CuratorAllocator wire | `setCuratorAllocator`, `_positionCoverage` | structural |
| V-C-28 | [new 2026-09-06 — CS-1/CS-2] In `_accruePosition` STEP 1b the applied coverage is `cov = min(_positionCoverage(p), p.coveredAtLastAccrual)`; discounted `gross = 0` when `cov ≥ principalDebt` else `mulRatio(gross, principalDebt − cov, principalDebt)`. The charge is monotone-nondecreasing in a smaller snapshot (a mid-window deposit cannot retro-zero-rate the elapsed window) | `_accruePosition`, `_accrueSegments` | arithmetic |
| V-C-29 | `_positionCoverage` sums only gas-capped `CuratorAllocator.principalOf(owner, vault)` for allocator-bound pointers; read failure contributes zero. A 12-hour recall ban retains measured coverage. | `_positionCoverage`, `_curatorPrincipal` | cross-organ |
| V-C-30 | `venueCoverageClaimedBy[owner][vault]` is created only by allocator-authenticated binding after positive principal and cleared only when allocator principal reaches zero; recall failure retains it | `bindCuratorAllocation`, `syncCuratorPrincipal` | structural |
| V-C-31 | [superseded 2026-09 — borrower registration removed] only CuratorAllocator may insert/update recall pointers, after factory template provenance and vault-wiring checks | `CuratorAllocator.allocate`, `Cdp.bindCuratorAllocation` | structural |
| V-C-32 | stateful coverage containment invariant: positive allocator principal has exactly one binding and bounded pointer; partial/final burns conserve/release it; a 12-hour failed-recall ban retains it | `CoverageContainmentInvariants` | cross-organ |
| V-C-33 | [superseded 2026-09 — canonical predicate removed] DeploymentVaultFactory provenance proves a vault came from an approved template; it is not permissioned per-vault coverage approval or an interest amount source | `DeploymentVaultFactory.isFactoryVault`, `CuratorAllocator._allocate` | structural |

| V-C-37 | STEP 4.4's mid-cascade freeze re-read only ever promotes `frozen: false → true` within one `liquidate` call — never `true → false` | `liquidate` (STEP 4.4) | trivial |
| V-C-34 | STEP 7's auto-handoff to `IBlacklistAuctionStarter.startBlacklistAuction` NEVER reverts `liquidate`, regardless of `auctionContract` being unwired, a non-contract address, or already holding a live auction for the position | `liquidate` (STEP 7) | structural (try/catch + code-size guard) |
| V-C-35 | `routeFrozenToBadDebt` succeeds only when EVERY remaining `p.collateral_assets[i]` is frozen (custodied or pooled, per `_isFrozenFor`); reverts `FrozenRoutingRequiresAllFrozen` if any entry is seizable. Does NOT require `custodyOf[positionId] != address(0)` | `routeFrozenToBadDebt` | structural |
| V-C-36 | `probeFrozen` writes `observedFrozen[positionId][denom]` ONLY through `_markObservedFrozen`, and only for a `denom` the position actually holds; a `false` verdict clears a previously-set flag (symmetric) | `probeFrozen` | trivial |
| V-C-38 | [PORT-ONLY, AAW-R3] `setAssetToken(denom, token)` succeeds iff `msg.sender ∈ {owner, ltvDisco}` AND `assetToken[denom] == address(0)` (create-once); a re-wire reverts `AssetTokenAlreadyWired(denom)`, a non-owner-non-disco caller reverts `NotOwner` | `setAssetToken` | trivial |
| V-C-39 | [new 2026-09-17, cap model 2026-09-19 — owner ruling, PORT-ONLY, SCI-A2] On `deposit`'s new-denom push branch, when the position already holds ≥1 entry and `collateral` is wired, `Collateral.requireSameCollateralClass(p.collateral_assets[0].asset_denom, f.denom)` succeeds or the call reverts `MixedDelayClassCollateral`; consequently every `p.collateral_assets[i]` in a stored position shares one derived `noDelay` class (`max_ltv_cap > MAX_LTV_HARD_CAP`) at every reachable state | `deposit` (`Cdp.sol:1460-1471`) | structural |
| V-C-40 | [new 2026-11-13 — Q85 / R58] `rateIndex` is the integral of the published rate: each refresh adds exactly `currentAdaptiveRate_before × (now − rateLastAccruedAt)`, and the index never decreases | `_refreshAdaptiveRate` | arithmetic (`invariant_Q85_IndexIntegratesThePublishedRate`, `test_Q85_IndexIsTheIntegralOfThePublishedRate`) |
| V-C-41 | [new — Q85 / R58] For floating principal `P` constant over a window, the interest booked is `floor(P × (rateIndex_now − snapshot) / (1e18 × YEAR))`; existing debt follows a rate move from the next refresh, and a refresh never re-prices elapsed time | `_accruePositionAt` | arithmetic (`test_R58_*`, `test_Q85_LateTouchChargesThePublishedRate`, `invariant_Q85_AccrualIsThePublishedRatePath`) |
| V-C-42 | [new — Q85] Splitting an accrual window never charges more and loses at most one wei per extra accrual (sub-additive floor; Lean `InterestAccrual.accrued_additive` over the index delta) | `_accruePositionAt` | arithmetic (`testFuzz_Q85_SplittingAWindowMovesAtMostOneWei`, `testFuzz_Q85_ConstantRateWindowEqualsSimpleInterest`) |
| V-C-43 | [new — Q85] `Σ_p pending_interest == Debt.basket.pending_revenue`, and every wei of interest collected by `repay` / `closePosition` is routed: `revenue + excess == interestPaid` | `_accruePositionAt`, `_collectInterestRevenue`, every drain | cross-organ (`invariant_Q85_InterestLedgerConserved`, `invariant_Q85_InterestPaidEqualsInterestRouted`, `testFuzz_Hook_ExcessBounds_AndConservation`) |
| V-C-44 | [new — Q85] Each pool holds at most one floating segment; `rate_segments.length ≤ 64` | `_addPrincipal`, `convertFixedToVariable` | structural (`invariant_Q85_OneFloatingSegmentPerPool`, `test_Hook_SameRateMerges_DistinctRatesBoundedAt64`) |
| V-C-45 | [new — Q85, N12] `increaseDebtFixed` and `convertFixedToVariable` revert unless `msg.sender == fixedRateModule` (fail closed while unwired); `increaseDebtFixed` also needs the owner's operator approval and `0 < fixedRate ≤ MAX_INTEREST_RATE_BPS`; `setFixedRateModule` is owner-only and SET-ONCE | hook entrypoints | structural (`test_Hook_UnwiredFailsClosed`, `test_Hook_NeedsOwnerApproval_AndArbitraryCallerReverts`, `test_Hook_SetModule_OwnerOnly_SetOnce`, `test_Hook_RateBounds_AndMintGoesToOwner`) |
| V-C-46 | [new — Q85, FG-9] Interest booked on fixed principal depends only on `fixedRate`, the principal and time: a move of the floating rate never changes it; fixed principal pays no stress surcharge | `_accruePositionAt` | arithmetic (`test_Hook_BorrowerBillDoesNotMoveWithFloating`, `test_Hook_FixedPrincipalPaysNoStressSurcharge`) |
| V-C-47 | [new — Q85] `excessPaid` only grows; each increase is `≤` the payment and `≤ max(fixedAccrued − floatingAccrued, 0) − excessPaid` at that payment, and is taken only after every other wei of the position's pending interest is paid (pool first); the CDT sent to `fixedRateModule` equals `excessPaid` | `_takeFixedRateExcess`, `_collectInterestRevenue` | cross-organ (`test_Hook_FixedOverFloating_*`, `test_Hook_FixedUnderFloating_*`, `test_Hook_PartialPayments_PoolIsPaidFirst`, `test_Hook_NoClawBack_*`, `testFuzz_Hook_ExcessBounds_AndConservation`) |
| V-C-48 | [id re-assigned in the Q89 merge 2026-11-15: the curator line numbered this row V-C-39, which `master` already used for the collateral-class rule above; V-C-40 to V-C-47 belong to Q85] `badDebtRecoveryDue[positionId]` increases by exactly the terminal bad debt socialized while that position retains at least one nonzero deployment-principal pointer, whether the write-off originates in the active LiquidationEngine callback or the unsold frozen-collateral terminal. It remains unchanged for out-of-band callbacks, partial liquidations with no bad debt, and terminal positions with no surviving deployment principal. One position has one cap regardless of how many CuratorVault pointers or collateral-denom chunks it has. | `recordPendingBadDebt`, `_routeFrozenToBadDebtInternal`, `_hasSurvivingDeploymentPrincipal`, `liquidate` | cross-organ |
| V-C-49 | [new 2026-11-18 — Q93 / R73] `increaseDebt*` reverts `BorrowAssetNotHeld` unless the position holds a non-zero amount of the named borrow asset; `repay` reduces `totalBorrowedAgainstAsset` and `supplyCaps[].debt_total` of the position's STORED `borrowAsset` whatever the caller names. OPEN: a position that holds asset A and dust of asset B may still name B (debt is not attributed by collateral value) | `_increaseDebt` STEP 2, `repay` STEP 4 | structural (`test/regression/R73BorrowAssetMustBeHeld.t.sol`) |
| V-C-50 | [new — Q93 / R64] When a `supplyCaps` entry is created, `current == collateralRateAssurance[denom]` and `debt_total == totalBorrowedAgainstAsset[denom]`; afterwards each pair moves together at every write site | `_writeSupplyCap` | structural (`test/regression/R64SupplyCapCountsEarlierDeposits.t.sol`) |
| V-C-51 | [new — Q93 / R65] `ratesConfig.baseInterestRate ≤ MAX_INTEREST_RATE_BPS` and `ratesConfig.maxAdaptiveRate ≤ MAX_INTEREST_RATE_BPS` from construction: the constructor reverts above the cap, as `_applyConfigChange` does | constructor, `_applyConfigChange` | trivial (`test_R65_CdpConstructor_RejectsARateAboveTheHardCap`) |
| V-C-52 | [new — Q93 / R77] One interest payment pays the affiliates of a position cuts that sum to at most `interest × affiliateFeeMax`; row `i` receives `interest × fee_i × (time row i was the newest in the period) / (period)`; a row that was replaced before the period receives 0 | `forwardInterestRevenue` | arithmetic (`test_R77_ForwardInterest_AffiliatesPaidByTimeAffiliated`) |
| V-D-01 | `basket.cdt_minted ≤ basket.debt_cap` at every reachable state | `mintBorrow`, `_applyConfigChange("debt.debt_cap")` | trivial |
| V-D-02 | `basket.base_interest_rate ≤ MAX_INTEREST_RATE` at every state | constructor, config change | trivial |
| V-D-03 | `borrow_limit_pct ≤ MAX_DAILY_BORROW_PCT` at every state | constructor, config change | trivial |
| V-D-04 | `cdt_minted ≤ borrowWindow.minted_at_window_start + _windowQuota()` after every mint (R92: the window is NET; debt retired in the window gives its room back) | `mintBorrow`; `test/invariants/DebtInvariants.t.sol::invariant_R92_net_window_two_sided` | structural |
| V-D-05 | `borrowWindow.window_start ≤ borrowWindow.window_start + DAILY_WINDOW_S` (i.e. window is well-formed) | trivial | trivial |
| V-D-06 | [deprecated 2026-08-10 — MINT-on-pull → COLLECT-on-repay: `accrueInterest(elapsed)` DELETED; the aggregate `cdt_minted*rate*elapsed` ledger no longer exists. Superseded by V-D-11.] | — | — |
| V-D-07 | [deprecated 2026-08-10 — `takeRevenue` DELETED (it MINTED revenue). Interest now arrives as real repaid CDT; superseded by V-D-12.] | — | — |
| V-D-08 | `burnAgainstBadDebt(amount)` pulls `amount` CDT from Auction, burns it, and saturating-subs `cdt_minted` | `burnAgainstBadDebt` | trivial |
| V-D-09 | `mintBorrow` reverts when `basket.circuit_breaker == true` | `mintBorrow` | trivial |
| V-D-10 | `_checkInvariants` succeeds at the END of every state-changing external | composite | structural |
| V-D-11 | `recordAccruedInterest(amount)` is a no-op when `amount == 0`, else `pending_revenue` increases by exactly `amount` and `last_accrued = now`; it books ONLY the CDP-supplied per-position figure (no self-recomputed aggregate), so `pending_revenue == Σ position.pending_interest` holds by construction | `recordAccruedInterest` | structural |
| V-D-12 | `settleRevenue(amount)` returns `settled == min(amount, pending_revenue_pre)` (saturating), sets `pending_revenue -= settled`, mints/burns NOTHING, and never reverts for `amount ≥ 0` | `settleRevenue` | trivial |
| V-D-13 | `basket.distribute_revenue` is TRUE at construction; only `_applyConfigChange("debt.distribute_revenue")` mutates it. It gates ONLY the CDP-side forward-vs-burn choice for a collected interest slice — it never changes `pending_revenue` or `cdt_minted` accounting | `_applyConfigChange`, `Cdp` interest-forward path | structural |
| V-CDP-B2 | [new 2026-09-17 — owner ruling] **`liquidate` post-check is MONOTONE, not full-solvency**: when the position still exists, is not frozen and the call was not timer-only, `debtPost × cvPre ≤ debtPre × cvPost` (LTV did not increase) or the call reverts `LiquidationRaisedLtv`. `liquidate` is therefore REMOVED from Invariant B's op list below. | `Cdp.liquidate` STEP 6 | structural |
| V-CDP-B3 | [new 2026-11-19 — owner ruling, board Q89 D1 option B] **A queue fill may raise the LTV.** When V-CDP-B2's whole-call check fails and the engine reports `queueRepaid > 0`, the call lands unless the sell wall's own leg is below the line: `wallRepaid × cvPre ≥ debtPre × wallSoldValue`. With `queueRepaid == 0` V-CDP-B2 applies unchanged. | `Cdp.liquidate` STEP 6; `LiquidationEngine.lastLiquidationFills`; `test/regression/Q94QueueFillMayRaiseLtv.t.sol`, `test/Cdp.t.sol::test_Q94_*` | structural |
| V-CDP-R125 | [new 2026-11-23, register R125] **A written-off frozen position's debt has an absorber.** After `routeFrozenToBadDebt`, the amounts the waterfall sinks took (Disco reservation + junior + senior + haircut record) sum to the debt that left the books. The call does not revert because the asset has Disco stake or an open MBRN sale | `_routeFrozenToBadDebtInternal`, `_absorbBadDebt`; `test/regression/R125FrozenRouteCascade.t.sol` | cross-organ |
| V-LE-R124 | [new 2026-11-23, register R124] **The engine debits only collateral that left the CDP.** For every liquidation call, collateral taken off the position's record == collateral that left the CDP's balance. With `Cdp.sellWallRouter == 0` Step 5 sells nothing and debits nothing | `_step5_sellWall`, `_executeSellWall`; `test/regression/R124NoRouterWallDebit.t.sol` | cross-organ |
| V-CDP-B | **Invariant B / `_assertPositionSolventPostOp`, NO-WORSE FORM since 2026-09-22**: at the END of `deposit`, `withdraw`, `increaseDebt`, `repay` and a partial `closePosition` (NOT `liquidate` since 2026-09-17, see V-CDP-B2; NOT `accrue` since 2026-09-22), a touched position reverts `PositionUnsolventPostOp` iff it is under-collateralized under LIVE oracle + LIVE `currentMaxLTV` reads AND the operation raised `debt/backing` versus the pre-op reading taken by `_solvencyPair`. Still complements the pre-mint cap formula by re-deriving solvency from a different path, and still catches cap-formula bugs in `increaseDebt` — that caller worsens by construction, so its behaviour is unchanged. | `_assertPositionSolventPostOp(p, preDebt, preColl)`, `_ratioWorsened`, `_solvencyPair` | structural |
| V-CDP-RA | `_assertCollateralRateAlignment()` reverts the current transaction on rate-assurance breach. REMEDIATION (Stream 3.D revert): no persistent freeze flag; the assertion bubbles up directly to the caller and the next call is clean. | `_assertCollateralRateAlignment` | structural |
| V-LE-01 | `liquidate(pid, owner)` always reaches Step 8 (terminal) or reverts | `liquidate` | structural |
| V-LE-02 | If Step 2 returns `earlyExit = true`, only Step 8 runs after (no fee transfer, no queue, no debt update) | `liquidate` | structural |
| V-LE-03 | `_applyFeeCap(c, r, v)` returns `c'` with `c' * r ≤ v` whenever `r > 0` and the cap fires (protocol fee 0 since Q58) | `_applyFeeCap` | arithmetic (Lean `LiqFeeCap.liq_fee_cap_safe`) |
| V-LE-04 | `_feeAmountForAsset(p, i, rate, repayValue)` returns 0 when the computed `feeColl >= p.collateralAmounts[i]`; otherwise returns `feeColl` strictly less than `posAmount`. NOT a clamp — the leg is fully dropped on overflow (matches Rust `reply.rs:411-417`). | `_feeAmountForAsset` | arithmetic |
| V-LE-05 | Step 9 debits `p.collateralAmounts[i]` by `callerAmt + protoAmt` (clamped to zero) before Step 3 reads it | `_step9_feeTransfer` | structural (M1-LE-2) |
| V-LE-06 | Step 3's `pullFee(..., recipient=address(liqQueue))` transfers exactly the (post-fee) `collateralAmounts[i]` | `_step3_lqQueueTransfer` | structural |
| V-LE-07 | `maxAmount = mulRatio(collAmount, cAssetPrices[i], creditPrice)` in Step 4 (CDT-equivalent) | `_step4_lqQueue` | arithmetic |
| V-LE-08 | Step 4 early-exits when `p.totalRepaid >= p.totalDebt` | `_step4_lqQueue` | trivial |
| V-LE-09 | Step 5 expands `additional` proportionally over `cAssetRatios`, with residue attached to the first slot (no token loss) | `_step5_sellWall` | arithmetic |
| V-LE-10 | Step 6 only stamps `Immediate` when prior outcome was `Pending ∧ totalRepaid >= totalDebt` | `_step6_debtUpdate` | trivial |
| V-LE-11 | Step 7's `badDebt = max(0, totalDebt − totalRepaid)` is recorded via `badDebtSink.recordPendingBadDebt` | `_step7_claimUpdate` | trivial |
| V-LE-12 | `_appendStat` ring-buffers at `LIQUIDATION_STATS_CAP (500)` | `_appendStat` | trivial |
| V-LE-13 | `_step1_debtAccrue` reverts `CreditPriceZero` when `td > 0 ∧ cp == 0` | `_step1_debtAccrue` | trivial |
| V-LE-14 [deprecated 2026-11-09, Q58] | protocol liquidation fee deleted; no `liqFee` state | — | — |
| V-LE-15 | `liquidationDelay > 0` at every state | constructor, `_applyConfigChange("le.liquidation_delay")` | trivial |
| V-LE-16 | `_timerKey(owner, pid)` is injective on `(owner, pid)` | `_timerKey` | trivial (keccak collision-resistance) |
| V-LE-17 | Only one in-flight liquidation per position (Step 2 reverts `TimerActive`) | `_step2_collateralAssess` | structural |
| V-LE-18 | `SavedByDelay` branch fires iff `hasTimer ∧ ¬aboveThreshold ∧ currentLtv ≤ avgMaxLtv` | `_step2_collateralAssess` | trivial |
| V-LE-19 | Step 9's fee-base clamp never widens the fee: the CAPPED `repayValue' = min(mulRatio(creditPrice, repayTarget, 1e18), collateralValue)` feeds `_applyFeeCap`/`_feeAmountForAsset`, while `p.repayTarget` (read by Steps 3-8) is left at the FULL debt | `_step9_feeTransfer` | arithmetic |
| V-LE-20 | [PORT-ONLY, AAW-R3] `setCollateralToken(asset, token)` succeeds iff `msg.sender ∈ {owner, ltvDiscoContract}` AND `collateralToken[asset] == address(0)` (create-once); re-wire reverts `CollateralTokenAlreadyWired(asset)`. `setLtvDiscoContract` is `onlyOwner` (launch-window). | `setCollateralToken`, `setLtvDiscoContract` | trivial |
| V-LE-21 | [new 2026-09-17 — owner ruling, PORT-ONLY, SCI-A3] `p.instantMode = _instantMode[key] \|\| p.avgMaxThresholdToDelay == 0`; whenever `avgMaxThresholdToDelay == 0` (a stable-only position, by SCI-A1/SCI-A2), Step 2 is forced into instant mode regardless of the `_instantMode[key]` opt-in flag — a `TimerStarted` classification is unreachable (it reverts `InstantModeNotLiquidatable` instead), so `_step2_collateralAssess` never WRITES a fresh `_timers[key]` entry for such a position | `_step2_collateralAssess` (`LiquidationEngine.sol:1330-1338`) | structural |
| V-LQ-01 | `submitBid(amount, …)` reverts if `amount < config.minimumBid` | `submitBid` | trivial |
| V-LQ-02 | `submitBid` increases `q.currentBidId` by exactly 1 | `submitBid` | trivial |
| V-LQ-03 | After `submitBid`, `bidIndex[asset][bidId]` is consistent with the bid's storage location | `submitBid` | structural |
| V-LQ-04 | `retractBid` rejects residues in `(0, config.minimumBid)` | `retractBid` | trivial |
| V-LQ-05 | After `retractBid(amount=available)`, `bidIndex[asset][bidId]` is cleared | `retractBid` + `_removeBid` | structural |
| V-LQ-06 | `liquidate` requires `msg.sender == config.positionsContract` | `liquidate` | trivial |
| V-LQ-07 | `liquidate` requires `collToken.balanceOf(this) >= sentAmount` (M1-LE-1) | `liquidate` | trivial |
| V-LQ-08 | `liquidate` walks slots ascending (`p` from 0 to `q.maxPremium`), never higher-premium before lower | `liquidate` | structural |
| V-LQ-09 (**superseded by PROPOSAL D15**: no drain-time walk; the bid records survive as dead old-epoch entries and settle on their owner's next action) | `_drainSlot` pre-accrues each bid's pending collateral via `_calculateLiquidatedCollateral` BEFORE bumping `currentEpoch`, then migrates the pending into `claimableCollateral[asset][bidder]` and pops the bid out of `bids[]` + `bidIndex` | `_drainSlot` | structural |
| V-LQ-10 (**D15**: same reset, performed by `_foldPending`) | `_drainSlot` sets `s.productSnapshot = 1e18` and `s.sumSnapshot = 0` after epoch bump | `_drainSlot` | trivial |
| V-LQ-11 (**D15**: `_recordDraw` is O(1) too, and additionally writes NO index and NO `epochScaleSum` entry) | `_partialDraw` is O(1) — does NOT iterate `s.bids[]`. Updates only `(productSnapshot, sumSnapshot, totalBidAmount)` and writes `epochScaleSum[(epoch, scale)]`. Per-bid live values are computed on read | `_partialDraw` | structural |
| V-LQ-12 | `_processWaitingBids` promotes a waiting bid iff `b.waitEnd <= now ∨ s.totalBidAmount <= q.bidThreshold` | `_processWaitingBids` | trivial |
| V-LQ-13 | `claimLiquidations(bidIds)` reverts if `bidIds` is not strictly increasing | `claimLiquidations` | trivial |
| V-LQ-14 | For every active bid b after any liquidate, `_calculateRemainingBid(b, s).remaining + b.pendingLiquidatedCollateral + _calculateLiquidatedCollateral(...).liquidated` is bounded by the pre-liquidate sum (pro-rata floor rounding is pro-protocol) | `_drainSlot`, `_partialDraw`, `_calculateRemainingBid`, `_calculateLiquidatedCollateral` | arithmetic |
| V-LQ-19 (**D15**: identical rule, applied inside `_slotView`; `_recordDraw`'s guard keeps the bump on the same draw the eager chain bumped on) | `_partialDraw` bumps `s.currentScale` and re-scales the product by `SCALE_FACTOR (1e9)` iff the post-draw product would have truncated below `SCALE_FACTOR` (Rust bid.rs:672-680) | `_partialDraw` | arithmetic |
| V-LQ-26 | `updateQueue`'s grow loop initialises a tier in `(oldMax, newMax]` IFF that tier is virgin (`s.productSnapshot == 0`); a tier left occupied + drawn above a previously shrunk window keeps its `productSnapshot`, so `Σ live bids ≤ s.totalBidAmount` survives a shrink→grow round-trip | `updateQueue` | structural |
| V-LQ-20 | `_calculateRemainingBid` returns 0 when `epoch_diff > 0` or `scale_diff >= 2`; same-scale branch returns `b.amount * P_now / P_snap`; `scale_diff == 1` divides that by `SCALE_FACTOR` (Rust bid.rs:862-913) | `_calculateRemainingBid` | arithmetic |
| V-LQ-21 | `_calculateLiquidatedCollateral` returns 0 when `epochScaleSum[(asset, premium, bid.epoch, bid.scale)] == 0` or `< bid.sumSnapshot` (Rust bid.rs:794-796) | `_calculateLiquidatedCollateral` | trivial |
| V-LQ-22 | Over any (submitBid → liquidate) iteration regime, the aggregate recovered collateral satisfies `0 < (totalLiquidated - totalClaimed) × 1e18 / totalLiquidated < 1e13` (drift under 0.001%), where `totalClaimed = Σ pendingCollateral(asset, bidId) + claimableCollateral[asset][bidder]`. Mirrors Rust `product_stress_tests.rs:259-266` TOLERANCE = 0.00001. | composite: `_partialDraw`, `_drainSlot`, `_calculateLiquidatedCollateral`, `_calculateRemainingBid` | arithmetic (stress) |
| V-LQ-23 | For every `liquidate(...)` call, per-call gas is bounded by an O(1) constant in active bid count (≤ 600k in the stress harness at bid counts up to 10 000). `_partialDraw` and `_processWaitingBids` carry no per-bid loop term wrt the slot's `bids[]` length. | `_partialDraw`, `_processWaitingBids`, `liquidate` | structural (stress) |
| V-LQ-27 (**PROPOSAL D15**) | A FULL DRAIN carries no per-bid loop term either. Pre-D15 `_drainSlot` was O(bids in tier) with no cap on active bids per tier; `_recordDraw` is O(1) on every path. | `_recordDraw`, `liquidate` | structural (stress) |
| V-LQ-28 (**PROPOSAL D15**) | Deferred settlement is EXACT up to flooring: for any op sequence, every bidder's retractable principal and claimable collateral on the deferred contract are ≥ the eager reference's and differ by at most one floored wei of the tier's `sumSnapshot` / `productSnapshot` per absorbed draw, amplified by `d / P_snapshot`. `liquidate`'s return values, every tier's effective capacity, `totalBidSupply`, `escrowedBidSupply` and the waiting tier mask are BIT-equal. | `_recordDraw`, `_foldPending`, `_slotView` | differential (`test/LiqQueueDeferredDifferential.t.sol` vs `contracts/test-harness/LiqQueueEagerReference.sol`) |
| V-LQ-29 (**PROPOSAL D15**) | The pending set of a tier never contains a combination whose aggregated fold crosses a `SCALE_FACTOR` bump — `_recordDraw` settles first when a draw would take it across — so scale bumps land on exactly the draws the eager chain bumped on. | `_recordDraw` | structural |
| V-LQ-24 | `totalClaimed ≤ totalLiquidated` across any regime — floor-only mulDiv math guarantees no over-allocation of collateral via the compute-on-read views. | `_calculateLiquidatedCollateral`, `pendingCollateral` | arithmetic (stress) |
| V-LQ-15 | `q.maxPremium ∈ [MIN_PREMIUM, MAX_PREMIUM]` at every state | `addQueue`, `updateQueue` | trivial |
| V-LQ-16 | `q.bidThreshold ∈ [MIN_BID_THRESHOLD, MAX_BID_THRESHOLD]` at every state | `addQueue`, `updateQueue` | trivial |
| V-LQ-17 | `IERC20(cdt).balanceOf(LiqQueue) ≥ Σ_{(asset, premium)} slots[asset][premium].totalBidAmount` | composite | cross-organ |
| V-LQ-18 | For every asset, `collateralToken[asset].balanceOf(LiqQueue) ≥ Σ over active bids of b.pendingLiquidatedCollateral` | composite | cross-organ |
| V-LQ-25 | [PORT-ONLY, AAW-R3] `addQueue` succeeds for a non-owner iff `msg.sender ∈ {config.positionsContract, ltvDiscoContract}`; else `NotOwnerOrPositions`. Create-once per asset (`DuplicateQueue`) is unchanged. | `addQueue` | trivial |
| V-LQ-26 | [PORT-ONLY, Q68] One `liquidate` call spends at most `WALK_WORK_BUDGET` work points; `liquidationReach(.., work).used ≤ work` | `liquidate`, `_reach`, `_walkSlot`, `LqProfileRegistry.legConsume` | structural |
| V-LQ-27 | [PORT-ONLY, Q68] `liquidate(asset, cdt, ..)` with `cdt = liquidationReach(asset, x, ∞, WALK_WORK_BUDGET).cdt` consumes exactly `cdt` (absent a leg that under-delivers) | `liquidate`, `liquidationReach` | cross-organ |
| V-LQ-28 | [PORT-ONLY, Q68] A slot with a bid record has its `slotMask` bit; a slot with a leg bid has its `legMask` bit | `submitBid`, `retractBid`, `_walkSlot`, `_seatLeg`, `_removeLegBid` | structural |
| V-LQ-29 | [PORT-ONLY, Q68] `premiumOf` rises strictly on `[0, MAX_PREMIUM]` and `premiumOf(MAX_PREMIUM) = 0.5e18` | `premiumOf` | trivial |
| V-LQ-30 | [H6] For every consumed slot `p`: `slotCollateral ≤ sent × (consume/(1−premiumOf(p)))/gross`, and `Σ slotCollateral ≤ sent` | `_walkSlot`, `liquidate` | arithmetic |
| V-LQ-31 | [PORT-ONLY, Q68] A walk never consumes slot `q` while a lower slot `p < q` it visited still offers depth, except where the collateral bound ended the fill (lowest premium first survives the cap) | `liquidate`, `_walkSlot` | structural |
| V-LE-Q68-1 | [PORT-ONLY, Q68] On a capped call `repayTarget` is narrowed BEFORE Step 9, so Σ ramp fees over a multi-call liquidation is charged on each repaid CDT once | `_queueReach`, `_step9_feeTransfer` | cross-organ |
| V-LE-Q68-2 | [PORT-ONLY, Q68] A continuation timer is armed only after a call that repaid > 0 through the queue; the next call never classifies as `TimerStarted` while it is armed | `_runLiquidation`, `_step2_collateralAssess` | structural |
| V-LE-Q68-3 | [Q68] After Step 4 the in-memory `collateralAmounts[i]` equals the pre-call amount minus every amount that physically left custody | `_step4_lqQueue` | arithmetic |
| V-X-01 | T3: `Debt.basket.cdt_minted == genesisCdtMinted + Σ mintBorrow − Σ decreaseOutstanding`. Physical `totalSupply()` additionally reflects bad-debt supply burns that don't retire principal (retire-at-absorption). | global | cross-organ |
| V-X-02 (T3) | `Cdp.creditMinted() == Debt.positionDebtOutstanding() == Debt.basket.cdt_minted − genesisCdtMinted` (exact equality — single writer + view) at every reachable state | global | cross-organ |
| V-X-02b (T3) | Venue-recall + partial liquidation retires the recalled principal exactly once (`_recalledDebtThisLiq` netting); no double-retire / segment over-drain | global | cross-organ |
| V-X-03 | After a successful `Cdp.liquidate`, the position is unreachable via every public CDP function (`PositionNotFound` everywhere) | global | cross-organ (B-1 fix) |
| V-X-04 | Bad-debt conservation: at cascade settle, `input_amount == reserveAbsorbed + discoReserved + juniorAbsorbed + seniorAbsorbed + haircut` | global | cross-organ |
| V-X-05 | Liquidation engine is the only entity that may invoke `Cdp.recordPendingBadDebt` | onlyEngine modifier | trivial |
| V-X-06 | Auction is the only entity that may invoke `Cdp.handleAuctionShortfall` | onlyAuction modifier | trivial |
| V-X-07 | Auction is the only entity that may invoke `Debt.burnAgainstBadDebt` | onlyAuction in Debt | trivial |
| V-X-08 | CDP is the only entity that may invoke `Debt.mintBorrow`, `Debt.recordAccruedInterest`, and `Debt.settleRevenue` — all `onlyCdp`. (The prior `Debt.takeRevenue`, RevenueDistributor-only per RDP-15, was DELETED with the mint-on-pull path; the RevenueDistributor no longer calls Debt.) | onlyCdp modifier | trivial |
| V-X-09 | Positions contract (CDP) is the only entity that may invoke `LiqQueue.liquidate` | `NotPositionsContract` check | trivial |
| V-X-10 | If `Cdp.basketFrozen == true`, all of `deposit`, `withdraw`, `increaseDebt`, `repay`, `liquidate`, `closePosition`, `accrue` revert with `BasketFrozen()` (`accrueGlobal` deleted) | `notFrozen` modifier | trivial |
| V-X-11 | [PORT-ONLY, AAW-R3 — STEP BA-7 self-wire] `LtvDisco._bootstrapAsset` writes `Cdp.assetToken[denom]`, `LiqQueue.collateralToken[denom]` (via `addQueue`), and `LiquidationEngine.collateralToken[denom]` in ONE tx iff `denom == bytes32(uint160(token))`; each leg is authorised only by the disco identity granted by the three owner-only launch setters (`LtvDisco.setLiqQueueContract`, `LiqQueue.setLtvDiscoContract`, `LiquidationEngine.setLtvDiscoContract`) which die at renounce; any leg revert aborts the whole bootstrap (no try/catch). | `_bootstrapAsset`, `setAssetToken`, `addQueue`, `setCollateralToken` | cross-organ |

---

### Appendix A — Module dependency map

```
Cdp ─── Collateral             (currentMaxLTV, requireBorrowAllowed, requireWithdrawAllowed)
    ─── Debt                   (mintBorrow, recordAccruedInterest, settleRevenue, decreaseOutstanding, basket())
    ─── SystemDiscounts        (getDiscountFor)
    ─── IOracleMin             (getPrice, isPriceSafe)
    ─── IRevDistReserveAbsorber (absorbFromReserve)
    ─── ILtvDiscoQueueAuction  (queueAuction)
    ─── IAvoidanceRateSource   (avoidanceRate)   // W1 Stage 3 — replaced ILtvDiscoRateView(comparativeSupply, queryAverageLTV), HP-35
    ─── ITransmuterJuniorAbsorber (absorbFromJunior)
    ─── ITransmuterSeniorAbsorber (absorbFromSenior)
    ─── ILiquidationEngine     (liquidate)
    ─── auctionContract        (handleAuctionShortfall caller)

LiquidationEngine ─── ILiquidationPositionView   (Cdp implementer)
                  ─── ICdpBadDebtSink            (Cdp implementer)
                  ─── ICollateralFeeExtractor    (Cdp/Collateral implementer)
                  ─── ILiqQueueLiquidate         (LiqQueue)
                  ─── IDebtAuctionStarter        (Auction)
                  ─── ITransmuterAssignBadDebt   (Transmuter)

LiqQueue ─── config.bidAsset = CDT ERC20
         ─── collateralToken[asset] = collateral ERC20

Debt   ─── cdt (CDT ERC20)
       ─── cdpContract (CDP)
       ─── revenueDistributor
       ─── auctionContract
```

### Appendix B — Solidity source line index

| Function | File | Lines |
|---|---|---|
| `Cdp.deposit` | Cdp.sol | 579-673 |
| `Cdp.withdraw` | Cdp.sol | 684-763 |
| `Cdp.increaseDebt` | Cdp.sol | 772-865 |
| `Cdp.repay` | Cdp.sol | 1904-2046 |
| `Cdp.liquidate` | Cdp.sol | 2200-2439 |
| `Cdp.probeFrozen` | Cdp.sol | 3513-3548 |
| `Cdp.routeFrozenToBadDebt` | Cdp.sol | 3949-3982 |
| `Cdp._reconcileCustody` | Cdp.sol | 3611-3664 |
| `Cdp.ensureUsdcCustody` | Cdp.sol | 1093-1096 |
| `Cdp.closePosition` | Cdp.sol | 2401-2565 |
| `Cdp.accrue` | Cdp.sol | 2578-2609 |
| `Cdp.setAffiliate` | Cdp.sol | 1309-1333 |
| `Cdp.recordPendingBadDebt` | Cdp.sol | 1352-1357 |
| `Cdp._absorbBadDebt` | Cdp.sol | 1360-1400 |
| `Cdp.handleAuctionShortfall` | Cdp.sol | 1403-1423 |
| `Cdp._assertCollateralRateAlignment` | Cdp.sol | 1478-1542 |
| `Cdp._accruePosition` | Cdp.sol | 1693-1727 |
| `Cdp._positionCoverage` (carry-spine CS-1) | Cdp.sol | 4091-4109 |
| `Cdp._accruePosition` STEP 1b (carry-spine CS-1/CS-2) | Cdp.sol | 4133-4158 |
| [removed 2026-11-13 — Q85] `Cdp._accrueSegments` | replaced by `Cdp._sumSegments` + the index delta in `Cdp._accruePositionAt` |
| [removed] `Cdp.setDeploymentVaultFactory` factory coverage wire | Superseded by set-once `Cdp.setCuratorAllocator`; factory remains template provenance only | current |
| [removed 2026-11-13 — Q85] `Cdp._positionEffectiveRate` / `_positionEffectiveRateView` | floating debt reads the single `rateIndex` |
| `Cdp._refreshAdaptiveRate` | Cdp.sol | 1808-1881 |
| `Cdp._creditPriceForController` | Cdp.sol | 1893-1906 |
| `Cdp._applyConfigChange` | Cdp.sol | 2002-2055 |
| `Debt.recordAccruedInterest` | Debt.sol | 217-231 |
| `Debt.settleRevenue` | Debt.sol | 248-256 |
| `Debt.mintBorrow` | Debt.sol | 262-289 |
| `Debt.burnAgainstBadDebt` | Debt.sol | 319-343 |
| `Debt._checkInvariants` | Debt.sol | 452-488 |
| `LE.liquidate` | LiquidationEngine.sol | 541-572 |
| `LE._step1_debtAccrue` | LiquidationEngine.sol | 589-611 |
| `LE._step2_collateralAssess` | LiquidationEngine.sol | 626-747 |
| `LE._step9_feeTransfer` | LiquidationEngine.sol | 1465-1637 |
| `LE._step3_lqQueueTransfer` | LiquidationEngine.sol | 887-913 |
| `LE._step4_lqQueue` | LiquidationEngine.sol | 929-995 |
| `LE._step5_sellWall` | LiquidationEngine.sol | 1010-1085 |
| `LE._step6_debtUpdate` | LiquidationEngine.sol | 1100-1114 |
| `LE._step7_claimUpdate` | LiquidationEngine.sol | 1125-1157 |
| `LE._step8_badDebtCheck` | LiquidationEngine.sol | 1174-1188 |
| `LE._applyFeeCap` | LiquidationEngine.sol | 1203-1217 |
| `LE._feeAmountForAsset` | LiquidationEngine.sol | 1232-1268 |
| `LiqQueue.addQueue` | LiqQueue.sol | 321-351 |
| `LiqQueue.submitBid` | LiqQueue.sol | 411-478 |
| `LiqQueue.retractBid` | LiqQueue.sol | 491-561 |
| `LiqQueue.liquidate` | LiqQueue.sol | 577-693 |
| `LiqQueue.claimLiquidations` | LiqQueue.sol | 707-760 |
| `LiqQueue._drainSlot` | LiqQueue.sol | 900-950 |
| `LiqQueue._partialDraw` | LiqQueue.sol | 966-1018 |
| `LiqQueue._processWaitingBids` | LiqQueue.sol | 1025-1074 |
| `CdpInternal.insolvent` | CdpInternal.sol | 334-352 |
| `CdpInternal.insuranceRatio` | [removed 2026-07-21 — HP-35] | — |
| `CdpInternal.lendingPoolComparativeRate` | [removed 2026-07-21 — HP-35] | — |
| `CdpInternal.discoComparativeRate` | [removed 2026-07-21 — HP-35] | — |
| `CdpInternal.averageInducedRate` | [removed 2026-07-21 — HP-35] | — |
| `CdpInternal.applyCreditPriceController` | [removed 2026-07-21] | — |
| `CdpInternal.taylorExp` | CdpInternal.sol | 680-688 |
| `CdpInternal.adaptiveSmoothRate` | CdpInternal.sol | 720-798 |

End of spec.
