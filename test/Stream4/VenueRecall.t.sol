// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4LEFixture} from "./Stream4LEFixture.t.sol";
import {HonestVenue} from "./Stream4Fixture.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @notice REMEDIATION (Stream 4 / DV-3): happy-path venue recall.
contract VenueRecallTest is Stream4LEFixture {
    HonestVenue internal venue;

    function setUp() public override {
        super.setUp();
        venue = new HonestVenue(IERC20(address(cdt)));
        // Fund the venue with CDT so balance-delta works.
        _mintCdt(address(venue), 1000e18);
        venue.fund(POS_OWNER, 1000e18);
    }

    function test_HappyPath_VenueReturnsCdt_DebtReduced() public {
        // Position has 500 CDT debt; venue has 1000 CDT available.
        // After Step 1.5 we expect applyVenueRecall(500e18) — capped at debt.
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageSolventCollateral();

        vm.prank(LIQUIDATOR);
        engine.liquidate(1, POS_OWNER);

        assertEq(view_.recallHistoryLength(), 1, "exactly one applyVenueRecall");
        (uint256 pid, address v, uint256 amt) = view_.recallHistory(0);
        assertEq(pid, 1);
        assertEq(v, address(venue));
        assertEq(amt, 500e18, "capped at outstanding debt");

        // Engine's CDT balance should reflect the transferred amount.
        assertEq(cdt.balanceOf(address(view_)), 500e18, "view (acting as cdp) received CDT");
        assertEq(view_.failHistoryLength(), 0, "no failures");
    }

    function test_VenueReturnsLessThanDebt_CompletesCascade() public {
        // Position has 1500 CDT debt; venue only has 1000.
        view_.setDebt(1500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageSolventCollateral();

        vm.prank(LIQUIDATOR);
        engine.liquidate(1, POS_OWNER);

        assertEq(view_.recallHistoryLength(), 1);
        (, , uint256 amt) = view_.recallHistory(0);
        assertEq(amt, 1000e18, "recalled all retrievable");
        assertEq(view_.failHistoryLength(), 0);
    }

    function test_TwoVenues_BothFullyRecalled() public {
        HonestVenue v2 = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(v2), 500e18);
        v2.fund(POS_OWNER, 500e18);

        view_.setDebt(2000e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        view_.pushVenue(1, address(v2), 500e18);
        _stageSolventCollateral();

        vm.prank(LIQUIDATOR);
        engine.liquidate(1, POS_OWNER);

        assertEq(view_.recallHistoryLength(), 2);
        // venue first → recalls 1000; v2 second → recalls 500.
        (, address first, uint256 a1) = view_.recallHistory(0);
        (, address second, uint256 a2) = view_.recallHistory(1);
        assertEq(first, address(venue));
        assertEq(a1, 1000e18);
        assertEq(second, address(v2));
        assertEq(a2, 500e18);
    }

    function test_FullCoverage_HaltsLoopEarly() public {
        // First venue covers the entire debt → engine breaks out of the
        // loop without calling the second venue. We assert via the
        // history length.
        HonestVenue v2 = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(v2), 500e18);
        v2.fund(POS_OWNER, 500e18);

        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        view_.pushVenue(1, address(v2), 500e18);
        _stageSolventCollateral();

        vm.prank(LIQUIDATOR);
        engine.liquidate(1, POS_OWNER);

        assertEq(view_.recallHistoryLength(), 1, "second venue skipped after debt covered");
    }

    function test_ZeroCdtToken_SkipsStep() public {
        // Engine without a CDT token wiring must skip Step 1.5 silently.
        vm.prank(OWNER);
        engine.setCdtToken(IERC20(address(0)));
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageSolventCollateral();

        vm.prank(LIQUIDATOR);
        engine.liquidate(1, POS_OWNER);

        assertEq(view_.recallHistoryLength(), 0, "no recall without CDT wired");
        assertEq(view_.failHistoryLength(), 0, "no failure either");
    }
}
