// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4LEFixture} from "./Stream4LEFixture.t.sol";
import {GasBurnerVenue, GasBurnerCallVenue, HonestVenue} from "./Stream4Fixture.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice REMEDIATION (Stream 4 / DV-5): gas-grief venues are caught by
///         the engine's gas-metered try/catch envelope and marked failed
///         + banned. The cascade survives and continues to the next venue.
contract VenueRecall_GasLimitTest is Stream4LEFixture {
    function setUp() public override { super.setUp(); }

    function test_ViewGasGriefer_Banned_CascadeContinues() public {
        GasBurnerVenue griefer = new GasBurnerVenue();
        HonestVenue good = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(good), 1000e18);
        good.fund(POS_OWNER, 1000e18);

        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(griefer), 1000e18);
        view_.pushVenue(1, address(good), 1000e18);
        _stageSolventCollateral();

        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView and forward the original caller as the keeper.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        // Griefer marked failed; good venue paid the ask (500 − 52.5).
        assertEq(view_.failHistoryLength(), 1, "griefer banned");
        (, address banned) = view_.failHistory(0);
        assertEq(banned, address(griefer));

        assertEq(view_.recallHistoryLength(), 1, "good venue paid");
        (, , uint256 amt) = view_.recallHistory(0);
        assertEq(amt, 500e18 - SOLVENT_STAGE_ASK_DISCOUNT);
    }

    function test_CallGasGriefer_Banned_CascadeContinues() public {
        GasBurnerCallVenue griefer = new GasBurnerCallVenue();
        griefer.fund(POS_OWNER, 1000e18);
        HonestVenue good = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(good), 1000e18);
        good.fund(POS_OWNER, 1000e18);

        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(griefer), 1000e18);
        view_.pushVenue(1, address(good), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.failHistoryLength(), 1);
        (, address banned) = view_.failHistory(0);
        assertEq(banned, address(griefer));
        assertEq(view_.recallHistoryLength(), 1);
    }
}
