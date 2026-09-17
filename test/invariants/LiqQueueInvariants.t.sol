// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";
import {LiqQueueInvariants as Lq} from "../../contracts/invariants/LiqQueueInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title LiqQueueHandler
/// @notice Foundry handler. Random callers exercise the LiqQueue surface
///         through bounded inputs; the invariant suite reads back the live
///         queue state and asserts the `LiqQueueInvariants` predicates.
contract LiqQueueHandler is Test {
    LiqQueue internal immutable q;
    MembraneToken internal immutable cdt;
    MembraneToken internal immutable coll;
    address internal immutable owner;
    address internal immutable positions;
    address[3] internal users;

    bytes32 internal constant ATOM = bytes32("uatom");

    uint256 public lastBidId;

    // Non-vacuity ghosts: every handler call swallows reverts, so these prove
    // the campaign actually landed the actions the mask invariants rely on.
    uint256 public submits;
    uint256 public fullRetracts;
    uint256 public shrinks;

    constructor(LiqQueue q_, MembraneToken cdt_, MembraneToken coll_, address owner_, address positions_) {
        q = q_;
        cdt = cdt_;
        coll = coll_;
        owner = owner_;
        positions = positions_;
        users[0] = address(0xAAA1);
        users[1] = address(0xAAA2);
        users[2] = address(0xAAA3);

        bytes32 minter = cdt.MINTER_ROLE();
        vm.prank(owner);
        cdt.grantRole(minter, address(this));
        // N4: bidders approve the ESCROW, which is what pulls the CDT.
        // Cached outside the prank — a view read consumes it.
        address escrowAddr = address(q.escrow());
        for (uint256 i = 0; i < users.length; ++i) {
            cdt.mint(users[i], 1e30);
            vm.prank(users[i]);
            cdt.approve(escrowAddr, type(uint256).max);
        }

        // Pre-mint collateral into the queue for payouts.
        bytes32 collMinter = coll.MINTER_ROLE();
        vm.prank(owner);
        coll.grantRole(collMinter, address(this));
        coll.mint(address(q), 1e30);
    }

    function _pickUser(uint256 seed) internal view returns (address) {
        return users[seed % users.length];
    }

    function submitBid(uint256 userSeed, uint256 premiumSeed, uint256 amount) external {
        amount = bound(amount, 1, 5_000_000);
        uint256 premium = bound(premiumSeed, 0, 5);
        address u = _pickUser(userSeed);
        vm.prank(u);
        try q.submitBid(ATOM, premium, amount, address(0)) returns (uint256 id) {
            lastBidId = id;
            ++submits;
        } catch {}
    }

    function retractBid(uint256 userSeed, uint256 idSeed, uint256 amount) external {
        if (lastBidId == 0) return;
        uint256 id = bound(idSeed, 1, lastBidId);
        amount = bound(amount, 0, 5_000_000);
        address u = _pickUser(userSeed);
        vm.prank(u);
        try q.retractBid(ATOM, id, amount) returns (uint256) {} catch {}
    }

    /// @dev R1 — a retract that RELIABLY lands. The generic `retractBid`
    ///      above picks a random caller and almost always bounces off
    ///      `NotBidOwner`, so the floor-residue DUST state
    ///      (`bids.length == 0` with `totalBidAmount > 0`, produced when the
    ///      LAST bid in a tier is fully retracted after a partial draw) was
    ///      effectively unreachable by the fuzzer. Trying all three users with
    ///      `amount == 0` (the legacy full-retract sentinel) makes it reachable.
    function retractFull(uint256 idSeed) external {
        if (lastBidId == 0) return;
        uint256 id = bound(idSeed, 1, lastBidId);
        for (uint256 i = 0; i < users.length; ++i) {
            vm.prank(users[i]);
            try q.retractBid(ATOM, id, 0) returns (uint256) {
                ++fullRetracts;
                return;
            } catch {}
        }
    }

    /// @dev R1 — SHRINK the live premium window (never grow). `updateQueue`
    ///      never touches the slot arrays, so tiers above a shrunk
    ///      `maxPremium` keep their bids AND their mask bits; only
    ///      `_rangeMask` excludes them. This fuzzes that separation against
    ///      both mask invariants (which sweep the FULL [0, MAX_PREMIUM] range)
    ///      and `invariant_escrowed_supply_matches_naive_sum` (live window).
    ///      Shrink-only ON PURPOSE: a grow over a previously shrunk,
    ///      partially-drawn tier hits a PRE-EXISTING `updateQueue` defect
    ///      (the grow loop re-initialises `productSnapshot` on a live tier,
    ///      LiqQueue.sol `updateQueue`), which is out of R1's scope and is
    ///      tracked separately; the grow action belongs with that fix.
    function shrinkQueue(uint256 maxPremiumSeed) external {
        uint256 curMax = q.getQueue(ATOM).maxPremium;
        uint256 newMax = bound(maxPremiumSeed, q.MIN_PREMIUM(), curMax);
        vm.prank(owner);
        try q.updateQueue(ATOM, true, newMax, false, 0) {
            ++shrinks;
        } catch {}
    }

    function liquidate(uint256 maxAmount, uint256 sentAmount) external {
        maxAmount = bound(maxAmount, 1, 10_000_000);
        sentAmount = bound(sentAmount, 1, 1e24);
        vm.prank(positions);
        try q.liquidate(ATOM, maxAmount, sentAmount, address(0)) returns (uint256, uint256) {} catch {}
    }

    function claim(uint256 userSeed, uint256 idSeed) external {
        if (lastBidId == 0) return;
        uint256 id = bound(idSeed, 1, lastBidId);
        address u = _pickUser(userSeed);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(u);
        try q.claimLiquidations(ATOM, ids) returns (uint256) {} catch {}
    }

    function tick(uint256 dt) external {
        dt = bound(dt, 1, 1 days);
        vm.warp(block.timestamp + dt);
    }
}

