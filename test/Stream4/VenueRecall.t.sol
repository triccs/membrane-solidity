// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4LEFixture} from "./Stream4LEFixture.t.sol";
import {HonestVenue} from "./Stream4Fixture.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";
// PROPOSAL D1: `statAt()` is gone; `debtRepaid` comes from the StatsAppended log.
import {StatsAppendedProbe} from "../StatsAppendedProbe.sol";

/// @notice REMEDIATION (Stream 4 / DV-3): happy-path venue recall.
contract VenueRecallTest is Stream4LEFixture {
    /// @notice change-control N12: these recall tests deliberately stage a
    ///         SOLVENT position (`_stageSolventCollateral`, currentLtv = 0) —
    ///         reachable only by pranking as the wired positionView (the Cdp
    ///         stand-in). From any other address the recall must not run: a
    ///         keeper calling the engine directly used to force-unwind a
    ///         healthy borrower's venue position.
    function test_VenueRecall_ArbitraryCallerReverts_NothingRecalled() public {
        _stageSolventCollateral();
        uint256 engineCdtBefore = cdt.balanceOf(address(engine));
        vm.prank(LIQUIDATOR);
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        assertEq(cdt.balanceOf(address(engine)), engineCdtBefore, "no CDT recalled");
        assertFalse(engine.isTimerActive(1, POS_OWNER), "no timer armed");
    }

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
        // After Step 1.5 we expect applyVenueRecall(447.5e18) — capped at the
        // OQ-18 ask (debt − 52.5, see SOLVENT_STAGE_ASK_DISCOUNT), not the debt.
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageSolventCollateral();

        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView (Cdp stand-in) and forward the original caller as the
        // keeper-fee recipient.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "exactly one applyVenueRecall");
        (uint256 pid, address v, uint256 amt) = view_.recallHistory(0);
        assertEq(pid, 1);
        assertEq(v, address(venue));
        assertEq(amt, 500e18 - SOLVENT_STAGE_ASK_DISCOUNT, "capped at the ask, not the debt");

        // Engine's CDT balance should reflect the transferred amount.
        assertEq(cdt.balanceOf(address(view_)), amt, "view (acting as cdp) received CDT");
        assertEq(view_.failHistoryLength(), 0, "no failures");
    }

    function test_VenueReturnsLessThanDebt_CompletesCascade() public {
        // Position has 1500 CDT debt; venue only has 1000.
        view_.setDebt(1500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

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

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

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

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "second venue skipped after debt covered");
    }

    function test_ZeroCdtToken_SkipsStep() public {
        // Engine without a CDT token wiring must skip Step 1.5 silently.
        vm.prank(OWNER);
        engine.setCdtToken(IERC20(address(0)));
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 0, "no recall without CDT wired");
        assertEq(view_.failHistoryLength(), 0, "no failure either");
    }

    /// Insolvency (LTV >= 100%), OQ-18 (owner 2026-10-05: the SAME rule at every
    /// LTV, insolvency included). Debt 1000, collateral value 100, venue holds
    /// 1000 recallable CDT. Before OQ-18 the recall took the FULL debt. Now it
    /// asks only for the debt that lands the position at borrow LTV (70%) after
    /// this call's fee: the fee base is capped at the $100 of collateral, fee =
    /// 25% x 100 = 25, so ask = 1000 − 0.7 x (100 − 25) = 947.5. Nothing is
    /// stranded: the venue keeps 52.5, the position survives at B, bad debt 0.
    function test_Insolvent_SameRule_RecallAsksOnlyDownToBorrowLtv() public {
        view_.setDebt(1000e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageInsolventCollateral(100e18); // collateral value 100 << debt 1000
        {
            // What the real Cdp reports AFTER this recall: 52.5 / 100 = 52.5%,
            // under the 70% line, so Step 2 takes the recall-only (cure) lane.
            bytes32[] memory assets = new bytes32[](1); assets[0] = ATOM;
            uint256[] memory amounts = new uint256[](1); amounts[0] = 100e18;
            uint256[] memory ratios = new uint256[](1); ratios[0] = 1e18;
            uint256[] memory prices = new uint256[](1); prices[0] = 1e18;
            view_.setCollateral(assets, amounts, ratios, prices, 7e17, 7e17, 95e16, 525e15, false);
        }

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        assertEq(view_.recallHistoryLength(), 1, "one recall");
        (, , uint256 amt) = view_.recallHistory(0);
        assertEq(amt, 9475e17, "recall asks only down to B, not the full debt");
        assertEq(cdt.balanceOf(address(view_)), amt, "all recalled CDT forwarded to the CDP");
        assertEq(cdt.balanceOf(address(venue)), 1000e18 - amt, "venue keeps the rest");
        assertEq(e.debtRepaid, amt, "debt repaid == the recall");
        assertEq(view_.failHistoryLength(), 0, "no venue failures");

        // EFFECT: lands at B (70%) after the capped fee, and is not closed.
        (,, , bool fully, bool valid, bool timerOnly,, uint256[] memory rem) = engine.lastLiquidationResult();
        assertTrue(valid && !timerOnly, "settleable");
        assertFalse(fully, "position survives");
        assertEq(rem[0], 75e18, "collateral 100 - fee 25");
        assertEq((1000e18 - amt) * 1e18 / rem[0], 7e17, "post-call LTV == borrow LTV");
    }

    /// Insolvency, partial recall: the cascade keeps working toward the FULL
    /// debt after recall. Debt 1000, collateral value 100, venue holds only
    /// 700. Under the old collateral-value target (100) the recalled 700
    /// already exceeded the target and the cascade stopped — leaving 300 debt
    /// dangling on an insolvent position. Now the sell wall is asked for the
    /// true remainder (1000 - 700 = 300) and the debt closes in one pass.
    function test_Insolvent_PartialRecall_CascadeContinuesToFullDebt() public {
        HonestVenue small = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(small), 700e18);
        small.fund(POS_OWNER, 700e18);

        view_.setDebt(1000e18, 1e18, 0);
        view_.pushVenue(1, address(small), 700e18);
        _stageInsolventCollateral(100e18);
        view_.setSellWall(type(uint128).max); // notional absorb — engine must cap at remainder

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        (, , uint256 amt) = view_.recallHistory(0);
        assertEq(amt, 700e18, "recall drained the venue");
        assertEq(e.debtRepaid, 1000e18, "sell wall covered the post-recall remainder up to FULL debt");
    }

    // ---------------------------------------------------------------
    // PROPOSAL N4 (gas, NEUTRAL) — the removed CALL frame.
    //
    // Step 1's `accrueAndReadDebt` now hands back the position's venue COUNT,
    // so step 1.5 no longer pays a `getDeployedTo` external call purely to
    // discover an empty list. These two tests are the frame-level proof: zero
    // calls when the position has no venue, exactly one when it has.
    // ---------------------------------------------------------------

    function test_N4_NoVenue_GetDeployedToIsNeverCalled() public {
        view_.setDebt(500e18, 1e18, 0);
        // deliberately NO pushVenue
        _stageSolventCollateral();

        vm.expectCall(address(view_), abi.encodeWithSignature("getDeployedTo(uint256)", uint256(1)), 0);
        // N12 (master): the engine is Cdp-only; prank as the wired positionView
        // and forward the keeper as `caller_`.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 0, "nothing recalled");
        assertEq(view_.failHistoryLength(), 0, "nothing banned");
    }

    function test_N4_WithVenue_GetDeployedToStillCalledExactlyOnce() public {
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageSolventCollateral();

        vm.expectCall(address(view_), abi.encodeWithSignature("getDeployedTo(uint256)", uint256(1)), 1);
        // N12 (master): the engine is Cdp-only; prank as the wired positionView
        // and forward the keeper as `caller_`.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "the recall still runs in full");
    }
}
