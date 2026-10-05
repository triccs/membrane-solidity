// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4LEFixture} from "./Stream4LEFixture.t.sol";
import {RevertViewVenue, HonestVenue} from "./Stream4Fixture.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice REMEDIATION (Stream 4 / DV-2): global ban semantics.
///         After the first failure, subsequent liquidations skip the
///         banned venue entirely — no gas burned on the bad address.
contract VenueRecall_GlobalBanTest is Stream4LEFixture {
    function setUp() public override { super.setUp(); }

    function test_BannedVenue_SkippedNextLiquidation() public {
        RevertViewVenue bad = new RevertViewVenue();
        HonestVenue good = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(good), 1000e18);
        good.fund(POS_OWNER, 1000e18);

        // Position 1: triggers the ban.
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(bad), 1000e18);
        _stageSolventCollateral();

        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView and forward the original caller as the keeper.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        assertEq(view_.failHistoryLength(), 1);
        uint64 banUntil = view_.globalVenueBannedUntil(address(bad));
        assertEq(banUntil, uint64(block.timestamp + 1 days));

        // Position 2 (same block): registers the SAME banned venue plus
        // a healthy one. Engine must skip `bad` without burning gas.
        view_.pushVenue(2, address(bad), 1000e18);
        view_.pushVenue(2, address(good), 1000e18);

        uint256 failCountBefore = view_.failHistoryLength();
        vm.prank(address(view_));
        engine.liquidate(2, POS_OWNER, LIQUIDATOR);

        // The banned venue was NOT re-attempted; only the good one was.
        // No new failure was recorded (the skip-on-banned path emits
        // `VenueRecallSkipped` but does not call `markVenueLiquidationFailed`).
        assertEq(view_.failHistoryLength(), failCountBefore, "no new failure");
        // Two recalls total: 0 from position 1 (bad reverted), 1 from
        // position 2 (good paid).
        assertEq(view_.recallHistoryLength(), 1);
        (, address v, uint256 amt) = view_.recallHistory(0);
        assertEq(v, address(good));
        assertEq(amt, 500e18 - SOLVENT_STAGE_ASK_DISCOUNT, "the OQ-18 ask");
    }

    function test_BanExpires_ReusableAfterWindow() public {
        RevertViewVenue bad = new RevertViewVenue();
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(bad), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        assertEq(view_.failHistoryLength(), 1);

        // Warp past ban window.
        vm.warp(block.timestamp + 1 days + 1);

        // The venue is no longer banned per the mock.
        assertEq(view_.globalVenueBannedUntil(address(bad)) > uint64(block.timestamp), false);
    }
}
