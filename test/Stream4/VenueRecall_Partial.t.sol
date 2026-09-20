// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4LEFixture} from "./Stream4LEFixture.t.sol";
import {PartialVenue, HonestVenue} from "./Stream4Fixture.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice REMEDIATION (Stream 4 / DV-3, DV-7): partialVenue recall — venue
///         returns less than asked. The applied amount must come from
///         BALANCE-DELTA, not from `retrievableCdt` nor from the
///         `actuallyReturned` return value.
contract VenueRecall_PartialTest is Stream4LEFixture {
    PartialVenue internal partialVenue;

    function setUp() public override {
        super.setUp();
        partialVenue = new PartialVenue(IERC20(address(cdt)));
        // The venue says it has 1000 CDT for the user but can only
        // deliver 200 per call due to an internal cap.
        partialVenue.fund(POS_OWNER, 1000e18);
        partialVenue.setCap(200e18);
        _mintCdt(address(partialVenue), 1000e18);
    }

    function test_PartialPayment_AppliesActualDelta() public {
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(partialVenue), 1000e18);
        _stageSolventCollateral();

        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView and forward the original caller as the keeper.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1);
        (, , uint256 amt) = view_.recallHistory(0);
        // Even though `retrievableCdt` reports 1000 and engine asked for
        // 500 (capped by debt), the venue only delivered its per-call
        // cap of 200. The balance-delta is 200.
        assertEq(amt, 200e18, "applied delta = actual transfer, not promise");
        assertEq(view_.failHistoryLength(), 0, "partialVenue payment is not failure");
        assertEq(cdt.balanceOf(address(view_)), 200e18);
    }
}
