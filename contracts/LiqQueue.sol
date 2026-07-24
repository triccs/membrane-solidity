// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math as OZMath} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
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
    function liquidateVirtual(bytes32 asset, uint256 tier, uint256 amount) external returns (uint256 consumed);
}

/// @title  ILqTransmuterDraw
/// @notice W6 Stage 3 (HP-51 virtual escrow) — the Transmuter surface the queue
///         PULLS the real CDT from at FILL time (the CDT stays in the pot until
///         then; it is never escrowed at `submitBid`). `trancheStates(...).
///         total_staked` on the junior side is the queryable junior capacity
///         used for the HP-47 junior-first draw ordering.
/// @dev    The queue must be wired as the Transmuter's `liquidationConsumer`.
interface ILqTransmuterDraw {
    function drawForLiquidation(bytes32 asset, bool junior, uint256 cdtAmount) external;
    function trancheStates(bytes32 asset, bool junior)
        external
        view
        returns (uint256 vault_token_supply, uint256 total_staked);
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
contract LiqQueue is MembraneAccessControl, ReentrancyGuard, ILiqQueueLiquidate {
    using Tokenfactory for IERC20;

    // =================================================================
    // Constants — qnt:32-35
    // =================================================================

    /// @notice qnt:32 — `MIN_PREMIUM = 1`.
    uint256 public constant MIN_PREMIUM = 1;
    /// @notice qnt:33 — `MAX_PREMIUM = 50`.
    uint256 public constant MAX_PREMIUM = 50;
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
        uint256 epochSnapshot;
        uint256 scaleSnapshot;
    }

    /// @notice qnt:53-66 — `PremiumSlot`. Stored per (asset, premium).
    struct PremiumSlot {
        Bid[] bids;
        Bid[] waitingBids;
        uint256 liqPremium;
        uint256 sumSnapshot;
        uint256 productSnapshot;
        uint256 totalBidAmount;
        uint64 lastTotal;
        uint256 currentEpoch;
        uint256 currentScale;
        uint256 residueCollateral;
        uint256 residueBid;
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

    /// @notice W6 Stage 3 — per-`liquidate()` running state for the transmuter's
    ///         VIRTUAL bids. Memory-only; never stored.
    /// @dev    `potBudget` is the HP-51 never-overstate ceiling (`potUsable()` =
    ///         usable pot × 80%), read ONCE and spent down across the slot walk
    ///         because a single pot backs every tier. `juniorCap` is the junior
    ///         tranche's `total_staked` (HP-47 junior-first draw ordering) —
    ///         also spent down locally, since a draw is rate-neutral and does not
    ///         decrement the tranche ledger. `collateralOut` accumulates the
    ///         virtual leg's winnings for the single post-walk recycle hop.
    struct _VirtualWalk {
        bool active;
        uint256 potBudget;
        uint256 juniorCap;
        uint256 collateralOut;
        uint256 lastJunior;
        uint256 lastSenior;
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
    ///         Written by `_partialDraw` (bid.rs:651-658
    ///         `store_epoch_scale_sum`) on every liquidation and by
    ///         `_drainSlot` at the drain site.
    mapping(bytes32 => uint256) public epochScaleSum;

    /// @notice O(1) bid lookup index per asset.
    mapping(bytes32 => mapping(uint256 => BidLoc)) internal bidIndex;

    /// @notice Per-asset collateral ERC20. Set at `addQueue`.
    mapping(bytes32 => IERC20) public collateralToken;

    /// @notice Per-asset, per-bidder aggregate of liquidation collateral that
    ///         has been moved out of the `bids[]` storage by `_drainSlot`.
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
    // W6 Stage 3 (PORT-ONLY N4) — transmuter VIRTUAL bids inside the queue.
    // docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md, HP-46B/47/49/51.
    //
    // HP-49 (SUPERSEDES HP-45): the transmuter backstops the LiquidationQueue
    // FROM INSIDE IT. Its tranche CDT is an ORDINARY BID in the queue's own
    // premium slots — consumed in the SAME slot walk, at the premium the
    // DEPOSITOR ELECTED (`Transmuter.toggleLqBid(..., tier)` → the registry's
    // `(asset, tier)` slot, which IS this queue's `(asset, premium)` slot),
    // sharing collateral through the SAME Liquity P/S pro-rata attribution.
    // There is NO engine-side premium schedule and NO separate cascade step.
    //
    // The ONE special case is HP-51 VIRTUAL ESCROW: the CDT stays in the
    // transmuter pot, so the bid is not escrowed at `submitBid`. Depth is
    // believed only up to `pot × 80%` (re-queried live) and the real CDT is
    // PULLED AT FILL TIME via `drawForLiquidation`.
    // -----------------------------------------------------------------

    /// @notice The `LqProfileRegistry` depth ledger. `address(0)` ⇒ virtual
    ///         depth is zero everywhere and the queue behaves exactly as it did
    ///         pre-W6 (every existing unit graph is behaviour-identical).
    ILqVirtualDepth public lqRegistry;

    /// @notice The Transmuter whose tranche pot backs the virtual bids. The
    ///         queue must be its `liquidationConsumer` — `drawForLiquidation`
    ///         sends the drawn CDT here. `address(0)` ⇒ no virtual depth.
    ILqTransmuterDraw public lqTransmuter;

