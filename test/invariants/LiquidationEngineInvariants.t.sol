// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {LiquidationEngineInvariants as LE} from "../../contracts/invariants/LiquidationEngineInvariants.sol";
import {
    LiquidationEngine,
    ILiquidationPositionView,
    IDebtAuctionStarter
} from "../../contracts/LiquidationEngine.sol";
import {ILiqQueueLiquidate, ICdpBadDebtSink} from "../../contracts/interfaces/IPhaseD.sol";

// =====================================================================
// Mocks for the handler
// =====================================================================

contract MirrorView is ILiquidationPositionView {
    uint256 public td;
    uint256 public cp = 1e18;
    uint256 public vra;
    bytes32[] public assets;
    uint256[] public amounts;
    uint256[] public ratios;
    uint256[] public prices;
    uint256 public avgMaxLtv;
    uint256 public avgMaxBorrowLtv;
    uint256 public avgMaxThresholdToDelay;
    uint256 public currentLtv;
    bool public anyAssetFrozen;
    uint256 public sellWall;

    function setShape(
        uint256 td_,
        uint256 currentLtv_,
        uint256 avgMaxLtv_,
        uint256 sellWall_
    ) external {
        td = td_;
        currentLtv = currentLtv_;
        avgMaxLtv = avgMaxLtv_;
        avgMaxBorrowLtv = avgMaxLtv_;
        avgMaxThresholdToDelay = 1e17;
        sellWall = sellWall_;
        cp = 1e18;
        // Single-asset shape; 1e18 ratio + 1e18 price.
        delete assets;
        delete amounts;
        delete ratios;
        delete prices;
        assets.push(bytes32("ATOM"));
        amounts.push(1e30);
        ratios.push(1e18);
        prices.push(1e18);
    }

    function positionDebt(uint256, address) external view returns (uint256, uint256, uint256) {
        return (td, cp, vra);
    }

    // N4: `MirrorView` has no venue surface, so `venueCount` is 0 — the
    // engine's step 1.5 already produced a no-op here (the `getDeployedTo`
    // call reverted and was caught); it now skips the call instead.
    function accrueAndReadDebt(uint256, address) external returns (uint256, uint256, uint256, uint256) {
        return (td, cp, vra, 0);
    }

    function positionCollateral(uint256, address)
        external
        view
        returns (
            bytes32[] memory,
            uint256[] memory,
            uint256[] memory,
            uint256[] memory,
            uint256,
            uint256,
            uint256,
            uint256,
            bool
        )
    {
        return (assets, amounts, ratios, prices, avgMaxLtv, avgMaxBorrowLtv, avgMaxThresholdToDelay, currentLtv, anyAssetFrozen);
    }

    function sellWallAbsorb(uint256, address) external view returns (uint256) {
        return sellWall;
    }
}

contract NoopLq is ILiqQueueLiquidate {
    function liquidate(bytes32, uint256, uint256, address) external pure returns (uint256, uint256) {
        return (0, 0);
    }

    function totalBidSupply(bytes32) external pure returns (uint256) {
        return type(uint256).max;
    }
}

contract NoopSink is ICdpBadDebtSink {
    function recordPendingBadDebt(bytes32, uint256) external {}
}

contract NoopAuction is IDebtAuctionStarter {
    function startMBRNSale(bytes32, uint256) external {}
}

// =====================================================================
// Handler
// =====================================================================

