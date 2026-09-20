// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4LEFixture} from "./Stream4LEFixture.t.sol";
import {LyingVenue} from "./Stream4Fixture.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice REMEDIATION (Stream 4 / DV-3): balance-delta is the only
///         signal the protocol trusts. A venue that LIES in its return
///         value cannot mislead the protocol's debt-offset accounting.
contract VenueRecall_BalanceDeltaTest is Stream4LEFixture {
    LyingVenue internal liar;

    function setUp() public override {
        super.setUp();
        liar = new LyingVenue(IERC20(address(cdt)));
        liar.fund(POS_OWNER, 1000e18);
        _mintCdt(address(liar), 1000e18);
    }

    function test_VenueLiesHigh_AppliedAmountIsReality() public {
        // Liar transfers 100 CDT but reports 999 returned.
        liar.setSplit(100e18, 999e18);

        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(liar), 1000e18);
        _stageSolventCollateral();

        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView and forward the original caller as the keeper.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1);
        (, , uint256 amt) = view_.recallHistory(0);
        // Engine uses balance-delta = 100, NOT the venue's 999.
        assertEq(amt, 100e18, "applied = balance delta");
    }

    function test_VenueLiesLow_AppliedAmountIsReality() public {
        // Liar transfers 200 but only reports 50. Still 200 applied.
        liar.setSplit(200e18, 50e18);

        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(liar), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        // retrievableCdt() returns 50; engine asks for min(50, debt)=50
        // (capped by reportedReturn since that's the view path). Liar
        // transfers 200 anyway. Balance-delta = 200, capped at outstanding
        // debt = 500, so applied = 200.
        assertEq(view_.recallHistoryLength(), 1);
        (, , uint256 amt) = view_.recallHistory(0);
        assertEq(amt, 200e18, "applied = balance delta, even if venue lies low");
    }

    function test_VenueClaimsTransferButSendsZero_Banned() public {
        // Reports something but transfers nothing → silent failure → ban.
        liar.setSplit(0, 100e18);

        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(liar), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.failHistoryLength(), 1, "zero-delta = ban");
        assertEq(view_.recallHistoryLength(), 0);
    }
}
