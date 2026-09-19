// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from
    "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {MembraneDeploymentDefaults} from "./lib/DeploymentDefaults.sol";
import {
    ILiquidationEngine,
    ILiqQueueLiquidate,
    ICdpBadDebtSink,
    ITransmuterAssignBadDebt
} from "./interfaces/IPhaseD.sol";
import {IDeployableVenue} from "./interfaces/IDeployableVenue.sol";

/// @title  ILiquidationPositionView
/// @notice Read interface a position-aware organ (CDP) implements so the
///         engine can fetch the per-position state needed for a single
///         synchronous run of the 9-step chain. The Rust engine pulled this
///         data from Debt/Collateral/Positions reply-by-reply; in the EVM
///         port everything is fetched up-front via this view.
/// @dev    Settable; default address(0) ⇒ the engine's read-helpers return
///         zero-shaped data and the chain produces an empty/no-op outcome
///         (used in unit tests).
///
///         REMEDIATION (LE-D-04): `accrueAndReadDebt` is the canonical
///         non-`view` accrual-and-read entry — Rust's `Debt.AccrueAndReturnDebt`
///         MUTATES `pending_revenue` and `last_accrued`. `positionDebt`
///         remains as a back-compat `view` shim; the engine prefers the
///         non-view path when wired. If the CDP-cluster's Debt.sol does
///         not yet expose `accrueInterest(positionId)`, implementors may
///         alias the two methods to the same body (idempotent reads).
interface ILiquidationPositionView {
    /// @notice Non-view accrual + read. Implementation MUST call the Debt
    ///         organ's `accrueInterest` lever before reading the position
    ///         total. Rust ref: `liquidations.rs:60-78`.
    /// @dev    PROPOSAL N4 (gas): `venueCount` is the length of the position's
    ///         deployment-venue pointer list, read from the SAME storage the
    ///         implementation already walks to produce `venueRecallAmount`.
    ///         `_step1_5_venueRecall` used to learn this by calling
    ///         `getDeployedTo` a second time; returning it here lets the engine
    ///         skip that external call when the list is empty. Implementations
    ///         MUST return exactly `getDeployedTo(positionId).length` — the two
    ///         must never disagree, or the engine will skip a recall that would
    ///         have run.
    function accrueAndReadDebt(uint256 positionId, address owner)
        external
        returns (uint256 totalDebt, uint256 creditPrice, uint256 venueRecallAmount, uint256 venueCount);

    /// @notice Position-level debt + price totals (matches Quint
    ///         `Reply_DebtAccrue` payload). Legacy `view` shim retained for
    ///         test harnesses that only need a stale read.
    function positionDebt(uint256 positionId, address owner)
        external
        view
        returns (uint256 totalDebt, uint256 creditPrice, uint256 venueRecallAmount);

    /// @notice Position-level collateral + LTV snapshot. Returns four parallel
    ///         arrays of equal length (`assets`, `amounts`, `ratios`, `prices`)
    ///         plus the four LTV scalars and the "any frozen" flag.
    function positionCollateral(uint256 positionId, address owner)
        external
        view
        returns (
            bytes32[] memory assets,
            uint256[] memory amounts,
            uint256[] memory ratios,
            uint256[] memory prices,
            uint256 avgMaxLtv,
            uint256 avgMaxBorrowLtv,
            uint256 avgMaxThresholdToDelay,
            uint256 currentLtv,
            bool anyAssetFrozen
        );

    /// @notice The amount the sell wall is able to absorb for this position.
    ///         Matches Quint `Reply_SellWall.additional_repaid`.
    function sellWallAbsorb(uint256 positionId, address owner) external view returns (uint256);
}

/// @title  ICdpDeploymentVenueView
/// @notice REMEDIATION (Stream 4 / DV-3): cross-organ CDP surface used by
///         `_step1_5_venueRecall`. Lets the engine enumerate a position's
///         deployment-venue pointers, check the global-ban registry, apply
///         a balance-delta debt offset on successful recall, and mark a
///         venue as failed on revert / zero-delta.
/// @dev    The concrete `Cdp` contract implements this interface. Settable
///         on the engine via the existing `positionView` slot (the CDP
///         already implements both `ILiquidationPositionView` and this
///         interface). When `positionView == address(0)` the engine
///         silently skips the venue-recall step (test-mode no-op).
interface ICdpDeploymentVenueView {
    /// @dev Mirrors `Cdp.DeploymentVenue` field-for-field. Solidity lets
    ///      external callers reconstruct the struct from a tuple of equal
    ///      shape, so we declare it locally to avoid the `Cdp` import.
    struct DeploymentVenue {
        address venue;
        uint256 deployedAmount;
    }

    function getDeployedTo(uint256 positionId) external view returns (DeploymentVenue[] memory);
    function globalVenueBannedUntil(address venue) external view returns (uint64);
    function applyVenueRecall(uint256 positionId, address venue, uint256 amount) external;
    function markVenueLiquidationFailed(uint256 positionId, address venue) external;
}

/// @title  ICollateralFeeExtractor
/// @notice REMEDIATION (LE-D-01): Rust's Step 2 submits a
///         `Collateral.AuthorizedTransfer` SubMsg to move per-asset fee
///         tokens out of the position's lockbox; Step 9 then sends those
///         tokens to the caller. The EVM port consolidates both motions
///         into this interface — the CDP/Collateral organ implements
///         `pullFee` to release the engine-requested fee tokens into the
///         engine's balance for forwarding.
///
/// @dev    `recipient` is the destination address (caller or protocol).
///         Settable; default address(0) ⇒ fee transfers are skipped (Phase C
///         wiring, used by current unit tests). The CDP-cluster wiring is
///         expected to land alongside `Cdp.handleAuthorizedTransfer` in
///         the Phase D wiring matrix.
interface ICollateralFeeExtractor {
    /// @notice Move `amount` of `asset` from the position's collateral
    ///         lockbox to `recipient`. Reverts if the position lacks
    ///         sufficient backing. Idempotent: if `amount == 0`, returns
    ///         a no-op.
    /// @return frozenSkip true iff the transfer failed because the ISSUER has
    ///         frozen the position's holdings of `asset` (verdict produced by
    ///         the CDP's `SeizureTransfer` guard stack — gas floors, bounded
    ///         returndata, recipient-failure discrimination). Nothing moved;
    ///         the engine must exclude the asset from the rest of the cascade
    ///         while still reporting it in `remainingAmounts`. Every other
    ///         failure reverts.
    function pullFee(uint256 positionId, address positionOwner, bytes32 asset, uint256 amount, address recipient)
        external
        returns (bool frozenSkip);

    /// @notice Step 5 sell wall: swap the per-asset `amounts` of `denoms` from
    ///         the position's lockbox to CDT (via the CDP's pluggable sell-wall
    ///         router), burn the proceeds, and return the CDT repaid. Mirrors
    ///         Rust `Collateral::AuthorizedSellCollateral`. The engine reduces
    ///         its in-memory `collateralAmounts` by `amounts` — except for
    ///         entries flagged in `frozenSkip`, which did not move (issuer
    ///         freeze discovered at the transfer; see `pullFee`). Returns 0
    ///         when no router is wired (sell wall skipped → leftover to the
    ///         bad-debt cascade).
    function sellCollateralViaWall(
        uint256 positionId,
        address positionOwner,
        bytes32[] calldata denoms,
        uint256[] calldata amounts,
        uint256 minCdtOut
    ) external returns (uint256 cdtRepaid, bool[] memory frozenSkip);
}

/// @title  IDebtAuctionStarter
/// @notice Optional MBRN-sale starter for residual bad debt. Mirrors the
///         Quint `Callback_BadDebtCheck` — when set and `amount > 0`, the
///         engine kicks off a debt auction.
interface IDebtAuctionStarter {
    function startMBRNSale(bytes32 asset, uint256 amount) external;
}

