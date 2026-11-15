// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4LEFixture} from "./Stream4LEFixture.t.sol";
import {
    RevertViewVenue,
    RevertCallVenue,
    SilentVenue,
    HonestVenue,
    EmptyVenue
} from "./Stream4Fixture.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice REMEDIATION (Stream 4 / DV-2): venue failure modes.
contract VenueRecall_FailureTest is Stream4LEFixture {
    function setUp() public override { super.setUp(); }

    function test_ViewRevert_MarksFailedAndBans() public {
        RevertViewVenue bad = new RevertViewVenue();
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(bad), 1000e18);
        _stageSolventCollateral();

        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView and forward the original caller as the keeper.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.failHistoryLength(), 1, "venue marked failed");
        (, address banned) = view_.failHistory(0);
        assertEq(banned, address(bad));
        assertEq(view_.recallHistoryLength(), 0, "no recall on view-revert");
        assertEq(view_.globalVenueBannedUntil(address(bad)), uint64(block.timestamp + 12 hours));
    }

    function test_CallRevert_MarksFailedAndBans() public {
        RevertCallVenue bad = new RevertCallVenue();
        bad.fund(POS_OWNER, 1000e18);
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(bad), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.failHistoryLength(), 1);
        assertEq(view_.recallHistoryLength(), 0);
        assertEq(view_.globalVenueBannedUntil(address(bad)), uint64(block.timestamp + 12 hours));
    }

    function test_SilentZeroDelta_MarksFailedAndBans() public {
        SilentVenue silent = new SilentVenue();
        silent.fund(POS_OWNER, 1000e18);
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(silent), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.failHistoryLength(), 1, "silent failure banned");
        assertEq(view_.recallHistoryLength(), 0);
    }

    function test_EmptyVenue_NotBanned() public {
        EmptyVenue empty = new EmptyVenue();
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(empty), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.failHistoryLength(), 0, "empty venue is legitimate, not failure");
        assertEq(view_.recallHistoryLength(), 0);
        assertEq(view_.globalVenueBannedUntil(address(empty)), 0);
    }

    function test_FailedVenue_CascadeContinuesToNextVenue() public {
        // Two venues: first reverts, second pays. The engine must keep
        // marching after marking the first failed.
        RevertCallVenue bad = new RevertCallVenue();
        bad.fund(POS_OWNER, 1000e18);
        HonestVenue good = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(good), 500e18);
        good.fund(POS_OWNER, 500e18);

        view_.setDebt(800e18, 1e18, 0);
        view_.pushVenue(1, address(bad), 1000e18);
        view_.pushVenue(1, address(good), 500e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.failHistoryLength(), 1, "bad venue marked failed");
        assertEq(view_.recallHistoryLength(), 1, "good venue paid");
        (, , uint256 amt) = view_.recallHistory(0);
        assertEq(amt, 500e18);
    }
}