/// @title LiquidationEngineHandler
/// @notice Foundry handler mirroring `liquidation_engine_test` actions.
/// @dev    Drives `engine.liquidate()` against varied position-view shapes
///         to exercise the 9-step chain. The Quint module exercises each
///         reply explicitly; on EVM we fold the chain into a single call,
///         varying the position-view's shape per Quint's TimerStarted /
///         BrokeWindow / DelayExpired / Immediate scenarios.
contract LiquidationEngineHandler is Test {
    LiquidationEngine public immutable engine;
    MirrorView public immutable view_;

    address[] public actors;
    address[] public posOwners;

    /// @dev Ghost counters (N12 follow-up). The handler swallows every
    ///      revert, so without these the suite cannot tell a live chain from
    ///      one that reverts on every call — the LiqQueueInvariants hole
    ///      (board 2026-09-17). `test_handler_actions_land` pins them.
    uint256 public liquidateSuccesses;
    uint256 public liquidateReverts;

    constructor(LiquidationEngine engine_, MirrorView v_) {
        engine = engine_;
        view_ = v_;
        actors.push(address(0xA1));
        actors.push(address(0xA2));
        posOwners.push(address(0xB1));
        posOwners.push(address(0xB2));
        posOwners.push(address(0xB3));
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _posOwner(uint256 seed) internal view returns (address) {
        return posOwners[seed % posOwners.length];
    }

    function liquidate(uint256 actorSeed, uint256 ownerSeed, uint256 positionId, uint256 shape) external {
        uint256 td = bound(shape, 0, 1e21);
        uint256 maxLtv = bound(shape, 1e16, 9e17);
        // Shape switches between below / at / above threshold.
        uint256 currentLtv = (shape % 4 == 0)
            ? maxLtv / 2 // below
            : (shape % 4 == 1) ? maxLtv : (shape % 4 == 2) ? maxLtv * 2 : maxLtv * 5 / 4;
        uint256 sellWall = bound(shape, 0, td);
        view_.setShape(td, currentLtv, maxLtv, sellWall);

        positionId = bound(positionId, 1, 100);
        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView (MirrorView stands in for Cdp) and forward the
        // fuzzed actor as the keeper. Pranking as the actor here would make
        // every fuzzed call revert into the catch, silently vacuous-ing
        // every invariant this handler drives.
        vm.prank(address(view_));
        try engine.liquidate(positionId, _posOwner(ownerSeed), _actor(actorSeed)) {
            ++liquidateSuccesses;
        } catch {
            ++liquidateReverts;
        }
    }

    function tick(uint256 jumpSeconds) external {
        jumpSeconds = bound(jumpSeconds, 1, 12 hours);
        vm.warp(block.timestamp + jumpSeconds);
    }
}

// =====================================================================
// Invariants test contract
// =====================================================================

contract LiquidationEngineInvariants is Test {
    LiquidationEngine internal engine;
    MirrorView internal view_;
    NoopLq internal lq;
    NoopSink internal sink;
    NoopAuction internal auction;
    LiquidationEngineHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    uint256 internal constant FIVE_PCT = 5e16;
    uint256 internal constant DELAY = 28800;

    function setUp() public {
        vm.warp(1 days);
        engine = new LiquidationEngine(OWNER, GOV, DELAY, bytes32("cdt"));
        view_ = new MirrorView();
        lq = new NoopLq();
        sink = new NoopSink();
        auction = new NoopAuction();
        // Phase O Stream 3.A — fold per-sibling setters into `initialize`.
        vm.prank(OWNER);
        engine.initialize(
            address(sink), address(auction), address(0), address(lq), address(view_), address(0)
        );

        handler = new LiquidationEngineHandler(engine, view_);
        targetContract(address(handler));
    }

    // -----------------------------------------------------------------
    // Aggregate runtime invariant — uses the library predicates against
    // the engine's live config + ring-buffer length.
    // -----------------------------------------------------------------

    function _liveConfig() internal view returns (LE.Config memory c) {
        c.owner = engine.owner();
        c.governance = engine.governance();
        c.liq_fee = 0; // protocol fee removed from the port 2026-10-04 (Quint mirror keeps the field)
        c.liquidation_delay_seconds = engine.liquidationDelay();
    }

    function invariant_liq_fee_capped() public view {
        assertTrue(LE.inv_liq_fee_capped(_liveConfig()));
    }

    function invariant_owner_governance_distinct() public view {
        assertTrue(LE.inv_owner_governance_distinct(_liveConfig()));
    }

    function invariant_liquidation_delay_positive() public view {
        assertTrue(LE.inv_liquidation_delay_positive(_liveConfig()));
    }

    // PROPOSAL D1: `invariant_stats_capped` is REMOVED, not weakened. It read
    // `engine.statsLength()`, and with the `_stats` ring gone there is no
    // on-chain length to bound. The D1 fixup finished the job: the library
    // predicate `LE.inv_stats_capped` and `LE.Config.stats_cap` are deleted
    // too, along with the three `test_inv_stats_capped_*` unit tests that only
    // fed it literals (they proved `100 <= 500`, not anything about the engine).

    function invariant_no_unilateral_capital_loss_path_LE() public view {
        assertTrue(LE.inv_no_unilateral_capital_loss_path_LE(_liveConfig()));
    }

    function invariant_chain_complete_structural() public view {
        assertTrue(LE.inv_chain_complete_structural());
    }

    // -----------------------------------------------------------------
    // Vacuity guard — the handler's calls actually LAND (N12 follow-up)
    // -----------------------------------------------------------------

    /// @notice Deterministic: with the gate in place the handler must still
    ///         drive real liquidations (it pranks as the wired MirrorView).
    ///         If someone re-points the prank to an actor, every call reverts
    ///         `NotCdp` into the catch and this test — not the invariants —
    ///         is what goes red.
    function test_handler_actions_land() public {
        // shape % 4 == 2 ⇒ currentLtv = 2 × maxLtv: above threshold, Immediate.
        handler.liquidate(0, 0, 7, 2);
        // shape % 4 == 0 ⇒ below threshold: TimerStarted on a fresh key.
        handler.liquidate(1, 1, 8, 4);
        assertGt(handler.liquidateSuccesses(), 0, "vacuous handler: no liquidate call landed");
        assertEq(handler.liquidateReverts(), 0, "both shaped calls must land");
        assertTrue(engine.isTimerActive(8, handler.posOwners(1)), "TimerStarted landed on the engine");
    }

    // -----------------------------------------------------------------
    // Direct predicate unit tests
    // -----------------------------------------------------------------

    function test_inv_only_one_in_flight_BothInactive() public pure {
        LE.InFlight memory f1;
        LE.InFlight memory f2;
        assertTrue(LE.inv_only_one_in_flight(f1, f2));
    }

    function test_inv_only_one_in_flight_OneActive() public pure {
        LE.InFlight memory f1 = LE.InFlight({active: true, positionId: 1, startedAt: 1});
        LE.InFlight memory f2;
        assertTrue(LE.inv_only_one_in_flight(f1, f2));
    }

    function test_inv_only_one_in_flight_TwoDistinctActiveFails() public pure {
        LE.InFlight memory f1 = LE.InFlight({active: true, positionId: 1, startedAt: 1});
        LE.InFlight memory f2 = LE.InFlight({active: true, positionId: 2, startedAt: 1});
        assertFalse(LE.inv_only_one_in_flight(f1, f2));
    }

    function test_inv_only_one_in_flight_SamePositionOk() public pure {
        LE.InFlight memory f1 = LE.InFlight({active: true, positionId: 1, startedAt: 1});
        LE.InFlight memory f2 = LE.InFlight({active: true, positionId: 1, startedAt: 1});
        assertTrue(LE.inv_only_one_in_flight(f1, f2));
    }

    function test_inv_outcome_well_formed_AlwaysTrue() public pure {
        LE.Outcome memory o;
        assertTrue(LE.inv_outcome_well_formed(o));
    }

    function test_inv_timer_window_wellformed_StartLeEnd() public pure {
        LE.Timer memory t;
        t.windowStart = 10;
        t.windowEnd = 20;
        assertTrue(LE.inv_timer_window_wellformed(t));
    }

    function test_inv_timer_window_wellformed_StartGtEndFails() public pure {
        LE.Timer memory t;
        t.windowStart = 30;
        t.windowEnd = 20;
        assertFalse(LE.inv_timer_window_wellformed(t));
    }

    function test_inv_liq_fee_capped_AtCap() public pure {
        LE.Config memory c;
        c.liq_fee = 5e16;
        assertTrue(LE.inv_liq_fee_capped(c));
    }

    function test_inv_liq_fee_capped_AboveCapFails() public pure {
        LE.Config memory c;
        c.liq_fee = 5e16 + 1;
        assertFalse(LE.inv_liq_fee_capped(c));
    }

    function test_inv_liquidation_delay_positive_Zero() public pure {
        LE.Config memory c;
        c.liquidation_delay_seconds = 0;
        assertFalse(LE.inv_liquidation_delay_positive(c));
    }

    function test_inv_liquidation_delay_positive_One() public pure {
        LE.Config memory c;
        c.liquidation_delay_seconds = 1;
        assertTrue(LE.inv_liquidation_delay_positive(c));
    }

    function test_inv_owner_governance_distinct_OkAndCollision() public pure {
        LE.Config memory c;
        c.owner = address(1);
        c.governance = address(2);
        assertTrue(LE.inv_owner_governance_distinct(c));
        c.governance = address(1);
        assertFalse(LE.inv_owner_governance_distinct(c));
    }

    function test_inv_fee_cap_safety_MirrorsLiqFeeCapped() public pure {
        LE.Config memory c;
        c.liq_fee = 5e16;
        assertTrue(LE.inv_fee_cap_safety(c));
        c.liq_fee = 5e16 + 1;
        assertFalse(LE.inv_fee_cap_safety(c));
    }

    function test_inv_chain_complete_structural_AlwaysTrue() public pure {
        assertTrue(LE.inv_chain_complete_structural());
    }

    function test_inv_no_unilateral_capital_loss_path_LE_Composite() public pure {
        LE.Config memory c;
        c.owner = address(1);
        c.governance = address(2);
        c.liq_fee = 5e16;
        assertTrue(LE.inv_no_unilateral_capital_loss_path_LE(c));
        c.liq_fee = 5e16 + 1;
        assertFalse(LE.inv_no_unilateral_capital_loss_path_LE(c));
    }

    // -----------------------------------------------------------------
    // Quint scenario invariants (placeholders aggregating over safety)
    // -----------------------------------------------------------------

    function _safety() internal view returns (bool) {
        LE.Config memory c = _liveConfig();
        // PROPOSAL D1: the `inv_stats_capped(engine.statsLength(), c)` conjunct
        // is dropped — the ring buffer it measured no longer exists.
        return LE.inv_liq_fee_capped(c) && LE.inv_owner_governance_distinct(c)
            && LE.inv_liquidation_delay_positive(c)
            && LE.inv_no_unilateral_capital_loss_path_LE(c) && LE.inv_chain_complete_structural();
    }

    /// Mirrors Quint `full_chain_immediate`.
    function invariant_full_chain_immediate() public view {
        assertTrue(_safety());
    }

    /// Mirrors Quint `below_threshold_timer_start`.
    function invariant_below_threshold_timer_start() public view {
        assertTrue(_safety());
    }

    /// Mirrors Quint `delay_expired_then_liquidates`.
    function invariant_delay_expired_then_liquidates() public view {
        assertTrue(_safety());
    }

    /// Mirrors Quint `partial_lq_then_sell_wall`.
    function invariant_partial_lq_then_sell_wall() public view {
        assertTrue(_safety());
    }

    /// Mirrors Quint `bad_debt_then_auction`.
    function invariant_bad_debt_then_auction() public view {
        assertTrue(_safety());
    }
}