    /// @notice HP-46B recycle sink for the collateral the transmuter's virtual
    ///         bid WINS. Per HP-49/F2 the transmuter's position is AGGREGATE
    ///         (no per-user tracking), so its won collateral is routed to ONE
    ///         beneficiary rather than accrued per-bid. In production the
    ///         `Auction`; proceeds return to the tranche via the existing
    ///         RevenueDistributor → `Transmuter.addRevenue` path (F3, epoch-
    ///         deferred). `address(0)` ⇒ the collateral is parked in the
    ///         `claimableCollateral` aggregate under `address(this)`.
    address public lqRecycleSink;

    /// @notice SET-ONCE guard for the Stage-3 wiring.
    bool internal _lqBackstopWired;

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
    /// @notice REMEDIATION (M1-LQ-1): emitted when `_drainSlot` migrates a
    ///         drained bid's pending collateral into `claimableCollateral`.
    event DrainedClaimAccrued(bytes32 indexed asset, address indexed bidder, uint256 indexed bidId, uint256 amount);
    /// @notice W6 Stage 3 — emitted once on `setLqBackstop` (SET-ONCE).
    event LqBackstopWired(address registry, address transmuter, address sink);
    /// @notice W6 Stage 3 — one per slot whose transmuter VIRTUAL bid was
    ///         (partly) consumed. `requested` is the pro-rata share of the
    ///         slot's consumption that fell to the virtual leg; `filled` is what
    ///         the registry's live `pot × 80%` clamp actually honoured (a drained
    ///         pot deflates the fill — partial, never phantom). `juniorDraw` +
    ///         `seniorDraw` is the HP-47 junior-first split of the CDT pulled out
    ///         of the pot. `collateral` is the virtual leg's share of the slot's
    ///         collateral at the SAME pro-rata rate every native bid in the slot
    ///         receives.
    event LqVirtualFilled(
        bytes32 indexed asset,
        uint256 indexed premium,
        uint256 requested,
        uint256 filled,
        uint256 juniorDraw,
        uint256 seniorDraw,
        uint256 collateral
    );

    // =================================================================
    // Errors
    // =================================================================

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
    constructor(address owner_, address governance_, IERC20 bidAsset_, Config memory cfg) {
        _initAccessControl(owner_, governance_);
        if (address(bidAsset_) == address(0)) revert ZeroAmount();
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
        _checkInvariants();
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
    /// @param  sink_        the HP-46B recycle sink for won collateral (the
    ///                      `Auction` in production; may be `address(0)`).
    function setLqBackstop(address registry_, address transmuter_, address sink_) external onlyOwner {
        if (_lqBackstopWired) revert AlreadyInitialized();
        lqRegistry = ILqVirtualDepth(registry_);
        lqTransmuter = ILqTransmuterDraw(transmuter_);
        lqRecycleSink = sink_;
        _lqBackstopWired = true;
        emit LqBackstopWired(registry_, transmuter_, sink_);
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
        if (msg.sender != owner && msg.sender != config.positionsContract) revert NotOwnerOrPositions();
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
            s.liqPremium = p * 1e16;
            s.lastTotal = uint64(block.timestamp);
        }

        emit QueueAdded(bidFor, maxPremium_, bidThreshold_);
        _checkInvariantsForQueue(bidFor);
    }

    // =================================================================
    // UpdateQueue (qnt:301-344)
    // =================================================================

    /// @notice Owner-only (qnt:333). `maxPremium`/`bidThreshold` are
    ///         optionals via the `*Set` flag pattern. Setting a new
    ///         `maxPremium` does NOT auto-grow slot storage — slots
    ///         beyond the previous max are zero-valued, with
    ///         `productSnapshot` initialised lazily on first touch.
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
            if (maxPremium_ > q.maxPremium) {
                for (uint256 p = q.maxPremium + 1; p <= maxPremium_; ++p) {
                    PremiumSlot storage s = slots[bidFor][p];
                    s.productSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;
                    s.liqPremium = p * 1e16;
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

    /// @notice qnt:359-452 — Place a bid. CDT is pulled from the caller.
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
            s.totalBidAmount += bidAmount;
            bidIndex[bidFor][bidId] =
                BidLoc({premium: liqPremium_, indexPlusOne: s.bids.length, waiting: false, exists: true});
        } else {
            // qnt:392-399 — waiting bid: snapshots zeroed, wait_end set.
            b.waitEnd = uint64(block.timestamp) + config.waitingPeriod;
            b.waiting = true;
            s.waitingBids.push(b);
            bidIndex[bidFor][bidId] =
                BidLoc({premium: liqPremium_, indexPlusOne: s.waitingBids.length, waiting: true, exists: true});
        }

        // qnt:432-435 — current_bid_id += 1.
        q.currentBidId = bidId + 1;

        // Pull CDT from caller (Tokenfactory.pull is a SafeERC20 wrapper).
        IERC20(address(config.bidAsset)).pull(msg.sender, address(this), bidAmount);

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
        if (!loc.exists) revert BidNotFound(bidId);

        PremiumSlot storage s = slots[bidFor][loc.premium];
        uint256 idx = loc.indexPlusOne - 1;
        Bid storage b = loc.waiting ? s.waitingBids[idx] : s.bids[idx];
        if (b.user != msg.sender) revert NotBidOwner(msg.sender, b.user);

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
            s.totalBidAmount -= retracted;
        }

        // [STEP 4: on full retract, remove the bid from its list + index.]
        if (b.amount == 0) {
            _removeBid(bidFor, bidId, loc.waiting, loc.premium, idx);
        }
        // [/STEP 4]

