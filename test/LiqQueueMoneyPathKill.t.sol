// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// L7 kill test for the money-paths-2 LiqQueue campaign
// (scripts/targeted-mut-liqqueue.sh, docs/MUT2-MONEY-PATHS-REPORT.md).

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

contract LiqQueueMoneyPathKillTest is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    MembraneToken internal cdt;
    MembraneToken internal coll;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant POSITIONS = address(0xCAFE);
    address internal constant ALICE = address(0x1111);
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
        vm.startPrank(OWNER);
        q.initialize(POSITIONS);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        coll.grantRole(coll.MINTER_ROLE(), OWNER);
        cdt.mint(ALICE, 1e30);
        // Pre-send model (M1-LE-1): the positions contract transfers the
        // collateral to the queue before calling `liquidate`.
        coll.mint(address(q), 1e18);
        q.addQueue(ATOM, 5, 5_000_000, IERC20(address(coll)));
        vm.stopPrank();
        vm.prank(ALICE);
        cdt.approve(address(esc), type(uint256).max);
    }

    /// @notice Kills LQ16 (refund of unallocated collateral dropped). The
    ///         positions contract pre-sends `sentAmount`; whatever the queue
    ///         does not allocate to bidders must be paid BACK to it, or the
    ///         collateral is stranded in the escrow where no bidder can claim
    ///         it. Two cases: an empty queue (nothing allocated) and per-tier
    ///         floor rounding (10 * 1/3 + 10 * 2/3 floors to 3 + 6 = 9 of 10).
    function test_Kill_EmptyQueue_RefundsAllCollateral() public {
        uint256 before = coll.balanceOf(POSITIONS);
        vm.prank(POSITIONS);
        (uint256 sold,) = q.liquidate(ATOM, 100_000, 5e17, address(0));
        assertEq(sold, 0, "precondition: nothing allocated");
        assertEq(coll.balanceOf(POSITIONS) - before, 5e17, "all pre-sent collateral refunded");
    }

    function test_Kill_RoundingDust_RefundedNotStranded() public {
        vm.prank(ALICE);
        q.submitBid(ATOM, 0, 1_000, address(0));
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 2_000, address(0));
        uint256 before = coll.balanceOf(POSITIONS);
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, 3_000, 10, address(0));
        assertEq(received, 3_000, "precondition: both tiers fully consumed");
        assertEq(sold, 9, "precondition: per-tier floors allocate 3 + 6");
        assertEq(coll.balanceOf(POSITIONS) - before, 1, "the 1-unit dust goes back to positions");
    }
}
