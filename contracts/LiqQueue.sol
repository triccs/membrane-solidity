// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math as OZMath} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from
    "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";
import {ILiqQueueLiquidate} from "./interfaces/IPhaseD.sol";
import {LiqQueueInvariants} from "./invariants/LiqQueueInvariants.sol";

/// @title  ILqVirtualDepth
/// @notice W6 Stage 3 (PORT-ONLY N4, HP-49) — the `LqProfileRegistry` surface
///         the queue reads its transmuter-backed VIRTUAL bid depth from, and
///         consumes at fill time.
/// @dev    `seedDepthOf` is the transmuter's aggregate election on
///         `(asset, tier)` — UNCLAMPED notional. `potUsable` is the HP-51
///         never-overstate ceiling shared across ALL tiers of the pot
///         (`usableCdt × 80%`), so the queue applies it as ONE budget across
///         its slot walk. `liquidateVirtual` consumes the seed and re-clamps
///         to the live `potUsable` — the authoritative fill size.
///         The queue must be wired as the registry's `liquidator`.
interface ILqVirtualDepth {
    function seedDepthOf(bytes32 asset, uint256 tier) external view returns (uint256);
    function potUsable() external view returns (uint256);

    // -----------------------------------------------------------------
    // HP-50 THE LEG BOOK (moved out of `LiqQueue`, 2026-07-25).
    //
    // The per-user shared-principal leg accounting — STATE AND LOGIC, for
    // BOTH capital sources — now lives in `LqProfileRegistry`. The queue
    // keeps ONLY its native escrowed-bid P/S machinery and the orchestration
    // that splits a premium slot across the three capital sources.
    //
    // WHY: the queue was 24,362 B with 214 B of EIP-170 headroom, and only
    // fit because of an anti-inline guard exploiting Yul-inliner behaviour.
    // The leg book measured 7,672 B of that. Moving it buys REAL structural
    // headroom and, as a bonus, makes VIRT and PHY reach the same book
    // through the same calls (they used to be asymmetric — PHY lived in the
    // queue, VIRT was mirrored into the registry through `adjustSeed`).
    // -----------------------------------------------------------------

    /// @notice Elect (or grow) ONE leg of a shared principal. `phy` selects the
    ///         capital source: `true` = direct-depositor CDT escrowed in
    ///         `LiquidationEscrow`, `false` = a Transmuter tranche position.
    ///         The queue passes its own per-queue bounds (`maxPremium`,
    ///         `minimumBid`) because the registry does not own the queue config.
    function legElect(
        bytes32 asset,
        uint256 premium,
        uint256 amount,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        bool phy,
        uint256 maxPremium,
        uint256 minimumBid
    ) external returns (uint256 bidId);

    /// @notice Shrink ONE leg. The shared principal is untouched.
    function legRetract(
        bytes32 asset,
        uint256 premium,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        uint256 amount,
        bool phy
    ) external returns (uint256 retracted);

    /// @notice Move the PHY shared principal ledger. `!up` performs the EAGER
    ///         CROSS-LEG DEPLETION FIRST, so no leg is left believing capital
    ///         that is about to walk out of the escrow door.
    /// @return principal the depositor's principal AFTER the move.
    function legPrincipalMove(address who, uint256 amount, bool up) external returns (uint256 principal);

    /// @notice Σ believed leg depth across `asset`'s tiers, under the two global
    ///         never-overstate budgets.
    function legSupply(bytes32 asset, uint256 maxPremium, uint256 potBudget, uint256 phyBudget)
        external
        view
        returns (uint256 vTotal, uint256 pTotal);

    /// @notice Believed leg depth at ONE slot, under the same two budgets.
    function legDepthAt(bytes32 asset, uint256 premium, uint256 potBudget, uint256 phyBudget)
        external
        view
        returns (uint256 vDepth, uint256 pDepth);

    /// @notice Q68 — the leg depth `legConsume` would believe at ONE slot under
    ///         a work allowance, the work it costs, and whether a leg is left out.
    function legPlan(bytes32 asset, uint256 premium, uint256 potBudget, uint256 phyBudget, uint256 work)
        external
        view
        returns (uint256 vDepth, uint256 pDepth, uint256 used, bool more);

    /// @notice Q68 — the slots of `asset` that hold a VIRT or PHY leg bid
    ///         (bit p = premium slot p). Exact: set on seat, cleared on the
    ///         last removal.
    function legMask(bytes32 asset) external view returns (uint256);

    /// @notice A principal's live leg: its registry-local bid id and remaining
    ///         believed depth. `(0, 0)` ⇒ no such leg.
    function legBidOf(address depositor, bytes32 trancheAsset, bool junior, bool phy, bytes32 asset, uint256 premium)
        external
        view
        returns (uint256 bidId, uint256 amount);

    /// @notice Distinct principals holding a leg at one slot.
    function legBidCount(bytes32 asset, uint256 premium, bool phy) external view returns (uint256);

    /// @notice Un-claimed collateral accrued to ONE leg bid.
    function legPending(bytes32 asset, uint256 bidId) external view returns (uint256);

    /// @notice Claim ONE leg bid's accrued collateral. Reverts if `claimant`
    ///         does not own it; returns 0 for an id this book does not hold.
    function legClaimBid(bytes32 asset, uint256 bidId, address claimant) external returns (uint256 owed);

    /// @notice Split ONE premium slot across escrowed / VIRT / PHY pro-rata and
    ///         FILL the two leg legs. Returns the post-shortfall numbers the
    ///         queue needs to allocate collateral.
    function legConsume(
        bytes32 asset,
        uint256 premium,
        uint256 escrowedTotal,
        uint256 cdtBudget,
        uint256 potBudget,
        uint256 phyBudget,
        uint256 work
    )
        external
        returns (
            uint256 consume,
            uint256 nPart,
            uint256 vFilled,
            uint256 pFilled,
            uint256 vRequested,
            uint256 used,
            bool more
        );

    /// @notice Attribute a filled slot's collateral back to the depositors that
    ///         funded it, at the same collateral-per-CDT rate the escrowed bids
    ///         receive. Uses the draw record `legConsume` just produced.
    function legCredit(bytes32 asset, uint256 premium, uint256 vColl, uint256 pColl) external;

    /// @notice Drain and zero a depositor's accrued leg winnings for `asset`.
    ///         Called from the queue's ordinary `claimLiquidations`.
    function legClaim(bytes32 asset, address who) external returns (uint256);

    /// @notice A principal's live PHY bidding principal.
    function biddingPrincipalOf(address who) external view returns (uint256);

    /// @notice Σ of every unconsumed PHY bidding principal.
    function biddingEscrowTotalOf() external view returns (uint256);
}

/// @title  ILqTransmuterDraw
/// @notice W6 Stage 3 (HP-51 virtual escrow) — the Transmuter surface the queue
///         PULLS the real CDT from at FILL time (the CDT stays in the pot until
///         then; it is never escrowed at `submitBid`).
/// @dev    The queue must be wired as the Transmuter's `liquidationConsumer`.
///         OWNER-CORRECTED MODEL (2026-07-22): the draw is PER-DEPOSITOR. The
///         consumed CDT comes OFF THAT DEPOSITOR'S TRANCHE POSITION (share burn
///         at the live rate — Liquity stability-pool semantics), so the ledger
///         and the physical CDT move together. The Transmuter returns what it
///         actually honoured (clamped to the depositor's remaining stake), which
///         may be less than requested; the queue attributes collateral off the
///         RETURNED number, never the requested one.
interface ILqTransmuterDraw {
    function drawForLiquidation(address user, bytes32 asset, bool junior, uint256 cdtAmount)
        external
        returns (uint256 drawn);
    /// @notice HP-50 — the depositor's live tranche principal. The queue owns the
    ///         "believed depth never exceeds the principal" bound now that the
    ///         queue asset is DECOUPLED from the tranche asset, so the bound is
    ///         checked here, per leg, against this number.
    function userStakeCdt(address user, bytes32 asset, bool junior) external view returns (uint256);
}

/// @title  ILiquidationEscrow
/// @notice PORT-ONLY (N4, owner ruling 2026-07-24) — the token-custody half of
///         the queue. `LiqQueue` holds NO tokens at rest: every pull, payout and
///         burn goes through this surface, and the escrow carries the
///         held-balance-vs-ledger runtime tripwire the queue could not afford
///         (HP-A13). See `contracts/LiquidationEscrow.sol`.
/// @dev    The queue is the escrow's ONLY authorized caller (`onlyQueue`), and
///         the binding is SET-ONCE in BOTH directions.
interface ILiquidationEscrow {
    /// @notice ONE money entrypoint for all seven custody operations. A single
    ///         calldata signature on purpose — the queue calls custody from ten
    ///         sites with 193 B of EIP-170 headroom, and seven distinct encoders
    ///         cost far more caller bytecode than the token handling this
    ///         refactor removed. See `LiquidationEscrow.move` for the slot table.
    function move(uint8 op, uint256 a, uint256 b, uint256 c) external;
    function queue() external view returns (address);
}