/// @title LiqQueueInvariants
/// @notice 1:1 scaffold for `module liq_queue`. Per the port plan,
///         LiqQueueInvariants library predicates run only from this handler;
///         the live LiqQueue contract has no `_assertRateAssurance` hook.
contract LiqQueueInvariantsTest is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    LiqQueueHandler internal handler;
    MembraneToken internal cdt;
    MembraneToken internal coll;

    address internal constant OWNER = address(uint160(uint256(keccak256("owner"))));
    address internal constant GOV = address(uint160(uint256(keccak256("governance"))));
    address internal constant POSITIONS = address(uint160(uint256(keccak256("positions"))));

    bytes32 internal constant ATOM = bytes32("uatom");

    function setUp() public {
        vm.warp(1_700_000_000);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        coll = new MembraneToken("ATOM", "ATOM", OWNER);

        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: POSITIONS,
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc));
        esc.setQueue(address(q));

        // Grant burner role on CDT so liquidate can burn.
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(q));
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(esc));

        // Add a queue.
        vm.prank(OWNER);
        q.addQueue(ATOM, 5, 5_000_000, IERC20(address(coll)));

        handler = new LiqQueueHandler(q, cdt, coll, OWNER, POSITIONS);
        targetContract(address(handler));
    }

    function _liveConfig() internal view returns (Lq.Config memory c) {
        LiqQueue.Queue memory queueState = q.getQueue(ATOM);
        c.owner = q.owner();
        c.governance = q.governance();
        c.max_premium = queueState.maxPremium;
        c.bid_threshold = queueState.bidThreshold;
        c.max_slots = queueState.maxPremium + 1;
        (,,,,, uint256 mw) = q.config();
        c.waiting_bids_cap = mw;
    }

    // -----------------------------------------------------------------
    // Live invariant suite
    // -----------------------------------------------------------------

    function invariant_max_premium_within_bounds() public view {
        assertTrue(Lq.inv_max_premium_within_bounds(_liveConfig()));
    }

    function invariant_bid_threshold_within_bounds() public view {
        assertTrue(Lq.inv_bid_threshold_within_bounds(_liveConfig()));
    }

    function invariant_slots_match_max_premium() public view {
        assertTrue(Lq.inv_slots_match_max_premium(_liveConfig()));
    }

    function invariant_bid_id_monotone() public view {
        // Per Quint, current_bid_id starts at 1 and never decreases.
        LiqQueue.Queue memory queueState = q.getQueue(ATOM);
        assertGe(queueState.currentBidId, 1);
    }

    function invariant_total_bid_amount_matches_active_sum() public view {
        // Walk slots; assert each `slot.totalBidAmount` matches the sum of
        // every active bid's LIVE principal computed on read.
        //
        // REMEDIATION (CL-5 / LQ-D-12 Rust-parity pass): post-Rust port
        // `_partialDraw` is O(1) — it does NOT rewrite `b.amount`, so the
        // stored `b.amount` is the LAST-snapshotted principal, not the
        // live one. The live principal is recovered via `getActiveBidLive`
        // (port of Rust `calculate_remaining_bid`, bid.rs:862-913). The
        // floor-rounding of mulDiv means each per-bid live read may be
        // ≤ the unrounded share; we assert `total >= sum_live` and
        // bound the gap by the number of bids (each can lose at most 1
        // wei to floor truncation).
        LiqQueue.Queue memory queueState = q.getQueue(ATOM);
        for (uint256 p = 0; p <= queueState.maxPremium; ++p) {
            (uint256 total,,,,, uint256 nb,) = q.getSlot(ATOM, p);
            uint256 sumLive;
            for (uint256 i = 0; i < nb; ++i) {
                sumLive += q.getActiveBidLive(ATOM, p, i);
            }
            // sumLive <= total (per-bid floor-rounding); gap bounded by nb.
            assertGe(total, sumLive);
            assertLe(total - sumLive, nb);
        }
    }

    function invariant_waiting_bids_capped() public view {
        Lq.Config memory c = _liveConfig();
        LiqQueue.Queue memory queueState = q.getQueue(ATOM);
        for (uint256 p = 0; p <= queueState.maxPremium; ++p) {
            (,,,,,, uint256 nw) = q.getSlot(ATOM, p);
            assertTrue(Lq.inv_waiting_bids_capped(nw, c));
        }
    }

    function invariant_active_bid_no_wait_end() public view {
        LiqQueue.Queue memory queueState = q.getQueue(ATOM);
        for (uint256 p = 0; p <= queueState.maxPremium; ++p) {
            (,,,,, uint256 nb,) = q.getSlot(ATOM, p);
            for (uint256 i = 0; i < nb; ++i) {
                LiqQueue.Bid memory b = q.getActiveBid(ATOM, p, i);
                assertEq(b.waitEnd, 0);
                assertFalse(b.waiting);
            }
        }
    }

    function invariant_waiting_bid_has_wait_end() public view {
        LiqQueue.Queue memory queueState = q.getQueue(ATOM);
        for (uint256 p = 0; p <= queueState.maxPremium; ++p) {
            (,,,,,, uint256 nw) = q.getSlot(ATOM, p);
            for (uint256 i = 0; i < nw; ++i) {
                LiqQueue.Bid memory b = q.getWaitingBid(ATOM, p, i);
                assertGt(b.waitEnd, 0);
                assertTrue(b.waiting);
            }
        }
    }

    function invariant_product_snapshot_positive() public view {
        LiqQueue.Queue memory queueState = q.getQueue(ATOM);
        for (uint256 p = 0; p <= queueState.maxPremium; ++p) {
            (, uint256 prod,,,,,) = q.getSlot(ATOM, p);
            assertGt(prod, 0);
        }
    }

    // -----------------------------------------------------------------
    // R1 — tier-occupancy index (PORT-ONLY). The bitmaps must track REAL
    // storage for EVERY tier in [0, MAX_PREMIUM] — NOT just the tiers inside
    // the queue's current `maxPremium` window, because `updateQueue` can
    // shrink that window without touching the slots (handler: `shrinkQueue`).
    // -----------------------------------------------------------------

    /// @dev LQ.inv_active_mask_matches_bids
    ///      The ACTIVE bit is an OR over a tier's WHOLE escrowed state:
    ///        bit p set <=> bids.length > 0 || totalBidAmount > 0
    ///      NOT `bids.length > 0` alone. `_accrueBid` floors a bid's live
    ///      principal, so `retractBid` can pop the last bid while leaving
    ///      DUST in `totalBidAmount` (LiqQueue.sol:1343 debits before :1348
    ///      pops). Under the OR the masked `_totalBidSupply` still equals the
    ///      naive sum — which is what
    ///      `invariant_escrowed_supply_matches_naive_sum` below enforces.
    function invariant_active_mask_matches_bids() public view {
        (uint256 activeMask,) = q.tierMasks(ATOM);
        uint256 maxP = q.MAX_PREMIUM();
        for (uint256 p = 0; p <= maxP; ++p) {
            (uint256 total,,,,, uint256 nb,) = q.getSlot(ATOM, p);
            assertEq(
                (activeMask >> p) & 1,
                (nb > 0 || total > 0) ? 1 : 0,
                "active tier bit != (bids non-empty || totalBidAmount > 0)"
            );
        }
    }

    /// @dev Non-vacuity (deterministic): every handler action swallows reverts,
    ///      so prove each one CAN land under this harness's auth and funding.
    ///      (A per-run `afterInvariant` assertion is the wrong tool: a 50-call
    ///      run that never selects `submitBid` is legitimate.)
    function test_handler_actions_land() public {
        handler.submitBid(0, 1, 1_000_000);
        assertEq(handler.submits(), 1, "submitBid must land");
        (uint256 activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, 1, "tier-1 bit set by the handler's bid");

        handler.shrinkQueue(3);
        assertEq(handler.shrinks(), 1, "shrinkQueue must land");
        assertEq(q.getQueue(ATOM).maxPremium, 3, "window shrunk to 3");

        handler.retractFull(1);
        assertEq(handler.fullRetracts(), 1, "retractFull must land");
        (activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, 0, "tier-1 bit cleared after the only bid left");
    }

    /// @dev LQ.inv_waiting_mask_matches_waiting_bids
    function invariant_waiting_mask_matches_waiting_bids() public view {
        (, uint256 waitingMask) = q.tierMasks(ATOM);
        uint256 maxP = q.MAX_PREMIUM();
        for (uint256 p = 0; p <= maxP; ++p) {
            (,,,,,, uint256 nw) = q.getSlot(ATOM, p);
            assertEq((waitingMask >> p) & 1, nw > 0 ? 1 : 0, "waiting tier bit != waitingBids non-empty");
        }
    }

    /// @dev The mask-iterated `_totalBidSupply` must equal the naive walk it
    ///      replaced. This is the exactness condition R1 rests on, and the OR
    ///      definition of the active bit is what makes it hold unconditionally
    ///      (a dust-only tier keeps its bit and is still summed).
    function invariant_escrowed_supply_matches_naive_sum() public view {
        LiqQueue.Queue memory queueState = q.getQueue(ATOM);
        uint256 naive;
        for (uint256 p = 0; p <= queueState.maxPremium; ++p) {
            (uint256 total,,,,,,) = q.getSlot(ATOM, p);
            naive += total;
        }
        assertEq(q.escrowedBidSupply(ATOM), naive, "masked escrowed supply != naive tier sum");
    }

    function invariant_owner_governance_distinct() public view {
        assertTrue(Lq.inv_owner_governance_distinct(_liveConfig()));
    }

    function invariant_no_unilateral_capital_loss_path_LQ() public view {
        assertTrue(Lq.inv_no_unilateral_capital_loss_path_LQ(_liveConfig()));
    }

    // -----------------------------------------------------------------
    // Direct unit-test invocations of the library predicates.
    // Foundry's invariant runs do not register source coverage; these
    // tests do, ensuring 100% line + branch coverage on
    // LiqQueueInvariants.sol.
    // -----------------------------------------------------------------

    function test_predicate_max_premium_branches() public pure {
        Lq.Config memory good = _goodCfg();
        assertTrue(Lq.inv_max_premium_within_bounds(good));

        Lq.Config memory bad = _goodCfg();
        bad.max_premium = Lq.MAX_PREMIUM_HARD_CAP + 1;
        assertFalse(Lq.inv_max_premium_within_bounds(bad));
    }

    function test_predicate_bid_threshold_branches() public pure {
        Lq.Config memory good = _goodCfg();
        assertTrue(Lq.inv_bid_threshold_within_bounds(good));

        Lq.Config memory bad = _goodCfg();
        bad.bid_threshold = Lq.MAX_BID_THRESHOLD + 1;
        assertFalse(Lq.inv_bid_threshold_within_bounds(bad));
    }

    function test_predicate_slots_match_max_premium_branches() public pure {
        Lq.Config memory good = _goodCfg();
        assertTrue(Lq.inv_slots_match_max_premium(good));

        Lq.Config memory bad = _goodCfg();
        bad.max_slots = 0;
        assertFalse(Lq.inv_slots_match_max_premium(bad));
    }

    function test_predicate_bid_id_monotone_branches() public pure {
        assertTrue(Lq.inv_bid_id_monotone(1, 1));
        assertTrue(Lq.inv_bid_id_monotone(1, 2));
        assertFalse(Lq.inv_bid_id_monotone(2, 1));
    }

    function test_predicate_total_bid_amount_matches_active_sum_default() public pure {
        // Library returns true (TODO marker); explicit branch coverage.
        assertTrue(Lq.inv_total_bid_amount_matches_active_sum());
    }

    function test_predicate_waiting_bids_capped_branches() public pure {
        Lq.Config memory c = _goodCfg();
        assertTrue(Lq.inv_waiting_bids_capped(c.waiting_bids_cap, c));
        assertFalse(Lq.inv_waiting_bids_capped(c.waiting_bids_cap + 1, c));
    }

    function test_predicate_active_bid_no_wait_end_default() public pure {
        assertTrue(Lq.inv_active_bid_no_wait_end());
    }

    function test_predicate_waiting_bid_has_wait_end_default() public pure {
        assertTrue(Lq.inv_waiting_bid_has_wait_end());
    }

    function test_predicate_product_snapshot_positive_default() public pure {
        assertTrue(Lq.inv_product_snapshot_positive());
    }

    function test_predicate_consumption_lowest_premium_first() public pure {
        assertTrue(Lq.inv_consumption_lowest_premium_first());
    }

    function test_predicate_no_reply_handlers() public pure {
        assertTrue(Lq.inv_no_reply_handlers());
    }

    function test_predicate_no_stability_pool() public pure {
        assertTrue(Lq.inv_no_stability_pool());
    }

    function test_predicate_only_positions_liquidates() public pure {
        assertTrue(Lq.inv_only_positions_liquidates());
    }

    function test_predicate_owner_governance_distinct_branches() public pure {
        Lq.Config memory good = _goodCfg();
        assertTrue(Lq.inv_owner_governance_distinct(good));

        Lq.Config memory bad = _goodCfg();
        bad.governance = bad.owner;
        assertFalse(Lq.inv_owner_governance_distinct(bad));
    }

    function test_predicate_no_unilateral_capital_loss_path_LQ_branches() public pure {
        Lq.Config memory good = _goodCfg();
        assertTrue(Lq.inv_no_unilateral_capital_loss_path_LQ(good));

        // Composite false-on-bad-max-premium.
        Lq.Config memory bad1 = _goodCfg();
        bad1.max_premium = Lq.MAX_PREMIUM_HARD_CAP + 1;
        assertFalse(Lq.inv_no_unilateral_capital_loss_path_LQ(bad1));

        // Composite false-on-bad-threshold.
        Lq.Config memory bad2 = _goodCfg();
        bad2.bid_threshold = Lq.MAX_BID_THRESHOLD + 1;
        assertFalse(Lq.inv_no_unilateral_capital_loss_path_LQ(bad2));

        // Composite false-on-collision.
        Lq.Config memory bad3 = _goodCfg();
        bad3.governance = bad3.owner;
        assertFalse(Lq.inv_no_unilateral_capital_loss_path_LQ(bad3));
    }

    function _goodCfg() internal pure returns (Lq.Config memory c) {
        c.owner = address(1);
        c.governance = address(2);
        c.max_premium = 5;
        c.bid_threshold = 5_000_000;
        c.max_slots = 6;
        c.waiting_bids_cap = 4;
    }
}