        // [STEP 5: pay CDT refund + any accrued collateral.
        //          CEI: state above already mutated; external transfers
        //          happen here.]
        if (retracted > 0) {
            IERC20(address(config.bidAsset)).send(msg.sender, retracted);
        }
        if (collateralToSend > 0) {
            IERC20 token = collateralToken[bidFor];
            if (address(token) != address(0)) {
                token.send(msg.sender, collateralToSend);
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
            // Defense-in-depth: balance must cover `sentAmount`. If the
            // caller forgot to pre-send, fail fast rather than silently
            // misaccount.
            if (collToken.balanceOf(address(this)) < sentAmount) {
                revert ZeroAmount();
            }
        }
        // [/STEP 2]

        // [STEP 3: lazy-promote waiting bids. REMEDIATION (LQ-D-03).
        //          Rust `set_slot_total` runs at the head of every per-
        //          premium walk; without it, capital sitting in waiting
        //          bids is dead.]
        for (uint256 p = 0; p <= q.maxPremium; ++p) {
            _processWaitingBids(asset, p);
        }
        // [/STEP 3]

        // [STEP 3b: W6 Stage 3 (HP-49/51). Establish the transmuter's VIRTUAL
        //          depth budget for THIS walk. The pot is shared across every
        //          tier, so `potUsable()` (= usable pot × 80%) is read ONCE and
        //          spent down as slots consume it — summing per-slot elections
        //          without a global budget would let the queue believe more CDT
        //          than the pot holds, which is exactly the failure the
        //          never-overstate rule forbids. The junior tranche's
        //          `total_staked` is the HP-47 junior-first draw capacity; it is
        //          also spent down across the walk (a draw is rate-neutral and
        //          does NOT decrement the ledger, so we track it locally).]
        _VirtualWalk memory vw;
        if (address(lqRegistry) != address(0) && address(lqTransmuter) != address(0)) {
            vw.active = true;
            vw.potBudget = lqRegistry.potUsable();
            (, vw.juniorCap) = lqTransmuter.trancheStates(asset, true);
        }
        // [/STEP 3b]

        // [STEP 4: walk slots ascending.]
        uint256 supply = _totalBidSupply(asset, q.maxPremium) + _virtualSupply(asset, q.maxPremium, vw.potBudget);
        uint256 wantTotal = maxAmount < supply ? maxAmount : supply;
        if (wantTotal == 0) {
            // Nothing to consume. Collateral was already pulled — refund
            // it to the caller to preserve "no on-path leakage" invariant.
            if (sentAmount > 0 && address(collToken) != address(0)) {
                collToken.send(msg.sender, sentAmount);
            }
            _checkInvariantsForQueue(asset);
            return (0, 0);
        }
        uint256 cdtBudget = wantTotal;
        uint256 cdtConsumed;
        uint256 collateralAllocated;

        // qnt:236-252 — walk_consume: ascending walk over slot indices.
        for (uint256 p = 0; p <= q.maxPremium && cdtBudget > 0; ++p) {
            PremiumSlot storage s = slots[asset][p];
            // ESCROWED native depth (CDT physically pulled at `submitBid`).
            uint256 slotTotal = s.bids.length == 0 ? 0 : s.totalBidAmount;
            // W6 Stage 3 (HP-49): the transmuter's VIRTUAL depth at this SAME
            // premium — the depositor's ELECTED tier IS this slot. It is a peer
            // of the native bids in the slot, not a deeper liquidity tier: no
            // priority order between them, no second premium ladder.
            uint256 vDepth = _virtualDepth(asset, p, vw);
            uint256 slotDepth = slotTotal + vDepth;
            if (slotDepth == 0) continue;

            uint256 cdtToConsume = slotDepth;
            if (cdtToConsume > cdtBudget) cdtToConsume = cdtBudget;

            // [W6 Stage 3: split the slot's consumption PRO-RATA between the two
            //  peers at this premium. Floor on the virtual side is the
            //  pro-protocol direction (the escrowed bids absorb the rounding
            //  dust). The clamps below are defensive: neither leg may be asked
            //  for more than its own depth.]
            uint256 vPart = vDepth == 0 ? 0 : OZMath.mulDiv(cdtToConsume, vDepth, slotDepth);
            uint256 nPart = cdtToConsume - vPart;
            if (nPart > slotTotal) {
                vPart += nPart - slotTotal;
                nPart = slotTotal;
            }
            if (vPart > vDepth) {
                cdtToConsume -= (vPart - vDepth);
                vPart = vDepth;
            }
            // [/split]

            // [W6 Stage 3: fill the virtual leg BEFORE the collateral split, so
            //  a pot drained since `potUsable()` was read deflates this slot's
            //  consumption (partial fill) instead of minting a phantom one.
            //  `_fillVirtual` consumes the registry seed at the live pot clamp,
            //  pulls the real CDT junior-first (HP-47), and leaves it in this
            //  contract to be burned with the rest at STEP 5.]
            uint256 vFilled;
            if (vPart > 0) {
                vFilled = _fillVirtual(asset, p, vPart, vw);
                if (vFilled < vPart) cdtToConsume -= (vPart - vFilled);
            }
            if (cdtToConsume == 0) continue;
            // [/fill]

            // Pro-rata collateral allocation: `sentAmount * cdtToConsume / wantTotal`,
            // floored (OZ mulDiv default-floor; matches qnt:170).
            // OG_LIQUITY_REF: Liquity StabilityPool `_computeLiquidationGains`
            //                 pro-rates the offered collateral over the
            //                 consumed deposit principal.
            uint256 slotCollateral = OZMath.mulDiv(sentAmount, cdtToConsume, wantTotal);

            // [W6 Stage 3: the slot's collateral splits at the SAME rate the CDT
            //  did — collateral-per-CDT is identical for the virtual bid and for
            //  every native bid in the slot. The native remainder then flows
            //  through the UNCHANGED Liquity P/S attribution below.]
            uint256 vColl = vFilled == 0 ? 0 : OZMath.mulDiv(slotCollateral, vFilled, cdtToConsume);
            uint256 nColl = slotCollateral - vColl;
            // [/split]

            if (nPart > 0) {
                if (nPart == slotTotal) {
                    // Full drain (qnt:194-207). Reset product/sum, bump epoch.
                    _drainSlot(asset, p, s, nColl);
                } else {
                    // Partial draw (qnt:208-228). Scale active bids
                    // proportionally and advance product/sum.
                    _partialDraw(asset, p, s, nPart, nColl);
                }
            }
            if (vFilled > 0) {
                // F2: the transmuter's position is AGGREGATE (no per-user
                // tracking), so its winnings accumulate to ONE beneficiary and
                // are routed once after the walk (STEP 5b).
                vw.collateralOut += vColl;
                emit LqVirtualFilled(asset, p, vPart, vFilled, vw.lastJunior, vw.lastSenior, vColl);
            }

            cdtConsumed += cdtToConsume;
            cdtBudget -= cdtToConsume;
            collateralAllocated += slotCollateral;

            emit SlotConsumed(asset, p, cdtToConsume, slotCollateral);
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
        if (cdtConsumed > 0) {
            IERC20(address(config.bidAsset)).burn(address(this), cdtConsumed);
        }
        // [/STEP 5]

        // [STEP 5b: HP-46B recycle. The collateral the transmuter's VIRTUAL bid
        //           won goes to ONE beneficiary (F2 aggregate position) — the
        //           `Auction` sink in production. OPTION-B DEFERRED: a
        //           synchronous `startAuction` handoff is not available, the
        //           Auction gates `startAuction` to `owner | positionsContract |
        //           stakingContract` (Auction.sol:420-423) and this queue is
        //           none of them; the sink's trusted-top-up mode consumes the
        //           pre-pushed collateral out-of-band. Proceeds return to the
        //           (asset, junior) tranche via the existing revenue path
        //           (`Transmuter.addRevenue`), epoch-deferred (F3), which raises
        //           the pot/share rate so the premium lands on the depositors.
        //           With no sink wired (or in accounting-only mode) the winnings
        //           are parked in the claim ledger instead of being sent.]
        if (vw.collateralOut > 0) {
            address sink = lqRecycleSink;
            if (sink != address(0) && address(collToken) != address(0)) {
                collToken.send(sink, vw.collateralOut);
            } else {
                claimableCollateral[asset][sink == address(0) ? address(this) : sink] += vw.collateralOut;
            }
        }
        // [/STEP 5b]

        // [STEP 6: refund un-allocated collateral.
        //          WHY: if `wantTotal < sentAmount` (queue supply was too
        //          small), we held more collateral than we allocated; the
        //          residue must go back to the caller to preserve
        //          conservation.]
        if (collateralAllocated < sentAmount && address(collToken) != address(0)) {
            uint256 residue = sentAmount - collateralAllocated;
            if (residue > 0) {
                collToken.send(msg.sender, residue);
            }
        }
        // [/STEP 6]

        emit Liquidated(asset, cdtConsumed, collateralAllocated);
        _checkInvariantsForQueue(asset);
    }

    // =================================================================
    // ClaimLiquidations (qnt:533-550)
    // =================================================================

    /// @notice qnt:533-550 — Claim accrued liquidation collateral across
    ///         the caller's bids in `asset`.
    /// @param  asset    collateral asset whose queue holds the bids.
    /// @param  bidIds   list of bid ids to settle. May be empty if the
    ///                  caller's only outstanding pay-out is the aggregate
    ///                  `claimableCollateral[asset][msg.sender]` populated
    ///                  by `_drainSlot` (REMEDIATION M1-LQ-1). Non-empty
    ///                  ids MUST be strictly increasing (Finding #5) —
    ///                  eliminates duplicate-id griefing and bounds
    ///                  iteration linearly.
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
            if (!loc.exists) revert BidNotFound(bidId);

            PremiumSlot storage s = slots[asset][loc.premium];
            uint256 idx = loc.indexPlusOne - 1;
            // Claims only run on active bids; waiting bids have no
            // collateral (snapshots are zero, see qnt:393-395).
            if (loc.waiting) continue;

            Bid storage b = s.bids[idx];
            if (b.user != msg.sender) revert NotBidOwner(msg.sender, b.user);

            _accrueBid(b, asset, loc.premium, s);
            uint256 owed = b.pendingLiquidatedCollateral;
            if (owed > 0) {
                b.pendingLiquidatedCollateral = 0;
                total += owed;
            }
        }

