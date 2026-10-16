// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TransmuterTest} from "./Transmuter.t.sol";

/// @notice GLOBAL largest-first hole recap (BAD_DEBT_WATERFALL.md). Reuses the
///         Transmuter test harness (setUp, _enter, tr, cdt, CDP, REVDIST,
///         ASSET, ASSET2) to open holes and exercise `refillLargestFirst`.
contract GlobalRecapTest is TransmuterTest {
    /// @dev Open a senior haircut hole of `holeSize` on `asset` by staking
    ///      `stake` senior then absorbing `stake + holeSize`.
    function _openHole(address staker, bytes32 asset, uint256 stake, uint256 holeSize) internal {
        _enter(staker, asset, false, stake);
        vm.prank(CDP);
        (, uint256 residual) = tr.absorbFromSenior(asset, stake + holeSize);
        assertEq(residual, holeSize, "hole opened at expected size");
    }

    function _recap(uint256 amount) internal returns (uint256 consumed) {
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), amount);
        consumed = tr.refillLargestFirst(amount);
        vm.stopPrank();
    }

    // ASSET hole = 50, ASSET2 hole = 200. Largest (ASSET2) fills first.
    function test_recap_largestFirstAcrossAssets() public {
        _openHole(ALICE, ASSET, 100e18, 50e18);
        _openHole(BOB, ASSET2, 100e18, 200e18);
        assertEq(tr.totalOutstandingHole(), 250e18, "global hole = sum");

        // Offer exactly the larger hole's size → it fills, the smaller is untouched.
        uint256 consumed = _recap(200e18);
        assertEq(consumed, 200e18, "consumed the largest hole");
        assertEq(tr.outstandingClaim(1, ASSET2), 0, "ASSET2 (largest) filled");
        assertEq(tr.outstandingClaim(1, ASSET), 50e18, "ASSET (smaller) untouched");
        assertEq(tr.totalOutstandingHole(), 50e18, "global hole reduced");
        assertEq(tr.oldestOpenEpoch(ASSET2), 0, "ASSET2 FIFO cursor cleared");
        assertEq(tr.oldestOpenEpoch(ASSET), 1, "ASSET FIFO cursor intact");
    }

    // Enough to fill everything: largest-first then the rest, hole → 0.
    function test_recap_fillsAllLargestFirst() public {
        _openHole(ALICE, ASSET, 100e18, 50e18);
        _openHole(BOB, ASSET2, 100e18, 200e18);

        uint256 consumed = _recap(1_000e18);
        assertEq(consumed, 250e18, "consumed both holes only");
        assertEq(tr.totalOutstandingHole(), 0, "protocol whole again");
        assertEq(tr.outstandingClaim(1, ASSET), 0);
        assertEq(tr.outstandingClaim(1, ASSET2), 0);
    }

    // Partial fill of the largest hole; global counter tracks exactly.
    function test_recap_partialFillTracksCounter() public {
        _openHole(ALICE, ASSET, 100e18, 50e18);
        _openHole(BOB, ASSET2, 100e18, 200e18);

        uint256 consumed = _recap(120e18);
        assertEq(consumed, 120e18);
        assertEq(tr.outstandingClaim(1, ASSET2), 80e18, "largest partially filled");
        assertEq(tr.outstandingClaim(1, ASSET), 50e18, "smaller untouched");
        assertEq(tr.totalOutstandingHole(), 130e18, "counter = 250 - 120");
    }

    // Regression for the FIFO-cursor guard: largest-first fills a NEWER epoch
    // before an OLDER still-open epoch; oldestOpenEpoch must NOT skip the older.
    function test_recap_outOfOrderFill_preservesOldestCursor() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 150e18); // epoch 1, hole 50 (older, smaller)

        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first
        _enter(BOB, ASSET, false, 100e18); // top up senior
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 300e18); // epoch 2, hole 200 (newer, larger)

        assertEq(tr.oldestOpenEpoch(ASSET), 1, "oldest is epoch 1");
        assertEq(tr.totalOutstandingHole(), 250e18);

        // Fill the LARGER (newer) epoch 2 first.
        uint256 consumed = _recap(200e18);
        assertEq(consumed, 200e18);
        assertEq(tr.outstandingClaim(2, ASSET), 0, "newer/larger filled");
        assertEq(tr.outstandingClaim(1, ASSET), 50e18, "older still open");
        // The bug would have advanced the cursor past the still-open epoch 1.
        assertEq(tr.oldestOpenEpoch(ASSET), 1, "cursor still points at epoch 1");
        assertEq(tr.totalOutstandingHole(), 50e18);
    }

    function test_recap_onlyRevenueDistributor() public {
        _openHole(ALICE, ASSET, 100e18, 50e18);
        vm.expectRevert();
        tr.refillLargestFirst(50e18); // caller != REVDIST
    }

    function test_recap_noHole_noOp() public {
        assertEq(tr.totalOutstandingHole(), 0);
        uint256 consumed = _recap(100e18);
        assertEq(consumed, 0, "nothing consumed when no hole");
    }
}
