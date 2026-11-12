// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {LiqQueueInvariants} from "../contracts/invariants/LiqQueueInvariants.sol";

/// @title  Q68 (R55) — the work cap of one `LiqQueue.liquidate` call.
/// @notice Escrowed-only queue (no registry), so every number is the queue's
///         own. Legs are covered end to end in `test/gas/Q68LiquidationGas.t.sol`.
contract LiqQueueWorkCapTest is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    MembraneToken internal cdt;
    MembraneToken internal coll;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant POSITIONS = address(0xC0FFEE);
    bytes32 internal constant ATOM = bytes32("ATOM");
    uint256 internal constant MIN = 5e18;
    uint256 internal seq;

    function setUp() public {
        vm.warp(1_700_000_000);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        coll = new MembraneToken("ATOM", "ATOM", OWNER);
        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: POSITIONS,
            osmosisProxyContract: address(0),
            waitingPeriod: 60,
            bidAsset: IERC20(address(0)),
            minimumBid: MIN,
            maximumWaitingBids: 100
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc));
        esc.setQueue(address(q));
        vm.startPrank(OWNER);
        q.initialize(POSITIONS);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        coll.grantRole(coll.MINTER_ROLE(), OWNER);
        coll.mint(POSITIONS, 1e30);
        q.addQueue(ATOM, 30, 1e24, IERC20(address(coll)));
        vm.stopPrank();
    }

    function _bid(uint256 slot, uint256 amount) internal returns (address u, uint256 id) {
        u = address(uint160(0xB0000000 + (++seq)));
        vm.prank(OWNER);
        cdt.mint(u, amount);
        vm.prank(u);
        cdt.approve(address(esc), amount);
        vm.prank(u);
        id = q.submitBid(ATOM, slot, amount, address(0));
    }

    /// The engine's flow: pre-send the collateral, then `liquidate`.
    function _liquidate(uint256 cdtAmount) internal returns (uint256 sold, uint256 received) {
        vm.startPrank(POSITIONS);
        coll.transfer(address(q), cdtAmount);
        (sold, received) = q.liquidate(ATOM, cdtAmount, cdtAmount, address(0));
        vm.stopPrank();
    }

    function _slotTotal(uint256 slot) internal view returns (uint256 total, uint256 active, uint256 epoch) {
        (total,,, epoch,, active,) = q.getSlot(ATOM, slot);
    }

    // ------------------------------------------------------------------ drain

    /// A slot with <= 8 bid records still drains in full (records deleted).
    function test_drain_smallSlotStillDrains() public {
        for (uint256 i = 0; i < 8; ++i) _bid(0, MIN);
        (, uint256 received) = _liquidate(8 * MIN);
        assertEq(received, 8 * MIN);
        (uint256 total, uint256 active, uint256 epoch) = _slotTotal(0);
        assertEq(total, 0);
        assertEq(active, 0, "drained records are deleted");
        assertEq(epoch, 1, "a full drain bumps the epoch");
    }

    /// A slot with more than 8 bid records keeps 1 wei back: no O(bids) drain.
    function test_drain_bigSlotKeepsOneWei() public {
        for (uint256 i = 0; i < 9; ++i) _bid(0, MIN);
        _bid(1, 1_000 * MIN);
        (, uint256 r9) = _liquidate(9 * MIN);
        assertEq(r9, 9 * MIN, "the next slot fills the 1 wei kept back");
        (uint256 total, uint256 active, uint256 epoch) = _slotTotal(0);
        assertEq(total, 1, "1 wei is kept back");
        assertEq(active, 9, "records stay; owners claim them");
        assertEq(epoch, 0, "no drain, no epoch bump");
    }

    function _nearDrainGas(uint256 n) internal returns (uint256 gasUsed) {
        for (uint256 i = 0; i < n; ++i) _bid(0, MIN);
        _bid(1, 1_000 * MIN);
        vm.cool(address(q));
        vm.cool(address(esc));
        vm.startPrank(POSITIONS);
        coll.transfer(address(q), n * MIN);
        uint256 g0 = gasleft();
        q.liquidate(ATOM, n * MIN, n * MIN, address(0));
        gasUsed = g0 - gasleft();
        vm.stopPrank();
    }

    /// An attacker wants the walk to loop over every record (R55: 201 dust
    /// bids in one slot cost 12.6M gas as built). The gas of consuming a slot
    /// must not grow with its record count.
    function test_drain_gasFlatInRecordCount() public {
        uint256 snap = vm.snapshotState();
        uint256 g9 = _nearDrainGas(9);
        vm.revertToState(snap);
        uint256 g300 = _nearDrainGas(300);
        assertLt(g300, g9 + 50_000, "gas must not scale with the record count");
        assertLt(g300, 1_000_000);
    }

    /// Every bidder of a near-drained slot is paid: claims sum to the
    /// collateral the slot was allocated, to within rounding dust.
    /// Attacker direction: over-claim (sum above the allocation) would steal.
    function test_drain_bigSlot_claimsConserved() public {
        address[] memory us = new address[](12);
        uint256[] memory ids = new uint256[](12);
        for (uint256 i = 0; i < 12; ++i) (us[i], ids[i]) = _bid(0, MIN * (i + 1));
        uint256 total = MIN * 78;
        (uint256 sold, uint256 received) = _liquidate(total);
        assertEq(received, total - 1, "all but the 1 wei kept back");
        uint256 paid;
        for (uint256 i = 0; i < 12; ++i) {
            uint256[] memory one = new uint256[](1);
            one[0] = ids[i];
            uint256 b0 = coll.balanceOf(us[i]);
            vm.prank(us[i]);
            q.claimLiquidations(ATOM, one);
            paid += coll.balanceOf(us[i]) - b0;
        }
        assertLe(paid, sold, "claims must not exceed the collateral sold");
        assertGe(paid + 12 * 1e9, sold, "claims must not lose more than rounding dust");
    }

    // ------------------------------------------------------------------ the cap

    /// Eight bids in each of 31 slots: the walk stops at the work cap, and
    /// the next calls resume at the lowest slot that still holds depth.
    function test_cap_stopsAndResumes() public {
        for (uint256 p = 0; p <= 30; ++p) {
            for (uint256 i = 0; i < 8; ++i) _bid(p, MIN);
        }
        uint256 perSlot = 8 * MIN;
        uint256 all = 31 * perSlot;
        (uint256 cdt1,, uint256 used, bool capped) =
            q.liquidationReach(ATOM, all, type(uint256).max, q.WALK_WORK_BUDGET());
        assertTrue(capped, "31 full slots do not fit one call");
        assertTrue(LiqQueueInvariants.inv_walk_work_bounded(used, q.WALK_WORK_BUDGET()), "LQ_walk_work_bounded");
        assertGt(cdt1, 0);
        assertEq(cdt1 % perSlot, 0, "whole slots only");

        (, uint256 r1) = _liquidate(all);
        assertEq(r1, cdt1, "liquidate consumes exactly what the preview said");
        uint256 first = r1 / perSlot;
        (uint256 tLow,,) = _slotTotal(first - 1);
        (uint256 tNext,,) = _slotTotal(first);
        assertEq(tLow, 0, "slots below the stop are consumed");
        assertEq(tNext, perSlot, "the stop slot is untouched");
        assertEq(q.slotMask(ATOM) & ((1 << first) - 1), 0, "consumed slots left the bitmap");

        uint256 done = r1;
        uint256 calls = 1;
        while (done < all) {
            (, uint256 r) = _liquidate(all - done);
            assertGt(r, 0, "every call makes progress");
            done += r;
            ++calls;
        }
        assertEq(done, all, "the calls finish the liquidation");
        assertEq(calls, 3, "31 slots at 490 points over a 5,700-point budget");
        assertEq(q.totalBidSupply(ATOM), 0);
        assertEq(q.slotMask(ATOM), 0);
    }

    // ------------------------------------------------------------------ the bitmap

    /// The bit follows the records: set on the first bid, kept while any
    /// record (active or waiting) is left, cleared with the last one.
    function test_bitmap_tracksRecords() public {
        assertEq(q.slotMask(ATOM), 0);
        (address a, uint256 ida) = _bid(3, MIN);
        (address b, uint256 idb) = _bid(3, MIN);
        _bid(17, MIN);
        assertEq(q.slotMask(ATOM), (1 << 3) | (1 << 17));
        vm.prank(a);
        q.retractBid(ATOM, ida, 0);
        assertEq(q.slotMask(ATOM), (1 << 3) | (1 << 17), "one record is left in slot 3");
        vm.prank(b);
        q.retractBid(ATOM, idb, 0);
        assertEq(q.slotMask(ATOM), 1 << 17, "last record left slot 3");
        _liquidate(MIN);
        assertEq(q.slotMask(ATOM), 0, "a full drain clears the bit");
    }

    /// A slot with a record ALWAYS has its bit (the bitmap never hides depth),
    /// and the masked supply equals the sum over the slots that hold records.
    /// Attacker direction: a cleared bit over live depth would make bids
    /// unreachable; a supply above the slot sum would over-seize.
    function testFuzz_bitmap_neverHidesDepth(uint256 seed) public {
        uint256 n = bound(seed, 1, 40);
        address[] memory us = new address[](n);
        uint256[] memory ids = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            (us[i], ids[i]) = _bid(uint256(keccak256(abi.encode(seed, i))) % 31, MIN * (1 + (i % 5)));
        }
        for (uint256 i = 0; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i, 2))) % 4;
            if (r == 0) {
                // A drained bid has no record left: its retract reverts.
                vm.prank(us[i]);
                try q.retractBid(ATOM, ids[i], 0) {} catch {}
            } else if (r == 1) {
                _liquidate(MIN * (1 + (i % 7)));
            }
        }
        uint256 mask = q.slotMask(ATOM);
        uint256 sum;
        for (uint256 p = 0; p <= 30; ++p) {
            (uint256 total,,,,, uint256 active, uint256 waiting) = q.getSlot(ATOM, p);
            assertTrue(LiqQueueInvariants.inv_slot_mask_covers_records(mask, p, active + waiting), "LQ_slot_mask_covers_records");
            if (active + waiting != 0) {
                assertTrue((mask >> p) & 1 == 1, "record without a bit");
                sum += total;
            } else {
                // No record: only floor-rounding dust can be left in the slot
                // total. No bid can claim it, so the walk must not count it.
                assertLt(total, 1e6, "depth without a record");
            }
        }
        assertEq(q.escrowedBidSupply(ATOM), sum, "masked supply != sum over slots with records");
    }

    /// The preview never promises more than `liquidate` delivers, and when
    /// asked for exactly the preview the call consumes it with no residue.
    /// Attacker direction: a preview above the delivery strands seized
    /// collateral in the engine.
    function testFuzz_reach_equalsLiquidate(uint256 seed, uint256 want) public {
        uint256 n = bound(seed, 1, 60);
        for (uint256 i = 0; i < n; ++i) {
            uint256 slot = uint256(keccak256(abi.encode(seed, i))) % 31;
            uint256 amt = MIN + (uint256(keccak256(abi.encode(seed, i, 1))) % (50 * MIN));
            _bid(slot, amt);
        }
        want = bound(want, 1, 4_000 * MIN);
        (uint256 cdtReach,,,) = q.liquidationReach(ATOM, want, type(uint256).max, q.WALK_WORK_BUDGET());
        vm.assume(cdtReach != 0);
        uint256 engineBefore = coll.balanceOf(POSITIONS);
        (uint256 sold, uint256 received) = _liquidate(cdtReach);
        assertEq(received, cdtReach, "exact consumption");
        // collateral residue refunded to the caller is rounding dust only
        assertLe(cdtReach - sold, 62, "residue above per-slot rounding dust");
        assertEq(engineBefore - coll.balanceOf(POSITIONS), sold, "caller is out exactly what was sold");
    }

    // ------------------------------------------------------------------ promotions

    /// At most 2 waiting bids are promoted per call; the rest stay waiting.
    function test_promotions_boundedPerCall() public {
        vm.prank(OWNER);
        q.updateQueue(ATOM, false, 0, true, 10e18);
        for (uint256 i = 0; i < 30; ++i) _bid(0, MIN);
        (,,,,, uint256 active0, uint256 waiting0) = q.getSlot(ATOM, 0);
        assertEq(active0 + waiting0, 30);
        assertGt(waiting0, 20);
        vm.warp(block.timestamp + 61);
        _bid(5, 100 * MIN);
        _liquidate(MIN);
        (,,,,, uint256 active1, uint256 waiting1) = q.getSlot(ATOM, 0);
        assertEq(waiting0 - waiting1, 2, "PROMOTE_MAX promotions");
        assertEq(active1 - active0, 2);
    }

    // ------------------------------------------------------------------ the grid

    /// 10 bp steps below 1 %, 1 % steps from 1 %: 30 % is slot 39, 50 % is slot 59.
    function test_grid_premiumOf() public view {
        assertEq(q.premiumOf(0), 0);
        assertEq(q.premiumOf(1), 1e15, "slot 1 = 10 bp");
        assertEq(q.premiumOf(9), 9e15, "slot 9 = 90 bp");
        assertEq(q.premiumOf(10), 1e16, "slot 10 = 1 %");
        assertEq(q.premiumOf(11), 2e16, "slot 11 = 2 %");
        assertEq(q.premiumOf(39), 30e16, "slot 39 = 30 %");
        assertEq(q.premiumOf(q.MAX_PREMIUM()), 50e16, "the ceiling is 50 %");
        for (uint256 p = 0; p < q.MAX_PREMIUM(); ++p) {
            assertLt(q.premiumOf(p), q.premiumOf(p + 1), "the grid must rise strictly");
            assertTrue(
                LiqQueueInvariants.inv_premium_grid_monotone(q.premiumOf(p), q.premiumOf(p + 1)), "LQ_premium_grid_monotone"
            );
        }
    }

    /// The ceiling is a slot index: 59 is accepted, 60 is not.
    function test_grid_maxPremiumIsASlotIndex() public {
        vm.startPrank(OWNER);
        q.addQueue(bytes32("WETH"), 59, 1e24, IERC20(address(coll)));
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.PremiumOutOfRange.selector, 60, 1, 59));
        q.addQueue(bytes32("WBTC"), 60, 1e24, IERC20(address(coll)));
        vm.stopPrank();
        (address u,) = _bid(9, MIN);
        u;
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.PremiumAboveMax.selector, 31, 30));
        q.submitBid(ATOM, 31, MIN, address(0));
    }

    // ------------------------------------------------------------------ H6: the premium sets the price

    /// One slot: sending the collateral `liquidationReach` asks for (`gross`)
    /// pays the slot exactly `cdt / (1 - premium)`. Two-sided: more would
    /// over-pay the bidder from the borrower, less would short the bidder.
    function testFuzz_H6_slotPricedByPremium(uint256 slot, uint256 amount, uint256 want) public {
        slot = bound(slot, 0, 30);
        amount = bound(amount, MIN, 1_000_000e18);
        want = bound(want, 1e12, amount);
        (address u, uint256 id) = _bid(slot, amount);
        (uint256 c, uint256 gross,,) = q.liquidationReach(ATOM, want, type(uint256).max, q.WALK_WORK_BUDGET());
        assertEq(c, want);
        vm.startPrank(POSITIONS);
        coll.transfer(address(q), gross);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, c, gross, address(0));
        vm.stopPrank();
        assertEq(received, want);
        assertTrue(
            LiqQueueInvariants.inv_slot_priced_by_premium(sold, received, q.premiumOf(slot), 2), "LQ_slot_priced_by_premium"
        );
        // and the bidder can claim it
        uint256[] memory ids = new uint256[](q.getBidLoc(ATOM, id).exists ? 1 : 0);
        if (ids.length == 1) ids[0] = id;
        vm.prank(u);
        q.claimLiquidations(ATOM, ids);
        assertApproxEqAbs(coll.balanceOf(u), sold, 1e9, "bidder's claim != the slot's collateral");
    }

    /// Two slots in one walk: the higher premium receives more collateral per CDT.
    function test_H6_higherPremiumBuysMore() public {
        _bid(10, 100 * MIN); // 1 %
        _bid(19, 100 * MIN); // 10 %
        (uint256 c, uint256 gross,,) = q.liquidationReach(ATOM, 200 * MIN, type(uint256).max, q.WALK_WORK_BUDGET());
        assertEq(c, 200 * MIN);
        assertEq(gross, 100 * MIN * 1e18 / 99e16 + 100 * MIN * 1e18 / 90e16);
        // the position's collateral bounds the fill: half the gross -> less CDT
        (uint256 cHalf, uint256 gHalf,,) = q.liquidationReach(ATOM, 200 * MIN, gross / 2, q.WALK_WORK_BUDGET());
        assertEq(gHalf, gross / 2, "the collateral bound is used in full");
        assertLt(cHalf, 100 * MIN + 1 + 100 * MIN / 2, "CDT is bounded by the collateral at the slot prices");
    }
}
