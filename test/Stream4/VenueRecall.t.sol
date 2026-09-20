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
        // After Step 1.5 we expect applyVenueRecall(500e18) — capped at debt.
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

    /// Insolvency (LTV >= 100%): venue recall alone fully closes a debt LARGER
    /// than the position's collateral value. Debt 1000, collateral value 100,
    /// venue holds 1000 recallable CDT. The repay target is the FULL debt (not
    /// collateral value — see `_getRepayQuantities` divergence note), recall
    /// answers all of it, and no residual is stranded: debtRepaid == totalDebt,
    /// so bad debt is zero by construction, while the leftover collateral keeps
    /// the position out of the collateral-exhausted close path.
    function test_Insolvent_RecallAloneClosesDebtLargerThanCollateral() public {
        view_.setDebt(1000e18, 1e18, 0);
        view_.pushVenue(1, address(venue), 1000e18);
        _stageInsolventCollateral(100e18); // collateral value 100 << debt 1000

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        assertEq(view_.recallHistoryLength(), 1, "one full recall");
        (, , uint256 amt) = view_.recallHistory(0);
        assertEq(amt, 1000e18, "recall covers the FULL debt, beyond collateral value");
        assertEq(cdt.balanceOf(address(view_)), 1000e18, "all recalled CDT forwarded to the CDP");
        assertEq(e.debtRepaid, 1000e18, "entire debt repaid via recall - nothing stranded");
        assertEq(view_.failHistoryLength(), 0, "no venue failures");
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
