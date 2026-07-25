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
    /// @notice HP-50 — grow/shrink a slot's aggregate virtual seed. Called by the
    ///         queue on election, retraction AND on the eager cross-leg patch (a
    ///         fill on one asset must shrink the registry's belief on the OTHER
    ///         assets the same principal elected).
    function adjustSeed(bytes32 asset, uint256 tier, int256 delta) external;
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
    // STORAGE SHAPE: virtual bids live in a SHADOW premium index,
    // `slots[asset][VIRTUAL_SLOT_BASE + premium]`, so every existing per-slot
    // primitive (`bidIndex`, `_removeBid`, `claimLiquidations`,
    // `pendingCollateral`, `_accrueBid`) applies to them verbatim. The shadow
    // slot's Liquity P/S accumulators are left at genesis (P = 1e18, S = 0) on
    // purpose: the virtual leg is settled by DIRECT per-bid writes (it must be —
    // the CDT for each bid is drawn from a different depositor's position and a
    // draw can come up short), and at genesis P/S the compute-on-read helpers
    // degrade to the identity, so the shared read paths stay correct.
    // -----------------------------------------------------------------

    /// @notice Shadow premium index for the virtual leg. Far above
    ///         `MAX_PREMIUM` (50), so a real premium can never collide.
    uint256 public constant VIRTUAL_SLOT_BASE = 1_000_000;

    /// @notice Per-slot cap on DISTINCT virtual bidders. The virtual leg is
    ///         settled by an O(n) walk at fill time (unavoidable — per-user
    ///         draws), so the walk must be bounded. Mirrors the
    ///         `LqProfileRegistry` per-slot registry cap C (HP-52b / HP-54).
    uint256 public constant MAX_VIRTUAL_BIDS_PER_SLOT = 32;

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
    // proves they never overlap or leak. N4 (2026-07-24): the CDT itself now
    // sits in `LiquidationEscrow`, which mirrors both ledgers and asserts that
    // inequality ONCHAIN on every money path (HP-A13). The queue keeps the
    // ACCOUNTING copy of `biddingEscrowTotal` because the fill walk budgets
    // against it; the escrow's copy is the CUSTODY copy and the two move in
    // lockstep through the calls below.
    // -----------------------------------------------------------------

    /// @notice Shadow premium index for the DIRECT-DEPOSITOR (PHY) leg. Far
    ///         above `VIRTUAL_SLOT_BASE` so the three legs of a premium can
    ///         never collide.
    uint256 public constant PHY_SLOT_BASE = 2_000_000;

    /// @notice Per-principal cap on elected legs. The eager cross-leg patch is
    ///         an O(legs) walk executed per filled bid, so it must be bounded.
    uint256 public constant MAX_LEGS_PER_PRINCIPAL = 8;

    /// @notice One elected leg of a shared principal: the queue slot it backs.
    struct PrincipalLeg {
        bytes32 asset;
        uint256 premium;
    }

    /// @notice `sourceKey` → the legs that principal has elected (≤
    ///         `MAX_LEGS_PER_PRINCIPAL`). A "source" is the principal's
    ///         identity: `(depositor, trancheAsset, junior)` for VIRT,
    ///         `(depositor, PHY)` for the direct-depositor pool.
    mapping(bytes32 => PrincipalLeg[]) internal principalLegs;

    /// @notice `legKey(sourceKey, queueAsset, premium)` → bid id + 1.
    ///         0 ⇒ this principal holds no bid in that slot.
    mapping(bytes32 => uint256) internal legBidIdPlus1;

    /// @notice Direct-depositor (PHY) shared principal: CDT physically escrowed
    ///         in THIS contract, elected across many `(asset, tier)` slots.
    mapping(address => uint256) public biddingPrincipal;

    /// @notice Σ of every unconsumed `biddingPrincipal`. The second, disjoint
    ///         CDT ledger this contract holds (the first is the `submitBid`
    ///         escrow accounted inside the real slots).
    uint256 public biddingEscrowTotal;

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
    /// @notice W6: the slot already holds `MAX_VIRTUAL_BIDS_PER_SLOT` distinct
    ///          virtual bidders — the fill walk must stay bounded.
    error VirtualSlotFull(bytes32 asset, uint256 premium);
    /// @notice W6: a virtual bid is retracted through
    ///          `Transmuter.untoggleLqBid`, never through `retractBid` (there is
    ///          no escrowed CDT here to refund).
    error VirtualBidNotRetractable(uint256 bidId);
    /// @notice HP-50: one LEG of a shared principal may never believe more CDT
    ///         than the principal itself. (Legs are NOT summed — the principal is
    ///         committed in full to each — so this is a per-leg bound.)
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
    ///                      It is also the ONLY authorized writer of virtual bids.
    function setLqBackstop(address registry_, address transmuter_) external onlyOwner {
        if (_lqBackstopWired) revert AlreadyInitialized();
        lqRegistry = ILqVirtualDepth(registry_);
        lqTransmuter = ILqTransmuterDraw(transmuter_);
        _lqBackstopWired = true;
        emit LqBackstopWired(registry_, transmuter_);
    }

    /// @dev Every money path funnels through here. ONE internal helper wrapping
    ///      the escrow's ONE signature — that is what keeps this contract under
    ///      EIP-170 while custody moves out. No `address(0)` guard is needed:
    ///      `escrow` is immutable and the constructor rejects zero.
    function _move(uint8 op, uint256 a, uint256 b, uint256 c) internal {
        // ANTI-INLINE GUARD — LOAD-BEARING, DO NOT "SIMPLIFY".
        // Unreachable: every call site below passes an `OP_*` literal, all of
        // which are <= OP_BURN_CONSUMED. Its only job is to make `_move`
        // RECURSIVE, because the Yul full-inliner never inlines a recursive
        // function. Without it solc copies this ~164 B call sequence into all
        // TEN money paths and LiqQueue lands ~1.3 kB over EIP-170; with it there
        // is one shared copy and ten jumps. Measured, not guessed.
        if (op > OP_BURN_CONSUMED) {
            _move(op - 1, a, b, c);
            return;
        }
        escrow.move(op, a, b, c);
    }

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
    function depositForBidding(uint256 amount) external nonReentrant {
        _moveBiddingPrincipal(amount, true);
    }

    /// @notice Return unconsumed bidding principal.
    /// @dev    THE ORDER IS LOAD-BEARING: believed depth on EVERY active leg is
    ///         reduced FIRST, so no leg is ever left believing capital that has
    ///         already walked out of the door.
    function withdrawBiddingPrincipal(uint256 amount) external nonReentrant {
        _moveBiddingPrincipal(amount, false);
    }

    /// @dev The one escrow-moving path. `up` pulls CDT in and grows the shared
    ///      principal; `!up` shrinks BELIEVED DEPTH ON EVERY ACTIVE LEG FIRST
    ///      (`bytes32(0)` = "no leg is the filled leg", so all are patched) and
    ///      only then lets the CDT leave — no leg is ever left believing capital
    ///      that has already walked out of the door.
    function _moveBiddingPrincipal(uint256 amount, bool up) internal {
        if (amount == 0) revert ZeroAmount();
        uint256 principal = biddingPrincipal[msg.sender];
        uint256 next;
        if (up) {
            next = principal + amount;
            biddingEscrowTotal += amount;
        } else {
            if (amount > principal) revert LegExceedsPrincipal(amount, principal);
            _depleteOtherLegs(_srcKey(msg.sender, bytes32(0), false, true), bytes32(0), type(uint256).max, amount, PHY_SLOT_BASE);
            next = principal - amount;
            biddingEscrowTotal -= amount;
        }
        biddingPrincipal[msg.sender] = next;
        // N4: custody lives in `LiquidationEscrow`; the CDT never touches this
        // contract. ONE call site for both directions — the queue has only a
        // few hundred bytes of EIP-170 headroom and each escrow call site costs
        // some of it.
        // THE WITHDRAW ORDER IS PRESERVED AND LOAD-BEARING: on the way OUT,
        // `_depleteOtherLegs` above has ALREADY shrunk believed depth on EVERY
        // active leg, so the CDT only leaves the escrow once no leg believes in
        // it. On the way IN the ledger is written before the pull, which is
        // safe in the same way every CEI credit is: the pull reverts the whole
        // transaction on failure, and the escrow re-asserts held >= ledgers
        // after it lands.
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

    // -----------------------------------------------------------------
    // HP-50 internals — shared by BOTH capital sources (HP-53: identical
    // principal accounting, different escrow location).
    // -----------------------------------------------------------------

    /// @dev HP-53 — THE ONE election path, shared by BOTH capital sources.
    ///      Principal accounting is IDENTICAL; only `principal` (where the
    ///      capital lives) and the shadow `base` (where the leg is seated)
    ///      differ. The bound is PER LEG, deliberately not summed across legs:
    ///      the principal is committed IN FULL to every leg it elects.
    function _elect(
        bytes32 asset,
        uint256 premium,
        uint256 amount,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        bool phy
    ) internal returns (uint256 bidId) {
        if (amount == 0) revert ZeroAmount();
        if (depositor == address(0)) revert ZeroAddress();
        bytes32 src = _srcKey(depositor, trancheAsset, junior, phy);
        uint256 principal =
            phy ? biddingPrincipal[depositor] : lqTransmuter.userStakeCdt(depositor, trancheAsset, junior);
        uint256 newLeg = _legAmountOf(src, asset, premium) + amount;
        if (newLeg > principal) revert LegExceedsPrincipal(newLeg, principal);

        bidId = _seatLeg(
            asset, premium, amount, depositor, junior, trancheAsset, src, phy ? PHY_SLOT_BASE : VIRTUAL_SLOT_BASE
        );
        // VIRT only: the registry's depth ledger + HP-51 pot clamp stay in
        // lockstep. PHY capital is not pot-backed — this contract IS the escrow.
        if (!phy) lqRegistry.adjustSeed(asset, premium, int256(amount));
    }

    /// @dev The mirror of `_elect`. Shrinks ONE leg only; the shared principal
    ///      is untouched and keeps backing the principal's other legs.
    function _retract(
        bytes32 asset,
        uint256 premium,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        uint256 amount,
        bool phy
    ) internal returns (uint256 retracted) {
        bytes32 src = _srcKey(depositor, trancheAsset, junior, phy);
        retracted = _shrinkLeg(src, asset, premium, amount, phy ? PHY_SLOT_BASE : VIRTUAL_SLOT_BASE);
        if (retracted == 0) return 0;
        if (!phy) lqRegistry.adjustSeed(asset, premium, -int256(retracted));
        emit BidRetracted(asset, _legBidId(src, asset, premium), depositor, retracted);
    }

    /// @dev A principal's identity. VIRT principals are `(depositor,
    ///      trancheAsset, junior)` tranche positions; the PHY principal is the
    ///      depositor's single escrow pool in this contract.
    function _srcKey(address u, bytes32 trancheAsset, bool junior, bool phy) internal pure returns (bytes32) {
        return phy ? keccak256(abi.encode(u, uint8(1))) : keccak256(abi.encode(u, trancheAsset, junior));
    }

    function _legKey(bytes32 src, bytes32 asset, uint256 premium) internal pure returns (bytes32) {
        return keccak256(abi.encode(src, asset, premium));
    }

    function _legBidId(bytes32 src, bytes32 asset, uint256 premium) internal view returns (uint256) {
        uint256 idp = legBidIdPlus1[_legKey(src, asset, premium)];
        return idp == 0 ? 0 : idp - 1;
    }

    /// @dev The principal's CURRENT believed depth on one leg (0 if unelected).
    function _legAmountOf(bytes32 src, bytes32 asset, uint256 premium) internal view returns (uint256) {
        uint256 idp = legBidIdPlus1[_legKey(src, asset, premium)];
        if (idp == 0) return 0;
        BidLoc memory loc = bidIndex[asset][idp - 1];
        if (!loc.exists) return 0;
        return slots[asset][loc.premium].bids[loc.indexPlusOne - 1].amount;
    }

    /// @dev Create or grow a principal's leg in a shadow slot. Identical for
    ///      VIRT and PHY — only `base` differs.
    function _seatLeg(
        bytes32 asset,
        uint256 premium,
        uint256 amount,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        bytes32 src,
        uint256 base
    ) internal returns (uint256 bidId) {
        Queue storage q = queues[asset];
        if (!q.exists) revert UnknownQueue(asset);
        if (premium > q.maxPremium) revert PremiumAboveMax(premium, q.maxPremium);

        PremiumSlot storage vs = slots[asset][base + premium];
        // Genesis P/S so the shared compute-on-read helpers are the identity.
        if (vs.productSnapshot == 0) vs.productSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;

        bytes32 lk = _legKey(src, asset, premium);
        uint256 idp = legBidIdPlus1[lk];
        if (idp != 0) {
            bidId = idp - 1;
            BidLoc memory loc = bidIndex[asset][bidId];
            vs.bids[loc.indexPlusOne - 1].amount += amount;
        } else {
            // Dust floor on a NEW bidder (top-ups are exempt, exactly as
            // `submitBid` floors only the initial escrow). Without it, 32
            // dust-stake addresses could squat the slot's bounded walk and lock
            // real depositors out — the same DoS `minimumBid` closes for
            // escrowed bids (LQ-D-08 / Finding #16).
            if (amount < config.minimumBid) revert BidTooSmall(amount, config.minimumBid);
            if (vs.bids.length >= MAX_VIRTUAL_BIDS_PER_SLOT) revert VirtualSlotFull(asset, premium);
            PrincipalLeg[] storage legs = principalLegs[src];
            if (legs.length >= MAX_LEGS_PER_PRINCIPAL) revert TooManyLegs(MAX_LEGS_PER_PRINCIPAL);
            bidId = q.currentBidId;
            q.currentBidId = bidId + 1;

            Bid memory b;
            b.user = depositor;
            b.id = bidId;
            b.amount = amount;
            b.liqPremium = premium;
            b.junior = junior;
            b.productSnapshot = vs.productSnapshot;
            b.epochSnapshot = vs.currentEpoch;
            b.scaleSnapshot = vs.currentScale;
            b.trancheAsset = trancheAsset;
            vs.bids.push(b);
            bidIndex[asset][bidId] =
                BidLoc({premium: base + premium, indexPlusOne: vs.bids.length, waiting: false, exists: true});
            legBidIdPlus1[lk] = bidId + 1;
            legs.push(PrincipalLeg({asset: asset, premium: premium}));
        }
        vs.totalBidAmount += amount;
        emit BidSubmitted(asset, bidId, depositor, premium, amount, false);
    }

    /// @dev Shrink one leg's believed depth; retire the bid when it hits zero.
    function _shrinkLeg(bytes32 src, bytes32 asset, uint256 premium, uint256 amount, uint256 base)
        internal
        returns (uint256 retracted)
    {
        bytes32 lk = _legKey(src, asset, premium);
        uint256 idp = legBidIdPlus1[lk];
        if (idp == 0 || amount == 0) return 0;
        uint256 bidId = idp - 1;
        BidLoc memory loc = bidIndex[asset][bidId];
        if (!loc.exists) return 0;

        PremiumSlot storage vs = slots[asset][base + premium];
        uint256 idx = loc.indexPlusOne - 1;
        Bid storage b = vs.bids[idx];

        retracted = amount > b.amount ? b.amount : amount;
        if (retracted == 0) return 0;
        b.amount -= retracted;
        vs.totalBidAmount -= retracted;
        if (b.amount == 0) _closeVirtualBid(asset, premium, vs, idx, bidId, src, base);
    }

    /// @dev THE HP-50 CORE — EAGER CROSS-LEG DEPLETION. `amount` of the shared
    ///      principal has just been consumed (or withdrawn) on
    ///      `(filledAsset, filledPremium)`; every OTHER leg of the SAME
    ///      principal must IMMEDIATELY stop believing it still has that CDT.
    ///      Saturating subtraction keeps every leg at `<= remaining principal`,
    ///      which is exactly the inductive step that bounds
    ///      `Σ fills across all legs <= the principal`.
    ///
    ///      Iterated tail→head because `_closeVirtualBid` swap-and-pops the leg
    ///      list, so a removal can never disturb an unvisited index.
    function _depleteOtherLegs(
        bytes32 src,
        bytes32 filledAsset,
        uint256 filledPremium,
        uint256 amount,
        uint256 base
    ) internal {
        if (amount == 0) return;
        PrincipalLeg[] storage legs = principalLegs[src];
        for (uint256 i = legs.length; i > 0; --i) {
            PrincipalLeg memory L = legs[i - 1];
            if (L.asset == filledAsset && L.premium == filledPremium) continue;
            uint256 cut = _shrinkLeg(src, L.asset, L.premium, amount, base);
            // The registry's per-slot belief must fall in lockstep with the
            // queue's, or the `min(shadow, seed)` cross-check would go stale.
            if (cut > 0 && base == VIRTUAL_SLOT_BASE) {
                lqRegistry.adjustSeed(L.asset, L.premium, -int256(cut));
            }
        }
    }

    /// @dev Retire an exhausted shadow bid: migrate any un-claimed collateral
    ///      into the depositor's `claimableCollateral` aggregate (the SAME
    ///      ledger `_drainSlot` uses, drained by `claimLiquidations`), then pop
    ///      the record so the bounded fill walk stays short.
    function _closeVirtualBid(
        bytes32 asset,
        uint256 premium,
        PremiumSlot storage vs,
        uint256 idx,
        uint256 bidId,
        bytes32 src,
        uint256 base
    ) internal {
        Bid storage b = vs.bids[idx];
        address depositor = b.user;
        uint256 owed = b.pendingLiquidatedCollateral;
        if (owed > 0) {
            claimableCollateral[asset][depositor] += owed;
            emit DrainedClaimAccrued(asset, depositor, bidId, owed);
        }
        delete legBidIdPlus1[_legKey(src, asset, premium)];
        _dropLeg(src, asset, premium);
        _removeBid(asset, bidId, false, base + premium, idx);
    }

    /// @dev Swap-and-pop a leg out of the principal's leg list.
    function _dropLeg(bytes32 src, bytes32 asset, uint256 premium) internal {
        PrincipalLeg[] storage legs = principalLegs[src];
        uint256 n = legs.length;
        for (uint256 i = 0; i < n; ++i) {
            if (legs[i].asset == asset && legs[i].premium == premium) {
                if (i != n - 1) legs[i] = legs[n - 1];
                legs.pop();
                return;
            }
        }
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
        if (!loc.exists) revert BidNotFound(bidId);
        // W6: a VIRTUAL bid escrows no CDT here, so there is nothing to refund.
        // Its size is governed by the depositor's tranche position — retraction
        // goes through `Transmuter.untoggleLqBid`, which drives
        // `retractVirtualBid` above.
        if (loc.premium >= VIRTUAL_SLOT_BASE) revert VirtualBidNotRetractable(bidId);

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
        for (uint256 p = 0; p <= q.maxPremium; ++p) {
            _processWaitingBids(asset, p);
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
        _VirtualWalk memory vw;
        vw.phyBudget = biddingEscrowTotal;
        if (address(lqRegistry) != address(0) && address(lqTransmuter) != address(0)) {
            vw.active = true;
            vw.potBudget = lqRegistry.potUsable();
        }
        // [/STEP 3b]

        // [STEP 4: walk slots ascending.]
        uint256 supply = _totalBidSupply(asset, q.maxPremium) + _virtualSupply(asset, q.maxPremium, vw.potBudget)
            + _phySupply(asset, q.maxPremium, vw.phyBudget);
        uint256 wantTotal = maxAmount < supply ? maxAmount : supply;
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

        // qnt:236-252 — walk_consume: ascending walk over slot indices.
        for (uint256 p = 0; p <= q.maxPremium && cdtBudget > 0; ++p) {
            // [W6 Stage 3 + HP-50: split the slot's consumption PRO-RATA across
            //  the THREE peers at this premium (escrowed / VIRT / PHY) and fill
            //  the two shadow legs BEFORE the collateral split, so a pot drained
            //  since `potUsable()` was read (or a depositor who has since exited)
            //  deflates this slot's consumption (partial fill) instead of minting
            //  a phantom one.]
            _SlotFill memory f = _consumeSlotLegs(asset, p, cdtBudget, vw);
            if (f.consume == 0) continue;

            // Pro-rata collateral allocation: `sentAmount * consume / wantTotal`,
            // floored (OZ mulDiv default-floor; matches qnt:170).
            // OG_LIQUITY_REF: Liquity StabilityPool `_computeLiquidationGains`
            //                 pro-rates the offered collateral over the
            //                 consumed deposit principal.
            uint256 slotCollateral = OZMath.mulDiv(sentAmount, f.consume, wantTotal);

            // [The slot's collateral splits at the SAME rate the CDT did —
            //  collateral-per-CDT is identical for all three capital sources in
            //  the slot. The escrowed remainder then flows through the UNCHANGED
            //  Liquity P/S attribution below.]
            uint256 vColl = f.vFilled == 0 ? 0 : OZMath.mulDiv(slotCollateral, f.vFilled, f.consume);
            uint256 pColl = f.pFilled == 0 ? 0 : OZMath.mulDiv(slotCollateral, f.pFilled, f.consume);
            uint256 nColl = slotCollateral - vColl - pColl;
            // [/split]

            if (f.nPart > 0) {
                PremiumSlot storage s = slots[asset][p];
                if (f.nPart == f.slotTotal) {
                    // Full drain (qnt:194-207). Reset product/sum, bump epoch.
                    _drainSlot(asset, p, s, nColl);
                } else {
                    // Partial draw (qnt:208-228). Scale active bids
                    // proportionally and advance product/sum.
                    _partialDraw(asset, p, s, f.nPart, nColl);
                }
            }
            // The winnings belong to the DEPOSITORS, split in exactly the
            // proportion their capital funded the fill. Credited to their own
            // bid records → `claimLiquidations` pays THEM. One loop over
            // `k = 0 (VIRT) | 1 (PHY)`.
            for (uint256 k = 0; k < 2; ++k) {
                uint256 fl = k == 0 ? f.vFilled : f.pFilled;
                if (fl == 0) continue;
                uint256 cc = k == 0 ? vColl : pColl;
                _creditLegCollateral(
                    asset, p, cc, fl, k == 0 ? vw.drawn : vw.drawnPhy, k == 0 ? VIRTUAL_SLOT_BASE : PHY_SLOT_BASE
                );
                if (k == 0) {
                    emit LqVirtualFilled(asset, p, f.vRequested, fl, cc);
                } else {
                    emit LqPhysicalFilled(asset, p, fl, cc);
                }
            }

            cdtConsumed += f.consume;
            cdtBudget -= f.consume;
            collateralAllocated += slotCollateral;

            emit SlotConsumed(asset, p, f.consume, slotCollateral);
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
        return _totalBidSupply(asset, q.maxPremium) + virtualBidSupply(asset) + physicalBidSupply(asset);
    }

    /// @notice HP-50 — Σ believed DIRECT-DEPOSITOR (PHY) depth across `asset`'s
    ///         tiers. Backed 1:1 by CDT escrowed in this contract.
    function physicalBidSupply(bytes32 asset) public view returns (uint256) {
        Queue storage q = queues[asset];
        if (!q.exists) return 0;
        return _phySupply(asset, q.maxPremium, biddingEscrowTotal);
    }

    /// @notice HP-50 — a principal's believed depth on ONE leg.
    /// @param  trancheAsset the tranche the principal lives in (VIRT), or
    ///                      `bytes32(0)` together with `phy = true` for the
    ///                      direct-depositor pool.
    function legDepthOf(address depositor, bytes32 trancheAsset, bool junior, bool phy, bytes32 asset, uint256 premium)
        external
        view
        returns (uint256)
    {
        return _legAmountOf(_srcKey(depositor, trancheAsset, junior, phy), asset, premium);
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
        _VirtualWalk memory vw;
        vw.active = true;
        vw.potBudget = lqRegistry.potUsable();
        return _virtualDepth(asset, premium, vw);
    }

    /// @notice The number of distinct depositors holding a virtual bid at one
    ///         premium slot (bounded by `MAX_VIRTUAL_BIDS_PER_SLOT`).
    function virtualBidCount(bytes32 asset, uint256 premium) external view returns (uint256) {
        return slots[asset][VIRTUAL_SLOT_BASE + premium].bids.length;
    }

    /// @notice A depositor's live virtual bid at `(asset, premium, junior)`:
    ///         its id and remaining size. `id == 0 && amount == 0` ⇒ none.
    function virtualBidOf(bytes32 asset, uint256 premium, address depositor, bool junior, bytes32 trancheAsset)
        external
        view
        returns (uint256 bidId, uint256 amount)
    {
        bytes32 src = _srcKey(depositor, trancheAsset, junior, false);
        uint256 idp = legBidIdPlus1[_legKey(src, asset, premium)];
        if (idp == 0) return (0, 0);
        bidId = idp - 1;
        BidLoc memory loc = bidIndex[asset][bidId];
        if (!loc.exists) return (bidId, 0);
        amount = slots[asset][VIRTUAL_SLOT_BASE + premium].bids[loc.indexPlusOne - 1].amount;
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

    /// @dev The believed virtual depth at ONE slot: the Σ of the per-depositor
    ///      virtual bids seated there, cross-checked against the registry's own
    ///      depth ledger (`min` of the two — the safe direction if they ever
    ///      drift) and clamped by the walk's remaining global pot budget.
    ///      Understatement is the safe direction — a slot never gets to believe
    ///      CDT another slot, or another ASSET's slot, already spent.
    function _virtualDepth(bytes32 asset, uint256 premium, _VirtualWalk memory vw)
        internal
        view
        returns (uint256 d)
    {
        if (!vw.active || vw.potBudget == 0) return 0;
        d = slots[asset][VIRTUAL_SLOT_BASE + premium].totalBidAmount;
        uint256 seed = lqRegistry.seedDepthOf(asset, premium);
        if (seed < d) d = seed;
        if (d > vw.potBudget) d = vw.potBudget;
    }

    /// @dev HP-50 — believed DIRECT-DEPOSITOR depth at one slot. No pot clamp
    ///      applies: the CDT is escrowed in this very contract, so the shadow
    ///      slot's own total IS the ground truth (it was floored at election by
    ///      `biddingPrincipal` and is eagerly shrunk by every cross-leg fill).
    function _phyDepth(bytes32 asset, uint256 premium, _VirtualWalk memory vw) internal view returns (uint256 d) {
        d = slots[asset][PHY_SLOT_BASE + premium].totalBidAmount;
        if (d > vw.phyBudget) d = vw.phyBudget;
    }

    /// @dev Σ direct-depositor depth across an asset's tiers, under the single
    ///      global `budget` (= Σ unconsumed bidding principal). One principal
    ///      backs every tier of every asset at once, so the sum of per-tier
    ///      elections is a NOTIONAL number and MUST NOT be advertised as
    ///      consumable.
    function _phySupply(bytes32 asset, uint256 maxPremium_, uint256 budget) internal view returns (uint256 total) {
        if (budget == 0) return 0;
        for (uint256 p = 0; p <= maxPremium_; ++p) {
            total += slots[asset][PHY_SLOT_BASE + p].totalBidAmount;
            if (total >= budget) return budget;
        }
    }

    /// @dev HP-50 — split ONE premium slot's consumption across the three
    ///      capital sources sharing it and fill the two shadow legs. Strictly
    ///      pro-rata by depth: there is NO priority between an escrowed bid, a
    ///      transmuter-backed leg and a direct-depositor leg, and no
    ///      junior/senior ordering (owner: "from the user perspective its all
    ///      prorata"). Rounding is floored on the two shadow legs, which is the
    ///      pro-protocol direction; any residue that the escrowed leg cannot
    ///      absorb is handed back to whichever shadow leg still has headroom,
    ///      and anything nobody can absorb simply shrinks the consumption.
    function _consumeSlotLegs(bytes32 asset, uint256 p, uint256 cdtBudget, _VirtualWalk memory vw)
        internal
        returns (_SlotFill memory f)
    {
        PremiumSlot storage s = slots[asset][p];
        // ESCROWED native depth (CDT physically pulled at `submitBid`).
        f.slotTotal = s.bids.length == 0 ? 0 : s.totalBidAmount;
        uint256 vDepth = _virtualDepth(asset, p, vw);
        uint256 pDepth = _phyDepth(asset, p, vw);
        uint256 slotDepth = f.slotTotal + vDepth + pDepth;
        if (slotDepth == 0) return f;

        uint256 c = slotDepth < cdtBudget ? slotDepth : cdtBudget;
        uint256 vPart = vDepth == 0 ? 0 : OZMath.mulDiv(c, vDepth, slotDepth);
        uint256 pPart = pDepth == 0 ? 0 : OZMath.mulDiv(c, pDepth, slotDepth);
        uint256 nPart = c - vPart - pPart;
        if (nPart > f.slotTotal) {
            // Floor-rounding residue: hand it to a shadow leg with headroom.
            uint256 excess = nPart - f.slotTotal;
            nPart = f.slotTotal;
            uint256 head = vDepth - vPart;
            uint256 add = excess < head ? excess : head;
            vPart += add;
            excess -= add;
            head = pDepth - pPart;
            add = excess < head ? excess : head;
            pPart += add;
            excess -= add;
            c -= excess; // nobody can absorb it — consume less
        }

        // Fill the two shadow legs first; a shortfall shrinks the consumption.
        // ONE loop over `k = 0 (VIRT) | 1 (PHY)`: identical principal
        // accounting, only the escrow location differs (HP-53).
        uint256[2] memory part = [vPart, pPart];
        uint256[2] memory got;
        for (uint256 k = 0; k < 2; ++k) {
            if (part[k] == 0) continue;
            got[k] = _fillLeg(asset, p, part[k], vw, k == 0 ? VIRTUAL_SLOT_BASE : PHY_SLOT_BASE);
            if (got[k] < part[k]) c -= (part[k] - got[k]);
        }

        f.consume = c;
        f.nPart = nPart;
        f.vFilled = got[0];
        f.pFilled = got[1];
        f.vRequested = vPart;
    }

    /// @dev Total believed virtual depth across an asset's tiers under a global
    ///      `budget` (= `potUsable()`). Σ elections is capped by the budget: the
    ///      pot backs all tiers of all assets at once, so the sum of per-tier
    ///      elections is a notional number and MUST NOT be advertised as
    ///      consumable.
    function _virtualSupply(bytes32 asset, uint256 maxPremium_, uint256 budget)
        internal
        view
        returns (uint256 total)
    {
        if (budget == 0 || address(lqRegistry) == address(0) || address(lqTransmuter) == address(0)) {
            return 0;
        }
        for (uint256 p = 0; p <= maxPremium_; ++p) {
            uint256 d = slots[asset][VIRTUAL_SLOT_BASE + p].totalBidAmount;
            uint256 seed = lqRegistry.seedDepthOf(asset, p);
            total += seed < d ? seed : d;
            if (total >= budget) return budget;
        }
    }

    /// @dev Consume `want` of the slot's virtual depth and draw the real CDT out
    ///      of the electing DEPOSITORS' tranche positions (HP-51: the CDT was
    ///      never escrowed here). Returns what was actually honoured.
    ///
    ///      TWO independent deflations, both in the never-overstate direction:
    ///        (1) the registry re-clamps to the LIVE `pot × 80%`, so a pot
    ///            drained between advertisement and fill shrinks the grant;
    ///        (2) each depositor's own draw is clamped to THEIR remaining stake,
    ///            so a depositor who exited since electing simply under-delivers.
    ///      Never a phantom fill.
    ///
    ///      Split within the slot is PRO-RATA by bid size — no junior/senior
    ///      priority (deleted; the premium ladder is the only ordering). The
    ///      requested share is removed from the bid whether or not the draw
    ///      honoured it in full: capacity that cannot be delivered was never
    ///      real, and dropping it keeps the queue's belief and the registry's
    ///      ledger in lockstep.
    ///      HP-50: after each per-bid consumption the SAME principal's depth on
    ///      EVERY OTHER LEG is eagerly shrunk by the consumed amount
    ///      (`_depleteOtherLegs`). That is the cross-asset core: a WETH fill
    ///      immediately reduces what the WBTC and ATOM queues believe the same
    ///      capital can honour, which is what bounds
    ///      `Σ fills across all legs <= the principal`.
    function _fillLeg(bytes32 asset, uint256 premium, uint256 want, _VirtualWalk memory vw, uint256 base)
        internal
        returns (uint256 filled)
    {
        bool virt = base == VIRTUAL_SLOT_BASE;
        PremiumSlot storage vs = slots[asset][base + premium];
        uint256 vTotal = vs.totalBidAmount;
        uint256 n = vs.bids.length;
        uint256[] memory drawn = new uint256[](n);
        if (virt) {
            vw.drawn = drawn;
        } else {
            vw.drawnPhy = drawn;
        }
        if (vTotal == 0 || n == 0) return 0;

        // VIRT: the registry re-clamps to the LIVE `pot x 80%` (HP-51). PHY: the
        // escrow is already here, so the grant is exactly what was asked.
        uint256 granted = virt ? lqRegistry.liquidateVirtual(asset, premium, want) : want;
        // Defensive: never believe the ledger over-reported past what we asked.
        if (granted > want) granted = want;
        if (granted > vTotal) granted = vTotal;
        if (granted == 0) return 0;

        uint256 remaining = granted;
        for (uint256 i = 0; i < n && remaining > 0; ++i) {
            Bid storage b = vs.bids[i];
            uint256 share = i + 1 == n ? remaining : OZMath.mulDiv(granted, b.amount, vTotal);
            if (share > b.amount) share = b.amount;
            if (share > remaining) share = remaining;
            if (share == 0) continue;

            address u = b.user;
            bytes32 src;
            uint256 got;
            if (virt) {
                bytes32 tAsset = b.trancheAsset;
                src = _srcKey(u, tAsset, b.junior, false);
                // HP-51/C6: the CDT comes OFF THE DEPOSITOR'S TRANCHE POSITION —
                // `(trancheAsset, junior)`, which is DECOUPLED from `asset`.
                got = lqTransmuter.drawForLiquidation(u, tAsset, b.junior, share);
                if (got > share) got = share; // defensive: never over-credit
            } else {
                src = _srcKey(u, bytes32(0), false, true);
                // PHY: the principal is already escrowed, so there is no
                // external draw — the ledger debit here is the whole spend, and
                // the matching custody debit happens once, in the STEP 5 burn.
                uint256 principal = biddingPrincipal[u];
                got = share > principal ? principal : share;
                biddingPrincipal[u] = principal - got;
                biddingEscrowTotal -= got;
            }
            b.amount -= share;
            remaining -= share;
            drawn[i] = got;
            filled += got;

            // THE HP-50 EAGER CROSS-LEG PATCH. Deplete by `share` (what this leg
            // stopped believing), which is >= `got`, so the other legs can only
            // ever UNDERSTATE — the safe direction.
            _depleteOtherLegs(src, asset, premium, share, base);
        }
        vs.totalBidAmount -= (granted - remaining);
        // `filled <= granted <= depth <= the leg's global budget`.
        if (virt) {
            vw.potBudget -= filled;
            vw.virtFilled += filled;
        } else {
            vw.phyBudget -= filled;
            vw.phyFilled += filled;
        }
    }

    /// @dev Attribute the virtual leg's collateral back to the depositors that
    ///      funded it, in EXACTLY the proportion their positions delivered CDT —
    ///      i.e. at the same collateral-per-CDT rate every escrowed bid in the
    ///      slot receives. Credited to each depositor's own `Bid` record, so
    ///      `claimLiquidations` pays THEM. Exhausted bids are retired into the
    ///      `claimableCollateral` aggregate (same ledger `_drainSlot` uses).
    ///      Iterated tail→head so the swap-and-pop never disturbs an unvisited
    ///      index. Floor rounding leaves at most `n` wei of dust held by the
    ///      queue — never over-attributed.
    function _creditLegCollateral(
        bytes32 asset,
        uint256 premium,
        uint256 vColl,
        uint256 filled,
        uint256[] memory drawn,
        uint256 base
    ) internal {
        bool virt = base == VIRTUAL_SLOT_BASE;
        PremiumSlot storage vs = slots[asset][base + premium];
        for (uint256 i = drawn.length; i > 0; --i) {
            uint256 idx = i - 1;
            Bid storage b = vs.bids[idx];
            uint256 got = drawn[idx];
            uint256 c = (got == 0 || vColl == 0) ? 0 : OZMath.mulDiv(vColl, got, filled);
            if (c > 0) b.pendingLiquidatedCollateral += c;
            if (got > 0) {
                emit LqVirtualBidFilled(asset, premium, b.user, b.junior, got, c);
            }
            if (b.amount == 0) {
                bytes32 src = virt
                    ? _srcKey(b.user, b.trancheAsset, b.junior, false)
                    : _srcKey(b.user, bytes32(0), false, true);
                _closeVirtualBid(asset, premium, vs, idx, b.id, src, base);
            }
        }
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