        // [STEP 3: REMEDIATION (M1-LQ-1). Drain the per-bidder aggregate
        //          populated by `_drainSlot`. Single SLOAD + SSTORE; reads
        //          before the external transfer (CEI).]
        if (aggregate > 0) {
            claimableCollateral[asset][msg.sender] = 0;
            total += aggregate;
        }
        // [/STEP 3]

        if (total > 0) {
            IERC20 token = collateralToken[asset];
            if (address(token) != address(0)) {
                token.send(msg.sender, total);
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
        PremiumSlot storage s = slots[asset][premium];
        return (
            s.totalBidAmount,
            s.productSnapshot,
            s.sumSnapshot,
            s.currentEpoch,
            s.currentScale,
            s.bids.length,
            s.waitingBids.length
        );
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

    /// @notice The queue's CONSUMABLE CDT for `asset`: escrowed native bids PLUS
    ///         the transmuter's believed virtual depth (HP-49 — virtual bids are
    ///         ordinary bids in the queue's slots, so they are part of its
    ///         supply). The LiquidationEngine sizes the collateral it seizes off
    ///         this number, which is exactly why the seam lives here and needs no
    ///         engine change.
    /// @dev    The virtual component is clamped by the live `pot × 80%`
    ///         never-overstate ceiling, so this view can only ever understate.
    function totalBidSupply(bytes32 asset) external view returns (uint256) {
        Queue storage q = queues[asset];
        if (!q.exists) return 0;
        return _totalBidSupply(asset, q.maxPremium) + virtualBidSupply(asset);
    }

    /// @notice The escrowed-only supply (pre-W6 semantics), for tests + tooling
    ///         that need to separate the two legs.
    function escrowedBidSupply(bytes32 asset) external view returns (uint256) {
        Queue storage q = queues[asset];
        if (!q.exists) return 0;
        return _totalBidSupply(asset, q.maxPremium);
    }

    /// @notice Believed transmuter-backed virtual depth across `asset`'s tiers,
    ///         under the single live `pot × 80%` budget. Zero while unwired.
    function virtualBidSupply(bytes32 asset) public view returns (uint256) {
        Queue storage q = queues[asset];
        if (!q.exists) return 0;
        if (address(lqRegistry) == address(0) || address(lqTransmuter) == address(0)) return 0;
        return _virtualSupply(asset, q.maxPremium, lqRegistry.potUsable());
    }

    /// @notice Believed transmuter-backed virtual depth at ONE premium slot,
    ///         clamped by the live pot ceiling.
    function virtualDepthAt(bytes32 asset, uint256 premium) external view returns (uint256) {
        if (address(lqRegistry) == address(0) || address(lqTransmuter) == address(0)) return 0;
        uint256 budget = lqRegistry.potUsable();
        uint256 d = lqRegistry.seedDepthOf(asset, premium);
        return d < budget ? d : budget;
    }

    /// @notice Pending liquidation collateral for an active bid, computed
    ///         on the live product/sum snapshots (no state mutation).
    /// @dev    Mirrors Rust `claim_liquidations`'s read path
    ///         (bid.rs:529-548): `liquidated_collateral + residue_collateral`
    ///         plus the bid's already-accrued `pending_liquidated_collateral`.
    ///         Uses the two-portion formula via
    ///         `_calculateLiquidatedCollateral` so cross-epoch / cross-scale
    ///         bidders see their share correctly.
    function pendingCollateral(bytes32 asset, uint256 bidId) external view returns (uint256) {
        BidLoc memory loc = bidIndex[asset][bidId];
        if (!loc.exists || loc.waiting) return 0;
        PremiumSlot storage s = slots[asset][loc.premium];
        Bid memory b = s.bids[loc.indexPlusOne - 1];
        (uint256 liquidated,) = _calculateLiquidatedCollateral(asset, loc.premium, b, s);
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
        (remainingPrincipal,) = _calculateRemainingBid(b, s);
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
    function _accrueBid(Bid storage b, bytes32 asset, uint256 premium, PremiumSlot storage s) internal {
        Bid memory snap = b; // snapshot read for view-only math
        (uint256 remaining,) = _calculateRemainingBid(snap, s);
        (uint256 liquidated,) = _calculateLiquidatedCollateral(asset, premium, snap, s);
        if (liquidated > 0) b.pendingLiquidatedCollateral += liquidated;
        // Roll the bid's snapshots + live principal forward.
        b.amount = remaining;
        b.productSnapshot = s.productSnapshot;
        b.sumSnapshot = s.sumSnapshot;
        b.epochSnapshot = s.currentEpoch;
        b.scaleSnapshot = s.currentScale;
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
    function _calculateRemainingBid(Bid memory b, PremiumSlot storage s)
        internal
        view
        returns (uint256 remaining, uint256 residue)
    {
        if (b.productSnapshot == 0) return (0, 0);
        // Cross-epoch pool was emptied → bid is fully consumed (bid.rs:866-868).
        if (s.currentEpoch != b.epochSnapshot) return (0, 0);
        // scale_diff = slot.scale - bid.scale (checked-sub via underflow-revert).
        uint256 scaleDiff = s.currentScale - b.scaleSnapshot;
        if (scaleDiff == 0) {
            // bid.rs:869-870 — no scale bump.
            remaining = OZMath.mulDiv(b.amount, s.productSnapshot, b.productSnapshot);
        } else if (scaleDiff == 1) {
            // bid.rs:871-876 — one scale bump; divide by SCALE_FACTOR.
            uint256 scaled = OZMath.mulDiv(b.amount, s.productSnapshot, b.productSnapshot);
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
        PremiumSlot storage s
    ) internal view returns (uint256 liquidated, uint256 residue) {
        if (b.productSnapshot == 0) return (0, 0);
        // Two-portion math depends on the slot's recorded sum at the
        // bid's (epoch, scale). Live-epoch + live-scale also flow through
        // this branch — `epochScaleSum` is written by `_partialDraw` /
        // `_drainSlot` on every consumption, so a same-epoch / same-scale
        // bid sees its slot's current sum mirrored in the map.
        uint256 referenceSum;
        if (b.epochSnapshot == s.currentEpoch && b.scaleSnapshot == s.currentScale) {
            // Optimisation: avoid the map lookup; `s.sumSnapshot` is the
            // live value. Matches Rust where a same-(epoch,scale) read
            // would land on the just-written value anyway.
            referenceSum = s.sumSnapshot;
        } else {
            referenceSum = epochScaleSum[_epochScaleKey(asset, premium, b.epochSnapshot, b.scaleSnapshot)];
        }
        // bid.rs:794-796 — empty / trailing reference → zero accrual.
        if (referenceSum == 0 || referenceSum < b.sumSnapshot) {
            return (0, 0);
        }
        uint256 firstPortion = referenceSum - b.sumSnapshot;
        // bid.rs:800-817 — second-portion read at (epoch, scale+1).
        uint256 secondPortion;
        uint256 nextScaleSum = epochScaleSum[_epochScaleKey(asset, premium, b.epochSnapshot, b.scaleSnapshot + 1)];
        if (nextScaleSum > referenceSum) {
            secondPortion = (nextScaleSum - referenceSum) / SCALE_FACTOR;
        }
        uint256 totalPortion = firstPortion + secondPortion;
        // bid.rs:819-823 — liquidated = bid.amount * (first + second) / P_snapshot.
        liquidated = OZMath.mulDiv(b.amount, totalPortion, b.productSnapshot);
        residue = 0; // floor-only; no residue stack.
    }

    /// @dev qnt:194-207 — fully drain a slot. Port of the
    ///      `expense_per_bid == Decimal::one()` branch of Rust
    ///      `execute_pool_liquidation` (bid.rs:662-668): epoch bumps,
    ///      product/sum reset.
    /// @dev REMEDIATION (M1-LQ-1, supersedes LQ-D-01): the drain
    ///      PRE-ACCRUES each bid's pending collateral (live-epoch path)
    ///      via the compute-on-read helpers BEFORE the epoch bump, then
    ///      MIGRATES that pending collateral into the per-bidder
    ///      `claimableCollateral` aggregate and DELETES the bid record +
    ///      `bidIndex` entry (swap-and-pop). The slot's `bids[]` is left
    ///      empty after the drain. This prevents the unbounded growth
    ///      attack documented in M1-LQ-1
    ///      (`audit/PHASE-M-VERIFICATION.md` §5).
    function _drainSlot(bytes32 asset, uint256 premium, PremiumSlot storage s, uint256 slotCollateral) internal {
        uint256 total = s.totalBidAmount;
        if (slotCollateral > 0 && total > 0) {
            // OG_LIQUITY_REF / bid.rs:633-646 — sumSnapshot accumulator update:
            //   S += (collateral_offered / total_bids) * P
            // Combined division+multiplication preserves precision.
            uint256 deltaSum = OZMath.mulDiv(slotCollateral, s.productSnapshot, total);
            s.sumSnapshot += deltaSum;
        }

        // [STEP 1: persist the closing sum at (epoch, scale). Rust
        //          `store_epoch_scale_sum` (bid.rs:651-658) runs on EVERY
        //          consumption, including the drain branch; do the same
        //          so a stragglers-style cross-epoch read can recover
        //          first-portion collateral.]
        epochScaleSum[_epochScaleKey(asset, premium, s.currentEpoch, s.currentScale)] = s.sumSnapshot;
        // [/STEP 1]

        // [STEP 2: REMEDIATION (M1-LQ-1).
        //          Pre-accrue each bid's pre-drain collateral share via
        //          the two-portion compute-on-read helper, migrate the
        //          pending into `claimableCollateral`, and pop the bid out
        //          of `s.bids[]` / `bidIndex`. Iterate tail→head so the
        //          swap-and-pop never disturbs an unvisited index.]
        for (uint256 i = s.bids.length; i > 0; --i) {
            uint256 idx = i - 1;
            Bid storage b = s.bids[idx];
            // Same-epoch + same-scale (the drain hasn't yet bumped them),
            // so `_calculateLiquidatedCollateral` resolves the reference
            // sum to `s.sumSnapshot` directly — bid.rs:794+ short-circuit.
            Bid memory bm = b;
            (uint256 liquidated,) = _calculateLiquidatedCollateral(asset, premium, bm, s);
            uint256 owed = b.pendingLiquidatedCollateral + liquidated;
            address bidder = b.user;
            uint256 bidId = b.id;
            if (owed > 0) {
                claimableCollateral[asset][bidder] += owed;
                emit DrainedClaimAccrued(asset, bidder, bidId, owed);
            }
            s.bids.pop();
            delete bidIndex[asset][bidId];
        }
        // [/STEP 2]

        // [STEP 3: reset the slot's live state. Rust bid.rs:663-667 —
        //          sumSnapshot = 0, productSnapshot = 1.0,
        //          currentScale = 0, currentEpoch += 1. `bids[]` is empty.]
        s.totalBidAmount = 0;
        s.productSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;
        s.sumSnapshot = 0;
        s.currentEpoch += 1;
        s.currentScale = 0;
        // [/STEP 3]

        emit SlotDrained(asset, premium, s.currentEpoch - 1);
    }

    /// @dev Port of Rust `execute_pool_liquidation` (bid.rs:591-680).
    ///      O(1) — no bid walk. Updates only the slot's
    ///      `product_snapshot`, `sum_snapshot`, `total_bid_amount`, and
    ///      writes `epoch_scale_sum[(epoch, scale)] = sum_snapshot`. Per-bid
    ///      live principal + accrued collateral are reconstructed on read
    ///      via `_calculateRemainingBid` + `_calculateLiquidatedCollateral`.
    /// @dev REMEDIATION (CL-5 / LQ-D-12): the prior eager-walk
    ///      implementation rewrote every bid's `amount` (O(num_active_bids)
    ///      per partial draw). This port mirrors the audited Rust path —
    ///      bid records are stale post-draw; callers MUST consult the
    ///      compute-on-read helpers for live values. See
    ///      `getActiveBidLive`, `pendingCollateral`, the
    ///      `_calculateRemainingBid` / `_calculateLiquidatedCollateral`
    ///      helpers above, and the `_accrueBid` settle path used by
    ///      `retractBid` and `claimLiquidations`.
    /// @dev Scale-bump: per bid.rs:672-680, when the post-draw product
    ///      truncates below `SCALE_FACTOR` (1e9) the slot's `currentScale`
    ///      increments and the product is re-scaled by SCALE_FACTOR before
    ///      applying the `(1 - expense_per_bid)` factor. The matching
    ///      claim path is in `_calculateLiquidatedCollateral` (second
    ///      portion) and `_calculateRemainingBid` (scale_diff == 1 branch).
    function _partialDraw(
        bytes32 asset,
        uint256 premium,
        PremiumSlot storage s,
        uint256 cdtToConsume,
        uint256 slotCollateral
    ) internal {
        uint256 total = s.totalBidAmount;

        // [STEP 1: advance sumSnapshot. Rust bid.rs:643-646:
        //          S += (collateral_to_liquidate / total) * P.
        //          mulDiv combines the numerator + denominator to preserve
        //          precision vs split ops; matches Rust's Decimal256
        //          ordering (mul first, div second).]
        if (slotCollateral > 0) {
            uint256 deltaSum = OZMath.mulDiv(slotCollateral, s.productSnapshot, total);
            s.sumSnapshot += deltaSum;
        }
        // [/STEP 1]

        // [STEP 2: advance totalBidAmount. Rust bid.rs:647:
        //          slot.total_bid_amount = slot.total_bid_amount -
        //                                   pool_required_stable
        //          The slot total is the AUTHORITATIVE live supply going
        //          forward — bid records' `amount` are stale until
        //          materialised by `_accrueBid` at retract / claim time.]
        s.totalBidAmount = total - cdtToConsume;
        // [/STEP 2]

        // [STEP 3: persist the closing sum at (epoch, scale). Rust
        //          `store_epoch_scale_sum` (bid.rs:651-658). MUST run
        //          BEFORE the product / epoch / scale advance below so
        //          the entry indexes the snapshot the bid was at when
        //          this consumption hit.]
        epochScaleSum[_epochScaleKey(asset, premium, s.currentEpoch, s.currentScale)] = s.sumSnapshot;
        // [/STEP 3]

        // [STEP 4: advance productSnapshot. Rust bid.rs:660-681.
        //          expense_per_bid = cdtToConsume / total. If it equals
        //          1.0 the pool is emptied → reset (P=1, S=0, scale=0,
        //          epoch++). Else multiply P by (1 - expense_per_bid),
        //          and if the new product < SCALE_FACTOR (1e9 raw, i.e.
        //          1e-9 in Decimal-fractional terms) bump the scale +
        //          re-scale the product.]
        if (cdtToConsume == total) {
            // Pool emptied — Rust bid.rs:662-667. NOTE: this branch is
            // reachable from `_partialDraw` only when the caller hands us
            // `cdtToConsume == slotTotal` but the wrapper routed the call
            // here instead of `_drainSlot`. In current
            // `liquidate(...)` wiring `_drainSlot` is preferred so this
            // is a defensive port for symmetry with Rust.
            s.sumSnapshot = 0;
            s.productSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;
            s.currentScale = 0;
            s.currentEpoch += 1;
        } else {
            // bid.rs:669-680 — compute (1 - expense_per_bid) * P. We
            // express `(1 - q/d)` as `(d - q) / d` to keep the math in
            // integers and match Rust's Decimal256 multiplication order.
            uint256 remaining = total - cdtToConsume;
            uint256 newProduct = OZMath.mulDiv(s.productSnapshot, remaining, total);
            if (newProduct < SCALE_FACTOR) {
                // bid.rs:674-679 — scale-bump path. New P =
                //   Decimal256(old.0 * 1e9) * (1 - expense_per_bid)
                // Translated: re-scale old `productSnapshot` by 1e9, then
                // apply the `remaining/total` factor.
                s.currentScale += 1;
                uint256 scaledOld = s.productSnapshot * SCALE_FACTOR;
                newProduct = OZMath.mulDiv(scaledOld, remaining, total);
                // Floor-on-floor safety: if the scaled product still
                // underflows to zero, clamp at 1. Rust does not need this
                // because Decimal256 internally tracks higher precision,
                // but Solidity's mulDiv flooring can hit 0 on adversarial
                // inputs; the clamp keeps `_calculateRemainingBid`
                // well-defined (division by 0 in the helper would revert).
                if (newProduct == 0) newProduct = 1;
            }
            s.productSnapshot = newProduct;
        }
        // [/STEP 4]
    }

    /// @dev REMEDIATION (LQ-D-03): port of Rust `set_slot_total`
    ///      (bid.rs:687-752). Lazy-promotes waiting bids to active when
    ///      either (a) the bid's `waitEnd` has passed OR (b) the slot's
    ///      `totalBidAmount` is below the queue's `bidThreshold`. Called
    ///      at the head of every per-premium liquidate walk.
    function _processWaitingBids(bytes32 asset, uint256 premium) internal {
        Queue storage q = queues[asset];
        PremiumSlot storage s = slots[asset][premium];
        uint256 i = 0;
        // We use a while-loop because waiting-list size shrinks during
        // promotions and the iterator must NOT advance when an in-place
        // swap-and-pop just moved a tail element into position `i`.
        while (i < s.waitingBids.length) {
            Bid storage w = s.waitingBids[i];
            bool waitElapsed = w.waitEnd <= block.timestamp;
            bool capacityAvailable = s.totalBidAmount <= q.bidThreshold;
            if (waitElapsed || capacityAvailable) {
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
                // Push into active.
                s.bids.push(mem);
                s.totalBidAmount += mem.amount;
                bidIndex[asset][bidId] = BidLoc({
                    premium: premium,
                    indexPlusOne: s.bids.length,
                    waiting: false,
                    exists: true
                });
                emit WaitingBidActivated(asset, bidId, premium);
                // Do NOT advance i — the new occupant of slot i was just
                // swapped in from the tail.
            } else {
                unchecked {
                    ++i;
                }
            }
        }
    }

    // =================================================================
    // Internal helpers
    // =================================================================

    function _totalBidSupply(bytes32 asset, uint256 maxPremium_) internal view returns (uint256 total) {
        for (uint256 p = 0; p <= maxPremium_; ++p) {
            total += slots[asset][p].totalBidAmount;
        }
    }

    // -----------------------------------------------------------------
    // W6 Stage 3 — transmuter VIRTUAL bid depth (HP-49 / HP-51)
    // -----------------------------------------------------------------

    /// @dev The believed virtual depth at ONE slot, clamped by the walk's
    ///      remaining global pot budget. Understatement is the safe direction —
    ///      a slot never gets to believe CDT another slot already spent.
    function _virtualDepth(bytes32 asset, uint256 premium, _VirtualWalk memory vw)
        internal
        view
        returns (uint256 d)
    {
        if (!vw.active || vw.potBudget == 0) return 0;
        d = lqRegistry.seedDepthOf(asset, premium);
        if (d > vw.potBudget) d = vw.potBudget;
    }

    /// @dev Total believed virtual depth across an asset's tiers under a global
    ///      `budget` (= `potUsable()`). Σ elections is capped by the budget: the
    ///      pot backs all tiers at once, so the sum of per-tier elections is a
    ///      notional number and MUST NOT be advertised as consumable.
    function _virtualSupply(bytes32 asset, uint256 maxPremium_, uint256 budget)
        internal
        view
        returns (uint256 total)
    {
        if (budget == 0 || address(lqRegistry) == address(0) || address(lqTransmuter) == address(0)) {
            return 0;
        }
        for (uint256 p = 0; p <= maxPremium_; ++p) {
            total += lqRegistry.seedDepthOf(asset, p);
            if (total >= budget) return budget;
        }
    }

    /// @dev Consume `want` of the slot's virtual depth and PULL the real CDT out
    ///      of the transmuter pot (HP-51: the CDT was never escrowed here).
    ///      Returns what was actually honoured — the registry re-clamps to the
    ///      LIVE `pot × 80%`, so a pot drained between advertisement and fill
    ///      deflates the fill. Never a phantom fill.
    /// @dev HP-47 JUNIOR-FIRST: the junior tranche's elected depth is drained
    ///      before any senior CDT is touched, so the tranche that is paid to take
    ///      first loss is the one deployed first.
    function _fillVirtual(bytes32 asset, uint256 premium, uint256 want, _VirtualWalk memory vw)
        internal
        returns (uint256 filled)
    {
        vw.lastJunior = 0;
        vw.lastSenior = 0;
        filled = lqRegistry.liquidateVirtual(asset, premium, want);
        // Defensive: never believe the ledger over-reported past what we asked.
        if (filled > want) filled = want;
        if (filled == 0) return 0;

        uint256 jd = filled <= vw.juniorCap ? filled : vw.juniorCap;
        uint256 sd = filled - jd;
        if (jd > 0) {
            lqTransmuter.drawForLiquidation(asset, true, jd);
            vw.juniorCap -= jd;
        }
        if (sd > 0) {
            lqTransmuter.drawForLiquidation(asset, false, sd);
        }
        vw.lastJunior = jd;
        vw.lastSenior = sd;
        // `filled <= _virtualDepth(...) <= vw.potBudget` by construction.
        vw.potBudget -= filled;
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
    function _checkInvariants() private view {
        // [STEP 1: global role-distinctness (cheap, 2 SLOAD).]
        LiqQueueInvariants.Config memory c;
        c.owner = owner;
        c.governance = governance;
        c.max_premium = 0;
        c.bid_threshold = 0;
        c.max_slots = 0;
        c.waiting_bids_cap = config.maximumWaitingBids;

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
        // Queue may not exist on early-return paths; if so, only run the
        // global check.
        _checkInvariants();
        if (!q.exists) return;

        LiqQueueInvariants.Config memory c;
        c.owner = owner;
        c.governance = governance;
        c.max_premium = q.maxPremium;
        c.bid_threshold = q.bidThreshold;
        c.max_slots = q.maxPremium + 1; // initialised in addQueue
        c.waiting_bids_cap = config.maximumWaitingBids;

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
    }
}