/// @title  LiqQueue
/// @notice Solidity port of `specs/quint/organs/liq_queue.qnt`. Per-asset
///         premium-priority bid auction. Liquidations consume bids
///         lowest-premium-first (qnt:489-490). Within a slot, payouts are
///         pro-rata via Liquity-style scalable `product / sum` snapshots
///         (qnt:492-493, 517-519).
/// @dev    Port-specific decisions:
///           1. Lowest-premium-first slot walk preserved (qnt:236, 489).
///           2. Pro-rata math uses OpenZeppelin `Math.mulDiv` with default
///              floor rounding (PRBMath is not vendored). Floor is
///              pro-protocol — bidders never receive more than their share.
///              See qnt:158-160 (Decimal::checked_mul semantics) and
///              qnt:167-181 (`scale_bid` proportional truncation).
///           3. `Liquidate` auth gate: `msg.sender == positionsContract`
///              (qnt:511 — `sender == config.positions_contract`).
///              `positionsContract` is settable post-deploy (default
///              `address(0)`), matching the Phase D wiring convention.
///           4. Implements `ILiqQueueLiquidate` from
///              `contracts/interfaces/IPhaseD.sol`.
///           5. NO `_assertRateAssurance` runtime hook — LiqQueue has no
///              rate-assurance per the port plan. Invariant predicates
///              run only from the Foundry handler.
///
///         Storage layout note: Quint stores slots as `List[PremiumSlot]`
///         indexed by integer premium 0..max. Solidity uses
///         `mapping(uint256 => PremiumSlot)` keyed identically, plus the
///         per-queue `max_premium` upper bound (qnt:262-298, 558-562).
///         Bid lookup is O(1) via a per-asset `bidId -> location` index
///         keyed by Quint's `q.current_bid_id` (qnt:578-581).
///
///         REMEDIATION NOTES (2026-05-17 Rust-parity pass; closes CL-5 +
///         LQ-D-12; supersedes the prior 2026-05-10 pass on `_partialDraw`):
///         - CL-5 / LQ-D-12: `_partialDraw` is now O(1) — it no longer
///           walks `s.bids[]`. The Rust reference (`bid.rs:591-680`
///           `execute_pool_liquidation`) updates only the slot's
///           `product_snapshot` / `sum_snapshot` / `total_bid_amount`,
///           then writes `epoch_scale_sum[epoch][scale] = sum_snapshot`.
///           Per-bid live principal + accrued collateral are computed on
///           read via `calculateRemainingBid` (port of Rust
///           `calculate_remaining_bid`, bid.rs:862-913) + two-portion
///           collateral recovery via `_calculateLiquidatedCollateral`
///           (port of Rust `calculate_liquidated_collateral`,
///           bid.rs:779-834). This closes the deferred LQ-D-12
///           cross-epoch claim path; cross-scale (1e9 scale-bump) reads
///           now wire through the second-portion path.
///         - LQ-D-01 / Finding #1: `_drainSlot` keeps the CL-1
///           "pre-accrue + per-bidder aggregate" pattern. Bids are
///           popped out of `s.bids[]` + `bidIndex`; their accrued
///           collateral is rolled into `claimableCollateral[asset][bidder]`.
///           Drain pre-accrual now uses the same compute-on-read path so
///           the live-amount + collateral computation is identical
///           regardless of which exit path (drain vs partial vs claim)
///           fires.
///         - LQ-D-02 / Finding #2: `liquidate` now PULLS `sentAmount` of
///           the collateral ERC20 from the caller (the positions contract).
///           Bidders' burnt CDT is backed by collateral physically held
///           in this contract.
///         - LQ-D-03: `_processWaitingBids` lazy-promotes waiting → active
///           at the head of every `liquidate` slot walk.
///         - LQ-D-08 / Finding #16: `submitBid` enforces
///           `bidAmount >= config.minimumBid`. Dust-bid spam DoS surface
///           closed.
///         - LQ-D-04: `retractBid` rejects residual below `minimumBid`.
///         - Finding #3 / Finding #4: `ReentrancyGuard` added on every
///           external state-changing surface; payout paths can no longer
///           re-enter via ERC777-style collateral hooks.
///         - Finding #5: `claimLiquidations` requires strictly-increasing
///           bid ids, eliminating duplicate-id griefing.
contract LiqQueue is MembraneAccessControl, ReentrancyGuardTransient, ILiqQueueLiquidate {
    using Tokenfactory for IERC20;

    // =================================================================
    // Constants — qnt:32-35
    // =================================================================

    // -----------------------------------------------------------------
    // Q68 — THE PREMIUM GRID (PORT-ONLY; the Rust queue has 1 % steps).
    // A "premium" argument, field or event value in this contract is a SLOT
    // INDEX, not a percent. The rate of a slot is `premiumOf(slot)`:
    //   slots 0..9   ->  0, 10, 20, .. 90 bp   (10 bp steps below 1 %)
    //   slot  10+k   ->  (1 + k) %              (1 % steps from 1 %)
    // so 30 % is slot 39 and the 50 % ceiling is slot 59. Fine steps stop at
    // 1 % because above it standing bids fragment over more slots and the
    // extra keeper gas exceeds the borrower saving (membrane-board Q62, Q68).
    // -----------------------------------------------------------------
    /// @notice Slots below 1 % (10 bp apart).
    uint256 public constant FINE_SLOTS = 10;
    /// @notice qnt:32 — lowest allowed `maxPremium` (a slot index).
    uint256 public constant MIN_PREMIUM = 1;
    /// @notice qnt:33 — highest allowed `maxPremium`: slot 59 = 50 %
    ///         (Rust `MAX_PREMIUM = 50`, in the grid's slot units).
    uint256 public constant MAX_PREMIUM = 59;

    /// @notice The premium of slot `slot` as a WAD fraction (1e16 = 1 %).
    function premiumOf(uint256 slot) public pure returns (uint256) {
        return slot < FINE_SLOTS ? slot * 1e15 : (slot - (FINE_SLOTS - 1)) * 1e16;
    }
    /// @notice qnt:34 — `MIN_BID_THRESHOLD = 1_000_000`.
    /// @dev    PORT NOTE (LQ-D-06): inherited from Quint's unitless
    ///         integer model. At 18-decimal CDT this floor is
    ///         ~1e-12 CDT — effectively zero, deliberately permissive
    ///         so dust-tier per-queue thresholds remain settable for
    ///         test harnesses. Production deployments should set
    ///         `bidThreshold_` well above this floor (e.g., ≥ 1 CDT).
    uint256 public constant MIN_BID_THRESHOLD = 1_000_000;
    /// @notice 1,000,000 CDT — upper bound governance can set on a
    ///         queue's `bidThreshold` (the active-vs-waiting boundary).
    /// @dev    REMEDIATION (LQ-D-06 / Stream 5.1 scaling fix): the
    ///         original port inherited `10_000_000` raw integer from
    ///         Quint's unitless model, which at 18-decimal CDT is
    ///         1e-11 CDT — meaningless. Bumped to 1_000_000 × 1e18
    ///         so queues can absorb realistic active-slot capacity
    ///         (1M CDT) before pushing bids into the waiting queue.
    ///         The lower bound (`MIN_BID_THRESHOLD`) is intentionally
    ///         left at 1e6 to preserve permissive test-harness setup;
    ///         production deploys MUST set thresholds well above the
    ///         dust floor.
    uint256 public constant MAX_BID_THRESHOLD = 1_000_000 ether;

    /// @notice Liquity-style scale-bump factor. Rust uses `U256::from(1e9)`
    ///         in `execute_pool_liquidation` (bid.rs:674, 677) and the
    ///         matching divisor in `calculate_liquidated_collateral`
    ///         (bid.rs:811). Holding the constant local keeps the magic
    ///         number traceable to the Rust source.
    uint256 public constant SCALE_FACTOR = 1_000_000_000;

    /// @notice PROPOSAL D15 FIXUP2 — the level at which `_foldPending` RESETS a
    ///         tier's draw counters to 0 instead of advancing the settled prefix.
    ///         2^127 ≈ 1.7e38 wei of LIFETIME draws into one tier, i.e. ~1.7e20
    ///         whole tokens at 18 decimals: never reached in practice, which is
    ///         the point — the counters keep the cheap non-zero→non-zero SSTORE
    ///         on the liquidation path, and the reset exists only to make the
    ///         `CumulativeDrawOverflow` cliff at 2^128 unreachable BY
    ///         ACCUMULATION (see `_foldPending`).
    uint128 internal constant CUM_RESET_THRESHOLD = uint128(1) << 127;

    // =================================================================
    // Types — qnt:40-86
    // =================================================================

    /// @notice qnt:40-51 — `Bid`. `wait_end == 0` means "active" (Quint
    ///         `None`); a non-zero `wait_end` means "waiting until t".
    struct Bid {
        address user;
        uint256 id;
        uint256 amount;
        uint256 liqPremium;
        uint256 productSnapshot;
        uint256 sumSnapshot;
        uint256 pendingLiquidatedCollateral;
        uint64 waitEnd; // 0 ⇒ active; nonzero ⇒ waiting until that timestamp
        bool waiting; // true iff this bid is in waiting_bids list
        /// @notice W6 (HP-49/51) — VIRTUAL (transmuter-backed) bids only: which
        ///         side of the depositor's tranche backs this bid. Meaningless
        ///         (and always false) for ordinary escrowed bids.
        bool junior;
        uint256 epochSnapshot;
        uint256 scaleSnapshot;
        /// @notice HP-50 — VIRTUAL bids only: the TRANCHE asset whose position
        ///         escrows this bid, which is DECOUPLED from the queue asset the
        ///         bid sits in. A WETH-tranche stake can back a WBTC-queue bid.
        ///         `bytes32(0)` for escrowed and for direct-depositor (PHY) bids.
        bytes32 trancheAsset;
    }

    /// @notice qnt:53-66 — `PremiumSlot`. Stored per (asset, premium).
    /// @dev    PROPOSAL D15 (deferred settlement): `totalBidAmount` stays EAGER —
    ///         a liquidation debits it on the spot, so effective tier capacity,
    ///         `totalBidSupply()`, `escrowedBidSupply()`, the R1 masked supply
    ///         walk and the drain test all read it unchanged. What is DEFERRED is
    ///         the Liquity index work: `sumSnapshot`, `productSnapshot`,
    ///         `currentEpoch`, `currentScale` and `epochScaleSum[...]` are folded
    ///         ("flushed") once, before the tier's NEXT bid-set change, from the
    ///         two cumulative counters below.
    struct PremiumSlot {
        Bid[] bids;
        Bid[] waitingBids;
        uint256 liqPremium;
        uint256 sumSnapshot;
        uint256 productSnapshot;
        /// @dev PROPOSAL D15 — narrowed from `uint256` so `liveBids` shares its
        ///      slot. 2^224 is 2.7e67, ~43 orders of magnitude above
        ///      `MAX_BID_THRESHOLD`; the two growth sites still check it rather
        ///      than narrow silently.
        uint224 totalBidAmount;
        /// @notice PROPOSAL D15 — the number of bids in `bids[]` that are still
        ///         MEMBERS of the tier's live set, i.e. exactly what
        ///         `bids.length` was before D15. It differs from `bids.length`
        ///         only by the dead old-epoch records a deferred drain leaves
        ///         behind, and it is what every liveness test must use.
        ///
        ///         LOAD-BEARING: `_consumeSlotLegs` gates a tier's consumable
        ///         depth on it. Gating on `bids.length` instead would let a
        ///         DUST-ONLY tier (no live bids, floor residue left in
        ///         `totalBidAmount` by the last full retract — GAS_DECISIONS F3)
        ///         be consumed the moment a dead record sat in its array, and a
        ///         767-wei "fill" would then be allocated the WHOLE `sentAmount`
        ///         by the pro-rata split. The differential caught exactly that.
        ///
        ///         It shares `totalBidAmount`'s slot on purpose: the consume walk
        ///         reads both in ONE SLOAD where it used to read the array-length
        ///         slot and the total separately.
        uint32 liveBids;
        uint64 lastTotal;
        uint256 currentEpoch;
        uint256 currentScale;
        uint256 residueCollateral;
        uint256 residueBid;
        /// PROPOSAL D15 — CDT / collateral drawn from this tier over its
        /// LIFETIME. Written by `_recordDraw` on the liquidation path; ONE
        /// packed slot, and MONOTONE NON-DECREASING (the only exception is the
        /// `CUM_RESET_THRESHOLD` reset in `_foldPending`, which zeroes this pair
        /// and `set*` together so the difference below is preserved).
        /// FIXUP2: the counters are deliberately NOT zeroed at every fold. A
        /// zero-at-fold cycles this slot 0→non-zero→0 forever, so the first draw
        /// of EVERY era pays a 20k zero→non-zero SSTORE on the LIQUIDATION path
        /// instead of a 2.9k non-zero→non-zero one (+17.1k per era). Keeping the
        /// prefix scheme keeps that 2.9k; the 2^128 cliff is closed by the
        /// threshold reset instead. See `_foldPending`.
        uint128 cumCdt;
        uint128 cumColl;
        /// PROPOSAL D15 — the prefix of (`cumCdt`, `cumColl`) already folded into
        /// the indexes above. `pending = cum - set`; a tier is fully
        /// pending-drained exactly when `totalBidAmount == 0` with pending > 0.
        /// Also monotone non-decreasing, and `set <= cum` always: `_foldPending`
        /// is its only writer and it either assigns the just-read `cum` or
        /// zeroes both pairs at once.
        uint128 setCdt;
        uint128 setColl;
    }

    /// @notice PROPOSAL D15 — one tier's state with its pending draws FOLDED IN,
    ///         computed on read. `_foldPending` writes exactly this struct back to
    ///         storage; every view and every per-bid calculation consumes it, so a
    ///         reader can never see half-settled indexes.
    /// @dev    `keyEpoch`/`keyScale`/`keySum` carry the single `epochScaleSum`
    ///         entry the fold would rewrite — the one at the PRE-fold (epoch,
    ///         scale). Nothing else in that map can move, because a fold only ever
    ///         advances from the live (epoch, scale) forwards.
    struct SlotView {
        uint256 total;
        uint256 product;
        uint256 sum;
        uint256 epoch;
        uint256 scale;
        uint256 keyEpoch;
        uint256 keyScale;
        uint256 keySum;
        bool dirty;
    }

    /// @notice qnt:68-74 — `Queue`. One per `bid_for_denom` asset.
    struct Queue {
        bytes32 bidForDenom;
        uint256 maxPremium;
        uint256 currentBidId;
        uint256 bidThreshold;
        bool exists;
    }

    /// @notice qnt:76-86 — `Config`. The Quint `added_assets` list is
    ///         derivable from the `queues` keys; we drop the explicit
    ///         field to avoid storage duplication. `bid_asset` is the
    ///         CDT ERC20 — held as an `IERC20` for direct token plumbing.
    struct Config {
        address positionsContract; // qnt:79; settable post-deploy.
        address osmosisProxyContract; // qnt:80; informational, no calls
        uint64 waitingPeriod; // qnt:84
        IERC20 bidAsset; // qnt:85 ("cdt")
        uint256 minimumBid; // qnt:85
        uint256 maximumWaitingBids; // qnt:86
    }

    /// @notice O(1) bid-id → location index. Per Quint, `current_bid_id`
    ///         is monotone per queue (qnt:579) so we key by `(asset,id)`.
    struct BidLoc {
        uint256 premium;
        uint256 indexPlusOne; // 0 ⇒ not present; otherwise index = -1
        bool waiting;
        bool exists;
    }

    /// @notice W6 Stage 3 — per-`liquidate()` running state for the transmuter-
    ///         backed VIRTUAL bids. Memory-only; never stored.
    /// @dev    `potBudget` is the HP-51 never-overstate ceiling (`potUsable()` =
    ///         usable pot × 80%), read ONCE and spent down across the slot walk
    ///         because a SINGLE pot backs every tier of every asset — that is the
    ///         cross-asset never-overstate seam. `drawn` carries the per-virtual-
    ///         bid CDT actually pulled for the slot currently being filled, so the
    ///         collateral pass can attribute winnings to the SAME depositors in
    ///         the SAME proportion.
    ///
    ///         There is NO junior-first ordering (deleted, owner 2026-07-22:
    ///         "junior first is unnecessary. from the user perspective its all
    ///         prorata") and NO recycle sink — won collateral belongs to the
    ///         depositor and is claimed through `claimLiquidations`.
    struct _VirtualWalk {
        bool active;
        // H6: the collateral sent for this call, the fill's value at the
        // oracle price (CDT), and the collateral allocated so far.
        uint256 sent;
        uint256 gross;
        uint256 allocated;
        uint256 potBudget;
        uint256[] drawn;
        /// @notice HP-50 — the same, for the DIRECT-DEPOSITOR (PHY) leg, whose
        ///         escrow is already inside this contract (no external draw).
        uint256[] drawnPhy;
        /// @notice HP-50 — the direct-depositor analogue of `potBudget`: the Σ
        ///         of every unconsumed bidding principal, read ONCE and spent
        ///         down across the walk. A principal is committed IN FULL to
        ///         every leg it elects, so summing per-slot elections WITHOUT a
        ///         global budget would advertise the same CDT several times —
        ///         the exact overstatement the HP-50 rule forbids, and the same
        ///         reason `potBudget` exists on the virtual side.
        uint256 phyBudget;
        /// @notice N4 — running Σ of what each shadow leg actually delivered
        ///         across the WHOLE walk. The STEP 5 burn is delegated to
        ///         `LiquidationEscrow`, which must debit the right ledger for
        ///         each source: the VIRT share was drawn from the Transmuter
        ///         into THIS contract moments ago (burned from here), the PHY
        ///         share and the escrowed remainder both sit in the escrow.
        ///         `ordinary = cdtConsumed - virtFilled - phyFilled`.
        uint256 virtFilled;
        uint256 phyFilled;
        /// @notice The two bounds of a PLAN (`_reach`): the collateral value
        ///         the fill may cost, and the work allowance. Carried in the
        ///         struct, not as arguments, so the fill path and the preview
        ///         share ONE compiled copy of the plan. (As literal arguments
        ///         the optimizer cloned `_reach` for `liquidate`'s constants.)
        uint256 capGross;
        uint256 capWork;
    }

    /// @notice HP-50 — per-slot split of one liquidation across the THREE
    ///         capital sources that share a premium: ordinary escrowed bids,
    ///         transmuter-backed VIRT legs, and direct-depositor PHY legs. There
    ///         is NO priority between them; consumption is strictly pro-rata by
    ///         depth, so collateral-per-CDT is identical for all three.
    struct _SlotFill {
        uint256 consume; // total CDT this slot delivers (post-shortfall)
        uint256 nPart; // escrowed share
        uint256 vFilled; // VIRT share actually honoured
        uint256 pFilled; // PHY share actually honoured
        uint256 slotTotal; // escrowed depth at entry (drain-vs-partial test)
        uint256 vRequested; // VIRT share asked for before shortfalls
        uint256 work; // Q68: work points the two legs cost
        bool more; // Q68: a leg bid of this slot did not fit the allowance
    }

    // =================================================================
    // Storage — qnt:91-97
    // =================================================================

    /// @notice qnt:91 — `config`.
    Config public config;

    /// @notice qnt:92 — `queues: Denom -> Queue`.
    mapping(bytes32 => Queue) internal queues;

    /// @notice Per-(asset, premium) slot. Premium index ∈ [0, q.maxPremium].
    mapping(bytes32 => mapping(uint256 => PremiumSlot)) internal slots;

    /// @notice qnt:96 / Rust `state.rs::EPOCH_SCALE_SUM` — per-(asset,
    ///         premium, epoch, scale) snapshot of the slot's `sumSnapshot`
    ///         at the point the (epoch, scale) closed. Key is
    ///         `keccak256(asset, premium, epoch, scale)`.
    /// @dev    REMEDIATION (CL-5 / LQ-D-12): consulted by
    ///         `_calculateLiquidatedCollateral` (port of Rust
    ///         `calculate_liquidated_collateral`, bid.rs:779-834) to recover
    ///         collateral accrued across epoch / scale boundaries via the
    ///         Liquity two-portion formula:
    ///           first_portion  = reference_sum - bid.sumSnapshot
    ///           second_portion = (next_scale_sum - reference_sum) / 1e9
    ///         PROPOSAL D15: written by `_foldPending` (bid.rs:651-658
    ///         `store_epoch_scale_sum`) — the single entry at the PRE-fold
    ///         (epoch, scale) — on the tier's next bid-set change, NOT on the
    ///         liquidation path. Pre-D15 it was written by `_partialDraw` on
    ///         every liquidation and by `_drainSlot` at the drain site.
    mapping(bytes32 => uint256) public epochScaleSum;

    /// @notice O(1) bid lookup index per asset.
    mapping(bytes32 => mapping(uint256 => BidLoc)) internal bidIndex;

    /// @notice Per-asset collateral ERC20. Set at `addQueue`.
    mapping(bytes32 => IERC20) public collateralToken;

    /// @notice The wired LtvDisco identity — a third `addQueue` authoriser
    ///         alongside owner/positions (autonomous STEP BA-7 self-wire,
    ///         AAW-R3). Owner-set, launch-window only (dies at renounce).
    address public ltvDiscoContract;

    /// @notice Per-asset, per-bidder aggregate of liquidation collateral that
    ///         had been moved out of the `bids[]` storage by `_drainSlot`.
    /// @dev    PROPOSAL D15: WRITE-NEVER on a fresh deploy (`_drainSlot` is
    ///         gone). Kept, with its getter, for ABI stability.
    /// @dev    REMEDIATION (M1-LQ-1): once a bid is fully drained, its
    ///         pre-accrued `pendingLiquidatedCollateral` is rolled into this
    ///         aggregate (keyed by bidder) and the bid record is removed from
    ///         `bids[]` + `bidIndex`. This prevents the slot's `bids[]` from
    ///         growing unboundedly across repeated drain cycles (the original
    ///         LQ-D-01 fix kept drained bids alive, which let an attacker
    ///         spam dust drains until liquidation gas-OOM'd). `claimLiquidations`
    ///         drains this aggregate for the caller at every call.
    mapping(bytes32 => mapping(address => uint256)) public claimableCollateral;

    // -----------------------------------------------------------------
    // W6 Stage 3 (PORT-ONLY N4) — transmuter-backed VIRTUAL bids inside the
    // queue. docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md, HP-49/50/51.
    //
    // OWNER-CORRECTED MODEL (2026-07-22). A tranche depositor's election is an
    // ORDINARY PER-USER BID:
    //   * `Transmuter.toggleLqBid` creates/updates a REAL `Bid` record whose
    //     `Bid.user` IS THE DEPOSITOR, at the premium the depositor elected.
    //   * Consumption inside a premium slot is PRO-RATA across every bid at
    //     that premium — escrowed and virtual alike, at one identical
    //     collateral-per-CDT rate. There is NO junior/senior priority: the
    //     premium ladder is the only ordering.
    //   * Won collateral belongs to the DEPOSITOR and is claimed through the
    //     ordinary `claimLiquidations` path. The tranche earns NOTHING from
    //     this; there is no recycle.
    //
    // The ONE special case is HP-51 VIRTUAL ESCROW: the CDT stays in the
    // transmuter pot, so the bid is not escrowed at submit. Depth is believed
    // only up to `pot × 80%` (re-queried live, ONE budget across every tier of
    // every asset — the cross-asset never-overstate seam) and the real CDT is
    // PULLED AT FILL TIME via `drawForLiquidation`, which BURNS THE DEPOSITOR'S
    // SHARES for exactly the CDT that left.
    //
    // STORAGE SHAPE (2026-07-25): leg bids USED to live in a shadow premium
    // index of this contract's own `slots`, riding the escrowed-bid primitives.
    // They no longer do — the whole leg book moved to `LqProfileRegistry` (see
    // `ILqVirtualDepth` above for why). What survives here is the ORCHESTRATION:
    // this contract still owns the pro-rata split of a premium slot across the
    // three capital sources, the collateral pricing, the custody instructions
    // and the burn. `bidIndex` / `slots` / `_removeBid` / `_accrueBid` are now
    // ESCROWED-BIDS-ONLY, which is why `claimLiquidations` and
    // `pendingCollateral` fall through to the registry on an id they do not
    // recognise.
    // -----------------------------------------------------------------

    /// @notice Shadow slot index for the VIRT leg. Far above `MAX_PREMIUM` (50)
    ///         so a real premium can never collide.
    /// @dev    The leg book keys by this in `LqProfileRegistry`; the constant is
    ///         mirrored here because it is part of this contract's published
    ///         surface (tests and tooling address legs through it).
    uint256 public constant VIRTUAL_SLOT_BASE = 1_000_000;

    /// @notice The `LqProfileRegistry` depth ledger. `address(0)` ⇒ virtual
    ///         depth is zero everywhere and the queue behaves exactly as it did
    ///         pre-W6 (every existing unit graph is behaviour-identical).
    ILqVirtualDepth public lqRegistry;

    /// @notice The Transmuter whose tranche positions back the virtual bids. It
    ///         is both the only authorized writer of virtual bids
    ///         (`submitVirtualBid` / `retractVirtualBid`) and the source of the
    ///         drawn CDT. The queue must be its `liquidationConsumer`.
    ///         `address(0)` ⇒ no virtual depth.
    ILqTransmuterDraw public lqTransmuter;

    /// @notice PORT-ONLY (N4, owner ruling 2026-07-24) — the ONLY custodian of
    ///         this queue's tokens. Every CDT pull / payout / burn and every
    ///         collateral payout is delegated to it, so this contract holds NO
    ///         tokens at rest and is pure logic.
    /// @dev    IMMUTABLE, taken in the constructor rather than a post-deploy
    ///         `setEscrow`. Two reasons, in order of importance:
    ///           1. There is then NO window in which the queue is live and
    ///              custody is missing or re-pointable. A settable custodian is
    ///              a standing "move everyone's escrow" lever; a constructor
    ///              argument is not.
    ///           2. EIP-170. The setter, its owner gate, its set-once guard and
    ///              the `address(0)` check at every money path measured ~200 B,
    ///              which this contract does not have (see `_move`).
    ///         The binding is still mutual and still set-once: the escrow's own
    ///         `setQueue` closes the loop, and the deploy script asserts both
    ///         directions point at each other.
    ILiquidationEscrow public immutable escrow;

    // -----------------------------------------------------------------
    // HP-50 — SHARED-PRINCIPAL CROSS-ASSET BIDDING (owner ruling 2026-07-22)
    //
    // ONE principal is committed IN FULL to EVERY leg it elects — it is NOT
    // split across them. A principal `P` elected on `(WETH,t1)`, `(WBTC,t2)`
    // and `(ATOM,t1)` makes each of those three slots see depth `P`. When a
    // liquidation on WETH consumes `X`, the principal becomes `P-X` and the
    // OTHER TWO legs must IMMEDIATELY see depth `P-X`. That EAGER CROSS-LEG
    // DEPLETION (`_depleteOtherLegs`) is the whole point, and the safety
    // property it buys is:
    //
    //     Σ(fills across ALL legs of a principal)  <=  that principal
    //
    // Proof sketch (maintained by construction): let `P` be the live principal
    // and `d_i` the believed depth of leg `i`. Election enforces `d_i <= P`.
    // A fill of `X` on leg `j` requires `X <= d_j <= P`; afterwards `P' = P-X`
    // and EVERY `d_i' = sat(d_i - X) <= P - X = P'`. So the bound is an
    // inductive invariant, `P` never goes negative, and the cumulative fill is
    // bounded by the initial principal.
    //
    // TWO CAPITAL SOURCES, IDENTICAL PRINCIPAL ACCOUNTING, DIFFERENT ESCROW
    // LOCATION (HP-53):
    //   * VIRT (`VIRTUAL_SLOT_BASE`) — the principal is a Transmuter tranche
    //     position `(trancheAsset, junior)`. It stays in the Transmuter and is
    //     drawn at fill by `drawForLiquidation`, which burns that depositor's
    //     shares for exactly the CDT that left (the C6 fix).
    //   * PHY  (`PHY_SLOT_BASE`) — the principal is CDT the depositor pushed
    //     into the `LiquidationEscrow` via `depositForBidding` (N4 — it used to
    //     be escrowed in the queue itself). At fill there is no external draw:
    //     the escrow spends that principal and burns it exactly as it burns
    //     ordinary bidder CDT.
    //
    // The PHY escrow ledger (`biddingPrincipal` / `biddingEscrowTotal`) is
    // kept STRICTLY DISJOINT from the `submitBid` escrow (which lives in the
    // real slots' `totalBidAmount`): no code path writes both, and the
    // invariant
    //   `cdt.balanceOf(escrow) >= escrow.ordinaryEscrowTotal + escrow.biddingEscrowTotal`
    // proves they never overlap or leak. N4 (2026-07-24): the CDT itself sits
    // in `LiquidationEscrow`, which mirrors both ledgers and asserts that
    // inequality ONCHAIN on every money path (HP-A13).
    //
    // 2026-07-25 — THE LEG BOOK MOVED. The per-user leg accounting for BOTH
    // capital sources (the leg list, the leg→bid index, the leg bid records,
    // the PHY principal ledger and the eager cross-leg depletion) now lives in
    // `LqProfileRegistry`. It measured 7,672 B here, against 214 B of EIP-170
    // headroom that only existed because of an anti-inline guard leaning on
    // Yul-inliner behaviour. The guarantees are UNCHANGED and are now enforced
    // in ONE place for both sources instead of two:
    //   * one principal committed IN FULL to every elected leg,
    //   * a fill on any leg EAGERLY shrinks belief on all its other legs,
    //   * Σ fills across a principal's legs <= that principal,
    //   * believed depth on any leg <= remaining principal.
    // What stays HERE is the escrowed-bid P/S machinery and the orchestration
    // that splits a premium slot pro-rata across the three capital sources —
    // plus the two things the registry cannot own: custody instructions to
    // `LiquidationEscrow` (`onlyQueue`) and the Transmuter draw
    // (`msg.sender == liquidationConsumer`, frozen at this address).
    // -----------------------------------------------------------------

    /// @notice Shadow premium index for the DIRECT-DEPOSITOR (PHY) leg. Far
    ///         above `VIRTUAL_SLOT_BASE` so the three legs of a premium can
    ///         never collide. Kept here as the frozen ABI constant the registry
    ///         keys its PHY book by.
    uint256 public constant PHY_SLOT_BASE = 2_000_000;

    /// @notice Per-principal cap on elected legs. The eager cross-leg patch is
    ///         an O(legs) walk executed per filled bid, so it must be bounded.
    ///         Enforced in `LqProfileRegistry`; mirrored here because it is part
    ///         of this contract's published surface.
    uint256 public constant MAX_LEGS_PER_PRINCIPAL = 8;

    /// @notice SET-ONCE guard for the Stage-3 wiring.
    bool internal _lqBackstopWired;

    // -----------------------------------------------------------------
    // R1 — TIER-OCCUPANCY INDEX (PORT-ONLY; NO RUST COUNTERPART).
    //
    // Two per-asset bitmaps over the premium index. NOTE the ACTIVE bit is an
    // OR over BOTH pieces of a tier's escrowed state, not just the array:
    //   bit p of `activeTierMask[asset]`  is set  <=>
    //        slots[asset][p].bids.length > 0 || slots[asset][p].totalBidAmount > 0
    //   bit p of `waitingTierMask[asset]` is set  <=>
    //        slots[asset][p].waitingBids.length > 0
    //
    // WHY the OR (and NOT `bids.length > 0` alone): `totalBidAmount` can
    // outlive the last bid as DUST. `_accrueBid` materialises a bid's live
    // principal with a FLOORING `mulDiv`, and `retractBid` debits only that
    // floored amount from `totalBidAmount` before popping the bid, so after a
    // partial draw a full retract of the last bid can leave `bids.length == 0`
    // with `totalBidAmount == 1 wei`. That dust is PRE-EXISTING behaviour —
    // the naive supply sum counts it and the next bid pushed into the tier
    // inherits it — and NOTHING here zeroes it. Defining the bit as the OR is
    // what makes the masked `_totalBidSupply` equal the naive Σ in EVERY
    // reachable state, and keeps the STEP-4 skip exact (a dust-only tier keeps
    // its bit, is visited, and `_consumeSlotLegs` returns `consume == 0` there
    // exactly as before).
    //
    // INVARIANT (fuzz-enforced — LQ.inv_active_mask_matches_bids /
    // LQ.inv_waiting_mask_matches_waiting_bids in
    // test/invariants/LiqQueueInvariants.t.sol): bit set <=> the predicate
    // above, for EVERY p in [0, MAX_PREMIUM]. The masks track REAL storage and
    // are deliberately INDEPENDENT of the queue's current `maxPremium`:
    // `updateQueue` may shrink it, and tiers above the new max keep both their
    // bids and their bits. They are excluded from every walk by
    // `_rangeMask(q.maxPremium)`, which is exactly how the `p <= maxPremium`
    // loop bound excludes them today — so a shrink-then-grow restores the tier
    // untouched.
    //
    // CONSULTED BY exactly three walks:
    //   1. `liquidate` STEP 3, the waiting-bid promotion walk — skips tiers
    //      with no waiting bids (`_processWaitingBids` is a no-op there).
    //   2. `_totalBidSupply` — sums `totalBidAmount` only over occupied tiers
    //      (exact by construction: a cleared bit means `totalBidAmount == 0`,
    //      since that field only becomes non-zero at the two push sites, which
    //      both set the bit, and PROPOSAL D15 `_recordDraw` zeroes it BEFORE
    //      the sync, where `_drainSlot` used to).
    //   3. `liquidate` STEP 4, the consume walk — but ONLY while the
    //      LqProfileRegistry is UNWIRED. With the registry wired the walk
    //      stays FULL: a tier with zero escrowed bids can still carry VIRT /
    //      PHY legs (`LqProfileRegistry`: slotDepth = escrowedTotal + vDepth
    //      + pDepth), and skipping it would silently drop that depth.
    //
    // This is a pure gas index. It changes no fill order, no amount consumed,
    // no promotion, no view result and no revert.
    // -----------------------------------------------------------------

    /// @notice PORT-ONLY (R1) tier-occupancy index over the ACTIVE bid lists.
    mapping(bytes32 => uint256) internal activeTierMask;

    /// @notice PORT-ONLY (R1) tier-occupancy index over the WAITING bid lists.
    mapping(bytes32 => uint256) internal waitingTierMask;

    // -----------------------------------------------------------------
    // Q68 (R55) — THE WORK CAP OF ONE `liquidate` CALL.
    //
    // On the curator line one call could be made to cost more than the
    // EIP-7825 per-transaction gas cap (16,777,216): 31 slots of minimum bids
    // cost 16.1M, 201 dust bids in ONE slot cost 12.6M, and one slot at the
    // leg caps cost 32.8M. PR #37 answered with a WORK budget for the walk.
    // One work point is about 1,000 gas.
    //
    // Q89 merge (2026-11-15) — what the budget counts on the merged queue.
    // `master`'s PROPOSAL D15 (deferred settlement) removed the loop over
    // bid records from every draw, so an escrowed slot now costs the same
    // whatever it holds. The budget therefore counts:
    //   * a consumed slot with escrowed depth: `W_SLOT`, flat (no per-bid
    //     term, no 1-wei hold-back; see `_slotPlan`);
    //   * leg bids: what `LqProfileRegistry` charges for them (the leg book
    //     still fills leg by leg);
    //   * at most `PROMOTE_MAX` waiting bids are promoted per call (outside
    //     the budget, so the preview stays exact).
    //
    // When the next slot does not fit, the walk STOPS (it never skips to a
    // worse premium). Nothing is stored: consumed depth is gone, so the next
    // call resumes at the lowest slot that still holds depth.
    // `liquidationReach` runs the same plan as a view, and the engine sizes
    // its seizure and its fee from it.
    // -----------------------------------------------------------------
    /// @notice Work points one `liquidate` call may spend.
    uint256 public constant WALK_WORK_BUDGET = 5700;
    uint256 internal constant W_SLOT = 90;
    uint256 internal constant PROMOTE_MAX = 2;

    /// @notice Q68 — NON-EMPTY-SLOT BITMAP. Bit `p` is set while slot `p` holds
    ///         escrowed state: an active bid record or residual depth, or a
    ///         waiting bid.
    /// @dev    Q89 merge: PR #37 stored this as its own `slotMask` mapping.
    ///         `master` already keeps the same information exactly, as two
    ///         fuzz-checked indexes (R1: `activeTierMask`, `waitingTierMask`),
    ///         so the stored copy is not carried over and this getter returns
    ///         their union. The ABI (`slotMask(bytes32)`) is unchanged.
    function slotMask(bytes32 asset) public view returns (uint256) {
        return activeTierMask[asset] | waitingTierMask[asset];
    }

    /// @dev Index of the lowest set bit. `m` must be non-zero.
    function _lsb(uint256 m) internal pure returns (uint256) {
        unchecked {
            return OZMath.log2(m & (~m + 1));
        }
    }


    // =================================================================
    // Events
    // =================================================================

    event QueueAdded(bytes32 indexed asset, uint256 maxPremium, uint256 bidThreshold);
    event QueueUpdated(bytes32 indexed asset, uint256 maxPremium, uint256 bidThreshold);
    event ConfigUpdated();
    event BidSubmitted(
        bytes32 indexed asset,
        uint256 indexed bidId,
        address indexed user,
        uint256 premium,
        uint256 amount,
        bool waiting
    );
    event BidRetracted(bytes32 indexed asset, uint256 indexed bidId, address indexed user, uint256 amount);
    event SlotConsumed(bytes32 indexed asset, uint256 indexed premium, uint256 cdtConsumed, uint256 collateralAllocated);
    event SlotDrained(bytes32 indexed asset, uint256 indexed premium, uint256 closingEpoch);
    event WaitingBidActivated(bytes32 indexed asset, uint256 indexed bidId, uint256 premium);
    event Liquidated(bytes32 indexed asset, uint256 cdtConsumed, uint256 collateralSold);
    event LiquidationsClaimed(bytes32 indexed asset, address indexed user, uint256 collateral);
    event PositionsContractUpdated(address previous, address current);
    event LtvDiscoContractUpdated(address previous, address current);
    /// @notice REMEDIATION (M1-LQ-1): emitted when `_drainSlot` migrated a
    ///         drained bid's pending collateral into `claimableCollateral`.
    ///         PROPOSAL D15: NEVER EMITTED on a fresh deploy — the drain no
    ///         longer walks the tier, so the collateral stays on the bid's own
    ///         `pendingLiquidatedCollateral`. Kept for ABI stability.
    event DrainedClaimAccrued(bytes32 indexed asset, address indexed bidder, uint256 indexed bidId, uint256 amount);
    /// @notice W6 Stage 3 — emitted once on `setLqBackstop` (SET-ONCE).
    event LqBackstopWired(address registry, address transmuter);
    /// @notice W6 Stage 3 — one per slot whose transmuter-backed VIRTUAL bids
    ///         were (partly) consumed. `requested` is the pro-rata share of the
    ///         slot's consumption that fell to the virtual leg; `filled` is the
    ///         CDT the depositors' positions actually honoured (a drained pot or
    ///         a depositor who has since exited deflates the fill — partial,
    ///         never phantom). `collateral` is the virtual leg's share of the
    ///         slot's collateral, at the SAME pro-rata rate every escrowed bid in
    ///         the slot receives, and it is credited PER DEPOSITOR.
    event LqVirtualFilled(
        bytes32 indexed asset, uint256 indexed premium, uint256 requested, uint256 filled, uint256 collateral
    );
    /// @notice W6 Stage 3 — a depositor's virtual bid was filled: `drawn` CDT
    ///         came off THEIR tranche position, `collateral` is now claimable by
    ///         THEM via `claimLiquidations`.
    event LqVirtualBidFilled(
        bytes32 indexed asset,
        uint256 indexed premium,
        address indexed depositor,
        bool junior,
        uint256 drawn,
        uint256 collateral
    );
    /// @notice HP-50 — a direct depositor escrowed shared bidding principal in
    ///         THIS contract (the LQ is the escrow).
    event BiddingPrincipalDeposited(address indexed depositor, uint256 amount, uint256 principal);
    /// @notice HP-50 — unconsumed bidding principal returned. Believed depth on
    ///         every active leg was reduced BEFORE the CDT moved.
    event BiddingPrincipalWithdrawn(address indexed depositor, uint256 amount, uint256 principal);
    /// @notice HP-50 — the DIRECT-DEPOSITOR (PHY) leg of a slot was filled from
    ///         escrow already held here: no external draw, the queue spent its
    ///         own escrow and burns it with the rest.
    event LqPhysicalFilled(bytes32 indexed asset, uint256 indexed premium, uint256 filled, uint256 collateral);

    // =================================================================
    // Errors
    // =================================================================

    /// @notice PROPOSAL D15 — a tier's cumulative draw counter would exceed
    ///         `uint128`. Unreachable in practice (2^128 wei is 3.4e20 tokens at
    ///         18 dp, cumulative over the LIFETIME of a single premium tier); it
    ///         exists so the packing can never silently truncate.
    error CumulativeDrawOverflow();

    /// @notice PROPOSAL D15 — a tier's escrowed depth would exceed `uint224`.
    ///         Unreachable below 2.7e67 wei; it exists so the packing that gives
    ///         `liveBids` a free slot can never silently truncate.
    error TierDepthOverflow();

    error NotPositionsContract();
    error NotOwnerOrPositions();
    error PremiumOutOfRange(uint256 value, uint256 min, uint256 max);
    error ThresholdOutOfRange(uint256 value, uint256 min, uint256 max);
    error DuplicateQueue(bytes32 asset);
    error UnknownQueue(bytes32 asset);
    error PremiumAboveMax(uint256 premium, uint256 max);
    error WaitingCapacityFull(uint256 cap);
    error ZeroAmount();
    error BidNotFound(uint256 bidId);
    error NotBidOwner(address caller, address owner);
    error UnknownConfigField(bytes32 fieldId);
    /// @notice REMEDIATION (LQ-D-08 / Finding #16): submit below minimum_bid.
    error BidTooSmall(uint256 amount, uint256 minimumBid);
    /// @notice REMEDIATION (LQ-D-04): partial retract leaving residual
    ///         below minimum_bid.
    error InvalidWithdrawal(uint256 residue, uint256 minimumBid);
    /// @notice REMEDIATION (Finding #5): duplicate / non-increasing bid id.
    error BidIdsNotStrictlyIncreasing();
    /// @notice W6: only the wired Transmuter may write virtual bids.
    error NotLqTransmuter(address caller);

    /// @notice Only the wired `LqProfileRegistry` may call the leg draw shim.
    error NotLqRegistry(address caller);
    /// @notice HP-50: one LEG of a shared principal may never believe more CDT
    ///         than the principal itself. (Legs are NOT summed — the principal is
    ///         committed in full to each — so this is a per-leg bound.)
    /// @notice DECLARED-NOT-THROWN. Since the 2026-07-25 leg-book move these two
    ///         are raised by `LqProfileRegistry` and bubble up through the
    ///         forwarders unchanged. Solidity derives an error selector from its
    ///         SIGNATURE, not its declaring contract, so keeping the identical
    ///         declarations here keeps `LiqQueue.LegExceedsPrincipal.selector`
    ///         (and `TooManyLegs`) matching what callers actually receive.
    error LegExceedsPrincipal(uint256 requested, uint256 principal);
    /// @notice HP-50: the eager cross-leg patch is an O(legs) walk per filled
    ///         bid, so a principal's leg count is capped.
    error TooManyLegs(uint256 cap);

    // =================================================================
    // Runtime invariant violation errors (PHASE-N1).
    // @dev Each predicate from `invariants/LiqQueueInvariants.sol` that
    //      is wired into `_checkInvariants()` gets a dedicated revert
    //      tag so off-chain monitoring can disambiguate failures.
    // =================================================================

    error InvariantViolation_inv_owner_governance_distinct();
    error InvariantViolation_inv_max_premium_within_bounds();
    error InvariantViolation_inv_bid_threshold_within_bounds();
    error InvariantViolation_inv_no_unilateral_capital_loss_path_LQ();
    error InvariantViolation_inv_consumption_lowest_premium_first();
    error InvariantViolation_inv_no_reply_handlers();
    error InvariantViolation_inv_no_stability_pool();
    error InvariantViolation_inv_only_positions_liquidates();

    // =================================================================
    // Constructor
    // =================================================================

    /// @notice Wires owner/governance and the static config. The
    ///         `positionsContract` may be `address(0)` here and set
    ///         later via `setPositionsContract` (Phase D wiring).
    /// @dev    `bidAsset` MUST be non-zero; CDT is the universally-pulled
    ///         token on `submitBid` and burned on `liquidate`.
    /// @param  escrow_ the `LiquidationEscrow` that custodies every token this
    ///                 queue accounts for. IMMUTABLE — see the state variable.
    constructor(address owner_, address governance_, IERC20 bidAsset_, Config memory cfg, address escrow_) {
        _initAccessControl(owner_, governance_);
        if (address(bidAsset_) == address(0)) revert ZeroAmount();
        // N4: custody is wired at birth and can never be moved. The escrow's
        // own `setQueue(address(this))` closes the loop after deployment.
        if (escrow_ == address(0)) revert ZeroAddress();
        escrow = ILiquidationEscrow(escrow_);
        // H7: reject a zero minimum bid at genesis (dust-spam floor). Governance
        // changes go through the same guard in `_applyConfigChange`.
        if (cfg.minimumBid == 0) revert ZeroAmount();
        cfg.bidAsset = bidAsset_;
        // Phase O Stream 3.A — cross-organ wiring goes through `initialize`,
        // not the constructor. Zero the positions-contract pointer.
        cfg.positionsContract = address(0);
        config = cfg;
    }

    // =================================================================
    // Admin
    // =================================================================

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. Replaces the legacy `setPositionsContract`.
    /// @dev    REQUIRED: `positionsContract_` (LiqQueue authorises the CDP
    ///         to call `liquidate`).
    function initialize(address positionsContract_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        if (positionsContract_ == address(0)) revert ZeroAddress();

        address prev = config.positionsContract;
        config.positionsContract = positionsContract_;
        emit PositionsContractUpdated(prev, positionsContract_);

        _initialized = true;
        emit Initialized(msg.sender);
        _checkInvariants(owner, governance, config.maximumWaitingBids);
    }

    /// @notice W6 Stage 3 (PORT-ONLY N4) — SET-ONCE wiring for the transmuter's
    ///         VIRTUAL bids (HP-49/51). Kept OUT of the 1-arg `initialize` on
    ///         purpose: that signature is pinned by the deploy script and every
    ///         LQ unit test. Leaving this unwired keeps the queue byte-for-byte
    ///         behaviour-identical to pre-W6 (virtual depth is zero everywhere).
    /// @param  registry_    the `LqProfileRegistry`; this queue MUST also be set
    ///                      as its `liquidator` or `liquidateVirtual` reverts.
    /// @param  transmuter_  the Transmuter; this queue MUST also be set as its
    ///                      `liquidationConsumer` or `drawForLiquidation` reverts.
    ///                      It is also the ONLY authorized writer of virtual bids.
    function setLqBackstop(address registry_, address transmuter_) external onlyOwner {
        if (_lqBackstopWired) revert AlreadyInitialized();
        lqRegistry = ILqVirtualDepth(registry_);
        lqTransmuter = ILqTransmuterDraw(transmuter_);
        _lqBackstopWired = true;
        emit LqBackstopWired(registry_, transmuter_);
    }

    /// @notice Wire the LtvDisco identity authorised to `addQueue` during
    ///         autonomous onboarding (AAW-R3). Owner-only, launch-window only
    ///         (dies at renounce).
    function setLtvDiscoContract(address ltvDisco_) external onlyOwner {
        emit LtvDiscoContractUpdated(ltvDiscoContract, ltvDisco_);
        ltvDiscoContract = ltvDisco_;
    }

    /// @dev Every money path funnels through here. ONE internal helper wrapping
    ///      the escrow's ONE signature — that is what keeps this contract under
    ///      EIP-170 while custody moves out. No `address(0)` guard is needed:
    ///      `escrow` is immutable and the constructor rejects zero.
    function _move(uint8 op, uint256 a, uint256 b, uint256 c) internal {
        escrow.move(op, a, b, c);
    }

    /// @dev 1e18, read as an IMMUTABLE and not written as a literal, in the
    ///      three price conversions of the plan and the walk (`_reachSlot`,
    ///      `_walkSlot`). EIP-170 (Q93): for a call with a literal argument the
    ///      optimizer emits a specialised copy of the callee, and the 512-bit
    ///      `mulDiv` is large. With the literal there were three copies of it
    ///      in the runtime code. With this there is one. The value and every
    ///      result are identical.
    uint256 private immutable _WAD = 1e18;

    /// @dev `LiquidationEscrow.OP_*`. Duplicated as plain literals rather than
    ///      read across the wire — they are part of the frozen ABI between the
    ///      two halves of the queue.
    uint8 internal constant OP_PULL_ORDINARY = 0;
    uint8 internal constant OP_PAY_ORDINARY = 1;
    uint8 internal constant OP_PULL_BIDDING = 2;
    uint8 internal constant OP_PAY_BIDDING = 3;
    uint8 internal constant OP_RECEIVE_COLLATERAL = 4;
    uint8 internal constant OP_PAY_COLLATERAL = 5;
    uint8 internal constant OP_BURN_CONSUMED = 6;

    // =================================================================
    // W6 Stage 3 — the per-depositor VIRTUAL bid write surface.
    // Sole caller: the wired Transmuter (`toggleLqBid` / `untoggleLqBid`).
    // =================================================================

    modifier onlyLqTransmuter() {
        if (address(lqTransmuter) == address(0) || msg.sender != address(lqTransmuter)) {
            revert NotLqTransmuter(msg.sender);
        }
        _;
    }

    /// @notice Create or grow `depositor`'s VIRTUAL bid at `premium`. This is an
    ///         ordinary bid in every respect that matters — `Bid.user` IS the
    ///         depositor, it is consumed pro-rata with the escrowed bids at the
    ///         same premium, and its winnings are claimed through
    ///         `claimLiquidations`. The ONLY difference is HP-51 virtual escrow:
    ///         no CDT is pulled here; it stays in the depositor's tranche
    ///         position and is drawn (with a matching share burn) at fill time.
    /// @dev    HP-50: `trancheAsset` is DECOUPLED from `asset`. The stake comes
    ///         from `(trancheAsset, junior)`; the bid lands in queue `asset` at
    ///         `premium`. The "believed depth never exceeds the principal" bound
    ///         is enforced HERE, PER LEG (not summed across legs — the principal
    ///         is committed in full to every leg, which is the point of HP-50);
    ///         the queue additionally can never fill more than the pot's live 80%
    ///         ceiling, and a fill can never exceed what `drawForLiquidation`
    ///         returns.
    function submitVirtualBid(
        bytes32 asset,
        uint256 premium,
        uint256 amount,
        address depositor,
        bool junior,
        bytes32 trancheAsset
    ) external onlyLqTransmuter returns (uint256 bidId) {
        return _elect(asset, premium, amount, depositor, junior, trancheAsset, false);
    }

    /// @dev THE ONE election forwarder. The leg book lives in
    ///      `LqProfileRegistry`; this contract only supplies the per-queue
    ///      bounds the registry cannot see (`maxPremium`, `minimumBid`) and
    ///      asserts the queue exists. Shared by BOTH capital sources, which is
    ///      the symmetry the old split (PHY here, VIRT mirrored there) lacked.
    function _elect(
        bytes32 asset,
        uint256 premium,
        uint256 amount,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        bool phy
    ) internal returns (uint256 bidId) {
        Queue storage q = queues[asset];
        if (!q.exists) revert UnknownQueue(asset);
        return lqRegistry.legElect(
            asset, premium, amount, depositor, junior, trancheAsset, phy, q.maxPremium, config.minimumBid
        );
    }

    /// @dev The mirror of `_elect`.
    function _retract(
        bytes32 asset,
        uint256 premium,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        uint256 amount,
        bool phy
    ) internal returns (uint256 retracted) {
        return lqRegistry.legRetract(asset, premium, depositor, junior, trancheAsset, amount, phy);
    }

    /// @notice Shrink (or close) `depositor`'s VIRTUAL bid at `(asset, premium)`
    ///         backed by the `(trancheAsset, junior)` position.
    /// @return retracted the amount actually removed (clamped to the live bid).
    function retractVirtualBid(
        bytes32 asset,
        uint256 premium,
        address depositor,
        bool junior,
        uint256 amount,
        bytes32 trancheAsset
    ) external onlyLqTransmuter returns (uint256 retracted) {
        return _retract(asset, premium, depositor, junior, trancheAsset, amount, false);
    }

    // =================================================================
    // HP-50 — the DIRECT-DEPOSITOR (PHY) surface. `LiquidationEscrow` custodies.
    //
    // A direct depositor pushes CDT into the escrow ONCE (N4 — it used to land
    // in this contract), then elects that single principal across many
    // `(asset, tier)` slots. Principal accounting
    // is IDENTICAL to the transmuter path — only the escrow location differs
    // (HP-53). No registry seed is involved: the registry is the pot-backed
    // (virtual) never-overstate seam, and PHY capital is not pot-backed — the
    // CDT is really escrowed, so this contract's own ledger IS the ground truth.
    // =================================================================

    /// @notice Escrow `amount` CDT as shared bidding principal. Pulled into the
    ///         `LiquidationEscrow` (the caller must have approved IT, not this
    ///         contract) and tracked on a ledger that is strictly disjoint from
    ///         the `submitBid` escrow.
    /// @notice Escrow `amount` CDT as shared bidding principal. Pulled into the
    ///         `LiquidationEscrow` (the caller must have approved IT, not this
    ///         contract) and tracked on a ledger — held by `LqProfileRegistry`
    ///         since the 2026-07-25 leg-book move — that is strictly disjoint
    ///         from the `submitBid` escrow.
    function depositForBidding(uint256 amount) external nonReentrant {
        _moveBiddingPrincipal(amount, true);
    }

    /// @notice Return unconsumed bidding principal.
    function withdrawBiddingPrincipal(uint256 amount) external nonReentrant {
        _moveBiddingPrincipal(amount, false);
    }

    /// @dev The one escrow-moving path for the PHY principal.
    ///      THE WITHDRAW ORDER IS LOAD-BEARING AND IS PRESERVED ACROSS THE
    ///      CONTRACT SEAM: `legPrincipalMove` performs the `amount > principal`
    ///      check AND the EAGER CROSS-LEG DEPLETION before it returns, so the
    ///      CDT only leaves the escrow once no leg believes in it any more. On
    ///      the way IN the ledger is written before the pull, which is safe in
    ///      the same way every CEI credit is: the pull reverts the whole
    ///      transaction on failure, and the escrow re-asserts held >= ledgers
    ///      after it lands.
    function _moveBiddingPrincipal(uint256 amount, bool up) internal {
        if (amount == 0) revert ZeroAmount();
        uint256 next = lqRegistry.legPrincipalMove(msg.sender, amount, up);
        _move(up ? OP_PULL_BIDDING : OP_PAY_BIDDING, uint256(uint160(msg.sender)), 0, amount);
        if (up) {
            emit BiddingPrincipalDeposited(msg.sender, amount, next);
        } else {
            emit BiddingPrincipalWithdrawn(msg.sender, amount, next);
        }
    }

    /// @notice Elect (or grow) a leg on `(asset, tier)` backed by the caller's
    ///         shared bidding principal. The FULL elected amount is visible as
    ///         depth on this slot AND on every other leg the same principal has
    ///         elected — that is HP-50.
    function electLeg(bytes32 asset, uint256 tier, uint256 amount) external {
        _elect(asset, tier, amount, msg.sender, false, bytes32(0), true);
    }

    /// @notice Remove `amount` of believed depth from ONE leg. The principal is
    ///         untouched (it stays escrowed and keeps backing the other legs);
    ///         use `withdrawBiddingPrincipal` to take the capital back out.
    function retractLeg(bytes32 asset, uint256 tier, uint256 amount) external returns (uint256 retracted) {
        return _retract(asset, tier, msg.sender, false, bytes32(0), amount, true);
    }

    /// @notice HP-51/C6 — the registry-only shim that PULLS the real CDT off a
    ///         depositor's tranche position during a VIRT fill.
    /// @dev    WHY THIS EXISTS: `Transmuter.drawForLiquidation` is gated on
    ///         `msg.sender == liquidationConsumer`, and that wiring is FROZEN at
    ///         this contract — the drawn CDT is delivered HERE, which is also
    ///         where `liquidate` STEP 5 burns it from. The leg book moved to the
    ///         registry but the draw authority could not follow it, so the
    ///         registry calls back through this shim.
    ///         REACHABILITY: the only caller is the registry, and the registry's
    ///         `legConsume` is `onlyLiquidator` = this contract, whose sole
    ///         entrypoint into it (`liquidate`) is `nonReentrant`. There is no
    ///         path that reaches this function outside a live liquidation walk.
    function drawForLeg(address user, bytes32 trancheAsset, bool junior, uint256 amount)
        external
        returns (uint256 drawn)
    {
        if (msg.sender != address(lqRegistry)) revert NotLqRegistry(msg.sender);
        return lqTransmuter.drawForLiquidation(user, trancheAsset, junior, amount);
    }

    /// @notice HP-50 — a principal's live PHY shared principal. Kept as a
    ///         forwarder so the queue's ABI is unchanged by the leg-book move.
    function biddingPrincipal(address who) external view returns (uint256) {
        return lqRegistry.biddingPrincipalOf(who);
    }

    /// @notice Σ of every unconsumed PHY bidding principal.
    function biddingEscrowTotal() external view returns (uint256) {
        return lqRegistry.biddingEscrowTotalOf();
    }


    // REMEDIATION (Phase O Stream 3.D — `updateConfig` deletion). The
    // queue's `Config` is frozen at deployment + the one-shot
    // `initialize` per Phase O Stream 3.A. Runtime config updates went
    // through this monolithic setter which let owner relabel waiting
    // period, minimum bid, and the queue's positions contract pointer.
    // With initialize one-shot + owner renounced, no admin runtime
    // override is acceptable. Field-level updates remain available via
    // the timelocked `_applyConfigChange` path (governance only). Prior
    // NatSpec:
    //
    //     "qnt:347-356 — UpdateConfig (owner OR pending-owner during a
    //      live transfer). The Solidity port keeps individual fields
    //      settable through `_applyConfigChange` for fine-grained
    //      timelock control; this top-level setter mirrors Quint's
    //      monolithic UpdateConfig."

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("liqqueue.waiting_period")) {
            config.waitingPeriod = abi.decode(newValue, (uint64));
        } else if (fieldId == bytes32("liqqueue.minimum_bid")) {
            uint256 mb = abi.decode(newValue, (uint256));
            // H7: a zero/dust minimum bid is the lever that lets dust-bid spam
            // approach the active-bid cap cheaply; require a non-zero floor.
            if (mb == 0) revert ZeroAmount();
            config.minimumBid = mb;
        } else if (fieldId == bytes32("liqqueue.maximum_waiting_bids")) {
            config.maximumWaitingBids = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("liqqueue.positions_contract")) {
            config.positionsContract = abi.decode(newValue, (address));
        } else if (fieldId == bytes32("liqqueue.osmosis_proxy")) {
            config.osmosisProxyContract = abi.decode(newValue, (address));
        } else {
            revert UnknownConfigField(fieldId);
        }
    }

    // =================================================================
    // AddQueue (qnt:262-298)
    // =================================================================

    /// @notice Auth: owner OR positions_contract (qnt:266). Validates
    ///         premium and threshold ranges (qnt:267-268). Initialises
    ///         `maxPremium + 1` empty slots (qnt:283-284) — slot
    ///         `productSnapshot` is `1e18` per qnt:275.
    /// @param  collateral concrete ERC20 for the collateral asset; used
    ///                    on payouts in `retractBid` / `claimLiquidations`.
    ///                    May be `address(0)` for accounting-only flows.
    function addQueue(bytes32 bidFor, uint256 maxPremium_, uint256 bidThreshold_, IERC20 collateral) external nonReentrant {
        if (msg.sender != owner && msg.sender != config.positionsContract && msg.sender != ltvDiscoContract) {
            revert NotOwnerOrPositions();
        }
        if (maxPremium_ < MIN_PREMIUM || maxPremium_ > MAX_PREMIUM) {
            revert PremiumOutOfRange(maxPremium_, MIN_PREMIUM, MAX_PREMIUM);
        }
        if (bidThreshold_ < MIN_BID_THRESHOLD || bidThreshold_ > MAX_BID_THRESHOLD) {
            revert ThresholdOutOfRange(bidThreshold_, MIN_BID_THRESHOLD, MAX_BID_THRESHOLD);
        }
        if (queues[bidFor].exists) revert DuplicateQueue(bidFor);

        collateralToken[bidFor] = collateral;
        queues[bidFor] = Queue({
            bidForDenom: bidFor,
            maxPremium: maxPremium_,
            currentBidId: 1,
            bidThreshold: bidThreshold_,
            exists: true
        });

        for (uint256 p = 0; p <= maxPremium_; ++p) {
            PremiumSlot storage s = slots[bidFor][p];
            // qnt:275 — productSnapshot init at DECIMAL_ONE.
            s.productSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;
            // qnt:273 — liq_premium == Decimal::percent(p).
            s.liqPremium = premiumOf(p);
            s.lastTotal = uint64(block.timestamp);
        }

        emit QueueAdded(bidFor, maxPremium_, bidThreshold_);
        _checkInvariantsForQueue(bidFor);
    }

    // =================================================================
    // UpdateQueue (qnt:301-344)
    // =================================================================

    /// @notice Owner-only (qnt:333). `maxPremium`/`bidThreshold` are
    ///         optionals via the `*Set` flag pattern. Growing `maxPremium`
    ///         eagerly initialises every tier in `(oldMax, newMax]` that has
    ///         never been initialised (`productSnapshot == 0`); a tier that a
    ///         previous shrink left outside the window keeps its bids and its
    ///         drawn-down state and is left untouched when it re-enters.
    function updateQueue(
        bytes32 bidFor,
        bool maxPremiumSet,
        uint256 maxPremium_,
        bool bidThresholdSet,
        uint256 bidThreshold_
    ) external onlyOwner nonReentrant {
        Queue storage q = queues[bidFor];
        if (!q.exists) revert UnknownQueue(bidFor);

        if (maxPremiumSet) {
            if (maxPremium_ < MIN_PREMIUM || maxPremium_ > MAX_PREMIUM) {
                revert PremiumOutOfRange(maxPremium_, MIN_PREMIUM, MAX_PREMIUM);
            }
            // Initialise any newly-exposed slots so `productSnapshot > 0`
            // (LQ.inv_product_snapshot_positive) holds without a lazy hop.
            //
            // VIRGINITY GUARD: a tier in `(oldMax, newMax]` is NOT necessarily
            // new. `updateQueue` never touches the slot arrays, so a SHRINK
            // leaves the tiers above the window holding their `bids[]`, their
            // `totalBidAmount` AND their drawn-down `productSnapshot`; a later
            // GROW walks straight back over them. Re-initialising `P` to 1.0
            // there while the bids keep an older `b.productSnapshot` makes
            // `_calculateRemainingBid` (`mulDiv(b.amount, s.P, b.P)`)
            // materialise MORE principal than the tier escrows — Σ live bids
            // > `s.totalBidAmount`, which breaks
            // `invariant_total_bid_amount_matches_active_sum` and lets a
            // bidder retract more CDT than the tier holds (or, on the tier's
            // last bid, underflow-brick the retract).
            //
            // `productSnapshot == 0` is the exact virginity test, and it
            // still is under PROPOSAL D15 (re-verified at the 2026-09-20
            // merge — D15 renamed the draw path, so the four write sites are
            // no longer the ones this comment used to name). Slot-level writes
            // are: `addQueue` and this loop, both DECIMAL_FRACTIONAL; and
            // `_foldPending`, which writes `_slotView`'s `v.product` —
            // DECIMAL_FRACTIONAL on the tier-consumed branch (STEP 3a) and
            // otherwise a value explicitly clamped at 1 after a scale bump
            // (STEP 3b) rather than allowed to floor to 0. So `P == 0` <=> the
            // slot has never been initialised, and the guard preserves
            // `LQ.inv_product_snapshot_positive` for every genuinely new tier.
            //
            // `liqPremium` and `lastTotal` are deliberately left alone on a
            // live tier too. `liqPremium` is a pure function of `p`, so
            // skipping the write is value-identical; `lastTotal` is a
            // write-only port-parity field (neither is read anywhere in this
            // contract), so neither can change behaviour — but keeping them
            // inside the single guard keeps "initialise" meaning exactly
            // "first initialisation".
            if (maxPremium_ > q.maxPremium) {
                for (uint256 p = q.maxPremium + 1; p <= maxPremium_; ++p) {
                    PremiumSlot storage s = slots[bidFor][p];
                    if (s.productSnapshot != 0) continue; // live tier — leave it alone
                    s.productSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;
                    s.liqPremium = premiumOf(p);
                    s.lastTotal = uint64(block.timestamp);
                }
            }
            q.maxPremium = maxPremium_;
        }

        if (bidThresholdSet) {
            if (bidThreshold_ < MIN_BID_THRESHOLD || bidThreshold_ > MAX_BID_THRESHOLD) {
                revert ThresholdOutOfRange(bidThreshold_, MIN_BID_THRESHOLD, MAX_BID_THRESHOLD);
            }
            q.bidThreshold = bidThreshold_;
        }

        emit QueueUpdated(bidFor, q.maxPremium, q.bidThreshold);
        _checkInvariantsForQueue(bidFor);
    }

    // =================================================================
    // SubmitBid (qnt:359-452)
    // =================================================================

    /// @notice qnt:359-452 — Place a bid. CDT is pulled from the caller into
    ///         the `LiquidationEscrow` (the caller must approve THAT address).
    ///         `bidOwner` may be set to `address(0)` to default to the
    ///         caller (qnt:376-379). Premium must be ≤ queue's `maxPremium`.
    /// @dev    REMEDIATION (LQ-D-08 / Finding #16): bid amount MUST be
    ///         ≥ `config.minimumBid`. The Rust spec enforces this at
    ///         `assert_bid_asset_from_sent_funds` (bid.rs:185-223). Without
    ///         the floor, attackers spam 1-wei bids to DoS partial draws.
    function submitBid(bytes32 bidFor, uint256 liqPremium_, uint256 bidAmount, address bidOwner)
        external
        nonReentrant
        returns (uint256 bidId)
    {
        // [STEP 1: floor + zero checks. REMEDIATION (LQ-D-08).
        //          WHY: dust-bid spam → `_partialDraw` gas-DoS attack
        //          vector (Finding #16). Reject anything below the
        //          configured minimum.]
        if (bidAmount == 0) revert ZeroAmount();
        if (bidAmount < config.minimumBid) revert BidTooSmall(bidAmount, config.minimumBid);
        // [/STEP 1]

        Queue storage q = queues[bidFor];
        if (!q.exists) revert UnknownQueue(bidFor);
        if (liqPremium_ > q.maxPremium) revert PremiumAboveMax(liqPremium_, q.maxPremium);

        PremiumSlot storage s = slots[bidFor][liqPremium_];
        // [PROPOSAL D15: settle this tier's deferred draws BEFORE the bid set
        //  changes. Two things depend on it: the new bid must snapshot the FOLDED
        //  product/sum/epoch/scale, and a tier that was fully pending-drained must
        //  bump its epoch here so the incoming bid starts in the new epoch (the
        //  eager drain did that inside `liquidate`). `fitsActive` and
        //  `totalBidAmount` are unaffected — the fold never moves them.]
        _foldPending(bidFor, liqPremium_, s);
        // [/D15]
        address ownerAddr = bidOwner == address(0) ? msg.sender : bidOwner;

        // qnt:381 — fits_active = slot.total + bid_amount < threshold + min_bid.
        bool fitsActive = s.totalBidAmount + bidAmount < q.bidThreshold + config.minimumBid;

        if (!fitsActive) {
            // qnt:436-439 — waiting capacity check.
            if (s.waitingBids.length >= config.maximumWaitingBids) {
                revert WaitingCapacityFull(config.maximumWaitingBids);
            }
        }

        bidId = q.currentBidId;

        Bid memory b;
        b.user = ownerAddr;
        b.id = bidId;
        b.amount = bidAmount;
        b.liqPremium = liqPremium_;

        if (fitsActive) {
            // qnt:382-391 — active bid snapshots from current slot.
            b.productSnapshot = s.productSnapshot;
            b.sumSnapshot = s.sumSnapshot;
            b.epochSnapshot = s.currentEpoch;
            b.scaleSnapshot = s.currentScale;
            b.waitEnd = 0;
            b.waiting = false;
            s.bids.push(b);
            // PROPOSAL D15: `liveBids` tracks the pre-D15 `bids.length`.
            uint256 newTotal_ = uint256(s.totalBidAmount) + bidAmount;
            if (newTotal_ > type(uint224).max) revert TierDepthOverflow();
            s.totalBidAmount = uint224(newTotal_);
            s.liveBids += 1;
            bidIndex[bidFor][bidId] =
                BidLoc({premium: liqPremium_, indexPlusOne: s.bids.length, waiting: false, exists: true});
            // R1: this tier now holds at least one active bid.
            _setTierBit(bidFor, liqPremium_, false);
        } else {
            // qnt:392-399 — waiting bid: snapshots zeroed, wait_end set.
            b.waitEnd = uint64(block.timestamp) + config.waitingPeriod;
            b.waiting = true;
            s.waitingBids.push(b);
            bidIndex[bidFor][bidId] =
                BidLoc({premium: liqPremium_, indexPlusOne: s.waitingBids.length, waiting: true, exists: true});
            // R1: this tier now holds at least one waiting bid.
            _setTierBit(bidFor, liqPremium_, true);
        }

        // qnt:432-435 — current_bid_id += 1.
        q.currentBidId = bidId + 1;

        // N4: pull CDT from the caller straight into `LiquidationEscrow`, which
        // books it on the ordinary ledger and asserts held >= ledgers.
        _move(OP_PULL_ORDINARY, uint256(uint160(msg.sender)), 0, bidAmount);

        emit BidSubmitted(bidFor, bidId, ownerAddr, liqPremium_, bidAmount, !fitsActive);
        _checkInvariantsForQueue(bidFor);
    }

    // =================================================================
    // RetractBid (qnt:455-485)
    // =================================================================

    /// @notice qnt:455-485 — Retract a (portion of a) bid. Caller must
    ///         own the bid. Refunds CDT to the caller. `amount = 0`
    ///         retracts the full bid.
    /// @dev    REMEDIATION (LQ-D-04): partial-retract leaving residual
    ///         strictly below `config.minimumBid` (but > 0) reverts — the
    ///         caller must either retract a smaller amount or retract in
    ///         full. Matches Rust `assert_withdraw_amount` (bid.rs:1062-1082).
    function retractBid(bytes32 bidFor, uint256 bidId, uint256 amount)
        external
        nonReentrant
        returns (uint256 retracted)
    {
        Queue storage q = queues[bidFor];
        if (!q.exists) revert UnknownQueue(bidFor);

        BidLoc memory loc = bidIndex[bidFor][bidId];
        // A LEG bid escrows no CDT here, so there is nothing to refund; its size
        // is governed by the principal and it is retracted through
        // `Transmuter.untoggleLqBid` / `retractLeg`. Since the 2026-07-25 leg-book
        // move it is not in this index at all, so the old `VirtualBidNotRetractable`
        // guard became unreachable and was deleted — `BidNotFound` is now the
        // (strictly stronger) rejection.
        if (!loc.exists) revert BidNotFound(bidId);

        PremiumSlot storage s = slots[bidFor][loc.premium];
        // [PROPOSAL D15: settle deferred draws before touching the bid set, so
        //  `_accrueBid`, `b.amount` and `s.totalBidAmount -= retracted` below all
        //  run against folded indexes — the dust semantics pinned by
        //  `test_TierMask_DustAfterLastRetract_KeepsBitAndSupply` are unchanged.]
        _foldPending(bidFor, loc.premium, s);
        // [/D15]
        uint256 idx = loc.indexPlusOne - 1;
        Bid storage b = loc.waiting ? s.waitingBids[idx] : s.bids[idx];
        if (b.user != msg.sender) revert NotBidOwner(msg.sender, b.user);

        // [PROPOSAL D15: is this record still a MEMBER of the tier's live set?
        //  A record a deferred drain left behind sits at an older epoch — the
        //  eager path had already popped it, so it must not be counted out of
        //  `liveBids` twice. Read BEFORE `_accrueBid` rolls the snapshot forward.
        //
        //  LAZY COMPACTION (owner ruling 2026-09-17: "Do the lazy compaction on
        //  claim/retract") is ALREADY the behaviour of this function and is kept
        //  deliberately, not by accident: for a dead record `_accrueBid` pays out
        //  its collateral (STEP 1) and sets `b.amount = 0`, so STEP 2 computes
        //  `retracted == 0`, STEP 3's residue is 0, and STEP 4 reaches
        //  `b.amount == 0` and swap-pops it through `_removeBid` WITHOUT
        //  decrementing `liveBids` (`liveMember` is false). RULED: it returns
        //  `0` rather than reverting — the D15-disclosed behaviour. Reverting
        //  would be WORSE now that compaction is the point of the call: a
        //  revert leaves the dead record in `bids[]` forever and gives the
        //  owner no way to reclaim the storage, and `BidNotFound` (what the
        //  eager path raised) is a lie about a record that demonstrably exists.
        //  The collateral pay-out is what makes the 0 honest: nothing is lost.]
        bool liveMember = !loc.waiting && b.epochSnapshot == s.currentEpoch;
        // [/D15]

        // [STEP 1: accrue + settle pending collateral on active bids.]
        uint256 collateralToSend;
        if (!loc.waiting) {
            _accrueBid(b, bidFor, loc.premium, s);
            collateralToSend = b.pendingLiquidatedCollateral;
            b.pendingLiquidatedCollateral = 0;
        }
        // [/STEP 1]

        // [STEP 2: determine retracted amount.
        //          NOTE (back-compat): zero or above-available → full retract.
        //          The legacy semantic is documented in NatSpec and is
        //          retained for ABI parity with tests + integrators.]
        uint256 available = b.amount;
        retracted = (amount == 0 || amount > available) ? available : amount;
        // [/STEP 2]

        // [STEP 3: dust-residue rejection. REMEDIATION (LQ-D-04).
        //          When a partial retract would leave 0 < residue <
        //          minimumBid, revert. Bidder must either retract the
        //          full bid or leave residue ≥ minimumBid.]
        uint256 residue = available - retracted;
        if (residue > 0 && residue < config.minimumBid) {
            revert InvalidWithdrawal(residue, config.minimumBid);
        }
        // [/STEP 3]

        b.amount -= retracted;
        if (!loc.waiting) {
            s.totalBidAmount = uint224(uint256(s.totalBidAmount) - retracted);
        }

        // [STEP 4: on full retract, remove the bid from its list + index.]
        if (b.amount == 0) {
            // PROPOSAL D15: decrement BEFORE `_removeBid`, whose
            // `_syncTierBitAfterPop` reads `liveBids`.
            if (liveMember) s.liveBids -= 1;
            _removeBid(bidFor, bidId, loc.waiting, loc.premium, idx);
        }
        // [/STEP 4]

        // [STEP 5: pay CDT refund + any accrued collateral.
        //          CEI: state above already mutated; external transfers
        //          happen here.]
        if (retracted > 0) {
            _move(OP_PAY_ORDINARY, uint256(uint160(msg.sender)), 0, retracted);
        }
        if (collateralToSend > 0) {
            IERC20 token = collateralToken[bidFor];
            if (address(token) != address(0)) {
                _move(OP_PAY_COLLATERAL, uint256(uint160(address(token))), uint256(uint160(msg.sender)), collateralToSend);
            }
        }
        // [/STEP 5]

        emit BidRetracted(bidFor, bidId, msg.sender, retracted);
        _checkInvariantsForQueue(bidFor);
    }

    // =================================================================
    // Liquidate (qnt:494-530)
    // =================================================================

    /// @inheritdoc ILiqQueueLiquidate
    /// @dev    qnt:511 — `sender == config.positions_contract`.
    ///         qnt:489-493 — walks slots ascending (lowest premium first).
    ///         Within a slot, distributes collateral proportionally via
    ///         the Liquity-style scalable sum/product update.
    /// @dev    REMEDIATION (LQ-D-02 / Finding #2): the function now PULLS
    ///         `sentAmount` of the asset's collateral ERC20 from the
    ///         caller (positions contract / liquidation engine) BEFORE
    ///         touching any state. Bidders' burnt CDT is now backed by
    ///         collateral physically held in this contract.
    function liquidate(bytes32 asset, uint256 maxAmount, uint256 sentAmount, address /* owner_ */ )
        external
        nonReentrant
        returns (uint256 amountSold, uint256 amountReceived)
    {
        // [STEP 1: auth + sanity.]
        if (msg.sender != config.positionsContract) revert NotPositionsContract();
        Queue storage q = queues[asset];
        if (!q.exists) revert UnknownQueue(asset);
        if (maxAmount == 0 || sentAmount == 0) revert ZeroAmount();
        // [/STEP 1]

        // [STEP 2: VERIFY collateral pre-funding. REMEDIATION (M1-LE-1).
        //          WHY: the LiquidationEngine's Step 3 pre-sends the
        //          collateral to this contract via the fee extractor
        //          BEFORE calling `liquidate`. If we also pulled here, we
        //          would double-source the same `sentAmount` (engine
        //          doesn't hold it; CDP lockbox already drained by Step 3)
        //          and every liquidation would revert. PORT NOTE: Rust
        //          uses Cosmos `info.funds` push (caller attaches funds
        //          atomically); the EVM equivalent is a pre-transfer by
        //          the caller, which Step 3 already performs. We just
        //          confirm the balance is here before consuming.
        IERC20 collToken = collateralToken[asset];
        if (address(collToken) != address(0)) {
            // N4: the old `balanceOf(this) >= sentAmount` pre-check is GONE
            // because the relay below strictly supersedes it: `Tokenfactory.send`
            // reverts if the pre-send never happened, and the escrow then
            // asserts it actually RECEIVED `sentAmount` (`_assertCollateralBacked`)
            // — a post-condition on the real custodian, which the old balance
            // read was only a proxy for.
            // RELAY into `LiquidationEscrow` and book the obligation. The
            // engine's `pullFee(..., recipient = address(this))` is FROZEN
            // wiring, so the collateral must land here first; it is forwarded
            // in the same call and every payout below (residue refunds,
            // `retractBid`, `claimLiquidations`) is made BY the escrow. This
            // contract therefore holds no collateral at rest.
            collToken.send(address(escrow), sentAmount);
            _move(OP_RECEIVE_COLLATERAL, uint256(uint160(address(collToken))), 0, sentAmount);
        }
        // [/STEP 2]

        // [STEP 3: lazy-promote waiting bids. REMEDIATION (LQ-D-03).
        //          Rust `set_slot_total` runs at the head of every per-
        //          premium walk; without it, capital sitting in waiting
        //          bids is dead.]
        //          R1: `_processWaitingBids` on a tier with an EMPTY
        //          `waitingBids[]` is a no-op (its `while` never enters), so
        //          gating the walk on the waiting-occupancy bitmap visits a
        //          strict subset with byte-identical effects. The mask is
        //          snapshotted BEFORE the loop: promotions only ever REMOVE
        //          waiting bids, so no tier can gain one mid-walk.
        //          C10: `q.maxPremium` is hoisted into `mp` for the whole
        //          walk. It is written ONLY by `addQueue` and
        //          `updateQueue`, both `external nonReentrant` on this
        //          contract, so neither can run between here and STEP 4 while
        //          `liquidate`'s own guard is held — the value is invariant
        //          across both loops and every `_rangeMask` argument.
        //          Q68: at most PROMOTE_MAX promotions per call, lowest slot
        //          first. The rest stay waiting for a later call.
        uint256 mp = q.maxPremium;
        {
            uint256 promo = PROMOTE_MAX;
            for (uint256 m = waitingTierMask[asset] & _rangeMask(mp); m != 0 && promo != 0; m &= m - 1) {
                promo = _processWaitingBids(asset, _lsb(m), promo);
            }
        }
        // [/STEP 3]

        // [STEP 3b: W6 Stage 3 (HP-49/51). Establish the VIRTUAL depth budget for
        //          THIS walk. ONE pot backs every tier of every asset, so
        //          `potUsable()` (= free pot CDT × 80%) is read ONCE and spent
        //          down as slots consume it — summing per-slot elections without
        //          a global budget would let the queue believe more CDT than the
        //          pot holds, which is exactly the failure the never-overstate
        //          rule forbids, and it is what makes a fill on ONE asset shrink
        //          the believed depth on every OTHER asset.]
        //          HP-50: the PHY budget (Σ unconsumed direct-depositor
        //          principal) is the second, disjoint global budget and comes
        //          from the same book.
        _VirtualWalk memory vw;
        if (address(lqRegistry) != address(0)) {
            vw.active = true;
            vw.phyBudget = lqRegistry.biddingEscrowTotalOf();
            // The pot ceiling only exists while the Transmuter is wired; with
            // no Transmuter there are no VIRT legs to believe.
            if (address(lqTransmuter) != address(0)) vw.potBudget = lqRegistry.potUsable();
        }
        // [/STEP 3b]

        // [STEP 4: walk slots ascending.]
        // Q68: the slots that hold a leg bid. Only those cost a registry call.
        uint256 legM = vw.active ? lqRegistry.legMask(asset) : 0;
        // H6: plan the walk first. `wantTotal` is the CDT this call consumes
        // (depth- and work-bounded) and `gross` is that fill valued at each
        // slot's own price, `consumed / (1 - premium)`. The sent collateral is
        // then split over the slots by their share of `gross`, so a bid at a
        // higher premium receives more collateral per CDT — the premium now
        // SETS the price (it was written and never read).
        uint256 wantTotal;
        uint256 gross;
        {
            _VirtualWalk memory plan;
            plan.active = vw.active;
            plan.potBudget = vw.potBudget;
            plan.phyBudget = vw.phyBudget;
            plan.capGross = type(uint256).max;
            plan.capWork = WALK_WORK_BUDGET;
            (wantTotal, gross,,) = _reach(asset, maxAmount, plan);
        }
        vw.sent = sentAmount;
        vw.gross = gross;
        // N4: the "nothing to consume" case no longer has its OWN refund +
        // early return. It falls through with `collateralAllocated == 0`, so
        // STEP 6's residue refund (`sentAmount - 0`) IS that refund, byte for
        // byte, and STEP 5's burn is skipped by `cdtConsumed == 0`. The
        // `Liquidated` event stays suppressed on this path exactly as before.
        // Collapsing the two refund paths removes one escrow call site, which
        // this contract cannot afford to duplicate (see `_move`).
        uint256 cdtBudget = wantTotal;
        uint256 cdtConsumed;
        uint256 collateralAllocated;

        // R1: tier-occupancy gate on the consume walk, read AFTER STEP 3 so
        // every promotion's freshly-set bit is visible.
        //   - registry UNWIRED (`!vw.active`): a tier's ONLY capital is its
        //     escrowed `bids[]`, so an unoccupied tier makes `_consumeSlotLegs`
        //     return `consume == 0` and the body `continue`s. Skipping it via
        //     the mask is exact. NOTE the mask's active bit is the OR
        //     `liveBids > 0 || totalBidAmount > 0` (PROPOSAL D15 restated it on
        //     `liveBids`; pre-D15 that was `bids.length`), so a DUST-ONLY tier
        //     (`liveBids == 0`, `totalBidAmount > 0` — see
        //     `_syncTierBitAfterPop`) is NOT skipped: it is visited and
        //     `_consumeSlotLegs` zeroes its `slotTotal`
        //     (`s.liveBids == 0 ? 0 : s.totalBidAmount`) exactly as it does
        //     today, so the fill order and amounts are byte-identical.
        //   - registry WIRED: a tier with ZERO escrowed bids can still carry
        //     registry VIRT / PHY legs (`slotDepth = escrowedTotal + vDepth +
        //     pDepth`), so the walk MUST stay full. `type(uint256).max` keeps
        //     every iteration, matching today's behaviour byte for byte.
        // Q89 merge: `master` walked EVERY tier while the registry was wired
        // (`am = type(uint256).max`), because a tier with no escrowed bid can
        // still carry leg depth. PR #37's `legMask` gives that set exactly, so
        // the walk below visits `activeTierMask | legMask` only.

        // qnt:236-252 — walk_consume: ascending walk over slot indices.
        // Q68: the walk spends `work`. A slot that does not fit ends the walk.
        {
            uint256 work = WALK_WORK_BUDGET;
            // Visit only the slots that hold escrowed depth (`master` R1 tier
            // index) or a leg bid (Q68 `legMask`), lowest premium first.
            for (
                uint256 m = (activeTierMask[asset] | legM) & _rangeMask(mp);
                m != 0 && cdtBudget > 0;
                m &= m - 1
            ) {
                uint256 p = _lsb(m);
                vw.active = ((legM >> p) & 1) != 0;
                (uint256 consume, uint256 slotCollateral, uint256 used, bool stop) =
                    _walkSlot(asset, p, cdtBudget, vw, work);
                work -= used;
                cdtConsumed += consume;
                cdtBudget -= consume;
                collateralAllocated += slotCollateral;
                vw.allocated = collateralAllocated;
                if (stop) break;
            }
        }
        // [/STEP 4]

        amountSold = collateralAllocated;
        amountReceived = cdtConsumed;

        // [STEP 5: burn CDT consumed against pending bad debt
        //          (qnt:520-522).]
        //          W6 Stage 3: `cdtConsumed` now covers BOTH legs. The native
        //          share was escrowed at `submitBid`; the virtual share was
        //          pulled out of the transmuter pot moments ago by
        //          `_fillVirtual`. Both are physically held here, so the burn is
        //          fully backed — and `amountReceived` (returned to the engine as
        //          `debtRepaid`) rises by exactly the same number, which is the
        //          debt decrement that backs the burn.]
        //          N4: the burn is EXECUTED BY `LiquidationEscrow` (it holds the
        //          CDT and the BURNER_ROLE) but happens at EXACTLY this point in
        //          the sequence. It is split by SOURCE so the escrow can debit
        //          the right ledger: the escrowed + PHY shares are burned out of
        //          the escrow, and the VIRT share — which the Transmuter
        //          delivered to THIS contract inside the slot walk above,
        //          because `liquidationConsumer` is frozen wiring — is burned
        //          out of this contract by the escrow. Net: the queue ends the
        //          call holding zero CDT.
        if (cdtConsumed > 0) {
            _move(OP_BURN_CONSUMED, cdtConsumed - vw.virtFilled - vw.phyFilled, vw.phyFilled, vw.virtFilled);
        }
        // [/STEP 5]

        // [STEP 5b DELETED — there is NO recycle. The collateral a virtual bid
        //  wins belongs to the DEPOSITOR who funded it, exactly as it does for
        //  any other bidder; it was credited to their own bid record inside the
        //  walk (`_creditVirtualCollateral`) and is drawn by the ordinary
        //  `claimLiquidations` path. The tranche earns nothing from a fill —
        //  the depositor's principal was spent and converted into their
        //  collateral claim (Liquity stability-pool semantics).]

        // [STEP 6: refund un-allocated collateral.
        //          WHY: if `wantTotal < sentAmount` (queue supply was too
        //          small), we held more collateral than we allocated; the
        //          residue must go back to the caller to preserve
        //          conservation.]
        if (collateralAllocated < sentAmount && address(collToken) != address(0)) {
            _move(
                OP_PAY_COLLATERAL,
                uint256(uint160(address(collToken))),
                uint256(uint160(msg.sender)),
                sentAmount - collateralAllocated
            );
        }
        // [/STEP 6]

        if (wantTotal > 0) emit Liquidated(asset, cdtConsumed, collateralAllocated);
        _checkInvariantsForQueue(asset);
    }

    // =================================================================
    // ClaimLiquidations (qnt:533-550)
    // =================================================================

    /// @notice qnt:533-550 — Claim accrued liquidation collateral across
    ///         the caller's bids in `asset`.
    /// @param  asset    collateral asset whose queue holds the bids.
    /// @param  bidIds   list of bid ids to settle. Non-empty ids MUST be
    ///                  strictly increasing (Finding #5) — eliminates
    ///                  duplicate-id griefing and bounds iteration linearly.
    ///                  PROPOSAL D15: an EMPTY list now only works for a caller
    ///                  with a non-zero HP-50 leg aggregate. The `_drainSlot`
    ///                  aggregate it used to serve is write-never (a drain no
    ///                  longer walks the tier), so a drained escrowed bidder
    ///                  must pass their bid ids — which still resolve, because
    ///                  the record survives the drain. An empty call with
    ///                  nothing to pay reverts `ZeroAmount` as before.
    /// @dev    PROPOSAL D15 — LAZY COMPACTION (owner ruling): claiming a record
    ///         a drain retired pays its collateral and swap-pops it, so a
    ///         drain cycle in which every owner claims leaves `bids.length`
    ///         back at `liveBids`.
    /// @return total    collateral sent to the caller (sum of per-bid
    ///                  pending + drained aggregate).
    function claimLiquidations(bytes32 asset, uint256[] calldata bidIds)
        external
        nonReentrant
        returns (uint256 total)
    {
        Queue storage q = queues[asset];
        if (!q.exists) revert UnknownQueue(asset);

        // [STEP 0: REMEDIATION (M1-LQ-1). Allow an empty `bidIds` ONLY
        //          when the caller has a non-zero drained aggregate to
        //          claim. Otherwise preserve the legacy `ZeroAmount` revert
        //          so accidental empty calls fail loudly.]
        uint256 aggregate = claimableCollateral[asset][msg.sender];
        // HP-50: a leg's winnings are accrued inside the registry's book, and a
        // CLOSED leg rolls into the registry's own per-bidder aggregate. Drain
        // it here so the DEPOSITOR is paid through this one ordinary path,
        // exactly as any escrowed bidder is — that is the HP-50 guarantee, and
        // it is why the empty-`bidIds` gate below counts it too.
        if (address(lqRegistry) != address(0)) aggregate += lqRegistry.legClaim(asset, msg.sender);
        if (bidIds.length == 0 && aggregate == 0) revert ZeroAmount();
        // [/STEP 0]

        // [STEP 1: enforce strictly increasing ids (Finding #5).
        //          WHY: a caller passing [1,1,1,...] would otherwise burn
        //          gas zeroing a single bid's pending repeatedly.]
        uint256 lastId;
        // [/STEP 1]

        for (uint256 i = 0; i < bidIds.length; ++i) {
            uint256 bidId = bidIds[i];
            // [STEP 2: monotonicity check. Note `bidId > lastId` (strict)
            //          and `i == 0 ⇒ lastId == 0` so the first iteration's
            //          `bidId > 0` rejects bidId == 0 (which is never a
            //          valid id since `currentBidId` starts at 1).]
            if (bidId <= lastId) revert BidIdsNotStrictlyIncreasing();
            lastId = bidId;
            // [/STEP 2]

            BidLoc memory loc = bidIndex[asset][bidId];
            if (!loc.exists) {
                if (address(lqRegistry) == address(0)) revert BidNotFound(bidId);
                // HP-50: not one of THIS book's escrowed bids — it may be a leg
                // bid, whose record lives in the registry. Claiming a leg BY ID
                // therefore still works through this one ordinary entrypoint;
                // the registry re-raises `BidNotFound` if it does not hold it
                // either, and `NotBidOwner` if the caller is not its depositor.
                total += lqRegistry.legClaimBid(asset, bidId, msg.sender);
                continue;
            }

            PremiumSlot storage s = slots[asset][loc.premium];
            uint256 idx = loc.indexPlusOne - 1;
            // Claims only run on active bids; waiting bids have no
            // collateral (snapshots are zero, see qnt:393-395).
            if (loc.waiting) continue;

            Bid storage b = s.bids[idx];
            if (b.user != msg.sender) revert NotBidOwner(msg.sender, b.user);

            // [PROPOSAL D15: settle this tier's deferred draws before accruing.
            //  Idempotent, so claiming several bids in the same tier folds once.]
            _foldPending(asset, loc.premium, s);
            _accrueBid(b, asset, loc.premium, s);
            uint256 owed = b.pendingLiquidatedCollateral;
            // [PROPOSAL D15 — LAZY COMPACTION. Owner ruling 2026-09-17: "Do the
            //  lazy compaction on claim/retract."
            //  The fold above advanced the tier's epoch past every record a
            //  deferred drain retired, and `_accrueBid` deliberately does NOT
            //  roll a retired record's `epochSnapshot` forward — so an epoch
            //  mismatch HERE is exactly "this record was fully consumed by a
            //  drain". `_accrueBid` has just credited the last collateral it
            //  will ever be owed (it also set `b.amount = 0`, so every later
            //  accrual on it returns 0 regardless of its stale snapshots), and
            //  this call pays that collateral out below. The record therefore
            //  carries no value and is swap-popped, which is what keeps
            //  `bids.length` bounded by the live set across drain cycles.
            //  `liveBids` is NOT touched: `_recordDraw` already counted a
            //  retired record out of the live set at the moment of the drain,
            //  and decrementing again would underflow.
            //  `_removeBid` re-keys the moved tail in `bidIndex`; every later
            //  iteration of this loop re-reads `bidIndex` from storage, so it
            //  sees the fixed-up index.]
            if (b.epochSnapshot != s.currentEpoch) {
                // No `pendingLiquidatedCollateral = 0` write: the pop frees the
                // record's storage, so zeroing it first is a wasted SSTORE.
                total += owed;
                _removeBid(asset, bidId, false, loc.premium, idx);
            } else if (owed > 0) {
                b.pendingLiquidatedCollateral = 0;
                total += owed;
            }
        }

        // [STEP 3: REMEDIATION (M1-LQ-1). Drain the per-bidder aggregate
        //          `_drainSlot` used to populate, plus the HP-50 leg aggregate
        //          collected in STEP 0. Single SLOAD + SSTORE; reads before the
        //          external transfer (CEI). PROPOSAL D15: the `_drainSlot` half
        //          is write-never, so on a fresh deploy only the leg aggregate
        //          can be non-zero here.]
        if (aggregate > 0) {
            claimableCollateral[asset][msg.sender] = 0;
            total += aggregate;
        }
        // [/STEP 3]

        if (total > 0) {
            IERC20 token = collateralToken[asset];
            if (address(token) != address(0)) {
                _move(OP_PAY_COLLATERAL, uint256(uint160(address(token))), uint256(uint160(msg.sender)), total);
            }
        }
        emit LiquidationsClaimed(asset, msg.sender, total);
        _checkInvariantsForQueue(asset);
    }

    // =================================================================
    // Views
    // =================================================================

    function getQueue(bytes32 asset) external view returns (Queue memory) {
        return queues[asset];
    }

    function getSlot(bytes32 asset, uint256 premium)
        external
        view
        returns (
            uint256 totalBidAmount,
            uint256 productSnapshot,
            uint256 sumSnapshot,
            uint256 currentEpoch,
            uint256 currentScale,
            uint256 activeBids,
            uint256 waitingBidsLen
        )
    {
        // PROPOSAL D15: report POST-FOLD values. The stored indexes lag the
        // liquidations that have already happened; folding on read is what keeps
        // this view, the invariant suite and off-chain consumers consistent with
        // what a bidder would actually get.
        PremiumSlot storage s = slots[asset][premium];
        SlotView memory v = _slotView(s);
        return (v.total, v.product, v.sum, v.epoch, v.scale, s.bids.length, s.waitingBids.length);
    }

    function getActiveBid(bytes32 asset, uint256 premium, uint256 idx) external view returns (Bid memory) {
        return slots[asset][premium].bids[idx];
    }

    function getWaitingBid(bytes32 asset, uint256 premium, uint256 idx) external view returns (Bid memory) {
        return slots[asset][premium].waitingBids[idx];
    }

    function getBidLoc(bytes32 asset, uint256 bidId) external view returns (BidLoc memory) {
        return bidIndex[asset][bidId];
    }

    /// @notice PORT-ONLY (R1) — the raw tier-occupancy bitmaps for `asset`.
    ///         Bit `p` of `active` is set iff `slots[asset][p]` holds escrowed
    ///         state at all — `liveBids > 0 || totalBidAmount > 0` (PROPOSAL
    ///         D15: the LIVE set, not the raw `bids.length`, so a drained tier
    ///         still holding dead records reads UNOCCUPIED exactly as it did
    ///         pre-D15; the OR covers the dust a floored retract can strand; see
    ///         `_syncTierBitAfterPop`). Bit `p` of `waiting` is set iff its
    ///         `waitingBids` array is non-empty.
    /// @dev    Bits ABOVE the queue's current `maxPremium` may legitimately be
    ///         set — `updateQueue` can shrink the range without touching the
    ///         underlying arrays — and every walk masks them off. Exposed for
    ///         the invariant suite and off-chain tooling.
    function tierMasks(bytes32 asset) external view returns (uint256 active, uint256 waiting) {
        return (activeTierMask[asset], waitingTierMask[asset]);
    }

    /// @notice PROPOSAL D15 — the number of bids in `slots[asset][premium].bids`
    ///         that are still members of the tier's LIVE set. This is the number
    ///         `getSlot(...).activeBids` reported before D15; after it, that
    ///         return value is the RAW array length, which additionally counts the
    ///         dead old-epoch records a deferred drain leaves behind (they read
    ///         back as zero principal and are popped when their owner next acts).
    ///         Iterate `bids[]` with the raw length; test liveness with this.
    function liveBidCount(bytes32 asset, uint256 premium) external view returns (uint256) {
        return slots[asset][premium].liveBids;
    }

    /// @notice The queue's CONSUMABLE CDT for `asset`: escrowed native bids PLUS
    ///         the believed LEG depth (HP-49/HP-50 — leg bids are ordinary bids
    ///         competing pro-rata in the same premium slots, so they are part of
    ///         its supply). The LiquidationEngine sizes the collateral it seizes
    ///         off this number, which is exactly why the seam lives here and
    ///         needs no engine change.
    /// @dev    The VIRT component is clamped by the live `pot × 80%` and the PHY
    ///         component by Σ escrowed bidding principal, so this view can only
    ///         ever understate.
    function totalBidSupply(bytes32 asset) external view returns (uint256) {
        Queue storage q = queues[asset];
        if (!q.exists) return 0;
        return _totalBidSupply(asset, q.maxPremium) + _legSupply(asset, q.maxPremium, _walk());
    }

    /// @dev The read-side twin of `liquidate` STEP 3b: one `_VirtualWalk`
    ///      carrying the two live global never-overstate budgets. Shared by
    ///      every depth view so they cannot drift from the fill path.
    /// @notice Q68 — the CDT one `liquidate(asset, maxAmount, ..)` call consumes
    ///         under a work allowance, the work it spends, and whether the work
    ///         cap (not the depth) is what stopped it. The engine calls this
    ///         BEFORE it takes fees or seizes collateral, with one allowance
    ///         shared over a position's assets, then asks `liquidate` for
    ///         exactly `cdt`. Waiting bids are not counted: `liquidate` may
    ///         promote some, which only adds depth at the same work.
    /// @dev    H6: `gross` is the collateral the fill costs, in CDT at the
    ///         oracle price: Σ over slots of `consumed / (1 - premiumOf(slot))`.
    ///         A bid at premium π buys collateral at `oracle × (1 - π)` (Rust
    ///         `bid.rs:607-608`). `maxGross` is the collateral the position can
    ///         give, in the same unit; the fill stops when it is used up.
    function liquidationReach(bytes32 asset, uint256 maxAmount, uint256 maxGross, uint256 work)
        external
        view
        returns (uint256 cdt, uint256 gross, uint256 used, bool capped)
    {
        if (!queues[asset].exists) revert UnknownQueue(asset);
        _VirtualWalk memory vw = _walk();
        vw.capGross = maxGross;
        vw.capWork = work;
        return _reach(asset, maxAmount, vw);
    }

    /// @dev The plan `liquidate` executes: same slots, same order, same work.
    ///      `vw` is consumed (its budgets are spent down) — pass a copy.
    function _reach(bytes32 asset, uint256 maxAmount, _VirtualWalk memory vw)
        internal
        view
        returns (uint256 cdt, uint256 gross, uint256 used, bool capped)
    {
        uint256 maxGross = vw.capGross;
        uint256 work = vw.capWork;
        uint256 legM = vw.active ? lqRegistry.legMask(asset) : 0;
        for (
            uint256 m = (activeTierMask[asset] | legM) & _rangeMask(queues[asset].maxPremium);
            m != 0 && cdt < maxAmount && gross < maxGross;
            m &= m - 1
        ) {
            uint256 p = _lsb(m);
            vw.active = ((legM >> p) & 1) != 0;
            (uint256 c, uint256 g, uint256 w, uint8 stop) =
                _reachSlot(asset, p, maxAmount - cdt, maxGross - gross, work - used, vw);
            cdt += c;
            gross += g;
            used += w;
            if (stop == 2) return (cdt, gross, used, true);
            if (stop == 1) return (cdt, gross, used, cdt < maxAmount && gross < maxGross);
        }
    }

    /// @dev ONE slot of the plan. `stop`: 0 go on, 1 a leg of this slot did not
    ///      fit the work allowance, 2 the slot itself did not fit.
    function _reachSlot(bytes32 asset, uint256 p, uint256 capCdt, uint256 capGross, uint256 left, _VirtualWalk memory vw)
        internal
        view
        returns (uint256 c, uint256 g, uint256 w, uint8 stop)
    {
        uint256 d;
        (d, w) = _slotPlan(slots[asset][p]);
        if (w > left) return (0, 0, 0, 2);
        uint256 v;
        uint256 ph;
        if (vw.active) {
            uint256 wl;
            bool more;
            (v, ph, wl, more) = lqRegistry.legPlan(asset, p, vw.potBudget, vw.phyBudget, left - w);
            w += wl;
            if (more) stop = 1;
        }
        uint256 all = d + v + ph;
        if (all == 0) return (0, 0, w, stop);
        c = all < capCdt ? all : capCdt;
        // H6: this slot's bids pay `1 - premium` per unit of collateral value.
        uint256 k = 1e18 - premiumOf(p);
        g = OZMath.mulDiv(c, _WAD, k);
        if (g > capGross) {
            // The position's collateral runs out inside this slot.
            g = capGross;
            c = OZMath.mulDiv(g, k, _WAD);
            stop = 0;
        }
        // The two global budgets fall by each leg's pro-rata share.
        vw.potBudget -= OZMath.mulDiv(c, v, all);
        vw.phyBudget -= OZMath.mulDiv(c, ph, all);
    }

    function _walk() internal view returns (_VirtualWalk memory vw) {
        if (address(lqRegistry) == address(0)) return vw;
        vw.active = true;
        vw.phyBudget = lqRegistry.biddingEscrowTotalOf();
        if (address(lqTransmuter) != address(0)) vw.potBudget = lqRegistry.potUsable();
    }

    /// @notice HP-50 — Σ believed DIRECT-DEPOSITOR (PHY) depth across `asset`'s
    ///         tiers. Backed 1:1 by CDT escrowed in `LiquidationEscrow`.
    function physicalBidSupply(bytes32 asset) public view returns (uint256) {
        Queue storage q = queues[asset];
        if (!q.exists || address(lqRegistry) == address(0)) return 0;
        _VirtualWalk memory vw = _walk();
        (, uint256 phy) = lqRegistry.legSupply(asset, q.maxPremium, vw.potBudget, vw.phyBudget);
        return phy;
    }

    /// @notice HP-50 — a principal's believed depth on ONE leg.
    /// @param  trancheAsset the tranche the principal lives in (VIRT), or
    ///                      `bytes32(0)` together with `phy = true` for the
    ///                      direct-depositor pool.
    function legDepthOf(address depositor, bytes32 trancheAsset, bool junior, bool phy, bytes32 asset, uint256 premium)
        external
        view
        returns (uint256 amount)
    {
        (, amount) = lqRegistry.legBidOf(depositor, trancheAsset, junior, phy, asset, premium);
    }

    /// @notice The escrowed-only supply (pre-W6 semantics), for tests + tooling
    ///         that need to separate the legs.
    function escrowedBidSupply(bytes32 asset) external view returns (uint256) {
        Queue storage q = queues[asset];
        if (!q.exists) return 0;
        return _totalBidSupply(asset, q.maxPremium);
    }

    /// @notice Believed transmuter-backed VIRT depth across `asset`'s tiers,
    ///         under the single live `pot × 80%` budget. Zero while unwired.
    function virtualBidSupply(bytes32 asset) public view returns (uint256 v) {
        Queue storage q = queues[asset];
        if (!q.exists || address(lqRegistry) == address(0) || address(lqTransmuter) == address(0)) return 0;
        _VirtualWalk memory vw = _walk();
        (v,) = lqRegistry.legSupply(asset, q.maxPremium, vw.potBudget, vw.phyBudget);
    }

    /// @notice Believed transmuter-backed VIRT depth at ONE premium slot,
    ///         clamped by the live pot ceiling.
    function virtualDepthAt(bytes32 asset, uint256 premium) external view returns (uint256 v) {
        if (address(lqRegistry) == address(0) || address(lqTransmuter) == address(0)) return 0;
        _VirtualWalk memory vw = _walk();
        (v,) = lqRegistry.legDepthAt(asset, premium, vw.potBudget, vw.phyBudget);
    }

    /// @notice The number of distinct depositors holding a VIRT bid at one
    ///         premium slot (bounded by the registry's per-slot cap).
    function virtualBidCount(bytes32 asset, uint256 premium) external view returns (uint256) {
        return lqRegistry.legBidCount(asset, premium, false);
    }

    /// @notice A depositor's live VIRT bid at `(asset, premium, junior)`: its id
    ///         and remaining size. `id == 0 && amount == 0` ⇒ none.
    function virtualBidOf(bytes32 asset, uint256 premium, address depositor, bool junior, bytes32 trancheAsset)
        external
        view
        returns (uint256 bidId, uint256 amount)
    {
        return lqRegistry.legBidOf(depositor, trancheAsset, junior, false, asset, premium);
    }

    /// @notice Pending liquidation collateral for an active bid, computed
    ///         on the live product/sum snapshots (no state mutation).
    /// @dev    Mirrors Rust `claim_liquidations`'s read path
    ///         (bid.rs:529-548): `liquidated_collateral + residue_collateral`
    ///         plus the bid's already-accrued `pending_liquidated_collateral`.
    ///         Uses the two-portion formula via
    ///         `_calculateLiquidatedCollateral` so cross-epoch / cross-scale
    ///         bidders see their share correctly.
    ///         HP-50: an id this book does not hold may still be a LEG bid, so
    ///         the read falls through to the registry rather than reporting a
    ///         depositor's accrued winnings as zero.
    function pendingCollateral(bytes32 asset, uint256 bidId) external view returns (uint256) {
        BidLoc memory loc = bidIndex[asset][bidId];
        if (!loc.exists) {
            return address(lqRegistry) == address(0) ? 0 : lqRegistry.legPending(asset, bidId);
        }
        if (loc.waiting) return 0;
        PremiumSlot storage s = slots[asset][loc.premium];
        Bid memory b = s.bids[loc.indexPlusOne - 1];
        // PROPOSAL D15: fold the tier's pending draws in before attributing.
        (uint256 liquidated,) = _calculateLiquidatedCollateral(asset, loc.premium, b, _slotView(s));
        return b.pendingLiquidatedCollateral + liquidated;
    }


    /// @notice Live principal of an active bid, computed on read.
    ///         Rust `calculate_remaining_bid` (bid.rs:862-913).
    /// @dev    Closes CL-5 / LQ-D-12: `b.amount` alone is STALE after a
    ///         partial draw because `_partialDraw` is now O(1) and no
    ///         longer rewrites per-bid amounts. Callers that need the
    ///         live principal of an active bid MUST use this view.
    function getActiveBidLive(bytes32 asset, uint256 premium, uint256 idx)
        external
        view
        returns (uint256 remainingPrincipal)
    {
        PremiumSlot storage s = slots[asset][premium];
        Bid memory b = s.bids[idx];
        // PROPOSAL D15: fold the tier's pending draws in before attributing.
        (remainingPrincipal,) = _calculateRemainingBid(b, _slotView(s));
    }

    // =================================================================
    // Internal — Liquity-style scalable product/sum
    // (Rust port; bid.rs:591-680, 779-913)
    // =================================================================

    /// @dev Settle a bid's accrued collateral + live principal into its
    ///      record. Mirrors the post-claim update in Rust
    ///      `claim_liquidations` (bid.rs:554-566): writes
    ///        b.amount       <- remaining_bid
    ///        b.productSnap  <- slot.product_snapshot
    ///        b.sumSnap      <- slot.sum_snapshot
    ///        b.scaleSnap    <- slot.current_scale
    ///        b.epochSnap    <- slot.current_epoch (set explicitly here;
    ///                        Rust only re-uses on same-epoch reads)
    ///      Adds the period's `liquidated_collateral` to
    ///      `pendingLiquidatedCollateral` (bid.rs:543) so the next
    ///      claim/retract can drain it. Caller is responsible for
    ///      emitting any external transfers.
    /// @dev PROPOSAL D15: every caller (`retractBid`, `claimLiquidations`) runs
    ///      `_foldPending` on the tier first, so the storage read below is already
    ///      settled and the `SlotView` it builds is clean (`dirty == false`).
    function _accrueBid(Bid storage b, bytes32 asset, uint256 premium, PremiumSlot storage s) internal {
        Bid memory snap = b; // snapshot read for view-only math
        SlotView memory v = _slotView(s);
        (uint256 remaining,) = _calculateRemainingBid(snap, v);
        (uint256 liquidated,) = _calculateLiquidatedCollateral(asset, premium, snap, v);
        if (liquidated > 0) b.pendingLiquidatedCollateral += liquidated;
        b.amount = remaining;
        // [PROPOSAL D15: roll the snapshots forward ONLY for a record that is
        //  still in the tier's CURRENT epoch. A record a deferred drain RETIRED
        //  sits at an older epoch, and that gap is what makes `liveBids`
        //  decidable at `retractBid` time — rolling it forward would make a dead
        //  record indistinguishable from a live one and underflow the counter.
        //  Leaving it behind is safe and costs nothing: `remaining` is already 0
        //  for a retired record, so `b.amount == 0` makes every later
        //  `_calculateRemainingBid` / `_calculateLiquidatedCollateral` on it
        //  return 0 regardless of its stale snapshots — it cannot double-claim.
        //  `epochSnapshot` is no longer written at all: on the live path it
        //  already equals `v.epoch`, so this also drops one SSTORE from every
        //  retract and claim.]
        if (snap.epochSnapshot == v.epoch) {
            b.productSnapshot = v.product;
            b.sumSnapshot = v.sum;
            b.scaleSnapshot = v.scale;
        }
        // [/D15]
    }

    /// @dev Port of Rust `calculate_remaining_bid` (bid.rs:862-913).
    ///      Returns the bid's live principal + a residue (always 0 in
    ///      the floored Solidity port; Rust's residue path is for
    ///      Decimal256-to-integer conversion and is captured here only
    ///      for signature parity).
    /// @dev   Branches:
    ///        - epoch_diff > 0   → 0 (pool was emptied; bid wiped)
    ///        - scale_diff == 0  → remaining = b.amount * P_now / P_snap
    ///        - scale_diff == 1  → remaining = b.amount * P_now / P_snap / 1e9
    ///        - scale_diff >= 2  → 0 (precision rot beyond two scales)
    function _calculateRemainingBid(Bid memory b, SlotView memory v)
        internal
        pure
        returns (uint256 remaining, uint256 residue)
    {
        if (b.productSnapshot == 0) return (0, 0);
        // Cross-epoch pool was emptied → bid is fully consumed (bid.rs:866-868).
        // PROPOSAL D15: a tier that is pending-drained reaches this branch through
        // the FOLDED epoch in `v`, so a dead bid reads 0 without the eager drain
        // ever having had to walk the tier and delete it.
        if (v.epoch != b.epochSnapshot) return (0, 0);
        // scale_diff = slot.scale - bid.scale (checked-sub via underflow-revert).
        uint256 scaleDiff = v.scale - b.scaleSnapshot;
        if (scaleDiff == 0) {
            // bid.rs:869-870 — no scale bump.
            remaining = OZMath.mulDiv(b.amount, v.product, b.productSnapshot);
        } else if (scaleDiff == 1) {
            // bid.rs:871-876 — one scale bump; divide by SCALE_FACTOR.
            uint256 scaled = OZMath.mulDiv(b.amount, v.product, b.productSnapshot);
            remaining = scaled / SCALE_FACTOR;
        } else {
            // bid.rs:877-878 — beyond two scale bumps the remaining is 0.
            remaining = 0;
        }
        residue = 0; // Solidity port floors at every mulDiv; no residue stack.
    }

    /// @dev Port of Rust `calculate_liquidated_collateral` (bid.rs:779-834).
    ///      Implements the two-portion formula:
    ///        first_portion  = reference_sum - bid.sumSnapshot
    ///        second_portion = (next_scale_sum - reference_sum) / SCALE_FACTOR
    ///        liquidated    = bid.amount * (first + second) / bid.productSnapshot
    ///      where `reference_sum = epochScaleSum[(asset, premium,
    ///      bid.epoch, bid.scale)]`. When the reference snapshot is
    ///      missing or trails the bid's own sum (drift / fresh bid),
    ///      the function returns 0.
    function _calculateLiquidatedCollateral(
        bytes32 asset,
        uint256 premium,
        Bid memory b,
        SlotView memory v
    ) internal view returns (uint256 liquidated, uint256 residue) {
        if (b.productSnapshot == 0) return (0, 0);
        // Two-portion math depends on the slot's recorded sum at the
        // bid's (epoch, scale). Live-epoch + live-scale also flow through
        // this branch — `epochScaleSum` is written by the fold on every
        // consumption, so a same-epoch / same-scale bid sees its slot's
        // current sum mirrored in the map.
        uint256 referenceSum;
        if (b.epochSnapshot == v.epoch && b.scaleSnapshot == v.scale) {
            // Optimisation: avoid the map lookup; `v.sum` is the live value.
            // Matches Rust where a same-(epoch,scale) read would land on the
            // just-written value anyway.
            referenceSum = v.sum;
        } else {
            referenceSum = _sumAt(asset, premium, b.epochSnapshot, b.scaleSnapshot, v);
        }
        // bid.rs:794-796 — empty / trailing reference → zero accrual.
        if (referenceSum == 0 || referenceSum < b.sumSnapshot) {
            return (0, 0);
        }
        uint256 firstPortion = referenceSum - b.sumSnapshot;
        // bid.rs:800-817 — second-portion read at (epoch, scale+1).
        uint256 secondPortion;
        uint256 nextScaleSum = _sumAt(asset, premium, b.epochSnapshot, b.scaleSnapshot + 1, v);
        if (nextScaleSum > referenceSum) {
            secondPortion = (nextScaleSum - referenceSum) / SCALE_FACTOR;
        }
        uint256 totalPortion = firstPortion + secondPortion;
        // bid.rs:819-823 — liquidated = bid.amount * (first + second) / P_snapshot.
        liquidated = OZMath.mulDiv(b.amount, totalPortion, b.productSnapshot);
        residue = 0; // floor-only; no residue stack.
    }

    /// @dev PROPOSAL D15 — `epochScaleSum[(asset, premium, e, sc)]` as it WOULD
    ///      read once the tier's pending draws are folded. A fold rewrites exactly
    ///      one entry of that map, the one at the PRE-fold `(epoch, scale)`; every
    ///      other key is historical and cannot move. So the override is a single
    ///      key comparison, and when the tier is clean this is the plain lookup.
    function _sumAt(bytes32 asset, uint256 premium, uint256 e, uint256 sc, SlotView memory v)
        internal
        view
        returns (uint256)
    {
        if (v.dirty && e == v.keyEpoch && sc == v.keyScale) return v.keySum;
        return epochScaleSum[_epochScaleKey(asset, premium, e, sc)];
    }

    // =================================================================
    // PROPOSAL D15 — DEFERRED SETTLEMENT
    //
    // WHAT MOVED. `liquidate` used to fold each touched tier's Liquity indexes
    // on the spot (`_partialDraw`: sumSnapshot, totalBidAmount,
    // epochScaleSum[...], productSnapshot + a possible scale bump) and, on a full
    // drain (`_drainSlot`), to LOOP over every bid in the tier crediting
    // `claimableCollateral` and popping the record. There is no cap on active
    // bids per tier, so that loop was unbounded — a liveness risk as well as the
    // single biggest line item on the liquidation path.
    //
    // Now `_recordDraw` debits the tier's live `totalBidAmount` and adds the
    // (CDT consumed, collateral received) pair to two cumulative counters. The
    // index fold happens ONCE, in `_foldPending`, before the tier's next bid-set
    // change: `submitBid`, `retractBid`, `claimLiquidations`, and waiting-bid
    // promotion inside `liquidate`. Views fold on read via `_slotView`.
    //
    // WHY IT IS EXACT. Within a tier consumption is pro-rata, so while the bid
    // set is fixed, sequential draws (c1,k1),(c2,k2) compose into the aggregate
    // (c1+c2, k1+k2):
    //     S:  S + k1·P/T + k2·(P·(T−c1)/T)/(T−c1)  =  S + (k1+k2)·P/T
    //     P:  P·(T−c1)/T · (T−c1−c2)/(T−c1)        =  P·(T−c1−c2)/T
    //     T:  T − c1 − c2
    // and every bidder's live principal d·(T−ΣC)/T and collateral d·ΣK/T follow.
    // The ONLY differences are wei-level: the fold floors ONCE where the eager
    // path floored per draw, and never above the collateral the tier actually
    // received (ΔS is itself floored).
    // DIRECTION — CORRECTED 2026-09-18. `mulDiv` flooring is superadditive, so
    // across a run of draws with a FIXED bid set the deferred side is never
    // BELOW the eager side for a bidder. A RETRACT in the middle of such a run
    // breaks that premise: `retractBid` debits the FLOORED live principal, so
    // from that point the two chains are seeded differently and the gap can go
    // either way. MEASURED by the 256-run differential fuzz: worst bidder
    // shortfall 486 wei on a 1.59e20 principal (~3e-18 relative), on both the
    // retractable-principal and the collateral-received legs. The property is a
    // BOUND, not a direction — see `BIDDER_SHORTFALL_TRIPWIRE` in
    // test/LiqQueueDeferredDifferential.t.sol.
    //
    // A fully consumed tier is simply `totalBidAmount == 0` with pending > 0. Its
    // bids are left in place as dead OLD-EPOCH records: `_calculateRemainingBid`
    // already returns 0 on an epoch mismatch, and `_calculateLiquidatedCollateral`
    // already reconstructs a cross-epoch bidder's share from
    // `epochScaleSum[(closing epoch, closing scale)]`, which the fold writes. The
    // record is popped when its owner next acts.
    // =================================================================

    /// @dev PROPOSAL D15 — one tier's state with its pending draws folded in.
    ///      Reads storage only; `_foldPending` is this function plus the writes.
    function _slotView(PremiumSlot storage s) internal view returns (SlotView memory v) {
        v.total = s.totalBidAmount;
        v.product = s.productSnapshot;
        v.sum = s.sumSnapshot;
        v.epoch = s.currentEpoch;
        v.scale = s.currentScale;
        v.keyEpoch = v.epoch;
        v.keyScale = v.scale;
        uint256 pendCdt = uint256(s.cumCdt) - s.setCdt;
        uint256 pendColl = uint256(s.cumColl) - s.setColl;
        if (pendCdt == 0 && pendColl == 0) {
            v.keySum = v.sum;
            return v;
        }
        v.dirty = true;
        // `totalBidAmount` is debited eagerly, so the tier's depth BEFORE the
        // pending draws is recoverable without a second counter.
        uint256 pre = v.total + pendCdt;
        // [STEP 1: advance sumSnapshot — bid.rs:643-646, S += (K/T)·P.]
        if (pendColl > 0 && pre > 0) v.sum += OZMath.mulDiv(pendColl, v.product, pre);
        // [STEP 2: the closing sum at the PRE-fold (epoch, scale) — bid.rs:651-658
        //  `store_epoch_scale_sum`. This is the single `epochScaleSum` entry a fold
        //  rewrites, and it is what a cross-epoch / cross-scale bidder reads.]
        v.keySum = v.sum;
        if (v.total == 0) {
            // [STEP 3a: the tier was fully consumed — bid.rs:662-667. Reset the
            //  indexes and bump the epoch. NO walk over `s.bids`: the records stay
            //  as dead old-epoch entries and settle when their owner next acts.]
            v.product = MembraneConstants.DECIMAL_FRACTIONAL;
            v.sum = 0;
            v.epoch += 1;
            v.scale = 0;
        } else {
            // [STEP 3b: advance productSnapshot — bid.rs:669-680. `(1 − C/T)` is
            //  expressed as `(T − C)/T` to stay in integers and keep Rust's
            //  Decimal256 multiplication order. `_recordDraw` guarantees the
            //  AGGREGATE never crosses a scale bump, so the branch below runs only
            //  for a pending set of exactly one draw — where it IS the eager step,
            //  single bump and clamp included.]
            uint256 newProduct = OZMath.mulDiv(v.product, v.total, pre);
            if (newProduct < SCALE_FACTOR) {
                v.scale += 1;
                newProduct = OZMath.mulDiv(v.product * SCALE_FACTOR, v.total, pre);
                if (newProduct == 0) newProduct = 1;
            }
            v.product = newProduct;
        }
    }

    /// @dev PROPOSAL D15 — write the folded view back and mark the pending
    ///      consumed. Idempotent: a clean tier returns before touching storage.
    function _foldPending(bytes32 asset, uint256 premium, PremiumSlot storage s) internal {
        uint128 cc = s.cumCdt;
        uint128 ck = s.cumColl;
        if (cc == s.setCdt && ck == s.setColl) return;

        SlotView memory v = _slotView(s);
        epochScaleSum[_epochScaleKey(asset, premium, v.keyEpoch, v.keyScale)] = v.keySum;
        s.sumSnapshot = v.sum;
        s.productSnapshot = v.product;
        if (v.epoch != v.keyEpoch) {
            s.currentEpoch = v.epoch;
            emit SlotDrained(asset, premium, v.epoch - 1);
        }
        if (v.scale != v.keyScale) s.currentScale = v.scale;
        // [PROPOSAL D15 FIXUP2 — THRESHOLD RESET, not zero-at-fold.
        //
        //  THE SCHEME: advance the settled prefix (`set := cum`), so both pairs
        //  are MONOTONE and the liquidation path's SSTORE on `cum` stays a
        //  non-zero→non-zero one (2.9k) for the whole life of the tier. Reset
        //  all four to 0 only when a counter passes `CUM_RESET_THRESHOLD`.
        //
        //  WHY NOT ZERO EVERY FOLD (the first fixup, reverted here): zeroing
        //  cycles the `cum` slot 0→non-zero→0 forever, so the FIRST DRAW OF
        //  EVERY ERA pays a 20k zero→non-zero SSTORE on the LIQUIDATION path —
        //  +17.1k per era, moved from the bidder who folds onto the liquidator.
        //  Every gas-audit scenario is era-1 blind (no tier is folded before the
        //  measured liquidation), so the regression could not show there; it is
        //  now pinned by `test_LiqQueue_D15_DrawAfterFold_CostsTheSameAsDrawWithoutFold`.
        //  Zeroing also left `setCdt/setColl` dead (only ever written 0).
        //
        //  WHY THE CLIFF IS STILL CLOSED. `cumCdt` was always bounded per drain
        //  cycle by `MAX_BID_THRESHOLD` (a tier's depth can never exceed
        //  `bidThreshold + minimumBid`), but `cumColl` accumulates the caller's
        //  `sentAmount`, which nothing in this contract bounds — a tier's
        //  LIFETIME collateral could cross 2^128 and brick every later
        //  liquidation into it. With the reset:
        //    (i)  every fold leaves `cum <= CUM_RESET_THRESHOLD` (= 2^127): it
        //         either passed the threshold and both pairs went to 0, or it
        //         did not and `cum` is unchanged at or below it;
        //    (ii) therefore an unfolded RUN starts from at most 2^127, and the
        //         2^128 wall can only be reached by a run that itself adds more
        //         than 2^127 — i.e. by ONE caller's own `sentAmount` stream
        //         between two bidder actions, never by LIFETIME accumulation.
        //  (ii) is exactly the residue `_recordDraw`'s check at the overflow
        //  site guards, which is why that check STAYS as belt and braces rather
        //  than being deleted: the reset removes the unbounded-lifetime cliff,
        //  not the unbounded-single-run one.
        //
        //  SPLIT-FOLD CORRECTNESS WITH `set* != 0`. Everything downstream reads
        //  only the DIFFERENCE `cum - set` (`_slotView`, and the early return at
        //  the head of this function), and `set <= cum` always holds because
        //  this is `set`'s only writer and it assigns the `cum` it just read (or
        //  zeroes both together). `_recordDraw`'s split path folds first — which
        //  lands here and makes `pending == 0` whichever branch runs — then adds
        //  the new draw to `cum` and folds again, so the second fold sees
        //  `pending == c/k` exactly, with or without a non-zero prefix.]
        if (cc > CUM_RESET_THRESHOLD || ck > CUM_RESET_THRESHOLD) {
            s.cumCdt = 0;
            s.cumColl = 0;
            s.setCdt = 0;
            s.setColl = 0;
        } else {
            s.setCdt = cc;
            s.setColl = ck;
        }
        // Belt and braces: `_recordDraw` already retired the live set and cleared
        // the bit at the moment the tier hit zero, so both lines below are
        // normally no-ops. They cost one warm SLOAD each and make `_foldPending`
        // correct on its own, independently of who calls it.
        // PROPOSAL D15: a drained tier has no live members any more — every
        // record in `bids[]` is now a dead old-epoch entry. This is what makes
        // `_consumeSlotLegs` and `_syncTierBitAfterPop` behave EXACTLY as they
        // did when the eager drain popped the array.
        if (v.total == 0) s.liveBids = 0;
        // R1: a tier whose escrowed depth is now zero AND whose LIVE set is empty
        // loses its bit. A pending-drained tier still holding dead bid records
        // CLEARS it, exactly where `_drainSlot` used to: `_syncTierBitAfterPop`
        // is stated on `liveBids`, not on `bids.length`, so the dead records do
        // not hold the bit open. That is what makes the R1 masks BIT-EQUAL to the
        // eager path rather than an over-approximation of it.
        if (v.total == 0) _syncTierBitAfterPop(asset, premium, false);
    }

    /// @dev PROPOSAL D15 — the liquidation path's ONLY tier write. Debits the live
    ///      escrowed depth and accumulates the draw. O(1), no bid walk, no index
    ///      work, and no per-tier `epochScaleSum` write.
    /// @param c CDT this liquidation consumed from the tier's ESCROWED depth.
    /// @param k collateral the tier's escrowed share received for it.
    function _recordDraw(bytes32 asset, uint256 premium, PremiumSlot storage s, uint256 c, uint256 k)
        internal
    {
        uint256 cur = s.totalBidAmount;
        uint256 newTotal = cur - c;
        uint256 pendCdt = uint256(s.cumCdt) - s.setCdt;

        // [SCALE-BUMP GUARD. One aggregated fold must never cross a scale bump:
        //  the eager chain bumps at most ONCE PER DRAW and then clamps, so an
        //  aggregate that needed two bumps would land on a different (product,
        //  scale) pair than the eager path and could move the `scaleDiff >= 2`
        //  wipe boundary — a behaviour difference, not a rounding one. When a draw
        //  WOULD take the aggregate across the bump, settle the earlier pending
        //  first (by induction that fold never bumps) and then let this draw fold
        //  on its own, which is bit-for-bit the eager step. With no pending there
        //  is nothing to aggregate, so the guard is skipped and the eventual
        //  single-draw fold is exact by the same argument.]
        bool splitFold;
        if (newTotal != 0 && pendCdt != 0) {
            if (OZMath.mulDiv(s.productSnapshot, newTotal, cur + pendCdt) < SCALE_FACTOR) splitFold = true;
        }
        if (splitFold) _foldPending(asset, premium, s);
        // [/guard]

        s.totalBidAmount = uint224(newTotal); // only ever DECREASES; bound checked at the growth sites
        if (newTotal == 0) {
            // [PROPOSAL D15: the tier is fully consumed. Retire its live set NOW,
            //  not at the fold — `liveBids` shares `totalBidAmount`'s slot, so
            //  this costs nothing, and it is what keeps three things byte-exact
            //  with the eager drain from the moment `liquidate` returns:
            //    - `_consumeSlotLegs` refuses the tier on any LATER draw in the
            //      same transaction or a later one (eager: `bids.length == 0`);
            //    - the R1 active bit clears here, exactly where `_drainSlot`
            //      cleared it, so `tierMasks()` never reports a drained tier as
            //      occupied;
            //    - a dust-only tier can never be "filled" by dead records, which
            //      is the defect the differential caught: 767 wei of stale
            //      `totalBidAmount` was absorbing an entire `sentAmount`.
            //  The records themselves stay; they become UNREADABLE as live the
            //  moment anything folds the tier, because the fold bumps the epoch
            //  past their snapshot. No caller can observe them in between: every
            //  entry point that touches a bid folds the tier first.]
            s.liveBids = 0;
            _syncTierBitAfterPop(asset, premium, false);
            // [/D15]
        }
        uint256 nc = uint256(s.cumCdt) + c;
        uint256 nk = uint256(s.cumColl) + k;
        if (nc > type(uint128).max || nk > type(uint128).max) revert CumulativeDrawOverflow();
        s.cumCdt = uint128(nc);
        s.cumColl = uint128(nk);

        if (splitFold) _foldPending(asset, premium, s);
    }

    /// @dev REMEDIATION (LQ-D-03): port of Rust `set_slot_total`
    ///      (bid.rs:687-752). Lazy-promotes waiting bids to active when
    ///      either (a) the bid's `waitEnd` has passed OR (b) the slot's
    ///      `totalBidAmount` is below the queue's `bidThreshold`. Called
    ///      at the head of every per-premium liquidate walk.
    /// @dev Q68: promotes at most `promo` bids and returns what is left of it.
    function _processWaitingBids(bytes32 asset, uint256 premium, uint256 promo) internal returns (uint256) {
        Queue storage q = queues[asset];
        PremiumSlot storage s = slots[asset][premium];
        uint256 i = 0;
        // PROPOSAL D15: the promotion below is a BID-SET CHANGE, so the tier's
        // deferred draws must be folded first — done lazily, on the first actual
        // promotion, so a tier whose waiting bids all stay put pays nothing.
        // `capacityAvailable` is evaluated on `totalBidAmount`, which is debited
        // eagerly by `_recordDraw`, so the promotion DECISION is unaffected by
        // where the fold sits; only the snapshots the promoted bid inherits are.
        bool flushed;
        // We use a while-loop because waiting-list size shrinks during
        // promotions and the iterator must NOT advance when an in-place
        // swap-and-pop just moved a tail element into position `i`.
        while (i < s.waitingBids.length && promo != 0) {
            Bid storage w = s.waitingBids[i];
            bool waitElapsed = w.waitEnd <= block.timestamp;
            bool capacityAvailable = s.totalBidAmount <= q.bidThreshold;
            if (waitElapsed || capacityAvailable) {
                if (!flushed) {
                    _foldPending(asset, premium, s);
                    flushed = true;
                }
                // Promote: pop from waiting, push into active, re-index.
                uint256 bidId = w.id;
                // Snapshot the bid into memory for re-emit.
                Bid memory mem = w;
                mem.waitEnd = 0;
                mem.waiting = false;
                mem.productSnapshot = s.productSnapshot;
                mem.sumSnapshot = s.sumSnapshot;
                mem.epochSnapshot = s.currentEpoch;
                mem.scaleSnapshot = s.currentScale;
                // Remove from waitingBids (swap-and-pop).
                uint256 lastIdx = s.waitingBids.length - 1;
                if (i != lastIdx) {
                    Bid memory tail = s.waitingBids[lastIdx];
                    s.waitingBids[i] = tail;
                    BidLoc storage tailLoc = bidIndex[asset][tail.id];
                    tailLoc.indexPlusOne = i + 1;
                }
                s.waitingBids.pop();
                // R1: the waiting list may have just emptied.
                _syncTierBitAfterPop(asset, premium, true);
                // Push into active.
                s.bids.push(mem);
                uint256 newTotal_ = uint256(s.totalBidAmount) + mem.amount;
                if (newTotal_ > type(uint224).max) revert TierDepthOverflow();
                s.totalBidAmount = uint224(newTotal_);
                s.liveBids += 1; // PROPOSAL D15

                bidIndex[asset][bidId] = BidLoc({
                    premium: premium,
                    indexPlusOne: s.bids.length,
                    waiting: false,
                    exists: true
                });
                // R1: and the active list is now certainly non-empty.
                _setTierBit(asset, premium, false);
                emit WaitingBidActivated(asset, bidId, premium);
                --promo;
                // Do NOT advance i — the new occupant of slot i was just
                // swapped in from the tail.
            } else {
                unchecked {
                    ++i;
                }
            }
        }
        return promo;
    }

    // =================================================================
    // Internal helpers
    // =================================================================

    /// @dev R1 — bits 0..`maxPremium_` set. Restricts a tier-mask walk to the
    ///      queue's live premium range, mirroring the `p <= q.maxPremium` loop
    ///      bound it stands in for. `maxPremium` is hard-capped at
    ///      `MAX_PREMIUM` (50) by `addQueue` / `updateQueue`, so the `>= 255`
    ///      arm is unreachable defensive code against a future cap raise.
    function _rangeMask(uint256 maxPremium_) internal pure returns (uint256) {
        return maxPremium_ >= 255 ? type(uint256).max : (uint256(1) << (maxPremium_ + 1)) - 1;
    }

    /// @dev R1 — mark tier `premium` occupied on the chosen list. Reads first
    ///      so a push into an ALREADY-occupied tier (the common case) costs a
    ///      warm SLOAD and no SSTORE.
    function _setTierBit(bytes32 asset, uint256 premium, bool waiting) internal {
        uint256 bit = uint256(1) << premium;
        if (waiting) {
            uint256 m = waitingTierMask[asset];
            if (m & bit == 0) waitingTierMask[asset] = m | bit;
        } else {
            uint256 m = activeTierMask[asset];
            if (m & bit == 0) activeTierMask[asset] = m | bit;
        }
    }

    /// @dev R1 — re-derive tier `premium`'s bit from REAL storage after a pop.
    ///      Clears the bit IFF that tier is now unoccupied; writes nothing
    ///      otherwise, so the mask can never disagree with storage.
    /// @dev  The ACTIVE bit's occupancy predicate is the OR
    ///       `bids.length > 0 || totalBidAmount > 0`, so this arm clears only
    ///       on its negation — `bids.length == 0 && totalBidAmount == 0`, NOT
    ///       `bids.length == 0` alone. WHY: `totalBidAmount` can survive the
    ///       last bid as DUST.
    ///       `_accrueBid` / `_calculateRemainingBid` materialise a bid's live
    ///       principal with a FLOORING `mulDiv`, and `retractBid` debits only
    ///       that floored amount (`s.totalBidAmount -= retracted`, :1343)
    ///       before `_removeBid` pops the bid (:1348) — so a full retract of
    ///       the last bid after a partial draw can leave `bids.length == 0`
    ///       with `totalBidAmount > 0`. That dust is PRE-EXISTING behaviour
    ///       (it is inherited by the next bid pushed into the tier and is
    ///       counted by the naive supply sum); keeping the bit set is what
    ///       makes the masked `_totalBidSupply` equal the naive sum in every
    ///       reachable state, and keeps the STEP-4 consume walk exact (a
    ///       dust-only tier is still VISITED, and `_consumeSlotLegs` returns
    ///       `consume == 0` there exactly as it does today).
    ///       The WAITING arm has no such case: waiting bids are not credited
    ///       to `totalBidAmount` at all, so it stays `waitingBids.length == 0`.
    function _syncTierBitAfterPop(bytes32 asset, uint256 premium, bool waiting) internal {
        PremiumSlot storage s = slots[asset][premium];
        if (waiting) {
            if (s.waitingBids.length != 0) return;
        } else {
            // PROPOSAL D15: LIVE members, not raw array length, so a tier whose
            // only remaining records are dead clears its bit exactly as the eager
            // drain made it — the R1 mask keeps its pre-D15 meaning bit for bit.
            if (s.liveBids != 0 || s.totalBidAmount != 0) return;
        }
        uint256 bit = uint256(1) << premium;
        if (waiting) {
            uint256 m = waitingTierMask[asset];
            if (m & bit != 0) waitingTierMask[asset] = m & ~bit;
        } else {
            uint256 m = activeTierMask[asset];
            if (m & bit != 0) activeTierMask[asset] = m & ~bit;
        }
    }

    /// @dev R1: iterate only OCCUPIED tiers within the live premium range.
    ///      EXACT BY CONSTRUCTION — the active bit is defined as the OR
    ///      `liveBids > 0 || totalBidAmount > 0` (PROPOSAL D15 restated the
    ///      first half on the LIVE set; pre-D15 it was `bids.length`), so every
    ///      tier this loop skips contributes a provable ZERO to the naive sum:
    ///        - `totalBidAmount` only becomes non-zero at the two push sites
    ///          (`submitBid`'s active branch, `_processWaitingBids`'
    ///          promotion), which BOTH `_setTierBit` in the same statement
    ///          group;
    ///        - PROPOSAL D15 `_recordDraw` zeroes `totalBidAmount` and retires
    ///          `liveBids` BEFORE its `_syncTierBitAfterPop` (as the deleted
    ///          `_drainSlot` did), so the clear it triggers is honest;
    ///        - `retractBid` debits `totalBidAmount` BEFORE `_removeBid` →
    ///          `_syncTierBitAfterPop`, so the residual DUST a floored
    ///          `_accrueBid` can leave behind (see that helper's NatSpec)
    ///          KEEPS the bit and is still summed here.
    ///      Fuzz-guarded by LQ.inv_escrowed_supply_matches_naive_sum (equality
    ///      with the naive Σ over ALL p) and LQ.inv_active_mask_matches_bids.
    /// @dev Q68 — the escrowed depth one slot offers to a walk and the work it
    ///      costs.
    ///      Q89 merge (2026-11-15): on the curator line a full drain walked
    ///      every bid record of the slot, so PR #37 charged `W_BID` per record
    ///      and held 1 wei back in a slot over `DRAIN_MAX` records to rule the
    ///      full drain out. `master`'s PROPOSAL D15 (deferred settlement) makes
    ///      EVERY draw O(1) in the number of bids — `_recordDraw` writes the
    ///      slot's product/sum and never touches a bid record. The per-record
    ///      charge and the 1-wei hold-back are therefore gone: a slot costs
    ///      the same `W_SLOT` whatever it holds, and it can be drained in full.
    ///      Depth exists only while the slot has a LIVE bid (D15 leaves
    ///      settled-out records in `bids[]` until their owner next acts).
    function _slotPlan(PremiumSlot storage s) internal view returns (uint256 esc, uint256 w) {
        if (s.liveBids == 0) return (0, 0);
        esc = s.totalBidAmount;
        if (esc == 0) return (0, 0);
        w = W_SLOT;
    }

    function _totalBidSupply(bytes32 asset, uint256 maxPremium_) internal view returns (uint256 total) {
        uint256 m = activeTierMask[asset] & _rangeMask(maxPremium_);
        for (uint256 p = 0; m != 0; ++p) {
            if (m & 1 == 1) total += slots[asset][p].totalBidAmount;
            m >>= 1;
        }
    }

    // -----------------------------------------------------------------
    // -----------------------------------------------------------------
    // HP-50 — THE LEG SEAM.
    //
    // Everything below is a thin call into `LqProfileRegistry`, which owns the
    // per-user leg book for BOTH capital sources (VIRT tranche positions and
    // PHY direct-depositor principal). The queue supplies only what the
    // registry cannot see — the slot's ESCROWED depth, which the pro-rata split
    // needs, and the walk's two live never-overstate budgets — and spends its
    // budgets down by EXACTLY what came back filled.
    //
    // The split itself, the shortfall handling, the per-depositor draw and the
    // EAGER CROSS-LEG DEPLETION all execute inside the registry. VIRT and PHY
    // reach that one book through the SAME calls, which is the symmetry the
    // old arrangement lacked (PHY lived here, VIRT was mirrored there through
    // `adjustSeed`, and the two beliefs had to be kept in lockstep by hand).
    // -----------------------------------------------------------------

    /// @dev ONE slot of the STEP 4 walk (qnt:236-252). Returns the CDT it
    ///      consumed, the collateral it was allocated, the work it spent, and
    ///      `stop` when the work cap ends the walk at this slot (Q68).
    function _walkSlot(
        bytes32 asset,
        uint256 p,
        uint256 cdtBudget,
        _VirtualWalk memory vw,
        uint256 work
    ) internal returns (uint256 consume, uint256 slotCollateral, uint256 used, bool stop) {
        PremiumSlot storage s = slots[asset][p];
        (uint256 esc, uint256 wE) = _slotPlan(s);
        if (wE > work) return (0, 0, 0, true);
        // [W6 Stage 3 + HP-50: split the slot's consumption PRO-RATA across
        //  the THREE peers at this premium (escrowed / VIRT / PHY) and fill
        //  the two shadow legs BEFORE the collateral split, so a pot drained
        //  since `potUsable()` was read (or a depositor who has since exited)
        //  deflates this slot's consumption (partial fill) instead of minting
        //  a phantom one.]
        _SlotFill memory f = _consumeSlotLegs(asset, p, esc, cdtBudget, vw, work - wE);
        used = wE + f.work;
        stop = f.more;
        consume = f.consume;
        if (consume == 0) return (0, 0, used, stop);

        // H6 — the slot's PRICE. The engine sent `vw.sent` collateral for a
        // fill worth `vw.gross` CDT at the oracle price. A bid at premium π
        // buys at `oracle × (1 - π)` (Rust `bid.rs:607-608`), so this slot's
        // fill is worth `consume / (1 - premiumOf(p))` and receives that share
        // of what was sent — floored (pro-protocol), and never more than is
        // left. Within the slot the P/S attribution below is unchanged: every
        // capital source in a slot gets the same price.
        slotCollateral =
            OZMath.mulDiv(vw.sent, OZMath.mulDiv(consume, _WAD, 1e18 - premiumOf(p)), vw.gross);
        if (slotCollateral > vw.sent - vw.allocated) slotCollateral = vw.sent - vw.allocated;

        // [The slot's collateral splits at the SAME rate the CDT did —
        //  collateral-per-CDT is identical for all three capital sources in
        //  the slot. The escrowed remainder then flows through the UNCHANGED
        //  Liquity P/S attribution below.]
        uint256 vColl = f.vFilled == 0 ? 0 : OZMath.mulDiv(slotCollateral, f.vFilled, consume);
        uint256 pColl = f.pFilled == 0 ? 0 : OZMath.mulDiv(slotCollateral, f.pFilled, consume);
        // [/split]

        if (f.nPart > 0) {
            // Q89 merge: `master`'s PROPOSAL D15 `_recordDraw` serves BOTH the
            // partial draw and the full drain in O(1): it advances the slot's
            // product/sum (bumping the epoch on a full drain) and never walks
            // a bid record. The curator line's `_drainSlot` loop over the
            // slot's bids, which PR #37 had to cap, does not exist here.
            _recordDraw(asset, p, s, f.nPart, slotCollateral - vColl - pColl);
        }
        // The winnings belong to the DEPOSITORS, split in exactly the
        // proportion their capital funded the fill. Credited to their own
        // leg records inside the registry → `claimLiquidations` pays THEM.
        // ONE call covers both legs; it is skipped entirely when neither
        // filled, so an escrowed-only slot costs no cross-contract write.
        if (f.vFilled != 0 || f.pFilled != 0) {
            lqRegistry.legCredit(asset, p, vColl, pColl);
            if (f.vFilled != 0) emit LqVirtualFilled(asset, p, f.vRequested, f.vFilled, vColl);
            if (f.pFilled != 0) emit LqPhysicalFilled(asset, p, f.pFilled, pColl);
        }

        emit SlotConsumed(asset, p, consume, slotCollateral);
    }

    /// @dev HP-50 — split ONE premium slot's consumption across the three
    ///      capital sources sharing it and fill the two legs. Strictly pro-rata
    ///      by depth: there is NO priority between an escrowed bid, a
    ///      transmuter-backed leg and a direct-depositor leg, and no
    ///      junior/senior ordering (owner: "from the user perspective its all
    ///      prorata").
    function _consumeSlotLegs(
        bytes32 asset,
        uint256 p,
        uint256 esc,
        uint256 cdtBudget,
        _VirtualWalk memory vw,
        uint256 work
    ) internal returns (_SlotFill memory f) {
        // ESCROWED native depth (CDT physically pulled at `submitBid`), as
        // `_slotPlan` offers it.
        f.slotTotal = esc;
        if (!vw.active) {
            // Registry unwired ⇒ there are no legs of EITHER kind (the PHY
            // principal ledger lives there too), so the queue is escrowed-only
            // and behaves exactly as it did pre-W6.
            f.consume = f.slotTotal < cdtBudget ? f.slotTotal : cdtBudget;
            f.nPart = f.consume;
            return f;
        }
        (f.consume, f.nPart, f.vFilled, f.pFilled, f.vRequested, f.work, f.more) =
            lqRegistry.legConsume(asset, p, f.slotTotal, cdtBudget, vw.potBudget, vw.phyBudget, work);
        // `filled <= granted <= depth <= that leg's global budget`, so neither
        // subtraction can underflow.
        vw.potBudget -= f.vFilled;
        vw.virtFilled += f.vFilled;
        vw.phyBudget -= f.pFilled;
        vw.phyFilled += f.pFilled;
    }

    /// @dev Σ believed leg depth across `asset`'s tiers under the walk's two
    ///      global budgets. ONE call replaces the old per-tier `seedDepthOf`
    ///      loop, so the ladder now costs a single cross-contract read instead
    ///      of `maxPremium + 1` of them.
    function _legSupply(bytes32 asset, uint256 maxPremium_, _VirtualWalk memory vw)
        internal
        view
        returns (uint256)
    {
        if (!vw.active) return 0;
        (uint256 v, uint256 phy) = lqRegistry.legSupply(asset, maxPremium_, vw.potBudget, vw.phyBudget);
        return v + phy;
    }



    function _epochScaleKey(bytes32 asset, uint256 premium, uint256 epoch, uint256 scale)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(asset, premium, epoch, scale));
    }

    /// @dev Post-op runtime invariant guard. Cheap predicates only:
    ///      ≤ a few SLOADs, no unbounded loops. Called as the LAST line of
    ///      every state-changing external. Per the PHASE-N1 directive,
    ///      capital-loss paths revert here even if the call would
    ///      otherwise succeed.
    /// @dev C15 — takes its three config reads as ARGUMENTS so
    ///      `_checkInvariantsForQueue` can SLOAD them once and reuse them for
    ///      its own per-queue `Config` instead of re-reading all three.
    ///      Predicate set, evaluation order and revert selectors unchanged.
    function _checkInvariants(address owner_, address governance_, uint256 waitingBidsCap_)
        private
        pure
    {
        // [STEP 1: global role-distinctness (cheap, 2 SLOAD).]
        LiqQueueInvariants.Config memory c;
        c.owner = owner_;
        c.governance = governance_;
        c.max_premium = 0;
        c.bid_threshold = 0;
        c.max_slots = 0;
        c.waiting_bids_cap = waitingBidsCap_;

        if (!LiqQueueInvariants.inv_owner_governance_distinct(c)) {
            revert InvariantViolation_inv_owner_governance_distinct();
        }
        // [/STEP 1]

        // [STEP 2: structural predicates (cheap, return constants).
        //          These document architectural decisions of the port:
        //          - no reply handlers (we're EVM, not CosmWasm),
        //          - no stability pool (Membrane never had one),
        //          - only positions contract calls liquidate (qnt:511),
        //          - lowest-premium-first consumption (qnt:489-490).]
        if (!LiqQueueInvariants.inv_consumption_lowest_premium_first()) {
            revert InvariantViolation_inv_consumption_lowest_premium_first();
        }
        if (!LiqQueueInvariants.inv_no_reply_handlers()) {
            revert InvariantViolation_inv_no_reply_handlers();
        }
        if (!LiqQueueInvariants.inv_no_stability_pool()) {
            revert InvariantViolation_inv_no_stability_pool();
        }
        if (!LiqQueueInvariants.inv_only_positions_liquidates()) {
            revert InvariantViolation_inv_only_positions_liquidates();
        }
        // [/STEP 2]
    }

    /// @dev Per-queue invariant guard. Called from the queue-mutating
    ///      externals (addQueue / updateQueue / submitBid / retractBid /
    ///      liquidate / claimLiquidations). Reads ONE queue's bounds —
    ///      bounded SLOADs, no array iteration.
    function _checkInvariantsForQueue(bytes32 asset) private view {
        Queue storage q = queues[asset];
        // C15: the three global config fields are read ONCE here and handed to
        // the global check, instead of `_checkInvariants()` reading them and
        // this function reading them again. Reads have no side effects, so
        // hoisting them above the global check cannot change behaviour.
        address owner_ = owner;
        address governance_ = governance;
        uint256 waitingBidsCap_ = config.maximumWaitingBids;
        // Queue may not exist on early-return paths; if so, only run the
        // global check.
        _checkInvariants(owner_, governance_, waitingBidsCap_);
        if (!q.exists) return;

        LiqQueueInvariants.Config memory c;
        uint256 mp_ = q.maxPremium;
        c.owner = owner_;
        c.governance = governance_;
        c.max_premium = mp_;
        c.bid_threshold = q.bidThreshold;
        c.max_slots = mp_ + 1; // initialised in addQueue
        c.waiting_bids_cap = waitingBidsCap_;

        // [STEP 3: per-queue cheap predicates.]
        if (!LiqQueueInvariants.inv_max_premium_within_bounds(c)) {
            revert InvariantViolation_inv_max_premium_within_bounds();
        }
        if (!LiqQueueInvariants.inv_bid_threshold_within_bounds(c)) {
            revert InvariantViolation_inv_bid_threshold_within_bounds();
        }
        if (!LiqQueueInvariants.inv_no_unilateral_capital_loss_path_LQ(c)) {
            revert InvariantViolation_inv_no_unilateral_capital_loss_path_LQ();
        }
        // [/STEP 3]
        // NOTE: inv_waiting_bids_capped is per-slot; we already enforce it
        // at the write site in submitBid (qnt:436-439). Iterating every
        // (asset, premium) slot to check post-op would violate the
        // "cheap predicate" budget — skip per the PHASE-N1 guidance.
        // NOTE: inv_bid_id_monotone holds structurally because
        // `q.currentBidId = bidId + 1` after every submitBid; the only
        // writer is monotone by construction.
        // NOTE: inv_total_bid_amount_matches_active_sum,
        // inv_active_bid_no_wait_end, inv_waiting_bid_has_wait_end,
        // inv_product_snapshot_positive are tagged `ghost` (iterate
        // bids/snapshots) and are test-only.
    }

    /// @dev O(1) bid removal via swap-and-pop. Re-keys the moved bid in
    ///      the index; `delete` the removed slot's index entry.
    function _removeBid(bytes32 asset, uint256 bidId, bool waiting, uint256 premium, uint256 idx) internal {
        PremiumSlot storage s = slots[asset][premium];
        Bid[] storage list = waiting ? s.waitingBids : s.bids;
        uint256 last = list.length - 1;
        if (idx != last) {
            Bid memory tail = list[last];
            list[idx] = tail;
            BidLoc storage tailLoc = bidIndex[asset][tail.id];
            tailLoc.indexPlusOne = idx + 1;
        }
        list.pop();
        delete bidIndex[asset][bidId];
        // R1: whichever list was popped may have just emptied. Two literal
        // calls: with a variable flag the optimizer kept a third, generic copy
        // of the helper beside the two it specialises for `true` and `false`.
        if (waiting) _syncTierBitAfterPop(asset, premium, true);
        else _syncTierBitAfterPop(asset, premium, false);
    }
}