/// @title  LiquidationEngine
/// @notice Solidity port of `specs/quint/organs/liquidation_engine.qnt`
///         (~604 lines). Orchestrates the 9-step liquidation chain as a
///         single synchronous call: `liquidate(positionId, owner)` invokes
///         9 private callees `_step1_*` through `_step9_*`. The Cosmos
///         SubMsg-reply pattern collapses on EVM because EVM is synchronous.
///
///         Step ordering (matches Quint `reply.rs:74` execution sequence
///         1→2→9→3→4→5→6→7→8):
///
///         Quint action / Rust handler                 | Solidity callee
///         --------------------------------------------|--------------------------
///         Reply_DebtAccrue        (qnt:456-476)       | `_step1_debtAccrue`
///         Reply_CollateralAssess  (qnt:479-554)       | `_step2_collateralAssess`
///         Reply_FeeTransfer       (qnt:562-589)       | `_step9_feeTransfer`
///         Reply_LqQueueTransfer   (qnt:598-619)       | `_step3_lqQueueTransfer`
///         Reply_LqQueue           (qnt:622-650)       | `_step4_lqQueue`
///         Reply_SellWall          (qnt:653-670)       | `_step5_sellWall`
///         Reply_DebtUpdate        (qnt:676-692)       | `_step6_debtUpdate`
///         Reply_ClaimUpdate       (qnt:701-735)       | `_step7_claimUpdate`
///         Reply_BadDebtCheck      (qnt:743-751)       | `_step8_badDebtCheck`
///
/// @dev    Style notes:
///         - `LiquidationPropagation` lives only in `memory`, threaded
///           between step functions. NOT in storage. Mirrors Quint
///           `var liquidation_propagation: Option[LiquidationPropagation]`
///           but eliminated as runtime state since the chain is synchronous.
///         - No `_checkInvariants` runtime call — LiquidationEngine has no
///           rate-assurance per the master plan (D row).
///         - Cross-organ deps via `IPhaseD.sol` interfaces with settable
///           addresses (default address(0) → graceful no-op).
///         - Bad debt residual flows to `ICdpBadDebtSink.recordPendingBadDebt`
///           per BAD_DEBT_WATERFALL.md §1 (CDP routes through its 5-step
///           cascade `_absorbBadDebt`). Optional direct slash via
///           `ITransmuterAssignBadDebt` is wired but unused by default.
///
///         REMEDIATION NOTES (2026-05-10 audit pass; findings + parity):
///         - LE-D-01 / Finding #1: `_step9_feeTransfer` now invokes the
///           settable `ICollateralFeeExtractor.pullFee` for each per-asset
///           caller-fee and protocol-fee tuple. Removed the `view` modifier.
///         - LE-D-02 / Finding #2: `_step4_lqQueue` converts `collAmount`
///           into a CDT-equivalent `maxAmount` via the per-asset price
///           and the credit price before invoking the queue.
///         - LE-D-03 / Finding #3: `_step3_lqQueueTransfer` now performs
///           an `ICollateralFeeExtractor.pullFee(..., recipient=address(liqQueue))`
///           call to physically deliver collateral to the queue BEFORE
///           the `liquidate()` invocation.
///         - LE-D-04 / Finding #4: `_step1_debtAccrue` is no longer
///           `view`; calls `ILiquidationPositionView.accrueAndReadDebt`.
///         - LE-D-05: Step 2 emits a `SavedByDelay` stat + early exit when
///           a previously-armed timer's position has fallen back to a
///           solvent LTV.
///         - LE-D-06 / Finding #6 / LE-D-08: `_step9_feeTransfer` now
///           computes `callerRate = max(0, currentLtv - avgMaxLtv)` per
///           Rust `liquidations.rs:134-138`; `_feeAmountForAsset` operates
///           in COLLATERAL units (converted via `p.cAssetPrices[i]`).
///         - LE-D-07 / Finding #5: `_step6_debtUpdate` only stamps
///           Outcome.Immediate when the prior outcome was `Pending`.
///         - LE-D-11 / Finding #9: `_step5_sellWall` preserves per-asset
///           provenance by expanding the absorbed amount across each
///           collateral asset proportionally to its `cAssetRatios` (best
///           available signal without changing the view interface).
///         - LE-D-14 / Finding #4: `ReentrancyGuard` added on `liquidate`.
///         - LE-D-14: `LiquidationEvent` now carries `timerStartedAt` for
///           full parity with Rust's stat record.
///         - LE-D-12 / Finding #8: `_step8_badDebtCheck` still routes ALL
///           shortfall to the auction. The `< $1 residual` collateral
///           threshold is TODO(remediation) pending a `positionView`
///           extension that returns the post-liquidation residual.
contract LiquidationEngine is ILiquidationEngine, MembraneAccessControl, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    // -----------------------------------------------------------------
    // Types — qnt:67-103
    // -----------------------------------------------------------------

    /// @notice qnt:59-65 LiquidationOutcome enum.
    enum LiquidationOutcome {
        Pending,
        Immediate,
        BrokeWindow,
        DelayExpired,
        TimerStarted,
        SavedByDelay
    }

    /// @notice qnt:67-90 LiquidationPropagation. Memory-only struct threaded
    ///         between the 9 step functions.
    struct LiquidationPropagation {
        uint256 positionId;
        address positionOwner;
        address caller;
        uint256 totalDebt;
        uint256 creditPrice;
        uint256 venueRecallAmount;
        // PROPOSAL N4 (gas): how many deployment venues the position has, taken
        // from the step-1 accrual read. `_step1_5_venueRecall` returns
        // immediately when this is 0 instead of paying a second external call
        // to `getDeployedTo` just to learn the list is empty.
        uint256 venueCount;
        // F1 partial-liquidation: the amount of debt this liquidation TARGETS —
        // the partial amount from `_getRepayQuantities` (only enough to restore
        // the position to avgMaxBorrowLtv, or all collateral when LTV >= 100%).
        // Every cascade stop measures against this, not totalDebt.
        uint256 repayTarget;
        bytes32[] collateralAssets;
        uint256[] collateralAmounts;
        // Set when a seizure transfer reported the asset issuer-frozen
        // mid-cascade: later steps skip the asset, its `collateralAmounts`
        // entry stays UNDEBITED, and it is therefore reported at full value in
        // `remainingAmounts` — preserving the position entry the blacklist
        // auction later consumes. Allocated in `_step2_collateralAssess`.
        bool[] frozenSkip;
        uint256[] cAssetRatios;
        uint256[] cAssetPrices;
        uint256 avgMaxLtv;
        uint256 avgMaxBorrowLtv;
        uint256 avgMaxThresholdToDelay;
        uint256 currentLtv;
        bytes32[] perAssetRepayDenoms;
        uint256[] perAssetRepayAmounts;
        uint256 liqQueueRepayment;
        bytes32[] sellWallDenoms;
        uint256[] sellWallAmounts;
        bytes32[] callerFeeDenoms;
        uint256[] callerFeeAmounts;
        bytes32[] protocolFeeDenoms;
        uint256[] protocolFeeAmounts;
        uint256 totalRepaid;
        uint64 timerStartedAt;
        bool timerStartedAtSet;
        bool timerStartOnly;
        bool instantMode;
        // PROPOSAL G4b (gas): the address that ARMED the timer this cascade is
        // firing on, snapshotted in `_step2_collateralAssess` BEFORE the
        // `delete _timers[key]` that would otherwise lose it. Non-zero ONLY on
        // the DelayExpired / BrokeWindow paths (the two outcomes reached with
        // `hasTimer == true`); zero everywhere else, which is what keeps
        // `_step9_feeTransfer`'s split off every other path.
        address armer;
        LiquidationOutcome outcome;
    }

    /// @notice F1 — the outcome of the most recent `liquidate()` cascade, stashed
    ///         so the calling CDP can settle the position (reduce-not-zero) after
    ///         the synchronous call returns. Read-after-return avoids a reentrant
    ///         callback into CDP's `nonReentrant` frame.
    /// @dev    `_lrValid` is false on timer-only / early-exit paths (no settlement).
    /// @dev    PROPOSAL D3 (gas): the record lives in EIP-1153 TRANSIENT storage.
    ///         The ONLY consumer is `Cdp.liquidate`, which reads it back through
    ///         `lastLiquidationResult()` in the SAME transaction, immediately
    ///         after the synchronous `liquidate()` call returns (Cdp.sol:2122).
    ///         Persisting it cost a full struct write (6 slots, plus the
    ///         delete+push churn on the two arrays) on every liquidation.
    ///         OBSERVABLE CHANGE: once the transaction ends the record is gone,
    ///         so `lastLiquidationResult()` reports the empty/invalid tuple
    ///         instead of the last liquidation. The getter's signature, the
    ///         in-transaction values and the CDP readback are unchanged.
    ///         A batch liquidating many positions in one transaction still sees
    ///         each result overwritten before the next readback: `_lrValid` is
    ///         cleared at the top of every `_runLiquidation` and both stash
    ///         sites re-stamp every field, exactly as the storage version did.
    uint256 internal transient _lrPositionId;
    address internal transient _lrOwner;
    uint256 internal transient _lrDebtRepaid;
    bool internal transient _lrFullyLiquidated;   // collateral exhausted → CDP closes the position
    bool internal transient _lrValid;             // the engine ran and stashed a result this call
    // Timer-only / SavedByDelay: the engine armed (or cleared) the delay
    // timer and touched NOTHING — the CDP must neither settle nor fall
    // back to the legacy full close. Before this flag, `valid == false`
    // was overloaded to mean both "legacy engine → full-close" and
    // "timer-only → don't touch", and the CDP's fallback full-closed
    // positions inside the delay band (sensory D-run 2026-08-14; latent
    // while D1 kept the band empty).
    bool internal transient _lrTimerOnly;

    /// @dev The two `remaining*` arrays are pushed in lockstep and always have
    ///      the SAME length, so one transient length serves both. `transient` is
    ///      value-types-only in solc 0.8.28, so the elements keep a manual
    ///      transient layout at `_LR_{DENOM,AMOUNT}_BASE + i` — the same pattern
    ///      `LqProfileRegistry` uses for its draw session.
    uint256 internal transient _lrRemLen;

    /// @dev Keccak-derived so they are disjoint from the compiler-assigned
    ///      transient slots (0,1,2,…) of the seven variables above, and from
    ///      `ReentrancyGuardTransient`'s own keccak-derived guard slot.
    uint256 private constant _LR_DENOM_BASE =
        uint256(keccak256("membrane.LiquidationEngine.lastResult.denoms"));
    uint256 private constant _LR_AMOUNT_BASE =
        uint256(keccak256("membrane.LiquidationEngine.lastResult.amounts"));

    /// @dev Element read of a manual transient array. Every index read is
    ///      provably in range (`lastLiquidationResult` iterates `i < _lrRemLen`),
    ///      so the absence of solc's array bounds check is not observable.
    function _lrGet(uint256 base, uint256 i) private view returns (uint256 v) {
        assembly ("memory-safe") {
            v := tload(add(base, i))
        }
    }

    /// @dev Element write of a manual transient array. Indices are in range for
    ///      the same reason (`_stashLiquidationResult` writes `i < _lrRemLen`,
    ///      the length it sets on the same pass).
    function _lrSet(uint256 base, uint256 i, uint256 v) private {
        assembly ("memory-safe") {
            tstore(add(base, i), v)
        }
    }

    /// @notice qnt:92-95 LiquidationTimer. Persistent across calls (delay
    ///         window).
    struct LiquidationTimer {
        bool active;
        uint64 startTime;
        address caller;
    }

    /// @notice qnt:97-103 LiquidationEvent. The per-liquidation stat record,
    ///         assembled by the cascade and handed to `_appendStat`.
    /// @dev    REMEDIATION (LE-D-14): `timerStartedAt` field added for
    ///         parity with Rust's stat record.
    /// @dev    PROPOSAL D1 (gas): this record is no longer PERSISTED. It is a
    ///         `memory` carrier only; `_appendStat` emits `StatsAppended` and
    ///         keeps nothing. `blockTime` and `timerStartedAt` are not part of
    ///         the event and are therefore no longer observable on-chain.
    struct LiquidationEvent {
        uint64 blockTime;
        uint256 positionId;
        address positionOwner;
        LiquidationOutcome outcome;
        uint256 debtRepaid;
        uint64 timerStartedAt;
    }

    // -----------------------------------------------------------------
    // Constants (qnt:38-40)
    // -----------------------------------------------------------------

    uint256 internal constant DEFAULT_LIQUIDATION_DELAY_S = 28800;
    // PROPOSAL D1 (gas): `LIQUIDATION_STATS_CAP = 500` removed with the ring
    // buffer it bounded. Liquidation history is now unbounded, in logs only.

    /// @notice REMEDIATION (Stream 4 / DV-5): venue-recall gas budgets.
    ///         Mirror `Cdp.VENUE_VIEW_GAS_LIMIT` / `VENUE_CALL_GAS_LIMIT`
    ///         / `VENUE_LIQ_MIN_RESERVE_GAS`. Duplicated here to avoid an
    ///         SLOAD-style external call per loop iteration (the CDP-side
    ///         constants are the source of truth; if they change, this
    ///         file is updated in lock-step under DV-5 review).
    uint256 internal constant VENUE_VIEW_GAS_LIMIT = 150_000;
    uint256 internal constant VENUE_CALL_GAS_LIMIT = 500_000;
    uint256 internal constant VENUE_LIQ_MIN_RESERVE_GAS = 300_000;

    /// @notice The invariants library uses 5e16 (5%) as the cap for
    ///         `inv_liq_fee_capped`. This is stricter than the protocol-wide
    ///         `MembraneConstants.MAX_LIQ_FEE = 1e17` (10%). The engine
    ///         enforces the stricter library cap so the runtime invariant
    ///         is always satisfied.
    uint256 internal constant MAX_LIQ_FEE_LE = 5e16;

    /// @notice qnt:148 — 1% in DECIMAL_FRACTIONAL units.
    uint256 internal constant ONE_PERCENT_RAW = 1e16;

    /// @notice qnt:40 MAX_SELL_WALL_SPREAD = 0.9.
    uint256 internal constant MAX_SELL_WALL_SPREAD = 9e17;

    // -----------------------------------------------------------------
    // PORT-ONLY (owner-ruled 2026-08-12/14): auction-fee rebase + gas
    // indexing. Diverges from Rust liquidations.rs:134-138, which pays
    // `current_ltv - avg_max_ltv` — under the delay window that formula
    // guarantees a hidden base rate of `window * maxLtv` at BrokeWindow.
    // The port instead ramps from the LIQUIDATABILITY threshold and is
    // bounded: fee = min((L - T)/L, FEE_RAMP_CAP), Euler-v1-shaped.
    // -----------------------------------------------------------------

    /// @notice 20% — hard cap on the caller-fee ramp. Real Euler-v2 vault
    ///         caps cluster at 10-15%; 20% is strictly interior to the
    ///         seize-all bound for every LTV below ~0.83.
    uint256 internal constant FEE_RAMP_CAP = 2e17;

    /// @notice Gas stipend reference: credit-VALUE paid per liquidation at
    ///         `STIPEND_REF_BASEFEE`, scaled linearly by `block.basefee`.
    ///         20e18 (~$20) at 5 gwei; 0 when basefee is 0 (tests/anvil).
    ///         No oracle: calibration assumes a rough gas-token price; the
    ///         50x chunk floor (below) bounds the error's blast radius.
    uint256 internal constant STIPEND_REF_VALUE = 20e18;
    uint256 internal constant STIPEND_REF_BASEFEE = 5 gwei;

    /// @notice Chunk-to-gas floor: the effective liq-debt minimum is at
    ///         least 50x the gas stipend, so a liquidation's fixed cost is
    ///         <= 2% of its size. This is what keeps the auction clearing
    ///         in gas crises (2026-08-12 study: crisis waterfall 74%->1.3%).
    uint256 internal constant CHUNK_GAS_MULT = 50;

    // -----------------------------------------------------------------
    // State (mirrors qnt:108-111)
    // -----------------------------------------------------------------

    /// @notice qnt:50 — the address of the on-chain LiqQueue. Settable.
    ILiqQueueLiquidate public liqQueue;

    /// @notice F1 residual-collateral dust threshold (credit-VALUE units) — the
    ///         backing store for the `residualDustValue()` getter.
    /// @dev    PROPOSAL D14 (gas): declared here so it PACKS into `liqQueue`'s
    ///         slot (address 20 B + uint96 12 B = 32 B). Unlike the shipped
    ///         `_liqFee` pack, this one is NOT free: the field had no ceiling,
    ///         so `setResidualDustValue` gains an explicit
    ///         `ConfigValueAboveCap` bound at `type(uint96).max`. Without that
    ///         bound the narrowing would silently truncate an admin value,
    ///         which is why it was skipped in the behaviour-neutral lane.
    uint96 internal _residualDustValue;

    /// @notice qnt:52 — the optional debt-auction starter (MBRN sale).
    ///         Settable. Default address(0) ⇒ skip.
    IDebtAuctionStarter public debtAuction;

    /// @notice CDP bad-debt sink (BAD_DEBT_WATERFALL §1). Settable.
    ///         Default address(0) ⇒ residual not routed.
    ICdpBadDebtSink public badDebtSink;

    /// @notice Optional direct Transmuter slash hook (legacy, kept on
    ///         interface). Settable. Default address(0) ⇒ unused.
    ITransmuterAssignBadDebt public transmuterAssign;

    /// @notice Per-position view data provider. Settable. Default
    ///         address(0) ⇒ all reads return zero (test mode).
    ILiquidationPositionView public positionView;

    /// @notice Engine mirror of the CDP `debt_minimum` (credit-VALUE units) —
    ///         the backing store for the `liqDebtMinimum()` getter.
    /// @dev    PROPOSAL D14 (gas): packs into `positionView`'s slot; bounded at
    ///         `type(uint96).max` by `setLiqDebtMinimum`. See
    ///         `_residualDustValue` for why the bound is required.
    uint96 internal _liqDebtMinimum;

    /// @notice REMEDIATION (LE-D-01 / LE-D-03): per-collateral-asset ERC20
    ///         + the org that owns "release this collateral" semantics.
    ///         `collateralToken[denom]` is the concrete ERC20; the
    ///         `feeExtractor` is the CDP/Collateral organ that pulls the
    ///         fee tokens out of the position's lockbox into a recipient.
    ///         When either is address(0), the engine logs the accounting
    ///         on the propagation struct but cannot settle on-chain.
    mapping(bytes32 => IERC20) public collateralToken;
    ICollateralFeeExtractor public feeExtractor;

    /// @notice qnt:54 liq_fee — the backing store for the `liqFee()` getter.
    /// @dev    GAS (N2/C6): declared here so it PACKS into `feeExtractor`'s slot
    ///         (address 20 B + uint96 12 B = 32 B), turning the second of the two
    ///         cold config SLOADs on the fee path into a warm one.
    ///
    ///         The narrowing is safe WITHOUT adding any new bound: BOTH write
    ///         paths already hard-cap the value at `MAX_LIQ_FEE_LE` (5e16) —
    ///         the constructor at `:607` and the timelocked
    ///         `_applyConfigChange("le.liq_fee")`. 5e16 is ~1.6e12x smaller than
    ///         `type(uint96).max`, so no input that is accepted today can
    ///         truncate. The set of accepted inputs is therefore unchanged.
    ///
    ///         The ABI is unchanged too: `liqFee()` below is an explicit getter
    ///         with the same name, the same `uint256` return type and the same
    ///         `view` mutability the `public` auto-getter generated.
    uint96 internal _liqFee;

    /// @notice The wired LtvDisco identity — the ONLY non-owner allowed to
    ///         `setCollateralToken` (autonomous STEP BA-7 self-wire, AAW-R3).
    ///         Owner-set, launch-window only (dies at renounce).
    address public ltvDiscoContract;

    /// @notice REMEDIATION (Stream 4 / DV-3): the CDT ERC20 the engine uses
    ///         for balance-delta accounting during venue recall. Settable
    ///         via `setCdtToken` (owner-only). When `address(0)`, the
    ///         venue-recall step is skipped silently — useful for unit
    ///         tests that don't stand up a real token.
    IERC20 public cdtToken;

    /// @notice REMEDIATION (LE-D-01): protocol-fee destination. Settable.
    ///         Default address(0) ⇒ protocol fees stay in the engine
    ///         (admin sweeps via `sweep`); production wiring will point
    ///         this at the RevenueDistributor.
    address public protocolFeeRecipient;

    /// @notice qnt:56 liquidation_delay — the backing store for the
    ///         `liquidationDelay()` getter.
    /// @dev    PROPOSAL D14 (gas): packs into `protocolFeeRecipient`'s slot
    ///         (address 20 B + uint64 8 B). Bounded at `type(uint64).max` on
    ///         BOTH write paths (constructor and
    ///         `_applyConfigChange("le.liquidation_delay")`); the existing
    ///         `> 0` floor is unchanged. `type(uint64).max` seconds is about
    ///         5.8e11 years.
    uint64 internal _liquidationDelay;

    /// @notice PROPOSAL G4b (gas): share of the CALLER fee paid to the address
    ///         that armed the delay timer, in basis points of that fee.
    /// @dev    Packs into `protocolFeeRecipient`'s slot behind `_liquidationDelay`
    ///         (address 20 B + uint64 8 B + uint16 2 B = 30 B), and that slot is
    ///         already read in `_step9_feeTransfer` for `protocolFeeRecipient`,
    ///         so reading the share costs a WARM SLOAD, not a cold one.
    ///         `uint16` holds the hard cap of 10_000 bps with room to spare;
    ///         `_applyConfigChange` rejects anything above it with
    ///         `ConfigValueAboveCap`, so the narrowing cannot truncate.
    ///         DEFAULT 0 — today's behaviour exactly: the closer takes the whole
    ///         caller fee and no second transfer leg is ever attempted.
    uint16 internal _armerFeeShare;

    /// @notice qnt:55 credit_denom (None encoded as bytes32(0)).
    bytes32 public creditDenom;

    /// @notice qnt:111 liquidation_timers[(owner, positionId)] -> timer.
    mapping(bytes32 => LiquidationTimer) internal _timers;

    /// @notice PORT-ONLY — per-position instant-liquidation opt-out (owner-ruled
    ///         2026-08-14). Keyed by `_timerKey(owner, positionId)`: the setter
    ///         derives the key from `msg.sender`, so a caller can only ever
    ///         flag positions under their own address (self-keyed auth — no
    ///         Cdp interface change). In instant mode the position skips the
    ///         delay timer AND the threshold window: liquidatable the moment
    ///         `currentLtv > avgMaxLtv`, and the fee ramp references
    ///         `avgMaxLtv` instead of the immediate threshold.
    mapping(bytes32 => bool) internal _instantMode;

    /// @notice SC-5 / LTVP-M-02 — unix timestamp of the most recent COMPLETED
    ///         liquidation that seized a given collateral denom. 0 ⇒ that denom
    ///         has never been liquidated.
    /// @dev    Consumed by `LtvDisco.completeUnstake` (contracts/LtvDisco.sol:971-991)
    ///         through `ILiquidationEngineLastLiq`
    ///         (contracts/interfaces/IPhaseD.sol:289-291), which locks Disco
    ///         depositors in that denom out of completing an unstake for
    ///         `config.unstakingPeriod` after a liquidation, so the bad-debt
    ///         cascade has time to land on them.
    ///         Rust parity: `LiquidationEngine::GetLastLiquidationTimestampForAsset`
    ///         consumed at `membrane-core/contracts/ltv_disco/src/execute.rs:751-762`.
    ///         BEFORE THIS FIX no contract implemented the query, so the
    ///         Disco-side `try` always hit its `catch` and the lockout was a
    ///         permanent no-op (fail-open).
    mapping(bytes32 => uint256) public lastLiquidationTimestampForAsset;

    // PROPOSAL D1 (gas): `_stats` (qnt:110 liquidation_stats) and `_statsHead`
    // (qnt:39) are GONE. They were written on every liquidation and read by
    // nothing on-chain — the whole record now lives in the `StatsAppended` log.
    // PORT DIVERGENCE pending the owner's ruling: `specs/quint/organs/*` still
    // models `liquidation_stats` + `inv_liquidation_stats_capped`.

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error LiqFeeAboveCap(uint256 attempted, uint256 cap);
    /// @notice `setCollateralToken` called for an already-wired asset
    ///         (create-once — AAW-R3).
    error CollateralTokenAlreadyWired(bytes32 asset);
    error LiquidationDelayZero();
    error AssetFrozen();
    error TimerActive();
    /// @notice Instant-mode position called for liquidation while still at or
    ///         below its max LTV — instant mode has no timer to arm.
    error InstantModeNotLiquidatable();
    /// @notice Liquidation-mode change refused: timer armed or LTV above max.
    error ModeChangeWhileAtRisk();
    /// @notice `clearRecoveredTimer` called with no armed timer.
    error TimerNotArmed();
    /// @notice `clearRecoveredTimer` called while the position is still past
    ///         its max LTV — recovery has not happened.
    error PositionNotRecovered();
    error InvalidPositionView();
    error UnknownConfigField(bytes32 fieldId);
    /// @notice PROPOSAL D14: an admin config value exceeded the ceiling of the
    ///         packed type that stores it. Thrown by `setLiqDebtMinimum` and
    ///         `setResidualDustValue` (`type(uint96).max`) and by both
    ///         `liquidationDelay` write paths (`type(uint64).max`). These
    ///         ceilings are NEW — before D14 the three fields had no upper
    ///         bound at all.
    error ConfigValueAboveCap(uint256 value, uint256 cap);
    // PROPOSAL D1 (gas): `StatOutOfBounds(uint256,uint256)` removed — its only
    // thrower was `statAt`, which is gone with the ring buffer.
    /// @notice REMEDIATION (Finding #8 / LE-D-10): zero credit price with
    ///         non-zero debt cannot value the position. Refuse rather than
    ///         silently route through a dead-code branch.
    error CreditPriceZero();

    // ---- PROPOSAL G4a (gas): `armTimer` / `armTimers` refusal set. ----
    // The arm entrypoint NEVER liquidates and NEVER silently no-ops, so every
    // state in which `liquidate` would have done something OTHER than write a
    // fresh timer gets its own error. `TimerActive`, `AssetFrozen`,
    // `InstantModeNotLiquidatable` and `CreditPriceZero` above are reused
    // verbatim — they already name exactly the state the arm path refuses.
    /// @notice `armTimer`: `currentLtv` is past the immediate threshold, so
    ///         `liquidate` would fire Immediate/BrokeWindow, not arm. Call
    ///         `liquidate` instead.
    error ArmAboveWindow(uint256 currentLtv, uint256 threshold);
    /// @notice `armTimer`: a timer is armed AND expired, so `liquidate` would
    ///         fire DelayExpired (or SavedByDelay), not arm. Call `liquidate`.
    error ArmTimerExpired(uint64 startTime, uint256 delay);
    /// @notice `armTimer`: the position is at or below its max LTV — it is not
    ///         at risk, so there is nothing to arm. NOTE: this is the ONE place
    ///         the arm path is STRICTER than `liquidate`, which today arms a
    ///         timer on any position below the threshold including a perfectly
    ///         healthy one. See the `_arm` doc comment.
    error ArmNotAtRisk(uint256 currentLtv, uint256 avgMaxLtv);
    /// @notice `armTimers`: the two calldata arrays are different lengths.
    error ArmArrayLengthMismatch(uint256 idsLength, uint256 ownersLength);

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event LiqQueueUpdated(address indexed previous, address indexed current);
    event DebtAuctionUpdated(address indexed previous, address indexed current);
    event BadDebtSinkUpdated(address indexed previous, address indexed current);
    event TransmuterAssignUpdated(address indexed previous, address indexed current);
    event PositionViewUpdated(address indexed previous, address indexed current);
    event FeeExtractorUpdated(address indexed previous, address indexed current);
    event CollateralTokenUpdated(bytes32 indexed asset, address previous, address current);
    event LtvDiscoContractUpdated(address previous, address current);
    event ProtocolFeeRecipientUpdated(address indexed previous, address indexed current);
    event LiqFeeUpdated(uint256 previous, uint256 current);
    event LiqDebtMinimumUpdated(uint256 previous, uint256 current);
    event InstantLiquidationModeSet(uint256 indexed positionId, address indexed owner, bool instant);
    event ResidualDustValueUpdated(uint256 previous, uint256 current);
    event CreditDenomUpdated(bytes32 previous, bytes32 current);
    event LiquidationDelayUpdated(uint256 previous, uint256 current);

    event LiquidationStarted(uint256 indexed positionId, address indexed owner, address indexed caller);
    event LiquidationOutcomeFinalized(
        uint256 indexed positionId, address indexed owner, LiquidationOutcome outcome, uint256 debtRepaid
    );
    event LiquidationTimerStarted(uint256 indexed positionId, address indexed owner, uint64 startTime);
    /// @notice PROPOSAL G4b: the armer's cut of the caller fee, per asset.
    event ArmerFeePaid(uint256 indexed positionId, address indexed armer, bytes32 indexed asset, uint256 amount);

    /// @notice The armer could not be paid and their share was redirected to
    ///         the CLOSER instead. Emitted ONLY for a reverting armer
    ///         transfer — a genuine issuer freeze on the ARMER leg itself
    ///         still takes the freeze tail untouched. Fires on every
    ///         armer-skip path, including when the CLOSER-bound redirect
    ///         itself then discovers an issuer freeze: in that case this
    ///         event is followed by `FrozenAssetSkipped` instead of a second
    ///         `CallerFeePaid` — indexers must not assume the redirect always
    ///         pairs with a `CallerFeePaid` leg.
    event ArmerFeeSkipped(
        uint256 indexed positionId, address indexed armer, bytes32 indexed asset, uint256 amount, bytes32 reason
    );
    /// @notice PROPOSAL G4b: `le.armer_fee_share` changed (timelocked).
    event ArmerFeeShareUpdated(uint256 previous, uint256 current);
    event LiquidationTimerCleared(uint256 indexed positionId, address indexed owner);
    event LiquidationSavedByDelay(uint256 indexed positionId, address indexed owner);
    /// @notice REMEDIATION (SC-5 / LTVP-M-02): emitted when a COMPLETED
    ///         liquidation stamps `lastLiquidationTimestampForAsset` for every
    ///         denom the position held, arming the LtvDisco unstake lockout.
    event AssetLiquidationStamped(uint256 indexed positionId, uint256 timestamp);
    event LiqQueueWalk(uint256 indexed positionId, bytes32 indexed asset, uint256 amountSold, uint256 amountReceived);
    /// @notice REMEDIATION (Stream 4 / DV-3): emitted once per successful
    ///         venue recall (balance-delta > 0). `recalled` is the
    ///         measured (NOT venue-reported) amount.
    event VenueRecalled(uint256 indexed positionId, address indexed venue, uint256 recalled);
    /// @notice REMEDIATION (Stream 4 / DV-2): emitted from the engine side
    ///         (paired with `Cdp.VenueLiquidationFailed`) so off-chain
    ///         monitoring can attribute the failure to the engine call.
    event VenueRecallSkipped(uint256 indexed positionId, address indexed venue, bytes32 reason);
    /// @notice REMEDIATION (Stream 4 / DV-3): emitted on `setCdtToken`.
    event CdtTokenUpdated(address indexed previous, address indexed current);
    event SellWallAbsorbed(uint256 indexed positionId, uint256 additionalRepaid);
    event ResidualBadDebtRouted(uint256 indexed positionId, bytes32 asset, uint256 amount);
    event MBRNSaleStarted(uint256 indexed positionId, bytes32 asset, uint256 amount);
    event StatsAppended(uint256 indexed positionId, address indexed owner, LiquidationOutcome outcome, uint256 debtRepaid);
    event FeeCapHit(uint256 indexed positionId, uint256 requestedCallerRate, uint256 cappedCallerRate);
    event CallerFeePaid(uint256 indexed positionId, address indexed caller, bytes32 indexed asset, uint256 amount);
    event ProtocolFeePaid(uint256 indexed positionId, address indexed recipient, bytes32 indexed asset, uint256 amount);
    /// @notice A seizure transfer reported the asset issuer-frozen mid-cascade;
    ///         the asset was masked out of the remaining steps and reported
    ///         untouched in `remainingAmounts` (blacklist auction takes over).
    event FrozenAssetSkipped(uint256 indexed positionId, bytes32 indexed asset);

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    /// @param owner_           access-control owner (timelock proposer)
    /// @param governance_      access-control governance (immediate-action multisig)
    /// @param liqFee_          DECIMAL_FRACTIONAL; ≤ MAX_LIQ_FEE_LE (5e16 = 5%)
    /// @param liquidationDelay_   delay window seconds; > 0
    /// @param creditDenom_     CDT denom identifier; bytes32(0) means "use default" (qnt:706 fallback "cdt")
    constructor(
        address owner_,
        address governance_,
        uint256 liqFee_,
        uint256 liquidationDelay_,
        bytes32 creditDenom_
    ) {
        _initAccessControl(owner_, governance_);
        if (liqFee_ > MAX_LIQ_FEE_LE) revert LiqFeeAboveCap(liqFee_, MAX_LIQ_FEE_LE);
        if (liquidationDelay_ == 0) revert LiquidationDelayZero();
        // PROPOSAL D14: new upper bound so the packed uint64 cannot truncate.
        if (liquidationDelay_ > type(uint64).max) {
            revert ConfigValueAboveCap(liquidationDelay_, type(uint64).max);
        }
        _liqFee = uint96(liqFee_); // cap-checked above; MAX_LIQ_FEE_LE << 2^96
        _liquidationDelay = uint64(liquidationDelay_); // cap-checked above
        creditDenom = creditDenom_;
        // F1 deploy defaults — applied at instantiation so the deployer need not
        // call the setters. Governance can still change them later via
        // `setResidualDustValue` / `setLiqDebtMinimum`. Keep `liqDebtMinimum` in
        // step with the CDP's `debtMinimum` (see MembraneDeploymentDefaults).
        //
        // PROPOSAL D14 (fixup, P1 refuter): the constructor is the SECOND write
        // path into these packed `uint96` fields, so it carries the same
        // `ConfigValueAboveCap` bound the setters do. Today both constants are
        // code-fixed and far below `type(uint96).max` (1e18 and 100e18 against
        // 7.9e28), so solc folds these two comparisons away and they cost
        // nothing; if a future edit to `DeploymentDefaults` ever raised one past
        // the bound, the constructor reverts instead of silently truncating the
        // deployed default. Without this the setters were guarded and the
        // constructor was not.
        if (MembraneDeploymentDefaults.RESIDUAL_DUST_VALUE > type(uint96).max) {
            revert ConfigValueAboveCap(MembraneDeploymentDefaults.RESIDUAL_DUST_VALUE, type(uint96).max);
        }
        if (MembraneDeploymentDefaults.DEBT_MINIMUM > type(uint96).max) {
            revert ConfigValueAboveCap(MembraneDeploymentDefaults.DEBT_MINIMUM, type(uint96).max);
        }
        _residualDustValue = uint96(MembraneDeploymentDefaults.RESIDUAL_DUST_VALUE); // cap-checked above
        _liqDebtMinimum = uint96(MembraneDeploymentDefaults.DEBT_MINIMUM); // cap-checked above
    }

    /// @notice Engine mirror of the CDP `debt_minimum` config, in credit-VALUE
    ///         units (DECIMAL_FRACTIONAL-scaled), used by `_getRepayQuantities`
    ///         to floor the partial-liquidation repay target (Rust
    ///         `cdp/src/liquidations.rs:485-499`). When 0 the floor branch is a
    ///         no-op and the engine repays exactly the computed partial amount.
    ///         Set via `setLiqDebtMinimum` to match `Cdp.debtMinimum`.
    /// @dev    PROPOSAL D14: ABI-identical stand-in for the auto-getter that
    ///         `uint256 public liqDebtMinimum` generated — same name, same
    ///         `uint256` return, same `view` mutability.
    function liqDebtMinimum() external view returns (uint256) {
        return _liqDebtMinimum;
    }

    /// @notice F1 residual-collateral dust threshold (credit-VALUE units). After
    ///         the cascade, if the position's REMAINING collateral value is at or
    ///         below this, the position is treated as fully liquidated: it closes
    ///         and any still-uncovered debt becomes bad debt. 0 = exact
    ///         ("exhausted" only when literally nothing remains).
    /// @dev    PROPOSAL D14: ABI-identical stand-in for the auto-getter.
    function residualDustValue() external view returns (uint256) {
        return _residualDustValue;
    }

    /// @notice qnt:56 liquidation_delay.
    /// @dev    PROPOSAL D14: ABI-identical stand-in for the auto-getter.
    function liquidationDelay() external view returns (uint256) {
        return _liquidationDelay;
    }

    /// @notice qnt:54 liq_fee.
    /// @dev    ABI-identical stand-in for the auto-getter that
    ///         `uint256 public liqFee` used to generate (same name, same
    ///         `uint256` return, same `view` mutability). The backing store is
    ///         the packed `_liqFee` — see its declaration for why the narrowing
    ///         accepts exactly the same inputs as before.
    function armerFeeShare() external view returns (uint256) {
        return _armerFeeShare;
    }

    /// @notice PROPOSAL G4b: the hard cap on `le.armer_fee_share`. 100% of the
    ///         CALLER fee — never of the protocol fee, and never of the
    ///         borrower's total penalty, both of which are untouched by the
    ///         split. At 10_000 the armer takes the whole caller fee and the
    ///         closer takes none.
    uint256 public constant MAX_ARMER_FEE_SHARE_BPS = 10_000;

    function liqFee() external view returns (uint256) {
        return _liqFee;
    }

    // -----------------------------------------------------------------
    // Owner-only setters for cross-organ wiring
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. The legacy `setLiqQueue` / `setDebtAuction`
    ///         / `setBadDebtSink` / `setTransmuterAssign` / `setPositionView`
    ///         / `setFeeExtractor` / `setProtocolFeeRecipient` setters were
    ///         deleted.
    /// @dev    Args alphabetical. All OPTIONAL — LE supports many partial
    ///         test graphs. NOTE: `setCollateralToken` (per-asset onboarding)
    ///         stays as a separate owner setter.
    function initialize(
        address badDebtSink_,
        address debtAuction_,
        address feeExtractor_,
        address liqQueue_,
        address positionView_,
        address protocolFeeRecipient_,
        address transmuterAssign_
    ) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();

        address prevLq = address(liqQueue);
        liqQueue = ILiqQueueLiquidate(liqQueue_);
        emit LiqQueueUpdated(prevLq, liqQueue_);

        address prevDa = address(debtAuction);
        debtAuction = IDebtAuctionStarter(debtAuction_);
        emit DebtAuctionUpdated(prevDa, debtAuction_);

        address prevSink = address(badDebtSink);
        badDebtSink = ICdpBadDebtSink(badDebtSink_);
        emit BadDebtSinkUpdated(prevSink, badDebtSink_);

        address prevTm = address(transmuterAssign);
        transmuterAssign = ITransmuterAssignBadDebt(transmuterAssign_);
        emit TransmuterAssignUpdated(prevTm, transmuterAssign_);

        address prevView = address(positionView);
        positionView = ILiquidationPositionView(positionView_);
        emit PositionViewUpdated(prevView, positionView_);

        address prevExt = address(feeExtractor);
        feeExtractor = ICollateralFeeExtractor(feeExtractor_);
        emit FeeExtractorUpdated(prevExt, feeExtractor_);

        address prevRecipient = protocolFeeRecipient;
        protocolFeeRecipient = protocolFeeRecipient_;
        emit ProtocolFeeRecipientUpdated(prevRecipient, protocolFeeRecipient_);

        _initialized = true;
        emit Initialized(msg.sender);
    }

    /// @notice REMEDIATION (LE-D-01): register the ERC20 backing a
    ///         collateral denom so transfer-side calls can resolve the
    ///         concrete token. Per-asset onboarding — NOT folded into
    ///         `initialize`.
    /// @dev AUTH: owner OR the wired LtvDisco identity (autonomous STEP BA-7,
    ///      AAW-R3). CREATE-ONCE: an asset's ERC20 is wired exactly once.
    function setCollateralToken(bytes32 asset, IERC20 token) external {
        if (msg.sender != owner && msg.sender != ltvDiscoContract) revert NotOwner();
        if (address(collateralToken[asset]) != address(0)) revert CollateralTokenAlreadyWired(asset);
        collateralToken[asset] = token;
        emit CollateralTokenUpdated(asset, address(0), address(token));
    }

    /// @notice Wire the LtvDisco identity authorised to `setCollateralToken`
    ///         during autonomous onboarding. Owner-only, launch-window only
    ///         (dies at renounce). AAW-R3.
    function setLtvDiscoContract(address ltvDisco_) external onlyOwner {
        emit LtvDiscoContractUpdated(ltvDiscoContract, ltvDisco_);
        ltvDiscoContract = ltvDisco_;
    }

    /// @notice REMEDIATION (Stream 4 / DV-3): register the CDT ERC20 the
    ///         engine uses for balance-delta accounting in
    ///         `_step1_5_venueRecall`. Per-asset onboarding (NOT folded
    ///         into `initialize`). Setting to `address(0)` disables the
    ///         venue-recall step.
    function setCdtToken(IERC20 token) external onlyOwner {
        address prev = address(cdtToken);
        cdtToken = token;
        emit CdtTokenUpdated(prev, address(token));
    }

    /// @notice Set the engine's mirror of CDP `debt_minimum` (credit-VALUE units)
    ///         used to floor the partial-liquidation repay target. Keep in sync
    ///         with `Cdp.debtMinimum`. 0 disables the floor (repay exact partial).
    /// @dev    Owner-only config; non-timelocked like the other per-asset wiring
    ///         setters. Part of partial-liquidation parity (F1).
    /// @dev    PROPOSAL D14: NEW upper bound at `type(uint96).max` (~7.9e28, i.e.
    ///         ~79 billion at 18 dp). Before D14 this setter accepted any
    ///         `uint256`; it now reverts `ConfigValueAboveCap` above the bound
    ///         so the packed `uint96` store cannot silently truncate.
    function setLiqDebtMinimum(uint256 value) external onlyOwner {
        if (value > type(uint96).max) revert ConfigValueAboveCap(value, type(uint96).max);
        uint256 prev = _liqDebtMinimum;
        _liqDebtMinimum = uint96(value); // cap-checked above
        emit LiqDebtMinimumUpdated(prev, value);
    }

    /// @notice PORT-ONLY (owner-ruled 2026-08-14) — opt this caller's position
    ///         in/out of instant liquidation ("how everyone else liquidates":
    ///         no 8h timer, no threshold window; liquidatable the moment
    ///         `currentLtv > avgMaxLtv`, same auction fee referenced to that
    ///         line). Self-keyed: the flag is stored under
    ///         `_timerKey(msg.sender, positionId)`, so it can only ever apply
    ///         to positions owned by the caller.
    /// @dev    Mode changes are refused while the position is at risk —
    ///         an armed timer or `currentLtv > avgMaxLtv` — so a borrower
    ///         cannot buy a free 8h window by flipping delayed mid-distress,
    ///         and cannot be sniped into instant eligibility mid-window.
    function setInstantLiquidationMode(uint256 positionId, bool instant) external {
        bytes32 key = _timerKey(msg.sender, positionId);
        if (_timers[key].active) revert ModeChangeWhileAtRisk();
        ILiquidationPositionView v = positionView;
        if (address(v) != address(0)) {
            (,,,, uint256 avgMaxLtv,,, uint256 currentLtv,) =
                v.positionCollateral(positionId, msg.sender);
            if (currentLtv > avgMaxLtv) revert ModeChangeWhileAtRisk();
        }
        _instantMode[key] = instant;
        emit InstantLiquidationModeSet(positionId, msg.sender, instant);
    }

    /// @notice Read a position's liquidation mode (true = instant, no delay).
    function instantLiquidationMode(address owner, uint256 positionId) external view returns (bool) {
        return _instantMode[_timerKey(owner, positionId)];
    }

    /// @notice Whether a delay timer is currently armed for (owner, position).
    /// @dev    PORT-ONLY (SavedByDelay reachability): consumed by the CDP's
    ///         solvency gate so a RECOVERED position's liquidate call can be
    ///         forwarded here — the SavedByDelay branch then clears the stale
    ///         timer instead of it silently consuming the next episode's
    ///         delay window (Rust strands the timer identically; divergence
    ///         ruled in the 2026-08-14 session, see KNOWN-BY-DESIGN).
    function hasArmedTimer(address owner, uint256 positionId) external view returns (bool) {
        return _timers[_timerKey(owner, positionId)].active;
    }

    /// @notice PORT-ONLY — SavedByDelay bookkeeping for a RECOVERED position:
    ///         requires an armed timer and `currentLtv <= avgMaxLtv`, then
    ///         clears the timer and records the SavedByDelay stat. No accrual,
    ///         no venue recall, no cascade — deliberately side-effect-minimal
    ///         so it is safe to expose permissionlessly (clearing a stale
    ///         timer only ever helps the borrower: it restores the fresh 8h
    ///         window on the next band entry).
    function clearRecoveredTimer(uint256 positionId, address owner_) external {
        bytes32 key = _timerKey(owner_, positionId);
        LiquidationTimer storage t = _timers[key];
        if (!t.active) revert TimerNotArmed();
        ILiquidationPositionView v = positionView;
        if (address(v) != address(0)) {
            (,,,, uint256 avgMaxLtv,,, uint256 currentLtv,) = v.positionCollateral(positionId, owner_);
            if (currentLtv > avgMaxLtv) revert PositionNotRecovered();
        }
        uint64 startWas = t.startTime;
        delete _timers[key];
        _appendStat(
            LiquidationEvent({
                blockTime: uint64(block.timestamp),
                positionId: positionId,
                positionOwner: owner_,
                outcome: LiquidationOutcome.SavedByDelay,
                debtRepaid: 0,
                timerStartedAt: startWas
            })
        );
        emit LiquidationSavedByDelay(positionId, owner_);
        emit LiquidationTimerCleared(positionId, owner_);
    }

    /// @notice Gas stipend in credit-VALUE units: linear in `block.basefee`,
    ///         `STIPEND_REF_VALUE` at `STIPEND_REF_BASEFEE`. 0 at basefee 0.
    function _gasStipendValue() internal view returns (uint256) {
        return STIPEND_REF_VALUE * block.basefee / STIPEND_REF_BASEFEE;
    }

    /// @notice Set the residual-collateral dust threshold (credit-VALUE units)
    ///         used to decide, post-cascade, whether a position is fully
    ///         liquidated. 0 = exact.
    /// @dev    PROPOSAL D14: NEW upper bound at `type(uint96).max`, same
    ///         reasoning as `setLiqDebtMinimum`.
    function setResidualDustValue(uint256 value) external onlyOwner {
        if (value > type(uint96).max) revert ConfigValueAboveCap(value, type(uint96).max);
        uint256 prev = _residualDustValue;
        _residualDustValue = uint96(value); // cap-checked above
        emit ResidualDustValueUpdated(prev, value);
    }

    // -----------------------------------------------------------------
    // Timelocked config — `_applyConfigChange`
    // -----------------------------------------------------------------

    /// @inheritdoc MembraneAccessControl
    /// @dev Three timelocked fields:
    ///      - `le.liq_fee`            (uint256, ≤ 5e16)
    ///      - `le.liquidation_delay`  (uint256, > 0)
    ///      - `le.armer_fee_share`    (uint256, ≤ 10_000 bps)  [PROPOSAL G4b]
    ///      - `le.credit_denom`       (bytes32)
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("le.liq_fee")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MAX_LIQ_FEE_LE) revert LiqFeeAboveCap(v, MAX_LIQ_FEE_LE);
            uint256 prev = _liqFee;
            _liqFee = uint96(v); // cap-checked above; MAX_LIQ_FEE_LE << 2^96
            emit LiqFeeUpdated(prev, v);
        } else if (fieldId == bytes32("le.liquidation_delay")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v == 0) revert LiquidationDelayZero();
            // PROPOSAL D14: new upper bound so the packed uint64 cannot truncate.
            if (v > type(uint64).max) revert ConfigValueAboveCap(v, type(uint64).max);
            uint256 prev = _liquidationDelay;
            _liquidationDelay = uint64(v); // cap-checked above
            emit LiquidationDelayUpdated(prev, v);
        } else if (fieldId == bytes32("le.armer_fee_share")) {
            // PROPOSAL G4b. Bps of the CALLER fee handed to the timer's armer
            // on the DelayExpired / BrokeWindow paths. CAPITAL_LOSS_SURFACE row
            // A-LE-G4b: the cap is what bounds it, and what it bounds is a
            // SPLIT of a fee that is already charged — the borrower pays the
            // same total at every value of this field.
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MAX_ARMER_FEE_SHARE_BPS) revert ConfigValueAboveCap(v, MAX_ARMER_FEE_SHARE_BPS);
            uint256 prev = _armerFeeShare;
            _armerFeeShare = uint16(v); // cap-checked above; 10_000 << 2^16
            emit ArmerFeeShareUpdated(prev, v);
        } else if (fieldId == bytes32("le.credit_denom")) {
            bytes32 v = abi.decode(newValue, (bytes32));
            bytes32 prev = creditDenom;
            creditDenom = v;
            emit CreditDenomUpdated(prev, v);
        } else {
            revert UnknownConfigField(fieldId);
        }
    }

    // -----------------------------------------------------------------
    // Public read helpers
    // -----------------------------------------------------------------

    /// @notice Returns true iff a delay-window timer is active for the
    ///         given position. Mirrors qnt:134 `timer_active`.
    function isTimerActive(uint256 positionId, address owner_) external view returns (bool) {
        LiquidationTimer memory t = _timers[_timerKey(owner_, positionId)];
        if (!t.active) return false;
        return block.timestamp < uint256(t.startTime) + _liquidationDelay;
    }

    // PROPOSAL D1 (gas): `statsLength()` and `statAt(uint256)` are GONE with
    // the ring buffer they read. Liquidation history is the `StatsAppended`
    // log stream, which carries `positionId`, `owner`, `outcome` and
    // `debtRepaid` — the record's `blockTime` and `timerStartedAt` are no
    // longer observable (the log's own block timestamp replaces the former).

    /// @notice Public view of the chosen `apply_fee_cap` (qnt:140-151)
    ///         result for unit testing.
    function applyFeeCap(uint256 callerFee, uint256 protocolFee, uint256 repayValue, uint256 collateralValue)
        external
        pure
        returns (uint256, uint256)
    {
        return _applyFeeCap(callerFee, protocolFee, repayValue, collateralValue);
    }

    /// @notice Public view of the qnt:129 `immediate_threshold` helper.
    function immediateThreshold(uint256 avgMaxLtv, uint256 avgMaxThresholdToDelay) external pure returns (uint256) {
        return _immediateThreshold(avgMaxLtv, avgMaxThresholdToDelay);
    }

    // -----------------------------------------------------------------
    // External entrypoint — `ILiquidationEngine`
    // -----------------------------------------------------------------

    /// @inheritdoc ILiquidationEngine
    /// @notice qnt:423-453 Liquidate(sender, position_id, position_owner).
    ///         Drives the 9-step chain synchronously.
    /// @dev    REMEDIATION (Finding #4 / LE-D-14): `nonReentrant` added.
    ///         The downstream `liqQueue.liquidate` may invoke hook-enabled
    ///         collateral via `_step3_lqQueueTransfer`; without the guard
    ///         a re-entry could double-route bad debt.
    function liquidate(uint256 positionId, address owner_) external override nonReentrant {
        _runLiquidation(positionId, owner_, msg.sender);
    }

    /// @notice Min-2 fix: liquidate routing the caller fee to `caller_`. The CDP
    ///         forwards the REAL liquidator here so the keeper fee reaches them
    ///         instead of the CDP (which is `msg.sender` when CDP calls the
    ///         engine). Permissionless like the 2-arg form; `caller_` only sets
    ///         the caller-fee recipient.
    function liquidate(uint256 positionId, address owner_, address caller_)
        external
        override
        nonReentrant
    {
        _runLiquidation(positionId, owner_, caller_);
    }

    function _runLiquidation(uint256 positionId, address owner_, address caller_) internal {
        if (owner_ == address(0)) revert ZeroAddress();
        emit LiquidationStarted(positionId, owner_, caller_);

        // F1: invalidate any prior stashed result up front. Only a completed
        // cascade re-validates it; early-exit paths leave it invalid so CDP
        // does not mis-settle on a timer-only call. In a batch this also clears
        // the PREVIOUS position's result from transient storage, so a cascade
        // that reverts to an early exit can never leave a stale `valid`.
        _lrValid = false;

        // Build the propagation; threads through every step in memory.
        LiquidationPropagation memory p;
        p.positionId = positionId;
        p.positionOwner = owner_;
        p.caller = caller_;
        p.outcome = LiquidationOutcome.Pending;

        // Step 1 → Step 1.5 → Step 2 → (early-exit on timer-only path) Step 9 → 3 → 4 → 5 → 6 → 7 → 8.
        // REMEDIATION (Stream 4 / DV-3): Step 1.5 — recall CDT from any
        // registered deployment venues BEFORE assessing collateral. A
        // successful recall reduces position debt via balance-delta, which
        // may either fully cover the position (no further cascade needed)
        // or shrink the seizure to the residual.
        p = _step1_debtAccrue(p);
        p = _step1_5_venueRecall(p);

        bool earlyExit;
        (p, earlyExit) = _step2_collateralAssess(p);
        if (earlyExit) {
            // qnt:539-541 timer-only path clears propagation & ends the chain.
            // Step 8's no-op still fires for parity with the Rust spec
            // (reply_on_error: even errored chain-tails run BadDebtCheck).
            // Stash an EXPLICIT timer-only result (valid + timerOnly, nothing
            // seized) so the CDP recognises "position untouched" instead of
            // hitting its legacy full-close fallback. Deliberately does NOT
            // stamp `lastLiquidationTimestampForAsset` (see SC-5 note in
            // `_stashLiquidationResult`: timer-only stamping is grief-able).
            _lrPositionId = p.positionId;
            _lrOwner = p.positionOwner;
            _lrDebtRepaid = 0;
            _lrFullyLiquidated = false;
            _lrTimerOnly = true;
            _lrValid = true;
            // 1:1 with the two `delete`s this replaced: the reader only walks
            // `i < _lrRemLen`, so zeroing the length hides any elements an
            // earlier liquidation in this same transaction left behind.
            _lrRemLen = 0;
            _step8_badDebtCheck(p);
            return;
        }

        p = _step9_feeTransfer(p);
        p = _step3_lqQueueTransfer(p);
        p = _step4_lqQueue(p);
        p = _step5_sellWall(p);
        p = _step6_debtUpdate(p);
        p = _step7_claimUpdate(p);
        _step8_badDebtCheck(p);

        // F1: stash the settlement result for the calling CDP to read.
        _stashLiquidationResult(p);
    }

    /// @notice F1 — record the post-cascade outcome for CDP settlement. Builds
    ///         the REMAINING per-asset collateral (what `collateralAmounts` was
    ///         debited down to), the actual debt repaid, and whether the
    ///         position is fully liquidated (collateral exhausted).
    function _stashLiquidationResult(LiquidationPropagation memory p) internal {
        _lrPositionId = p.positionId;
        _lrOwner = p.positionOwner;
        _lrDebtRepaid = p.totalRepaid;
        _lrFullyLiquidated = _collateralValueTotal(p) <= _residualDustValue;
        _lrTimerOnly = false;
        _lrValid = true;

        // [STEP 0: SC-5 — stamp the per-denom liquidation clock for LTVP-M-02.]
        // WHY HERE: `_stashLiquidationResult` is called from exactly ONE place —
        // the tail of `_runLiquidation`, after Steps 9→3→4→5→6→7→8 have all run.
        // Both non-liquidating lanes short-circuit in `_step2_collateralAssess`
        // and `return` before ever reaching here:
        //   - `LiquidationOutcome.TimerStarted` (timer-only, qnt:539-541) —
        //     arms the delay window, seizes nothing.
        //   - `LiquidationOutcome.SavedByDelay` (LE-D-05) — the position
        //     recovered to solvency, timer cleared, seizes nothing.
        // Stamping on either of those would be grief-able: anyone could poke
        // `liquidate()` on a healthy position to arm a timer and thereby freeze
        // every Disco depositor in that denom for a full `unstakingPeriod`.
        // Reaching this line means fees were extracted and the LqQueue /
        // sell-wall cascade actually settled against `p.collateralAssets`, i.e.
        // collateral was genuinely seized — the exact event whose bad debt the
        // Disco lockout exists to make depositors absorb. It is deliberately
        // the same instant as `_lrValid = true`: "a real liquidation
        // happened this call" is precisely the lockout's trigger condition.
        // NOTE: iterate `p.collateralAssets` (the position's FULL original denom
        // set), not the surviving `remainingDenoms` below — a denom drained to
        // zero is the most-liquidated one and must lock out hardest.
        uint256 na = p.collateralAssets.length;
        for (uint256 i = 0; i < na; i++) {
            lastLiquidationTimestampForAsset[p.collateralAssets[i]] = block.timestamp;
        }
        emit AssetLiquidationStamped(p.positionId, block.timestamp);
        // [/STEP 0]

        // Rebuild the two remaining-collateral arrays. The old code did
        // `delete` + `push`; the transient form writes the elements and then
        // publishes the new length, which is indistinguishable to every reader
        // (the only reader walks `i < _lrRemLen`, and nothing external can run
        // between the element writes and the length write — this function makes
        // no external call after `_collateralValueTotal`, and `liquidate` is
        // `nonReentrant`). A shorter result therefore hides the tail an earlier
        // liquidation in the same transaction left, exactly as `delete` did.
        uint256 n = p.collateralAssets.length;
        uint256 m = 0;
        for (uint256 i = 0; i < n; i++) {
            if (p.collateralAmounts[i] > 0) {
                _lrSet(_LR_DENOM_BASE, m, uint256(p.collateralAssets[i]));
                _lrSet(_LR_AMOUNT_BASE, m, p.collateralAmounts[i]);
                unchecked { ++m; }
            }
        }
        _lrRemLen = m;
    }

    /// @notice F1 — the most recent liquidation's settlement result, read by CDP
    ///         after `liquidate()` returns. `timerOnly` marks the delay-band
    ///         lanes (TimerStarted / SavedByDelay): the position is untouched
    ///         and the CDP must not settle OR fall back to a full close.
    /// @dev    Legacy 7-tuple consumers abi-decode-fail on the widened tuple
    ///         and land in the CDP's `catch` → legacy fallback, which is the
    ///         designed compatibility lane for legacy/mock engines.
    /// @dev    PROPOSAL D3 (gas): backed by TRANSIENT storage. Signature and
    ///         in-transaction values are unchanged; called in a LATER
    ///         transaction it returns the empty tuple (`valid == false`) rather
    ///         than the previous liquidation's record.
    function lastLiquidationResult()
        external
        view
        returns (
            uint256 positionId,
            address owner_,
            uint256 debtRepaid,
            bool fullyLiquidated,
            bool valid,
            bool timerOnly,
            bytes32[] memory remainingDenoms,
            uint256[] memory remainingAmounts
        )
    {
        uint256 n = _lrRemLen;
        remainingDenoms = new bytes32[](n);
        remainingAmounts = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            remainingDenoms[i] = bytes32(_lrGet(_LR_DENOM_BASE, i));
            remainingAmounts[i] = _lrGet(_LR_AMOUNT_BASE, i);
        }
        return (
            _lrPositionId,
            _lrOwner,
            _lrDebtRepaid,
            _lrFullyLiquidated,
            _lrValid,
            _lrTimerOnly,
            remainingDenoms,
            remainingAmounts
        );
    }

    /// @notice SC-5 / LTVP-M-02 — unix timestamp of the most recent COMPLETED
    ///         liquidation that touched `asset`. 0 ⇒ never liquidated.
    /// @dev    Satisfies `ILiquidationEngineLastLiq`
    ///         (contracts/interfaces/IPhaseD.sol:290) EXACTLY, so the
    ///         `try` in `LtvDisco.completeUnstake` (contracts/LtvDisco.sol:977)
    ///         resolves instead of falling through its fail-open `catch`.
    ///         Rust parity: `membrane-core/contracts/ltv_disco/src/execute.rs:751-762`.
    /// @param  asset collateral denom (bytes32).
    function getLastLiquidationTimestampForAsset(bytes32 asset) external view returns (uint256) {
        return lastLiquidationTimestampForAsset[asset];
    }

    // =================================================================
    // Step 1 (qnt:456-476) — DebtAccrue
    // Reply ID:  DEBT_ACCRUE_REPLY (Rust reply.rs:74)
    // Next step: triggers Step 2 (CollateralAssess) unconditionally.
    // Role:      MUTATING accrual + read of position debt totals.
    // Notes:     Rust `Debt.AccrueAndReturnDebt` MUTATES pending_revenue
    //            and last_accrued; non-view interface required.
    // =================================================================

    /// @dev Pulls position-level debt + price totals from the position view.
    ///      When `positionView == address(0)` the values stay zero and the
    ///      chain still completes (used by unit tests for shape coverage).
    /// @dev REMEDIATION (LE-D-04): non-view; calls
    ///      `accrueAndReadDebt`. The CDP/Debt cluster should route this
    ///      through `Debt.accrueInterest(elapsed)` internally.
    function _step1_debtAccrue(LiquidationPropagation memory p) internal returns (LiquidationPropagation memory) {
        // [STEP 1: bind the wired position view; bail out gracefully when
        //          unset so unit tests can still drive the chain.]
        ILiquidationPositionView v = positionView;
        if (address(v) == address(0)) return p;
        // [/STEP 1]

        // [STEP 2: call the MUTATING accrual path. This may revert if the
        //          CDP rejects the position (e.g., closed). PORT NOTE:
        //          Rust submits this as a SubMsg; we collapse the round-trip.]
        (uint256 td, uint256 cp, uint256 vra, uint256 vc) = v.accrueAndReadDebt(p.positionId, p.positionOwner);
        // [/STEP 2]

        // [STEP 3: validate creditPrice is non-zero when totalDebt > 0
        //          (Finding #8 / LE-D-10).]
        if (td > 0 && cp == 0) revert CreditPriceZero();
        // [/STEP 3]

        p.totalDebt = td;
        p.creditPrice = cp;
        p.venueRecallAmount = vra;
        p.venueCount = vc;
        // Default the liquidation target to the full debt. Step 2 narrows it to
        // the partial `_getRepayQuantities` amount when partialLiquidationEnabled.
        // Set here (before step 1.5 venue recall) so every pre-step-2 stop has a
        // valid for the pre-step-2 venue-recall stop; step 2 narrows it to the
        // partial `_getRepayQuantities` amount once the collateral snapshot is in.
        p.repayTarget = td;
        return p;
    }

    // =================================================================
    // Step 1.5 (Stream 4 — REMEDIATION DV-3..DV-7) — VenueRecall
    // Rust ref: contracts/cdp/src/liquidations.rs:600-689
    // Next step: Step 2 (CollateralAssess) regardless of recall outcome.
    // Role:      Walk position.deployedTo[] and recall CDT from each
    //            non-banned venue using BALANCE-DELTA accounting. A
    //            successful recall reduces position debt (via
    //            applyVenueRecall) and shrinks the seizure that Step 2+
    //            will compute. A failed venue is GLOBAL-BANNED so it
    //            cannot burn cascade gas on subsequent liquidations
    //            within the ban window.
    // =================================================================

    /// @notice Stream-4 venue recall pass.
    /// @dev    REMEDIATION (Stream 4 / DV-3, DV-4, DV-5, DV-6, DV-7):
    ///         - Skips when `positionView` is unwired (test mode).
    ///         - Skips when `cdtToken` is unwired — balance-delta is
    ///           impossible without it. The whole step degrades
    ///           gracefully: collateral seizure still runs in Step 2+.
    ///         - Skips a venue when its `globalVenueBannedUntil > now`.
    ///         - Reserves `VENUE_VIEW_GAS_LIMIT + VENUE_LIQ_MIN_RESERVE_GAS`
    ///           before the view call and `VENUE_CALL_GAS_LIMIT +
    ///           VENUE_LIQ_MIN_RESERVE_GAS` before the external call.
    ///           When `gasleft()` is below either threshold, breaks out
    ///           of the loop — the rest of the cascade is then guaranteed
    ///           to have its full gas envelope.
    ///         - Wraps both calls in `try` with explicit gas budgets so
    ///           a malicious venue cannot consume more than 150k / 500k
    ///           respectively.
    ///         - `retrievableCdt() == 0` returns are LEGITIMATE (venue is
    ///           empty for this user); we skip without banning.
    ///         - Caps the sent amount at remaining debt
    ///           (`totalDebt - totalRepaid`) so we don't over-recall.
    ///         - Measures the actual CDT transfer via
    ///           `cdtToken.balanceOf(address(cdp))` deltas — NEVER trusts
    ///           the venue-reported `actuallyReturned`.
    ///         - Zero-delta = silent failure → ban.
    ///         - Both `applyVenueRecall` and `markVenueLiquidationFailed`
    ///           are gated by the CDP's `onlyEngine` modifier; we are
    ///           inside the LE's reentrancy-guarded frame.
    function _step1_5_venueRecall(LiquidationPropagation memory p)
        internal
        returns (LiquidationPropagation memory)
    {
        // [STEP 1: graceful no-op when the wiring isn't fully set up.]
        ILiquidationPositionView pv = positionView;
        if (address(pv) == address(0)) return p;
        IERC20 cdt = cdtToken;
        if (address(cdt) == address(0)) return p;
        // Edge: zero-debt position has nothing to recall against.
        if (p.totalDebt == 0) return p;
        if (p.totalRepaid >= p.repayTarget) return p;
        // [/STEP 1]

        // [PROPOSAL N4 (gas, NEUTRAL): the step-1 accrual read already walked
        //  the position's `deployedTo` array to produce `venueRecallAmount`,
        //  and now hands back its LENGTH. When it is 0 the `getDeployedTo`
        //  call below can only return an empty array, and the very next line
        //  (`venues.length == 0`) would `return p` having done nothing — no
        //  storage write, no event, no revert. Gating on the length here is
        //  therefore observationally identical and removes one external CALL
        //  frame (~2.9k) from every liquidation of a position with no venues.
        //
        //  NOTE the gate is on the venue COUNT, never on `venueRecallAmount`:
        //  a position CAN have venues that all report 0 retrievable, and the
        //  loop below still has observable work to do for them — it BANS a
        //  venue whose `retrievableCdt` reverts (`markVenueLiquidationFailed`,
        //  a CDP storage write) and emits `VenueRecallSkipped` for a banned or
        //  out-of-gas one. Gating on the amount would silently drop all of
        //  that, so it is NOT neutral.]
        if (p.venueCount == 0) return p;

        // [STEP 2: enumerate the position's deployed-to list once.]
        ICdpDeploymentVenueView cdp = ICdpDeploymentVenueView(address(pv));
        ICdpDeploymentVenueView.DeploymentVenue[] memory venues;
        try cdp.getDeployedTo(p.positionId) returns (ICdpDeploymentVenueView.DeploymentVenue[] memory list) {
            venues = list;
        } catch {
            // Position view does not implement the venue surface — skip.
            return p;
        }
        if (venues.length == 0) return p;
        // [/STEP 2]

        address cdpAddr = address(cdp);
        address owner = p.positionOwner;

        // [STEP 3: walk venues with per-call gas + ban filtering.]
        for (uint256 i = 0; i < venues.length; ++i) {
            address venue = venues[i].venue;

            // [STEP 3a: skip globally-banned venues. Reads the live CDP
            //          mapping so a venue banned mid-loop (impossible
            //          today; defensive) still gets skipped.]
            try cdp.globalVenueBannedUntil(venue) returns (uint64 bannedUntil) {
                if (bannedUntil > block.timestamp) {
                    emit VenueRecallSkipped(p.positionId, venue, "banned");
                    continue;
                }
            } catch {
                // View failure → skip without banning (CDP-side problem,
                // not venue-side).
                continue;
            }

            // [STEP 3b: gas reserve check before the view call.]
            if (gasleft() < VENUE_VIEW_GAS_LIMIT + VENUE_LIQ_MIN_RESERVE_GAS) {
                emit VenueRecallSkipped(p.positionId, venue, "no_gas_view");
                break;
            }

            // [STEP 4: gas-metered retrievableCdt query. A revert /
            //          out-of-gas marks the venue failed + bans it.]
            uint256 retrievable;
            try IDeployableVenue(venue).retrievableCdt{gas: VENUE_VIEW_GAS_LIMIT}(owner) returns (uint256 r) {
                retrievable = r;
            } catch {
                cdp.markVenueLiquidationFailed(p.positionId, venue);
                emit VenueRecallSkipped(p.positionId, venue, "view_revert");
                continue;
            }
            if (retrievable == 0) {
                // Legitimate empty venue — skip without banning.
                continue;
            }
            // [/STEP 4]

            // [STEP 5: cap the sent amount at remaining debt.]
            uint256 outstanding = p.repayTarget - p.totalRepaid;
            uint256 sendAmount = retrievable > outstanding ? outstanding : retrievable;
            if (sendAmount == 0) break;
            // [/STEP 5]

            // [STEP 6: gas reserve check before the external call.]
            if (gasleft() < VENUE_CALL_GAS_LIMIT + VENUE_LIQ_MIN_RESERVE_GAS) {
                emit VenueRecallSkipped(p.positionId, venue, "no_gas_call");
                break;
            }
            // [/STEP 6]

            // [STEP 7: balance-delta accounting. NEVER trust the venue's
            //          return value.
            //
            //          NOTE: `repayUserDebt` runs with the LE as
            //          `msg.sender`, so a conforming venue transfers CDT
            //          to THIS contract. We measure OUR balance delta,
            //          then forward the recalled tokens to the CDP so its
            //          `applyVenueRecall` can burn them in lockstep with
            //          the `creditMinted` decrement.]
            uint256 preBalance = cdt.balanceOf(address(this));
            bool callOk;
            // The venue MAY revert; we catch and ban.
            try IDeployableVenue(venue).repayUserDebt{gas: VENUE_CALL_GAS_LIMIT}(owner, sendAmount) {
                callOk = true;
            } catch {
                cdp.markVenueLiquidationFailed(p.positionId, venue);
                emit VenueRecallSkipped(p.positionId, venue, "call_revert");
                continue;
            }
            if (!callOk) continue;

            uint256 postBalance = cdt.balanceOf(address(this));
            // Defensive: a malicious venue could deliver MORE than asked
            // (impossible in well-behaved flows). Use the floor.
            uint256 delta = postBalance > preBalance ? postBalance - preBalance : 0;
            if (delta == 0) {
                // Venue accepted the call but transferred nothing —
                // silent failure → ban.
                cdp.markVenueLiquidationFailed(p.positionId, venue);
                emit VenueRecallSkipped(p.positionId, venue, "zero_delta");
                continue;
            }

            // Cap delta at outstanding so applyVenueRecall never gets a
            // larger figure than the position's live debt. The CDP also
            // clamps internally; double-belt for clarity.
            uint256 applied = delta > outstanding ? outstanding : delta;

            // Forward the recalled CDT to the CDP so it can burn them
            // against the debt-side decrement inside `applyVenueRecall`.
            // We forward the FULL delta (could exceed `applied` if the
            // venue over-paid); the CDP clamps its burn at the lesser of
            // `toDrain` and its own balance. Excess CDT remains on the
            // CDP for admin sweep / re-routing.
            cdt.safeTransfer(cdpAddr, delta);

            cdp.applyVenueRecall(p.positionId, venue, applied);
            p.totalRepaid += applied;
            emit VenueRecalled(p.positionId, venue, applied);
            // [/STEP 7]

            // Short-circuit when the position is fully covered.
            if (p.totalRepaid >= p.repayTarget) break;
        }
        // [/STEP 3]

        return p;
    }

    // =================================================================
    // Step 2 (qnt:479-554) — CollateralAssess
    // Reply ID:  COLLATERAL_ASSESS_REPLY (Rust reply.rs:74)
    // Next step: Step 9 (FeeTransfer) on Immediate/BrokeWindow/DelayExpired,
    //            or short-circuit + Step 8 on TimerStarted / SavedByDelay.
    // Role:      classify outcome; open/close per-position timers.
    // Notes:     REMEDIATION (LE-D-05) adds the SavedByDelay branch.
    // =================================================================

    /// @dev Implements the timer logic + immediate / broke-window / delay-
    ///      expired / timer-started classification. Returns `earlyExit` =
    ///      true iff the chain must short-circuit (timer-only path,
    ///      qnt:539-541).
    function _step2_collateralAssess(LiquidationPropagation memory p)
        internal
        returns (LiquidationPropagation memory, bool)
    {
        // [STEP 1: load collateral snapshot.]
        ILiquidationPositionView v = positionView;
        bool anyAssetFrozen;
        if (address(v) != address(0)) {
            (
                p.collateralAssets,
                p.collateralAmounts,
                p.cAssetRatios,
                p.cAssetPrices,
                p.avgMaxLtv,
                p.avgMaxBorrowLtv,
                p.avgMaxThresholdToDelay,
                p.currentLtv,
                anyAssetFrozen
            ) = v.positionCollateral(p.positionId, p.positionOwner);
            p.frozenSkip = new bool[](p.collateralAssets.length);
        }
        if (anyAssetFrozen) revert AssetFrozen();
        // [/STEP 1]

        // [STEP 2: compute thresholds + timer state.]
        bytes32 key = _timerKey(p.positionOwner, p.positionId);
        // PORT-ONLY instant mode: no window, no timer — the threshold IS the
        // max LTV, and the position must already be past it to liquidate.
        p.instantMode = _instantMode[key];
        uint256 threshold = p.instantMode
            ? p.avgMaxLtv
            : _immediateThreshold(p.avgMaxLtv, p.avgMaxThresholdToDelay);
        bool aboveThreshold = p.currentLtv > threshold;

        LiquidationTimer storage t = _timers[key];
        bool hasTimer = t.active;
        // PORT-ONLY stale-timer amnesty (owner-ruled 2026-08-15): an expired
        // timer that nobody acted on for a FURTHER full delay period is
        // evidence the position recovered in between — solvent liquidate
        // calls revert and carry no fee, so no keeper observes the recovery.
        // Without this, a dead episode's clock re-classifies the NEXT band
        // entry as DelayExpired (instant seizure, no fresh window). Once
        // expired, an in-band position pays the auction fee, so a live
        // episode is acted on within [delay, 2*delay); past that, clear and
        // reclassify fresh (in-band -> TimerStarted restart; above the
        // window -> Immediate, so deep breaches gain no delay).
        if (hasTimer && block.timestamp >= uint256(t.startTime) + 2 * uint256(_liquidationDelay)) {
            delete _timers[key];
            emit LiquidationTimerCleared(p.positionId, p.positionOwner);
            hasTimer = false;
        }
        bool timerExpired = hasTimer && block.timestamp >= uint256(t.startTime) + _liquidationDelay;
        bool timerActive_ = hasTimer && block.timestamp < uint256(t.startTime) + _liquidationDelay;
        if (hasTimer) {
            p.timerStartedAt = t.startTime;
            p.timerStartedAtSet = true;
        }
        // [/STEP 2]

        // [STEP 3: SavedByDelay branch (LE-D-05).
        //          WHY: when a previously-armed timer's position has fallen
        //          back to solvency (currentLtv ≤ avgMaxLtv), Rust emits a
        //          `SavedByDelay` stat and clears the timer rather than
        //          re-arming. Solidity port adds the symmetric branch.
        //          Rust ref: reply.rs:228-266.]
        if (hasTimer && !aboveThreshold && p.currentLtv <= p.avgMaxLtv) {
            // Snapshot the timer-start before delete.
            uint64 startWas = t.startTime;
            delete _timers[key];
            _appendStat(
                LiquidationEvent({
                    blockTime: uint64(block.timestamp),
                    positionId: p.positionId,
                    positionOwner: p.positionOwner,
                    outcome: LiquidationOutcome.SavedByDelay,
                    debtRepaid: 0,
                    timerStartedAt: startWas
                })
            );
            emit LiquidationSavedByDelay(p.positionId, p.positionOwner);
            emit LiquidationTimerCleared(p.positionId, p.positionOwner);
            p.outcome = LiquidationOutcome.SavedByDelay;
            p.timerStartOnly = true; // reuse the short-circuit lane
            return (p, true);
        }
        // [/STEP 3]

        // [STEP 4: timer-active block. qnt:545: not(timer_is_active) or
        //          above_threshold or timer_is_expired.]
        if (timerActive_ && !aboveThreshold && !timerExpired) revert TimerActive();
        // [/STEP 4]

        // [STEP 5: outcome classification.]
        LiquidationOutcome outcome;
        if (aboveThreshold && hasTimer) {
            outcome = LiquidationOutcome.BrokeWindow;
        } else if (aboveThreshold) {
            outcome = LiquidationOutcome.Immediate;
        } else if (timerExpired) {
            outcome = LiquidationOutcome.DelayExpired;
        } else {
            outcome = LiquidationOutcome.TimerStarted;
        }
        // [/STEP 5]

        // PORT-ONLY instant mode: a solvent-side call must not arm a timer —
        // the mode's contract is "liquidatable at the line, never delayed".
        if (p.instantMode && outcome == LiquidationOutcome.TimerStarted) {
            revert InstantModeNotLiquidatable();
        }

        bool timerStartOnly = (outcome == LiquidationOutcome.TimerStarted);

        if (timerStartOnly) {
            // Open / refresh the delay-window timer for this position.
            _timers[key] = LiquidationTimer({
                active: true,
                startTime: uint64(block.timestamp),
                caller: p.caller
            });
            p.timerStartedAt = uint64(block.timestamp);
            p.timerStartedAtSet = true;
            emit LiquidationTimerStarted(p.positionId, p.positionOwner, uint64(block.timestamp));
        } else if (hasTimer) {
            // PROPOSAL G4b: the armer is READ HERE, one line before the delete
            // that destroys it. This is the only path on which `LiquidationTimer.caller`
            // was ever written and then reached a fee transfer; before G4b the
            // field was written on every arm and read NOWHERE.
            p.armer = t.caller;
            // Window broken / expired — clear the timer (qnt:512-513).
            delete _timers[key];
            emit LiquidationTimerCleared(p.positionId, p.positionOwner);
        }

        p.timerStartOnly = timerStartOnly;
        p.outcome = outcome;

        if (timerStartOnly) {
            // qnt:520-528 — append a TimerStarted event before short-circuit.
            _appendStat(
                LiquidationEvent({
                    blockTime: uint64(block.timestamp),
                    positionId: p.positionId,
                    positionOwner: p.positionOwner,
                    outcome: outcome,
                    debtRepaid: 0,
                    timerStartedAt: p.timerStartedAt
                })
            );
            return (p, true);
        }

        // F1 partial-liquidation: now that the collateral snapshot + LTVs are
        // known and we've committed to liquidating (no timer short-circuit),
        // narrow the target to the partial repay amount (Rust get_repay_quantities).
        // A zero result means "solvent" — leave repayTarget at totalDebt rather
        // than no-op'ing a real liquidation. At insolvency (LTV >= 100%) the
        // helper returns the FULL debt, so repayTarget stays totalDebt and the
        // Step 1.5 venue recall + collateral cascade both work toward closing
        // the whole debt. Whether the position ends up FULLY liquidated (and
        // any uncovered debt becomes bad debt) is decided AFTER the cascade
        // from the collateral actually left, not from LTV here.
        {
            (, uint256 tgt) = _getRepayQuantities(p);
            if (tgt > 0) p.repayTarget = tgt;
        }

        return (p, false);
    }

    // =================================================================
    // Step 9 (qnt:562-589) — FeeTransfer
    // Reply ID:  FEE_TRANSFER_REPLY (Rust reply.rs:74)
    // Next step: Step 3 (LqQueueTransfer).
    // Role:      compute + DELIVER caller + protocol fees.
    // Notes:     REMEDIATION (LE-D-01, LE-D-06, LE-D-08, Finding #1):
    //            actual ERC20 transfers wired via ICollateralFeeExtractor.
    // =================================================================

    /// @dev Applies the aggregate fee cap (qnt:140-151), expands per-asset
    ///      fee splits in COLLATERAL UNITS (qnt:334-350 build_fee_lists),
    ///      then PULLS the fee tokens from the position's lockbox and
    ///      pushes them to caller / protocol.
    /// @dev REMEDIATION (LE-D-06): `callerRate = max(0, currentLtv -
    ///      avgMaxLtv)` per Rust `liquidations.rs:134-138`. The `protocol
    ///      rate` remains the static `liqFee` config.
    function _step9_feeTransfer(LiquidationPropagation memory p) internal returns (LiquidationPropagation memory) {
        // [STEP 1: compute aggregate values (qnt:329-330).
        //          repayValue is in (DECIMAL × debt) units;
        //          collateralValue is in (DECIMAL × ?) units. Rust collapses
        //          to a single Decimal numeraire; the port assumes both
        //          prices are quoted in the same numeraire (same as Rust
        //          `oracle.get_value`).]
        // F1: fees scale with what we actually repay (repayTarget), not the
        // full debt. When the flag is off repayTarget == totalDebt → unchanged.
        uint256 repayValue = MembraneMath.mulRatio(p.creditPrice, p.repayTarget, MembraneConstants.DECIMAL_FRACTIONAL);
        uint256 collateralValue = _collateralValueTotal(p);
        // FEE-BASE CAP (owner ruling 2026-08-27; Rust rs:472-473 semantics).
        // `repayTarget` is the FULL debt at insolvency (`baa080a9` — so venue
        // recall and the cascade chase the whole hole), but the Euler ramp
        // below is a percentage of the amount ACTUALLY LIQUIDATED, and at
        // insolvency that is bounded by the seizable collateral. Billing the
        // ramp against full debt made the insolvency caller fee 20% of debt =
        // 50% of collateral and cut recovery in half. Clamping the FEE BASE
        // only — `p.repayTarget` is untouched — keeps the full-debt target and
        // the Euler semantics simultaneously. Before `fe7c4908` the two
        // coincided because `_applyFeeCap` always fired at insolvency; the
        // Euler rebase dropped the rate below `collateralValue/repayValue` and
        // silently switched that cap off. Sub-100% LTV this is a no-op.
        if (repayValue > collateralValue) repayValue = collateralValue;
        // [/STEP 1]

        // [STEP 2: derive caller + protocol rates.
        //          PORT-ONLY (owner-ruled 2026-08-12/14; supersedes LE-D-06's
        //          Rust-parity formula `currentLtv - avgMaxLtv`, rs:134-138):
        //          the caller fee is a Dutch-auction ramp measured from the
        //          LTV at which the position became LIQUIDATABLE — the
        //          immediate threshold in delayed mode, avgMaxLtv in instant
        //          mode — normalised by current LTV (Euler-v1 shape, bounded
        //          at 100%) and hard-capped at FEE_RAMP_CAP. Measuring from
        //          avgMaxLtv would let the delay window mint a hidden base
        //          rate of `window×maxLtv` on every BrokeWindow fire.
        //          A gas stipend (credit value, basefee-linear) rides on top
        //          as an equivalent rate so the fee-cap machinery sees the
        //          true total. protocolRate = static liqFee.]
        uint256 refLtv = p.instantMode
            ? p.avgMaxLtv
            : _immediateThreshold(p.avgMaxLtv, p.avgMaxThresholdToDelay);
        uint256 callerRate = 0;
        if (p.currentLtv > refLtv) {
            callerRate = MembraneMath.mulRatio(
                p.currentLtv - refLtv, MembraneConstants.DECIMAL_FRACTIONAL, p.currentLtv
            );
            if (callerRate > FEE_RAMP_CAP) callerRate = FEE_RAMP_CAP;
        }
        uint256 stipend = _gasStipendValue();
        if (stipend != 0 && repayValue != 0) {
            callerRate += MembraneMath.mulRatio(stipend, MembraneConstants.DECIMAL_FRACTIONAL, repayValue);
        }
        uint256 protocolRate = _liqFee;

        uint256 requestedCallerRate = callerRate;
        (callerRate, protocolRate) = _applyFeeCap(callerRate, protocolRate, repayValue, collateralValue);
        if (callerRate != requestedCallerRate) {
            emit FeeCapHit(p.positionId, requestedCallerRate, callerRate);
        }
        // [/STEP 2]

        // [STEP 3+4 FUSED: per-asset fee lists (qnt:334-350 build_fee_lists)
        //          AND settlement (LE-D-01) in ONE walk.
        //          REMEDIATION (LE-D-08 / Finding #6): convert into
        //          COLLATERAL UNITS via per-asset price BEFORE clamping to
        //          `posAmount`.
        //          WHY FUSED: the extractor's `pullFee` can now discover an
        //          issuer FREEZE at the transfer itself (`frozenSkip=true`,
        //          nothing moved). Settling per-asset lets us learn that
        //          BEFORE recording the asset's fee tuples and BEFORE the
        //          M1-LE-2 ledger debit — a frozen asset keeps its full
        //          `collateralAmounts[i]` (so it reaches `remainingAmounts`
        //          intact for the blacklist auction) and is masked from every
        //          later cascade step via `frozenSkip`.]
        uint256 n = p.collateralAssets.length;
        bytes32[] memory callerDenoms = new bytes32[](n);
        uint256[] memory callerAmts = new uint256[](n);
        bytes32[] memory protoDenoms = new bytes32[](n);
        uint256[] memory protoAmts = new uint256[](n);
        uint256 callerCount;
        uint256 protoCount;
        ICollateralFeeExtractor ext = feeExtractor;
        // Protocol fees → protocolFeeRecipient (falls back to this engine if
        // unset; admin sweeps via the legacy escape hatch).
        address dest = protocolFeeRecipient == address(0) ? address(this) : protocolFeeRecipient;
        // [PROPOSAL G4b: resolve the armer split ONCE, outside the asset loop.]
        // `p.armer` is non-zero only on DelayExpired / BrokeWindow (the outcome
        // test is belt-and-braces over that); the self-pay case collapses to the
        // single payment it already is; and a zero share leaves `armerBps` at 0,
        // which makes the per-asset split a single `!= 0` test on a memory word.
        // The `_armerFeeShare` SLOAD shares `protocolFeeRecipient`'s slot, which
        // the line above has already warmed.
        uint256 armerBps;
        address armer = p.armer;
        if (
            armer != address(0) && armer != p.caller
                && (p.outcome == LiquidationOutcome.DelayExpired || p.outcome == LiquidationOutcome.BrokeWindow)
        ) {
            armerBps = _armerFeeShare;
        }
        // [/PROPOSAL G4b]
        for (uint256 i = 0; i < n; i++) {
            uint256 callerAmt = _feeAmountForAsset(p, i, callerRate, repayValue);
            uint256 protoAmt = _feeAmountForAsset(p, i, protocolRate, repayValue);

            // SETTLEMENT. When the extractor is unset the loop is
            // accounting-only (Phase C / unit tests) — tuples and debits are
            // still recorded. Production deploys MUST wire the extractor.
            if (address(ext) != address(0)) {
                if (callerAmt > 0) {
                    // [PROPOSAL G4c: the split lives in its own frame.]
                    // G4b inlined the split's four locals into this loop body and
                    // via-IR's stack layout charged +918 to EVERY fee-paying
                    // liquidation, share 0 included. `_settleCallerFee` carries
                    // them instead; the loop is back to one call and one test.
                    (uint256 callerMoved, bool callerFrozen) =
                        _settleCallerFee(p, ext, i, callerAmt, armerBps, armer);
                    if (callerFrozen) {
                        if (callerMoved > 0) {
                            callerDenoms[callerCount] = p.collateralAssets[i];
                            callerAmts[callerCount] = callerMoved;
                            callerCount++;
                            p.collateralAmounts[i] = callerMoved >= p.collateralAmounts[i]
                                ? 0
                                : p.collateralAmounts[i] - callerMoved;
                        }
                        p.frozenSkip[i] = true;
                        emit FrozenAssetSkipped(p.positionId, p.collateralAssets[i]);
                        continue;
                    }
                    // [/PROPOSAL G4c]
                }
                if (protoAmt > 0) {
                    if (ext.pullFee(p.positionId, p.positionOwner, p.collateralAssets[i], protoAmt, dest)) {
                        // Freeze discovered on the SECOND leg (the caller leg
                        // above, if any, already moved — record and debit it),
                        // then mask the asset.
                        if (callerAmt > 0) {
                            callerDenoms[callerCount] = p.collateralAssets[i];
                            callerAmts[callerCount] = callerAmt;
                            callerCount++;
                            p.collateralAmounts[i] = callerAmt >= p.collateralAmounts[i]
                                ? 0
                                : p.collateralAmounts[i] - callerAmt;
                        }
                        p.frozenSkip[i] = true;
                        emit FrozenAssetSkipped(p.positionId, p.collateralAssets[i]);
                        continue;
                    }
                    emit ProtocolFeePaid(p.positionId, dest, p.collateralAssets[i], protoAmt);
                }
            }

            if (callerAmt > 0) {
                callerDenoms[callerCount] = p.collateralAssets[i];
                callerAmts[callerCount] = callerAmt;
                callerCount++;
            }
            if (protoAmt > 0) {
                protoDenoms[protoCount] = p.collateralAssets[i];
                protoAmts[protoCount] = protoAmt;
                protoCount++;
            }
            // REMEDIATION (M1-LE-2): debit the in-memory snapshot by the fees
            // Step 9 physically pulled above. Without this, Step 4 reads the
            // PRE-FEE `collateralAmounts[i]` and tries to pull a quantity the
            // lockbox no longer holds → revert on every liquidation where
            // `callerAmt + protoAmt > 0`.
            uint256 totalFee = callerAmt + protoAmt;
            if (totalFee > 0) {
                // Bounded subtraction: `_feeAmountForAsset` returns 0 when
                // a single leg would exceed `posAmount = p.collateralAmounts[i]`,
                // but the SUM of both legs (caller + protocol) can still
                // exceed `posAmount` even when each leg individually is
                // below it. We clamp the SUM so Step 4 reads a
                // non-negative remaining amount.
                p.collateralAmounts[i] = totalFee >= p.collateralAmounts[i]
                    ? 0
                    : p.collateralAmounts[i] - totalFee;
            }
        }
        // Trim.
        bytes32[] memory cd = new bytes32[](callerCount);
        uint256[] memory ca = new uint256[](callerCount);
        for (uint256 i = 0; i < callerCount; i++) {
            cd[i] = callerDenoms[i];
            ca[i] = callerAmts[i];
        }
        bytes32[] memory pd = new bytes32[](protoCount);
        uint256[] memory pa = new uint256[](protoCount);
        for (uint256 i = 0; i < protoCount; i++) {
            pd[i] = protoDenoms[i];
            pa[i] = protoAmts[i];
        }
        p.callerFeeDenoms = cd;
        p.callerFeeAmounts = ca;
        p.protocolFeeDenoms = pd;
        p.protocolFeeAmounts = pa;
        // [/STEP 3+4]

        return p;
    }

    /// @dev PROPOSAL G4c: the caller-fee leg(s) of `_step9_feeTransfer`, lifted
    ///      out of the per-asset loop so the split's locals stop widening that
    ///      loop's via-IR stack frame (G4b cost +918 on EVERY fee-paying
    ///      liquidation, share 0 included, purely from the re-layout).
    ///      Behaviour is identical to the inlined G4b form at every share:
    ///      `armerAmt + closerAmt == callerAmt` EXACTLY, the armer leg is
    ///      floored and the closer takes the complement, and `armerBps == 0`
    ///      collapses to the single pre-G4b transfer.
    /// @return callerMoved what ACTUALLY left the lockbox on the caller-fee
    ///         axis (`callerAmt` unless a leg hit an issuer freeze).
    /// @return callerFrozen an issuer freeze was discovered at a transfer.
    function _settleCallerFee(
        LiquidationPropagation memory p,
        ICollateralFeeExtractor ext,
        uint256 i,
        uint256 callerAmt,
        uint256 armerBps,
        address armer
    ) internal returns (uint256 callerMoved, bool callerFrozen) {
        // Plain checked multiply, NOT `MembraneMath.mulRatio`: `armerBps <=
        // 10_000` and `callerAmt` is a collateral amount, so the product can
        // only overflow above ~1.1e73 — unreachable — and 0.8 checked
        // arithmetic reverts rather than wrapping if it ever were.
        uint256 armerAmt = armerBps == 0 ? 0 : (callerAmt * armerBps) / MAX_ARMER_FEE_SHARE_BPS;
        uint256 closerAmt = callerAmt - armerAmt;
        if (closerAmt > 0) {
            if (ext.pullFee(p.positionId, p.positionOwner, p.collateralAssets[i], closerAmt, p.caller)) {
                return (0, true);
            }
            callerMoved = closerAmt;
            emit CallerFeePaid(p.positionId, p.caller, p.collateralAssets[i], closerAmt);
        }
        if (armerAmt > 0) {
            // FIXUP (G4b): THE ARMER LEG CAN NEVER REVERT THE CASCADE.
            // `armer` is `LiquidationTimer.caller` — chosen by whoever armed
            // the timer, which is permissionless and batchable through
            // `Cdp.armTimers`. `SeizureTransfer.attempt` classifies only the
            // SENDER as frozen and bubbles a RECIPIENT-specific failure as
            // `SeizureTransferFailed` (`lib/SeizureTransfer.sol:99-105`), so a
            // hook-reverting contract or an issuer-blacklisted account stored
            // here would otherwise revert the WHOLE liquidation — letting an
            // attacker arm every at-risk position with a hostile address and
            // brick it for up to 2x the delay, with the stale-timer amnesty
            // the only escape.
            try ext.pullFee(p.positionId, p.positionOwner, p.collateralAssets[i], armerAmt, armer) returns (
                bool armerFrozen
            ) {
                if (armerFrozen) return (callerMoved, true); // genuine ISSUER freeze: unchanged semantics
                callerMoved += armerAmt;
                emit ArmerFeePaid(p.positionId, armer, p.collateralAssets[i], armerAmt);
            } catch {
                // The armer is unpayable. Their share goes to the CLOSER — it
                // is never left in the position, which would silently
                // under-charge the borrower's penalty and break the
                // `armerAmt + closerAmt == callerAmt` identity every G4b test
                // asserts. This leg keeps the CLOSER's semantics exactly: it
                // may revert, but only on the closer's own address, which is
                // `msg.sender` and precisely what the pre-G4b single leg did.
                //
                // FIXUP (G4d): emit the skip signal BEFORE the redirect can
                // early-return on a frozen closer. The redirect pull can
                // itself discover an issuer freeze (`callerFrozen == true`),
                // in which case the pre-fix code returned above this emit —
                // an indexer would see `CallerFeePaid` (for the non-armer
                // share, if any) + `FrozenAssetSkipped` (emitted by the
                // caller on `callerFrozen`) with no `ArmerFeeSkipped` at all,
                // losing the "the armer leg specifically was skipped"
                // signal. `ArmerFeeSkipped` now fires on every armer-skip
                // path, frozen redirect or not. No amounts or pull order
                // changed — only where this emit sits relative to the
                // frozen-return.
                emit ArmerFeeSkipped(
                    p.positionId, armer, p.collateralAssets[i], armerAmt, bytes32("armer_transfer_revert")
                );
                if (ext.pullFee(p.positionId, p.positionOwner, p.collateralAssets[i], armerAmt, p.caller)) {
                    return (callerMoved, true);
                }
                callerMoved += armerAmt;
                emit CallerFeePaid(p.positionId, p.caller, p.collateralAssets[i], armerAmt);
            }
        }
    }

    // =================================================================
    // Step 3 (qnt:598-619) — LqQueueTransfer
    // Reply ID:  LQ_QUEUE_TRANSFER_REPLY (Rust reply.rs:74)
    // Next step: Step 4 (LqQueue invocation).
    // Role:      MOVE collateral from the position into the LiqQueue.
    // Notes:     REMEDIATION (LE-D-03 / Finding #3): the prior identity
    //            no-op left bidders with un-backed IOUs. Now performs an
    //            ICollateralFeeExtractor.pullFee(..., recipient=liqQueue)
    //            for each collateral asset.
    // =================================================================

    /// @dev MOVES the per-asset collateral from the position's lockbox into
    ///      the LiqQueue contract. Per Rust `reply.rs:1132-1147`, the
    ///      AuthorizedTransfer fires BEFORE the queue's `liquidate` call.
    function _step3_lqQueueTransfer(LiquidationPropagation memory p)
        internal
        returns (LiquidationPropagation memory)
    {
        // [STEP 1: early-exit when there's no queue OR no extractor — the
        //          port's accounting-only mode (Phase C / unit tests).]
        ILiqQueueLiquidate q = liqQueue;
        ICollateralFeeExtractor ext = feeExtractor;
        if (address(q) == address(0) || address(ext) == address(0)) return p;
        // [/STEP 1]

        // [STEP 2: (REMEDIATION C3) the collateral seizure was MOVED into
        //          `_step4_lqQueue`. WHY: pre-sending the FULL collateral here
        //          and then capping only the CDT budget in Step 4 let the
        //          queue distribute 100% of the collateral for a fraction of
        //          its value (the queue pro-rates `sentAmount` over the CDT it
        //          consumes). Step 4 now seizes ONLY the collateral worth
        //          `min(maxAmount, queue supply)` per asset, so `sentAmount`
        //          always equals the collateral the queue will actually
        //          consume. Un-seized collateral stays in the lockbox and is
        //          available to the Step 5 sell wall. This function is kept as
        //          a pipeline stage for the reply-chain shape; `ext`/`q` are
        //          resolved again in Step 4.]
        // [/STEP 2]

        return p;
    }

    // =================================================================
    // Step 4 (qnt:622-650) — LqQueue (premium walk)
    // Reply ID:  LQ_QUEUE_REPLY (Rust reply.rs:74)
    // Next step: Step 5 (SellWall).
    // Role:      invoke per-asset LiqQueue.liquidate; collect repayment.
    // Notes:     REMEDIATION (LE-D-02 / Finding #2): maxAmount is now the
    //            CDT-equivalent of the offered collateral (price-converted).
    // =================================================================

    /// @dev Iterates over every collateral asset and calls the LiqQueue
    ///      premium walk. Each non-zero asset records (amountSold,
    ///      amountReceived); the totals stamp into liqQueueRepayment +
    ///      totalRepaid + perAssetRepay*. Stops early if the running
    ///      total covers totalDebt.
    function _step4_lqQueue(LiquidationPropagation memory p) internal returns (LiquidationPropagation memory) {
        ILiqQueueLiquidate q = liqQueue;
        uint256 n = p.collateralAssets.length;

        // Pre-allocate per-asset ledger; trim later.
        bytes32[] memory perAssetDenoms = new bytes32[](n);
        uint256[] memory perAssetAmts = new uint256[](n);
        uint256 perCount;

        for (uint256 i = 0; i < n; i++) {
            if (p.totalRepaid >= p.repayTarget) break;
            // Masked by an earlier freeze discovery (Step 9): unseizable.
            if (i < p.frozenSkip.length && p.frozenSkip[i]) continue;
            uint256 collAmount = p.collateralAmounts[i];
            if (collAmount == 0) continue;

            // [STEP A: convert collateral → CDT-equivalent.
            //          maxAmount = collAmount * cAssetPrices[i] / creditPrice
            //          Floored. Floor is pro-protocol: the queue will absorb
            //          at most the CDT-equivalent of the collateral we send.
            //          WHY (LE-D-02): the prior port passed `collAmount`
            //          for both arguments, causing scale mismatch when
            //          collateral price ≠ credit price.]
            uint256 maxAmount;
            if (p.creditPrice > 0 && i < p.cAssetPrices.length) {
                maxAmount = MembraneMath.mulRatio(collAmount, p.cAssetPrices[i], p.creditPrice);
            } else {
                // Fallback: pre-existing port behavior. Tests that don't
                // set prices rely on this equality.
                maxAmount = collAmount;
            }
            // F1: never ask the queue to repay past the (partial) target — cap
            // at the remaining target so a single rich asset can't overshoot
            // repayTarget and over-liquidate the position.
            {
                uint256 remainingTarget = p.repayTarget > p.totalRepaid
                    ? p.repayTarget - p.totalRepaid
                    : 0;
                if (maxAmount > remainingTarget) maxAmount = remainingTarget;
            }
            // [/STEP A]

            uint256 amountSold;
            uint256 amountReceived;
            if (address(q) != address(0)) {
                ICollateralFeeExtractor ext = feeExtractor;
                if (address(ext) != address(0)) {
                    // [REMEDIATION C3] Real collateral path. Seize ONLY the
                    // collateral worth the CDT the queue can actually consume
                    // (`min(maxAmount, supply)`), so `sentAmount` always equals
                    // the collateral the queue's pro-rata walk will allocate.
                    // Prior code pre-sent the FULL collateral and capped only
                    // the CDT budget, so the queue gave away 100% of the
                    // collateral for a fraction of its value. Un-seized
                    // collateral stays in the lockbox for the Step 5 sell wall.
                    uint256 supply = q.totalBidSupply(p.collateralAssets[i]);
                    uint256 consumeCdt = maxAmount < supply ? maxAmount : supply;
                    if (consumeCdt == 0) continue; // no bids — leave for sell wall
                    uint256 sentColl;
                    if (p.creditPrice > 0 && i < p.cAssetPrices.length && p.cAssetPrices[i] > 0) {
                        // Collateral worth `consumeCdt`, floored (pro-protocol).
                        sentColl = MembraneMath.mulRatio(consumeCdt, p.creditPrice, p.cAssetPrices[i]);
                    } else {
                        // Price==credit fallback (parity with the maxAmount branch).
                        sentColl = consumeCdt;
                    }
                    if (sentColl > collAmount) sentColl = collAmount;
                    if (sentColl == 0) continue;
                    // Seize exactly `sentColl` into the queue, then consume.
                    if (ext.pullFee(p.positionId, p.positionOwner, p.collateralAssets[i], sentColl, address(q))) {
                        // Issuer freeze discovered at the seizure transfer:
                        // nothing reached the queue — do NOT invoke it. Mask
                        // the asset; its ledger entry stays undebited so it is
                        // reported intact in `remainingAmounts`.
                        p.frozenSkip[i] = true;
                        emit FrozenAssetSkipped(p.positionId, p.collateralAssets[i]);
                        continue;
                    }
                    (amountSold, amountReceived) =
                        q.liquidate(p.collateralAssets[i], consumeCdt, sentColl, p.positionOwner);
                } else {
                    // Accounting-only mode (no extractor wired — Phase C unit
                    // tests): no real collateral moves; preserve legacy shape.
                    (amountSold, amountReceived) =
                        q.liquidate(p.collateralAssets[i], maxAmount, collAmount, p.positionOwner);
                }
            }

            // F1: debit the in-memory collateral snapshot by what the queue
            // actually consumed, so post-cascade `p.collateralAmounts` reflects
            // the collateral REMAINING on the position (used to decide bad debt
            // and what CDP keeps). Bounded subtraction for safety.
            if (amountSold > 0) {
                p.collateralAmounts[i] = amountSold >= p.collateralAmounts[i]
                    ? 0
                    : p.collateralAmounts[i] - amountSold;
            }

            // qnt:628 — add_repaid bumps both liqQueueRepayment and totalRepaid
            // by the same `repay_amount` value. amountReceived is the
            // CDT/credit-side return.
            p.liqQueueRepayment += amountReceived;
            p.totalRepaid += amountReceived;

            if (amountReceived > 0) {
                perAssetDenoms[perCount] = p.collateralAssets[i];
                perAssetAmts[perCount] = amountReceived;
                perCount++;
            }

            emit LiqQueueWalk(p.positionId, p.collateralAssets[i], amountSold, amountReceived);
        }

        bytes32[] memory dTrim = new bytes32[](perCount);
        uint256[] memory aTrim = new uint256[](perCount);
        for (uint256 i = 0; i < perCount; i++) {
            dTrim[i] = perAssetDenoms[i];
            aTrim[i] = perAssetAmts[i];
        }
        p.perAssetRepayDenoms = dTrim;
        p.perAssetRepayAmounts = aTrim;
        return p;
    }

    // =================================================================
    // Step 5 (qnt:653-670) — SellWall
    // Reply ID:  SELL_WALL_REPLY (Rust reply.rs:74)
    // Next step: Step 6 (DebtUpdate).
    // Role:      ask the position view for sell-wall absorption; record
    //            per-asset provenance.
    // Notes:     REMEDIATION (LE-D-11 / Finding #9): per-asset provenance
    //            preserved via cAssetRatios-weighted split.
    // =================================================================

    /// @dev Pulls the sell-wall absorption amount from the position view and
    ///      adds it to totalRepaid. Skipped when the LiqQueue walk already
    ///      covered totalDebt.
    function _step5_sellWall(LiquidationPropagation memory p) internal returns (LiquidationPropagation memory) {
        if (p.totalRepaid >= p.repayTarget) return p;

        // REAL sell wall: when the collateral extractor (the CDP) is wired, swap
        // leftover collateral → CDT via the CDP's pluggable router and credit the
        // REALIZED proceeds. Mirrors Rust Collateral::AuthorizedSellCollateral.
        if (address(feeExtractor) != address(0)) {
            return _executeSellWall(p);
        }

        // LEGACY notional path (no extractor wired — Phase C unit tests): read the
        // position view's notional absorb amount and credit it without a swap.
        ILiquidationPositionView v = positionView;
        uint256 additional;
        if (address(v) != address(0)) {
            additional = v.sellWallAbsorb(p.positionId, p.positionOwner);
        }
        // F1: cap sell-wall absorption at the remaining target so the sell-wall
        // can't push totalRepaid past repayTarget and over-liquidate.
        if (additional > 0) {
            uint256 remainingTarget = p.repayTarget > p.totalRepaid ? p.repayTarget - p.totalRepaid : 0;
            if (additional > remainingTarget) additional = remainingTarget;
        }
        if (additional > 0) {
            p.totalRepaid += additional;

            // [STEP 1: expand `additional` per asset proportionally to
            //          `cAssetRatios`. This preserves the per-asset
            //          provenance Rust records (`Vec<Asset>` per qnt:281-302)
            //          without requiring a new view-interface return shape.
            //          WHY (LE-D-11): the prior sentinel `bytes32(0)`
            //          slot lost off-chain analytics' ability to attribute
            //          absorption to specific collateral. The proportional
            //          split is a faithful approximation when the view
            //          doesn't expose per-asset granularity.
            //          Floor-rounding leaves dust in the residual slot.]
            uint256 n = p.collateralAssets.length;
            if (n > 0) {
                bytes32[] memory sd = new bytes32[](n);
                uint256[] memory sa = new uint256[](n);
                uint256 written;
                uint256 distributed;
                for (uint256 i = 0; i < n; i++) {
                    if (i < p.cAssetRatios.length) {
                        uint256 share = MembraneMath.mulRatio(
                            additional, p.cAssetRatios[i], MembraneConstants.DECIMAL_FRACTIONAL
                        );
                        if (share > 0) {
                            sd[written] = p.collateralAssets[i];
                            sa[written] = share;
                            written++;
                            distributed += share;
                            // F1: debit the collateral the sell-wall consumed to
                            // produce this credit `share`, so post-cascade
                            // `collateralAmounts` reflects what REMAINS. Convert
                            // credit-units → collateral-units via prices.
                            if (i < p.cAssetPrices.length && p.cAssetPrices[i] > 0) {
                                uint256 collConsumed =
                                    MembraneMath.mulRatio(share, p.creditPrice, p.cAssetPrices[i]);
                                p.collateralAmounts[i] = collConsumed >= p.collateralAmounts[i]
                                    ? 0
                                    : p.collateralAmounts[i] - collConsumed;
                            }
                        }
                    }
                }
                // Dust residue (additional - distributed) attaches to the
                // first written slot or a sentinel slot when ratios summed
                // to 0 (defensive — preserves total).
                if (distributed < additional) {
                    uint256 residue = additional - distributed;
                    if (written > 0) {
                        sa[0] += residue;
                    } else {
                        sd[0] = bytes32(0);
                        sa[0] = residue;
                        written = 1;
                    }
                }
                // Trim.
                bytes32[] memory sdT = new bytes32[](written);
                uint256[] memory saT = new uint256[](written);
                for (uint256 i = 0; i < written; i++) {
                    sdT[i] = sd[i];
                    saT[i] = sa[i];
                }
                p.sellWallDenoms = sdT;
                p.sellWallAmounts = saT;
            } else {
                // Fallback: legacy sentinel slot when no asset list.
                bytes32[] memory sd = new bytes32[](1);
                uint256[] memory sa = new uint256[](1);
                sd[0] = bytes32(0);
                sa[0] = additional;
                p.sellWallDenoms = sd;
                p.sellWallAmounts = sa;
            }
            // [/STEP 1]

            emit SellWallAbsorbed(p.positionId, additional);
        }
        return p;
    }

    /// @dev Real sell-wall execution. Computes per-asset collateral sell amounts
    ///      (proportional to value ratios, capped at holdings) needed to cover
    ///      the remaining target, hands them to the CDP's `sellCollateralViaWall`
    ///      (which swaps via the pluggable router and burns the CDT), credits the
    ///      REALIZED proceeds, and debits the sold collateral so the post-cascade
    ///      `collateralAmounts` reflect what remains.
    function _executeSellWall(LiquidationPropagation memory p) internal returns (LiquidationPropagation memory) {
        uint256 remaining = p.repayTarget - p.totalRepaid; // credit units
        uint256 n = p.collateralAssets.length;
        bytes32[] memory sd = new bytes32[](n);
        uint256[] memory sa = new uint256[](n); // collateral units to sell
        uint256 written;
        for (uint256 i = 0; i < n; i++) {
            if (i >= p.cAssetRatios.length || i >= p.cAssetPrices.length) continue;
            // Masked by an earlier freeze discovery: unseizable, don't offer it.
            if (i < p.frozenSkip.length && p.frozenSkip[i]) continue;
            if (p.cAssetPrices[i] == 0 || p.collateralAmounts[i] == 0) continue;
            uint256 creditShare = MembraneMath.mulRatio(remaining, p.cAssetRatios[i], MembraneConstants.DECIMAL_FRACTIONAL);
            if (creditShare == 0) continue;
            // credit-units → collateral-units: collateral = creditShare * creditPrice / collateralPrice
            uint256 collToSell = MembraneMath.mulRatio(creditShare, p.creditPrice, p.cAssetPrices[i]);
            if (collToSell > p.collateralAmounts[i]) collToSell = p.collateralAmounts[i];
            if (collToSell == 0) continue;
            sd[written] = p.collateralAssets[i];
            sa[written] = collToSell;
            written++;
        }
        if (written == 0) return p;

        bytes32[] memory sdT = new bytes32[](written);
        uint256[] memory saT = new uint256[](written);
        for (uint256 i = 0; i < written; i++) {
            sdT[i] = sd[i];
            saT[i] = sa[i];
        }

        (uint256 realized, bool[] memory fz) =
            ICollateralFeeExtractor(address(feeExtractor)).sellCollateralViaWall(p.positionId, p.positionOwner, sdT, saT, 0);

        // Debit the collateral actually sent to be sold. An entry the CDP
        // flagged issuer-frozen did NOT move: mask it for the cascade, keep
        // its ledger entry undebited, and zero its provenance slot.
        for (uint256 i = 0; i < written; i++) {
            bool skipped = i < fz.length && fz[i];
            for (uint256 j = 0; j < n; j++) {
                if (p.collateralAssets[j] == sdT[i]) {
                    if (skipped) {
                        p.frozenSkip[j] = true;
                        emit FrozenAssetSkipped(p.positionId, sdT[i]);
                        saT[i] = 0;
                    } else {
                        p.collateralAmounts[j] = saT[i] >= p.collateralAmounts[j] ? 0 : p.collateralAmounts[j] - saT[i];
                    }
                    break;
                }
            }
        }

        // Credit realized proceeds, capped at the remaining target so the sell
        // wall can't push totalRepaid past repayTarget and over-liquidate.
        if (realized > remaining) realized = remaining;
        p.totalRepaid += realized;
        p.sellWallDenoms = sdT;
        p.sellWallAmounts = saT;
        emit SellWallAbsorbed(p.positionId, realized);
        return p;
    }

    // =================================================================
    // Step 6 (qnt:676-692) — DebtUpdate (finalize_outcome)
    // Reply ID:  DEBT_UPDATE_REPLY (Rust reply.rs:74)
    // Next step: Step 7 (ClaimUpdate).
    // Role:      finalize the outcome label (Rust `finalize_outcome`).
    // Notes:     REMEDIATION (LE-D-07 / Finding #5): only upgrade to
    //            Immediate when prior outcome was Pending; preserve
    //            BrokeWindow / DelayExpired provenance.
    // =================================================================

    /// @dev qnt:379-403 finalize_outcome: if totalRepaid covered totalDebt
    ///      AND the prior outcome was Pending, stamp Outcome.Immediate.
    ///      Otherwise preserve the Step 2 classification.
    function _step6_debtUpdate(LiquidationPropagation memory p)
        internal
        pure
        returns (LiquidationPropagation memory)
    {
        // WHY (LE-D-07): Rust `reply.rs:967-975` reads the outcome assigned
        // in Step 2 (BrokeWindow / DelayExpired / Immediate) and DOES NOT
        // overwrite. The previous port-bug unconditionally stamped
        // Immediate, destroying off-chain analytics' ability to distinguish
        // "broke the delay window" from "above threshold from the start".
        if (p.outcome == LiquidationOutcome.Pending && p.totalRepaid >= p.repayTarget) {
            p.outcome = LiquidationOutcome.Immediate;
        }
        return p;
    }

    // =================================================================
    // Step 7 (qnt:701-735) — ClaimUpdate (commit + bad-debt route)
    // Reply ID:  CLAIM_UPDATE_REPLY (Rust reply.rs:74)
    // Next step: Step 8 (BadDebtCheck).
    // Role:      append stats; route residual bad debt to the CDP sink.
    // =================================================================

    /// @dev Final commit: appends a stat, routes residual bad debt to the
    ///      CDP sink (BAD_DEBT_WATERFALL §1).
    function _step7_claimUpdate(LiquidationPropagation memory p) internal returns (LiquidationPropagation memory) {
        // F1: bad debt is decided AFTER the cascade from the collateral that
        // actually remains, NOT from LTV up front. `p.collateralAmounts` was
        // debited by every consumer (fees, queue sales, sell-wall), so its
        // remaining value tells us whether the position is fully liquidated:
        // - collateral exhausted (<= dust): the position closes, so ALL
        //   still-uncovered debt (totalDebt - repaid) is bad debt. This covers
        //   BOTH seize-all (LTV >= 100%) AND a partial that ran the collateral
        //   dry without clearing the target.
        // - collateral remains: a successful partial; the residual debt stays on
        //   the still-open position and is NOT bad debt.
        bool collateralExhausted = _collateralValueTotal(p) <= _residualDustValue;
        uint256 badDebt = (collateralExhausted && p.totalDebt > p.totalRepaid)
            ? (p.totalDebt - p.totalRepaid)
            : 0;

        bytes32 cd = creditDenom == bytes32(0) ? bytes32("cdt") : creditDenom;

        _appendStat(
            LiquidationEvent({
                blockTime: uint64(block.timestamp),
                positionId: p.positionId,
                positionOwner: p.positionOwner,
                outcome: p.outcome,
                debtRepaid: p.totalRepaid,
                timerStartedAt: p.timerStartedAt
            })
        );

        emit LiquidationOutcomeFinalized(p.positionId, p.positionOwner, p.outcome, p.totalRepaid);

        if (badDebt > 0) {
            // M2: route the shortfall to EXACTLY ONE sink (priority: primary
            // sink > legacy direct-slash hook). Previously both fired when both
            // were wired, double-booking the same bad debt across organs.
            //
            // LE-D-16 (BadDebtDenomMiskey): the sink argument is a COLLATERAL
            // denom, NOT `cd`. Both sinks key per-asset state that only ever
            // holds registered collateral denoms — `trancheStates[asset][..]`
            // (Transmuter:817,854,915), `assetTotalMbrn[asset]` (LtvDisco:1526),
            // `epochRevenueAccumulation[asset]` (Cdp:2712). `IPhaseD.sol:134-136`
            // states the contract outright: the key "MUST be a registered
            // collateral denom ... It is NOT the canonical CDT denom." Passing
            // `cd` made waterfall steps 2-7 read structurally-empty slots and
            // absorb zero, dumping 100% of every loss on the step-8 haircut.
            ICdpBadDebtSink sink = badDebtSink;
            bool haveSink = address(sink) != address(0);
            bool haveAssign = address(transmuterAssign) != address(0);
            if (haveSink || haveAssign) {
                (bytes32[] memory bdDenoms, uint256[] memory bdAmounts) = _badDebtAttribution(p, badDebt, cd);
                for (uint256 i; i < bdDenoms.length; ++i) {
                    if (bdAmounts[i] == 0) continue;
                    if (haveSink) {
                        sink.recordPendingBadDebt(bdDenoms[i], bdAmounts[i]);
                        emit ResidualBadDebtRouted(p.positionId, bdDenoms[i], bdAmounts[i]);
                    } else {
                        transmuterAssign.assignBadDebt(bdDenoms[i], bdAmounts[i]);
                    }
                }
            }
        }

        return p;
    }

    // =================================================================
    // Step 8 (qnt:743-751) — BadDebtCheck (no-op self-callback)
    // Reply ID:  BAD_DEBT_CHECK_REPLY (Rust reply.rs:74)
    // Next step: terminal — fires once the chain completes.
    // Role:      kicks off the optional MBRN sale on residual debt.
    // Notes:     LE-D-12 (ADDRESSED via F1 partial liquidation): bad debt is
    //            non-zero ONLY when the position's collateral is exhausted
    //            (remaining value <= `residualDustValue`). A position that keeps
    //            collateral worth more than the dust floor settles as a partial
    //            (bad debt 0) and never reaches the MBRN sale. Set
    //            `residualDustValue` to the "$1" floor to realise the Rust
    //            threshold exactly.
    // =================================================================

    /// @dev qnt:743-751 — kick off the optional MBRN sale (qnt:759-768
    ///      Callback_BadDebtCheck), which the spec inlines into the
    ///      callback that immediately follows reply 8 in Cosmos.
    function _step8_badDebtCheck(LiquidationPropagation memory p) internal {
        if (p.timerStartOnly) return;

        // F1: bad debt is decided AFTER the cascade from the collateral that
        // actually remains, NOT from LTV up front. `p.collateralAmounts` was
        // debited by every consumer (fees, queue sales, sell-wall), so its
        // remaining value tells us whether the position is fully liquidated:
        // - collateral exhausted (<= dust): the position closes, so ALL
        //   still-uncovered debt (totalDebt - repaid) is bad debt. This covers
        //   BOTH seize-all (LTV >= 100%) AND a partial that ran the collateral
        //   dry without clearing the target.
        // - collateral remains: a successful partial; the residual debt stays on
        //   the still-open position and is NOT bad debt.
        bool collateralExhausted = _collateralValueTotal(p) <= _residualDustValue;
        uint256 badDebt = (collateralExhausted && p.totalDebt > p.totalRepaid)
            ? (p.totalDebt - p.totalRepaid)
            : 0;
        if (badDebt == 0) return;

        // M2: the MBRN sale is the LAST-resort sink. If a primary sink
        // (badDebtSink or the legacy transmuterAssign hook) is wired it already
        // booked this shortfall in Step 7 — skip the auction so the same bad
        // debt is never counted twice.
        if (address(badDebtSink) != address(0) || address(transmuterAssign) != address(0)) return;

        IDebtAuctionStarter da = debtAuction;
        if (address(da) == address(0)) return;
        bytes32 cd = creditDenom == bytes32(0) ? bytes32("cdt") : creditDenom;
        // LE-D-12 (addressed via F1): we only reach here when badDebt > 0, which
        // now requires the collateral to be exhausted (<= residualDustValue), so
        // positions retaining collateral above the dust floor are already
        // skipped — the Rust "skip when residual collateral >= $1" behavior.
        // LE-D-16: same denom contract as the Step-7 sinks — the MBRN sale is
        // opened against the collateral whose shortfall it is covering, not the
        // credit denom. (`debtAuction` is `address(0)` in both deploy scripts,
        // so this is the legacy/partial-graph path; fixed for consistency so the
        // class detector below sees one rule, not two.)
        (bytes32[] memory saleDenoms, uint256[] memory saleAmounts) = _badDebtAttribution(p, badDebt, cd);
        for (uint256 i; i < saleDenoms.length; ++i) {
            if (saleAmounts[i] == 0) continue;
            da.startMBRNSale(saleDenoms[i], saleAmounts[i]);
            emit MBRNSaleStarted(p.positionId, saleDenoms[i], saleAmounts[i]);
        }
    }

    // =================================================================
    // Pure helpers (qnt:128-156)
    // =================================================================

    /// @notice LE-D-16 — split residual bad debt across the position's OWN
    ///         collateral denoms, weighted by `cAssetRatios`.
    /// @dev    The bad-debt sinks (`ICdpBadDebtSink`, `ITransmuterAssignBadDebt`,
    ///         `IDebtAuctionStarter`) all key per-asset state that is populated
    ///         exclusively under registered collateral denoms — see
    ///         `IPhaseD.sol:134-136` and the `_requireValidCollateralAsset` gate
    ///         at `Transmuter.sol:3291`. Routing under the credit denom made
    ///         every per-asset step a silent no-op.
    ///
    ///         `cAssetRatios` is the same value-weight the engine already uses
    ///         to preserve per-asset provenance in the sell-wall expansion
    ///         (LE-D-11, `_step5_sellWall`), so a multi-collateral position
    ///         apportions its loss the same way it apportions everything else.
    ///         Rounding dust lands on the last weighted asset, so the split sums
    ///         to EXACTLY `badDebt` — no wei is created or destroyed.
    ///
    ///         Falls back to `fallbackDenom` (the credit denom) only when the
    ///         position view returned no usable collateral snapshot; that keeps
    ///         partial test graphs and degraded views from bricking `liquidate`.
    function _badDebtAttribution(LiquidationPropagation memory p, uint256 badDebt, bytes32 fallbackDenom)
        internal
        pure
        returns (bytes32[] memory denoms, uint256[] memory amounts)
    {
        uint256 n = p.collateralAssets.length;
        if (n == 0 || p.cAssetRatios.length != n) {
            denoms = new bytes32[](1);
            amounts = new uint256[](1);
            denoms[0] = fallbackDenom;
            amounts[0] = badDebt;
            return (denoms, amounts);
        }

        denoms = new bytes32[](n);
        amounts = new uint256[](n);

        // Highest-indexed asset carrying weight — it absorbs the remainder so
        // the split is exact regardless of how the ratios round.
        uint256 last = type(uint256).max;
        for (uint256 i; i < n; ++i) {
            denoms[i] = p.collateralAssets[i];
            if (p.cAssetRatios[i] != 0) last = i;
        }
        if (last == type(uint256).max) {
            // No weight anywhere (all-zero ratios): attribute to the first
            // asset rather than silently dropping the loss.
            amounts[0] = badDebt;
            return (denoms, amounts);
        }

        uint256 remaining = badDebt;
        for (uint256 i; i < last; ++i) {
            if (p.cAssetRatios[i] == 0) continue;
            uint256 share = MembraneMath.mulRatio(badDebt, p.cAssetRatios[i], MembraneConstants.DECIMAL_FRACTIONAL);
            if (share > remaining) share = remaining;
            amounts[i] = share;
            remaining -= share;
        }
        amounts[last] = remaining;
    }

    /// @notice qnt:129-132 immediate_threshold(avgMaxLtv, avgMaxThresholdToDelay).
    /// @dev `avgMaxLtv + avgMaxThresholdToDelay * avgMaxLtv / 1e18`.
    function _immediateThreshold(uint256 avgMaxLtv, uint256 avgMaxThresholdToDelay) internal pure returns (uint256) {
        return avgMaxLtv
            + MembraneMath.mulRatio(avgMaxThresholdToDelay, avgMaxLtv, MembraneConstants.DECIMAL_FRACTIONAL);
    }

    /// @notice qnt:140-151 apply_fee_cap. Returns (callerRate, protocolRate)
    ///         capped if `(callerFee + protocolFee) * repayValue > collateralValue`.
    function _applyFeeCap(uint256 callerFee, uint256 protocolFee, uint256 repayValue, uint256 collateralValue)
        internal
        pure
        returns (uint256, uint256)
    {
        uint256 totalRate = callerFee + protocolFee;
        uint256 totalEst = MembraneMath.mulRatio(totalRate, repayValue, MembraneConstants.DECIMAL_FRACTIONAL);
        if (totalEst > collateralValue && repayValue > 0) {
            // qnt:146 maxRate = collateralValue / repayValue (in decimal units).
            uint256 maxRate = MembraneMath.mulRatio(collateralValue, MembraneConstants.DECIMAL_FRACTIONAL, repayValue);
            uint256 capped = ONE_PERCENT_RAW <= maxRate ? ONE_PERCENT_RAW : maxRate;
            return (capped, 0);
        }
        return (callerFee, protocolFee);
    }

    /// @notice qnt:313-321 fee_amount_for_asset, in COLLATERAL units.
    /// @dev    REMEDIATION (LE-D-08 / Finding #6): the prior port mixed
    ///         debt-units and collateral-units in the `rawFee >= posAmount`
    ///         guard. The fix:
    ///           1. Compute the *value* assigned to this asset:
    ///                assetValue = ratio * repayValue / 1e18  (DECIMAL units)
    ///           2. Multiply by the fee rate:
    ///                feeValue = rate * assetValue / 1e18
    ///           3. Convert to COLLATERAL units via the asset's price:
    ///                feeColl = feeValue * 1e18 / price
    ///           4. **Return 0 when `feeColl >= posAmount`** (defensive
    ///              zero-cap on overflow, matches Rust `reply.rs:411-417`).
    ///              Note: this is NOT a clamp-to-posAmount; the fee is
    ///              dropped entirely when the computed amount would exceed
    ///              the position's holding. Step 9's downstream debit logic
    ///              accounts for this by skipping the leg.
    function _feeAmountForAsset(LiquidationPropagation memory p, uint256 i, uint256 rate, uint256 repayValue)
        internal
        pure
        returns (uint256)
    {
        uint256 ratio = p.cAssetRatios[i];
        uint256 posAmount = p.collateralAmounts[i];
        uint256 price = i < p.cAssetPrices.length ? p.cAssetPrices[i] : 0;

        // [STEP 1: assetValue = ratio × repayValue / 1e18 (value-numeraire).
        //          When `ratio` or `repayValue` is zero this is zero — no
        //          fee due.]
        uint256 assetValue = MembraneMath.mulRatio(ratio, repayValue, MembraneConstants.DECIMAL_FRACTIONAL);
        // [/STEP 1]

        // [STEP 2: feeValue = rate × assetValue / 1e18.]
        uint256 feeValue = MembraneMath.mulRatio(rate, assetValue, MembraneConstants.DECIMAL_FRACTIONAL);
        // [/STEP 2]

        // [STEP 3: convert to collateral units via the asset's price.
        //          PORT NOTE: when `price == 0` we fall back to the
        //          value-as-units approximation (back-compat with tests
        //          that don't set prices).]
        uint256 feeColl;
        if (price > 0) {
            feeColl = MembraneMath.mulRatio(feeValue, MembraneConstants.DECIMAL_FRACTIONAL, price);
        } else {
            feeColl = feeValue;
        }
        // [/STEP 3]

        // [STEP 4: clamp to posAmount. Rust returns 0 when the cap would
        //          be exceeded; we preserve that defensive behavior.]
        if (feeColl >= posAmount) return 0;
        return feeColl;
        // [/STEP 4]
    }

    /// @notice qnt:323-327 collateral_value_total. Σ prices[i] × amounts[i].
    function _collateralValueTotal(LiquidationPropagation memory p) internal pure returns (uint256) {
        uint256 acc;
        uint256 n = p.collateralAssets.length;
        uint256 priceLen = p.cAssetPrices.length;
        for (uint256 i = 0; i < n; i++) {
            if (i < priceLen) {
                acc += MembraneMath.mulRatio(
                    p.cAssetPrices[i], p.collateralAmounts[i], MembraneConstants.DECIMAL_FRACTIONAL
                );
            }
        }
        return acc;
    }

    /// @notice Port of Rust `cdp/src/liquidations.rs:457-513` `get_repay_quantities`.
    ///         Computes the PARTIAL-liquidation target: repay only enough debt to
    ///         restore the position to `avgMaxBorrowLtv`, NOT the full debt. This
    ///         is the foundation of partial-liquidation parity (F1) — the live
    ///         cascade currently targets `p.totalDebt` (full liquidation); this
    ///         helper produces the smaller target that later steps will thread.
    ///         At insolvency (LTV >= 100%) the target is the FULL debt — see the
    ///         intentional-divergence note in the body: venue recall can recover
    ///         deployed capital beyond collateral value, so capping the target at
    ///         collateral value would strand recallable debt as bad debt.
    /// @dev    Decimal ops in DECIMAL_FRACTIONAL units:
    ///         - decimal_division(a,b) = mulRatio(a, DECIMAL, b)
    ///         - decimal_multiplication(a,b) = mulRatio(a, b, DECIMAL)
    ///         - credit_price.get_value(amt) = mulRatio(price, amt, DECIMAL)
    ///         - credit_price.get_amount(val) = mulRatio(val, DECIMAL, price)
    /// @return repayValue        credit-VALUE to repay (DECIMAL-scaled).
    /// @return creditRepayAmount CDT amount to repay; clamped to (0, totalDebt].
    function _getRepayQuantities(LiquidationPropagation memory p)
        internal
        view
        returns (uint256 repayValue, uint256 creditRepayAmount)
    {
        uint256 D = MembraneConstants.DECIMAL_FRACTIONAL;

        // loan_value = credit_price.get_value(total_debt)   (liquidations.rs:467)
        uint256 loanValue = MembraneMath.mulRatio(p.creditPrice, p.totalDebt, D);

        if (p.currentLtv >= D) {
            // LTV >= 100% → target the FULL debt, not collateral value.
            // INTENTIONAL DIVERGENCE from Rust cdp rs:472-473 (repay_value =
            // collateral_value): the Rust cap only sizes its queue walk + fee
            // base — its venue recall and leftover/sell-wall math work from
            // total_debt (liquidation-engine reply.rs:148, 1112-1115,
            // 1166-1172). This port threads EVERYTHING (incl. Step 1.5 venue
            // recall) through `repayTarget`, so a collateral-value cap here
            // strands recallable venue capital as bad debt at insolvency.
            // Collateral consumers stay holdings-bounded downstream (queue
            // clamps `sentColl` at collAmount; sell wall clamps `collToSell`
            // at collateralAmounts[i]); fees stay BASED on collateral value (fee base capped in Step 9,
            // Rust rs:472-473 fee semantics; `_applyFeeCap` backstops).
            // The debt-minimum floor below is a provable
            // no-op when repayValue == loanValue, so return directly.
            return (loanValue, p.totalDebt);
        } else {
            // Restore-to-B partial: repay enough that post-liquidation LTV
            // lands at borrow_LTV, ACCOUNTING for the collateral that leaves
            // with the repay:
            //   repay = loan × (L − B) / (L × (1 − B))
            // D2 fix (sensory 2026-08-14) — diverges from Rust rs:475-482,
            // which omits the /(1−B) factor and under-repays 5× at B=0.8.
            // In CosmWasm that self-heals over repeated keeper calls; here
            // `_assertPositionSolventPostOp` turns it into a hard revert, so
            // the faithful port bricked every partial in (maxLtv, 100%).
            // The fraction is ≤ 1 for all L < 1 by construction (equality at
            // L = 1). Fee legs remove slightly more collateral on top, so the
            // position lands marginally above B — inside the BORROW_LTV_GAP
            // hysteresis, still below maxLtv.
            uint256 ltvGap = p.currentLtv > p.avgMaxBorrowLtv
                ? (p.currentLtv - p.avgMaxBorrowLtv)
                : 0;
            uint256 frac = MembraneMath.mulRatio(ltvGap, D, p.currentLtv); // (L-B)/L
            uint256 denomB = p.avgMaxBorrowLtv < D ? D - p.avgMaxBorrowLtv : 1;
            frac = MembraneMath.mulRatio(frac, D, denomB);                 // /(1-B)
            if (frac > D) frac = D;
            repayValue = MembraneMath.mulRatio(frac, loanValue, D);        // decimal_multiplication
        }

        // debt_minimum floor (rs:485-499). `liqDebtMinimum == 0` disables it.
        // PORT-ONLY: the floor is additionally gas-indexed — a chunk must be
        // at least CHUNK_GAS_MULT × the current gas stipend so its fixed cost
        // stays <= ~2% of its size. In gas crises this scales chunks up
        // instead of letting the auction starve (2026-08-12 study).
        uint256 dMin = _liqDebtMinimum;
        uint256 gasFloor = _gasStipendValue() * CHUNK_GAS_MULT;
        if (gasFloor > dMin) dMin = gasFloor;
        if (dMin != 0 && repayValue < dMin) {
            if (loanValue < dMin) {
                repayValue = loanValue;                       // repay all (rs:491-492)
            } else if (loanValue - dMin >= dMin) {
                repayValue = dMin;                            // partial, leave >= min (rs:493-494)
            } else {
                repayValue = loanValue;                       // repay all (rs:496-497)
            }
        }

        // credit_repay_amount = credit_price.get_amount(repay_value), clamped
        // to (0, total_debt] (rs:501-510). 0 here means "position solvent" upstream.
        creditRepayAmount = p.creditPrice == 0
            ? 0
            : MembraneMath.mulRatio(repayValue, D, p.creditPrice);
        if (creditRepayAmount > p.totalDebt) creditRepayAmount = p.totalDebt;
    }

    /// @notice Record one liquidation outcome.
    /// @dev    PROPOSAL D1 (gas): emit-only. The storage ring (qnt:153-156
    ///         stats_capped, wrap at `LIQUIDATION_STATS_CAP`) is gone; the
    ///         `StatsAppended` log is emitted with exactly the same four
    ///         arguments, in the same place in the call, as before.
    function _appendStat(LiquidationEvent memory e) internal {
        emit StatsAppended(e.positionId, e.positionOwner, e.outcome, e.debtRepaid);
    }

    /// @notice Pack (owner, positionId) into a single mapping key.
    function _timerKey(address owner_, uint256 positionId) internal pure returns (bytes32) {
        return keccak256(abi.encode(owner_, positionId));
    }

    // =================================================================
    // PROPOSAL G4a (gas) — arm the delay timer WITHOUT the liquidation
    // machinery.
    //
    // WHY. Today the only way to arm a delay timer is a full `liquidate`
    // call, which on the TimerStarted path runs `_step1_debtAccrue`,
    // `_step1_5_venueRecall` (an UNCONDITIONAL `getDeployedTo` external call,
    // even for a position with no venues), `_step2_collateralAssess`, writes
    // the timer, stashes a timer-only result and early-exits at the top of
    // `_runLiquidation` BEFORE `_step9_feeTransfer` — so the armer pays for
    // all of that and is never paid (G4b pays them).
    //
    // WHAT CHANGES, observably:
    //   * Arming no longer triggers venue recall. A position whose venues
    //     hold recallable CDT is NOT recalled at arm time; the recall still
    //     runs in full on the `liquidate` that closes the window. (`liquidate`
    //     itself is untouched — its own arm path still recalls.)
    //   * Arming no longer writes the timer-only `_lastResult` stash, appends
    //     no `StatsAppended` record and stamps no liquidation timestamp.
    //     `LiquidationTimerStarted` / `LiquidationTimerCleared` are emitted
    //     exactly as today.
    //   * The arm path REFUSES where `liquidate` would arm a timer on a
    //     position at or below `avgMaxLtv`. `liquidate`'s classification tree
    //     has no lower bound — with no timer and any LTV below the threshold
    //     it lands on `TimerStarted` and arms, healthy position or not. The
    //     arm entrypoint will not do that: `ArmNotAtRisk`. This is the single
    //     deliberate divergence from `liquidate`'s timer behaviour and it only
    //     ever REFUSES to write a timer that `liquidate` would have written.
    //
    // AUTH. Mirrors `liquidate` on this branch: PERMISSIONLESS. If `liquidate`
    // is ever gated Cdp-only, these two must be gated with it in the same
    // commit.
    // =================================================================

    /// @notice Arm the delay-window timer for one position, with none of the
    ///         liquidation machinery. Reverts (never liquidates, never
    ///         silently no-ops) unless the position is in-band with no live
    ///         timer. `msg.sender` is recorded as the armer and is what G4b
    ///         pays out of the caller fee when the window is closed.
    function armTimer(uint256 positionId, address owner_) external nonReentrant {
        _arm(positionId, owner_, msg.sender);
    }

    /// @notice Batch form of {armTimer}. Arms every listed position or reverts
    ///         — one ineligible entry reverts the whole batch, exactly as N
    ///         separate `armTimer` calls would leave the eligible ones armed
    ///         and the ineligible one reverted, but atomically.
    /// @dev    The oracle/credit-price sharing this batch exists for is NOT in
    ///         this contract: the prices come back from the CDP's
    ///         `accrueAndReadDebt` / `positionCollateral` callbacks, so the
    ///         memo that serves them has to be the CDP's own D4-narrow price
    ///         memo. Route a batch through `Cdp.armTimers` to get it; calling
    ///         this entrypoint directly resolves every position's prices live.
    function armTimers(uint256[] calldata positionIds, address[] calldata owners) external nonReentrant {
        uint256 n = positionIds.length;
        if (n != owners.length) revert ArmArrayLengthMismatch(n, owners.length);
        for (uint256 i = 0; i < n; ++i) {
            _arm(positionIds[i], owners[i], msg.sender);
        }
    }

    /// @dev The eligibility classification is the SAME decision tree as
    ///      `_step2_collateralAssess` STEP 2/3/4/5, read in the same order, on
    ///      the same two CDP reads — so a position this function arms is
    ///      exactly a position on which `liquidate` would have produced
    ///      `LiquidationOutcome.TimerStarted`, with an identical
    ///      `LiquidationTimer` written. The differences are listed on the
    ///      section header above.
    function _arm(uint256 positionId, address owner_, address armer) internal {
        if (owner_ == address(0)) revert ZeroAddress();

        ILiquidationPositionView v = positionView;
        if (address(v) == address(0)) revert InvalidPositionView();

        // Step 1 parity: the MUTATING accrual read, same call, same order.
        // `venueRecallAmount` / `venueCount` are deliberately dropped — no
        // recall happens here.
        (uint256 td, uint256 cp,,) = v.accrueAndReadDebt(positionId, owner_);
        if (td > 0 && cp == 0) revert CreditPriceZero();

        // Step 2 parity: the collateral snapshot. The four arrays are decoded
        // and discarded; only the LTV scalars and the frozen flag classify.
        (,,,, uint256 avgMaxLtv,, uint256 avgMaxThresholdToDelay, uint256 currentLtv, bool anyAssetFrozen) =
            v.positionCollateral(positionId, owner_);
        if (anyAssetFrozen) revert AssetFrozen();

        bytes32 key = _timerKey(owner_, positionId);

        // PORT-ONLY instant mode: the mode's contract is "liquidatable at the
        // line, never delayed", so no timer is EVER written for it — the same
        // refusal `_step2_collateralAssess` raises on its TimerStarted branch.
        if (_instantMode[key]) revert InstantModeNotLiquidatable();

        uint256 threshold = _immediateThreshold(avgMaxLtv, avgMaxThresholdToDelay);

        LiquidationTimer storage t = _timers[key];
        bool hasTimer = t.active;
        uint256 delay = _liquidationDelay;

        // PORT-ONLY stale-timer amnesty, mirrored EXACTLY (including the
        // `LiquidationTimerCleared` emit): a timer nobody acted on for a
        // further full delay period is evidence the position recovered, and
        // an in-band position re-arms fresh underneath it.
        if (hasTimer && block.timestamp >= uint256(t.startTime) + 2 * delay) {
            delete _timers[key];
            emit LiquidationTimerCleared(positionId, owner_);
            hasTimer = false;
        }

        // Above the window: `liquidate` fires Immediate (no timer) or
        // BrokeWindow (clears the timer). Neither writes a timer.
        if (currentLtv > threshold) revert ArmAboveWindow(currentLtv, threshold);

        if (hasTimer) {
            // Expired: `liquidate` fires DelayExpired, or SavedByDelay if the
            // position has fallen back under `avgMaxLtv`. Neither arms.
            if (block.timestamp >= uint256(t.startTime) + delay) {
                revert ArmTimerExpired(t.startTime, delay);
            }
            // Live: `liquidate` reverts `TimerActive` (in-band) or clears via
            // SavedByDelay (recovered). Neither arms.
            revert TimerActive();
        }

        // The one divergence — see the section header.
        if (currentLtv <= avgMaxLtv) revert ArmNotAtRisk(currentLtv, avgMaxLtv);

        // Byte-for-byte the write `_step2_collateralAssess` makes on the
        // TimerStarted branch, with the same event.
        _timers[key] = LiquidationTimer({active: true, startTime: uint64(block.timestamp), caller: armer});
        emit LiquidationTimerStarted(positionId, owner_, uint64(block.timestamp));
    }

    /// @notice Admin escape hatch — when `protocolFeeRecipient` is unset,
    ///         protocol fees pool here; admin sweeps to RevDist/Governance.
    function sweep(IERC20 token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
    }
}
