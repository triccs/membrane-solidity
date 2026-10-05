// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4LEFixture} from "./Stream4LEFixture.t.sol";
import {HonestVenue} from "./Stream4Fixture.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";

/// @title  Venue recall that CURES a position — the paid recall-only lane
///         (owner ruling 2026-09-17; CAPITAL_LOSS_SURFACE SCI-A3).
/// @notice Found by the independent refuter pass: Step 1.5 (venue recall)
///         MUTATES CDP + Debt state BEFORE Step 2 classifies the outcome. In
///         instant mode a position that the recall CURED classifies
///         `TimerStarted`, which instant mode turned into a revert — rolling
///         the completed recall back, identically on every retry. A
///         stable-collateral carry position (zero window ⇒ instant lane, debt
///         deployed to a venue) is exactly that shape.
///
///         These drive the REAL LiquidationEngine; the position view is the
///         Stream-4 mock, whose canned `currentLtv` lets each test pin which
///         side of the line Step 2 sees AFTER the recall.
///
///         OQ-18 (owner 2026-10-05): Step 1.5 asks the venues only for the
///         liquidation amount — the fee-inclusive restore to borrow LTV, from
///         the PRE-recall collateral value (the mock's amounts x prices) — and
///         the keeper is paid on that ask ("the total ask pre-anything"). The
///         venue here holds 500; the ask at 95% on a 90% line is ~87.8.
contract VenueRecallInstantLaneTest is Stream4LEFixture {
    HonestVenue internal venue;

    uint256 internal constant MAX_LTV = 9e17;
    // 1000 units @ $1 against 950 CDT of debt ⇒ the keeper ACTS at 95% LTV.
    uint256 internal constant COLLATERAL = 1000e18;
    uint256 internal constant DEBT = 950e18;
    uint256 internal constant RECALL = 500e18; // venue-funded; more than the ask
    uint256 internal constant BORROW_LTV = MAX_LTV - 3e16; // what `_stage` reports
    uint256 internal constant LIQ_FEE = 5e16; // Stream4LEFixture engine liqFee

    function setUp() public override {
        super.setUp();
        venue = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(venue), RECALL);
        venue.fund(POS_OWNER, RECALL);
    }

    /// @dev `window` = avgMaxThresholdToDelay; `ltv` = what Step 2 reads.
    function _stage(uint256 window, uint256 ltv) internal {
        bytes32[] memory assets = new bytes32[](1);
        assets[0] = ATOM;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = COLLATERAL;
        uint256[] memory ratios = new uint256[](1);
        ratios[0] = 1e18;
        uint256[] memory prices = new uint256[](1);
        prices[0] = 1e18;
        view_.setCollateral(assets, amounts, ratios, prices, MAX_LTV, MAX_LTV - 3e16, window, ltv, false);
    }

    function _timerLogs(Vm.Log[] memory logs) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] == LiquidationEngine.LiquidationTimerStarted.selector) ++n;
        }
    }

    function _stampLogs(Vm.Log[] memory logs) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] == LiquidationEngine.AssetLiquidationStamped.selector) ++n;
        }
    }

    /// @dev The recall-only lane's rates at the PRE-recall LTV (95%) against
    ///      max LTV (90%): Euler ramp (L − M)/L, plus the fixture's 5% protocol
    ///      liqFee (basefee is 0 in tests, so no gas stipend).
    function _ramp() internal pure returns (uint256) {
        uint256 lPre = DEBT * 1e18 / COLLATERAL; // 95e16
        return (lPre - MAX_LTV) * 1e18 / lPre;
    }

    /// @dev OQ-18 ask, closed form from the owner ruling: repay r so that
    ///      (DEBT − r) / (COLLATERAL − ρ·r) = B, ρ = ramp + liqFee. ~87.84.
    function _ask() internal pure returns (uint256) {
        uint256 rho = _ramp() + LIQ_FEE;
        return (DEBT - BORROW_LTV * COLLATERAL / 1e18) * 1e18 / (1e18 - BORROW_LTV * rho / 1e18);
    }

    /// @dev Fees owed on the ask (the keeper's base, "pre-anything").
    function _expectedFees() internal pure returns (uint256 callerFee, uint256 protoFee) {
        callerFee = _ask() * _ramp() / 1e18;
        protoFee = _ask() * LIQ_FEE / 1e18;
    }

    function _remaining0() internal view returns (uint256) {
        (,,,,,, , uint256[] memory rem) = engine.lastLiquidationResult();
        return rem.length == 0 ? 0 : rem[0];
    }

    /// @notice INSTANCE REGRESSION + keeper pay. Zero window + a recall that
    ///         cures the position (Step 2 sees LTV <= max LTV): the recall must
    ///         COMMIT, the KEEPER IS PAID on the recalled amount ("the Keeper
    ///         needs to get paid anytime CDP.liquidate is called by them",
    ///         owner 2026-09-17), nothing else is seized, no timer is armed.
    ///         Pre-fix this reverted `InstantModeNotLiquidatable`, discarding
    ///         the recall; the first fix committed it but paid the keeper 0.
    /// @dev    N10 — which way does an attacker want the fee to move? A KEEPER
    ///         wants it UP (over-seizure from a cured borrower); a BORROWER
    ///         wants it to 0 (then no rational keeper ever sends the cure).
    ///         Both sides are pinned by the exact-amount assertion below.
    function test_ZeroWindow_RecallCures_CommitsRecall_PaysKeeper_NoTimer() public {
        view_.setDebt(DEBT, 1e18, 0);
        view_.pushVenue(1, address(venue), RECALL);
        _stage(0, 45e16); // zero window; post-recall: cured, 45% <= 90%

        vm.recordLogs();
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        // STATE / BALANCE deltas — the recall persisted, and asked only for
        // the liquidation amount (OQ-18), not the 500 the venue holds.
        assertEq(view_.recallHistoryLength(), 1, "recall committed, not rolled back");
        (,, uint256 amt) = view_.recallHistory(0);
        assertApproxEqAbs(amt, _ask(), 1e6, "recalled the ask, not the venue's whole balance");
        assertLt(amt, RECALL / 5, "vacuity: the venue held far more than the ask");
        assertEq(cdt.balanceOf(address(view_)), amt, "recalled CDT physically reached the CDP");
        assertEq(cdt.balanceOf(address(venue)), RECALL - amt, "and only that left the venue");

        // A REAL (settleable) result, not the timer-only lane: the CDP must
        // settle the fee debit. debtRepaid == the recall, so the CDP's cascade
        // netting (`rRepaid - _recalledDebtThisLiq`) retires nothing twice.
        (,, uint256 repaid, bool fully, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && !timerOnly, "settleable result");
        assertFalse(fully, "position stays open");
        assertEq(repaid, amt, "debtRepaid is exactly the recall");

        // KEEPER PAY — exact, both directions.
        (uint256 callerFee, uint256 protoFee) = _expectedFees();
        assertGt(callerFee, 0, "vacuity guard: the ramp pays at 95% vs a 90% line");
        assertApproxEqAbs(
            _remaining0(), COLLATERAL - callerFee - protoFee, 1e6, "collateral debited by EXACTLY the Step-9 fee on the ask"
        );

        // EFFECT (two-sided): the position lands at B after the fee legs.
        assertApproxEqAbs((DEBT - repaid) * 1e18 / _remaining0(), BORROW_LTV, 1e10, "lands at B after fees");

        // No timer lane, and no Disco lockout stamp (nothing was seized into
        // the cascade; a cured recall cannot produce bad debt).
        assertEq(_timerLogs(vm.getRecordedLogs()), 0, "no TimerStarted emitted");
        assertFalse(engine.hasArmedTimer(POS_OWNER, 1), "no timer armed");
        assertFalse(engine.isTimerActive(1, POS_OWNER), "no timer active");
        assertEq(engine.lastLiquidationTimestampForAsset(ATOM), 0, "recall-only lane does not stamp the Disco clock");
    }

    /// @notice Same, for the borrower OPT-IN instant mode (non-zero window):
    ///         the hole was in the shared branch, so the fix covers both.
    function test_OptInInstant_RecallCures_CommitsRecall_NoTimer() public {
        view_.setDebt(DEBT, 1e18, 0);
        _stage(4e16, 45e16);
        vm.prank(POS_OWNER);
        engine.setInstantLiquidationMode(1, true);
        view_.pushVenue(1, address(venue), RECALL);

        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "recall committed");
        assertFalse(engine.hasArmedTimer(POS_OWNER, 1), "no timer armed");
        (uint256 callerFee, uint256 protoFee) = _expectedFees();
        assertApproxEqAbs(_remaining0(), COLLATERAL - callerFee - protoFee, 1e6, "keeper paid on the ask");
    }

    /// @notice The OTHER side (N10): with NO recall there is nothing to commit,
    ///         so a solvent-side call on a zero-window position still reverts
    ///         and still can never arm a timer. A keeper wants this number to
    ///         move toward "arm/settle on a healthy position" — it must not.
    function test_ZeroWindow_NoRecall_SolventSide_StillReverts() public {
        view_.setDebt(DEBT, 1e18, 0);
        _stage(0, 85e16);

        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        vm.expectRevert(LiquidationEngine.InstantModeNotLiquidatable.selector);
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        assertFalse(engine.hasArmedTimer(POS_OWNER, 1), "no timer armed");
    }

    /// @notice MUTANT KILLER for the `|| avgMaxThresholdToDelay == 0` clause:
    ///         identical call, only the window differs. Delayed (4%) arms a
    ///         timer on the solvent side; zero-window must not.
    function test_Control_NonZeroWindow_SolventSide_ArmsTimer() public {
        view_.setDebt(DEBT, 1e18, 0);
        _stage(4e16, 85e16);

        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        assertTrue(engine.hasArmedTimer(POS_OWNER, 1), "delayed mode: timer armed (unchanged behaviour)");
    }

    // -----------------------------------------------------------------
    // Delayed (volatile) regime — owner rulings 2026-09-17: a curing recall
    // "should get paid but we shouldn't arm the timer of a healthy position".
    // -----------------------------------------------------------------

    /// @notice Delayed mode, recall CURES: keeper paid exactly the same Step-9
    ///         fee (reference = max LTV — a recall is never delayed by the
    ///         window), and NO timer is armed on the now-healthy position.
    ///         On master this armed a timer and paid the keeper nothing.
    function test_Delayed_RecallCures_PaysKeeper_NoTimerOnHealthyPosition() public {
        view_.setDebt(DEBT, 1e18, 0);
        view_.pushVenue(1, address(venue), RECALL);
        _stage(4e16, 45e16);

        vm.recordLogs();
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "recall committed");
        assertEq(_timerLogs(vm.getRecordedLogs()), 0, "no TimerStarted on a healthy position");
        assertFalse(engine.hasArmedTimer(POS_OWNER, 1), "no timer armed on a healthy position");
        (,, uint256 repaid,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && !timerOnly, "settleable result");
        assertApproxEqAbs(repaid, _ask(), 1e6, "recalled the ask");
        (uint256 callerFee, uint256 protoFee) = _expectedFees();
        assertApproxEqAbs(_remaining0(), COLLATERAL - callerFee - protoFee, 1e6, "keeper paid on the ask, exactly");
        assertEq(engine.lastLiquidationTimestampForAsset(ATOM), 0, "no Disco stamp");
    }

    /// @notice Delayed mode, recall does NOT cure but lands IN-BAND (90% <
    ///         92% <= 93.6%): unchanged — the delay window still applies, the
    ///         timer arms, the recall commits on the timer-only lane. (Paying
    ///         the keeper for timer-arming calls is a separate, gas-lane item.)
    function test_Delayed_RecallLeavesInBand_ArmsTimer_Unchanged() public {
        view_.setDebt(DEBT, 1e18, 0);
        view_.pushVenue(1, address(venue), RECALL);
        _stage(4e16, 92e16);

        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "recall committed");
        assertTrue(engine.hasArmedTimer(POS_OWNER, 1), "in-band: delay timer armed, as before");
        (,,,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && timerOnly, "timer-only lane");
    }

    /// @notice An ARMED timer must not switch keeper pay off: with a timer armed
    ///         from an earlier in-band episode (still active — no time passes),
    ///         a later curing recall clears the timer AND pays the keeper (it
    ///         used to fall into SavedByDelay — recall committed, keeper paid
    ///         nothing). The lane runs BEFORE the SavedByDelay branch.
    function test_ArmedTimer_RecallCures_ClearsTimer_PaysKeeper() public {
        view_.setDebt(DEBT, 1e18, 0);
        _stage(4e16, 92e16); // in-band, no venue yet
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        assertTrue(engine.hasArmedTimer(POS_OWNER, 1), "precondition: timer armed");

        view_.pushVenue(1, address(venue), RECALL);
        _stage(4e16, 45e16); // this call's recall cures it
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertFalse(engine.hasArmedTimer(POS_OWNER, 1), "stale timer cleared");
        (,,,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && !timerOnly, "NOT the SavedByDelay lane");
        (uint256 callerFee, uint256 protoFee) = _expectedFees();
        assertApproxEqAbs(_remaining0(), COLLATERAL - callerFee - protoFee, 1e6, "keeper paid despite the stale timer");
    }

    /// @notice SavedByDelay with NO recall stays unpaid (owner 2026-09-17:
    ///         "SavedByDelay isn't curing at risk assets so no pay").
    function test_SavedByDelay_NoRecall_StaysUnpaid() public {
        view_.setDebt(DEBT, 1e18, 0);
        _stage(4e16, 92e16);
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        _stage(4e16, 85e16); // recovered on its own
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        assertFalse(engine.hasArmedTimer(POS_OWNER, 1), "timer cleared");
        (,,,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && timerOnly, "timer-only lane: nothing debited, nobody paid");
    }

    /// @notice Pre-recall liquidatability is judged on the CDP gate's OWN
    ///         formula (debt / value, no credit-price scaling). With CDT below
    ///         peg the credit-price-scaled LTV can read UNDER max LTV while the
    ///         CDP gate (raw) admitted the call: 950 / 1000 = 95% raw, but
    ///         x 0.9 = 85.5% scaled. The lane must still pay and commit —
    ///         judging on the scaled figure reverted here and rolled the recall
    ///         back on every retry (refuter pass 2026-09-17).
    function test_CreditPriceBelowPeg_RawLtvGovernsPay() public {
        view_.setDebt(DEBT, 9e17, 0); // creditPrice 0.90
        view_.pushVenue(1, address(venue), RECALL);
        _stage(0, 45e16);

        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "recall committed");
        (,, uint256 repaid,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && !timerOnly, "paid lane, not a revert");
        // The ask is sized on the RAW ratio too (`_recallAsk`), so it is > 0
        // although the scaled LTV (85.5%) reads under B (87%).
        assertGt(repaid, 0, "the raw-LTV ask is non-zero");
        assertLt(repaid, RECALL, "and it is the ask, not the venue balance");
        assertLt(_remaining0(), COLLATERAL, "keeper paid");
    }

    /// @notice OQ-18 INSTANCE. The venue holds the WHOLE debt (950). Before
    ///         2026-10-05 Step 1.5 recalled all 950 (ask = full debt) and the
    ///         keeper was billed on min(sale target ~615, recall). Now the
    ///         recall asks only for the liquidation amount (~87.8) and the
    ///         keeper is billed on that ask; the venue keeps the rest.
    function test_RecallAsksOnlyLiquidationAmount_VenueKeepsRest_FeeOnAsk() public {
        _mintCdt(address(venue), DEBT - RECALL);
        venue.fund(POS_OWNER, DEBT);
        view_.setDebt(DEBT, 1e18, 0);
        view_.pushVenue(1, address(venue), DEBT);
        _stage(0, 80e16); // post-recall: under the line

        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        (,, uint256 repaid,,,,,) = engine.lastLiquidationResult();
        assertApproxEqAbs(repaid, _ask(), 1e6, "recalled the ask");
        assertLt(repaid, DEBT / 10, "not the whole debt");
        assertEq(cdt.balanceOf(address(venue)), DEBT - repaid, "venue keeps the rest of the stake");
        (uint256 callerFee, uint256 protoFee) = _expectedFees();
        assertApproxEqAbs(_remaining0(), COLLATERAL - callerFee - protoFee, 1e6, "fee on the ASK");
        assertApproxEqAbs((DEBT - repaid) * 1e18 / _remaining0(), BORROW_LTV, 1e10, "lands at B after fees");
    }

    /// @notice Owner 2026-10-05: "The Keeper should be paid the total ask
    ///         pre-anything." A venue that holds LESS than the ask (50 of
    ///         ~87.8) can still cure (Step 2 sees 89% <= 90%). The keeper is
    ///         billed on the full ask, not on the 50 delivered.
    /// @dev    N10: the keeper wants the base UP, the borrower wants it DOWN to
    ///         the delivered amount (the pre-ruling 2026-09-17 cap). The exact
    ///         assertion pins the ruling in both directions.
    function test_CureWithLessThanAsk_KeeperStillPaidOnTotalAsk() public {
        venue = new HonestVenue(IERC20(address(cdt)));
        _mintCdt(address(venue), 50e18);
        venue.fund(POS_OWNER, 50e18);
        view_.setDebt(DEBT, 1e18, 0);
        view_.pushVenue(1, address(venue), 50e18);
        _stage(0, 89e16); // cured, just under the line

        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        (,, uint256 repaid,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && !timerOnly, "recall-only lane, settleable");
        assertEq(repaid, 50e18, "delivered 50, less than the ask");
        (uint256 callerFee, uint256 protoFee) = _expectedFees();
        assertGt(callerFee, 50e18 * _ramp() / 1e18, "vacuity: the ask base beats the delivered base");
        assertApproxEqAbs(_remaining0(), COLLATERAL - callerFee - protoFee, 1e6, "keeper paid on the TOTAL ask");
    }

    /// @notice A keeper is NEVER paid on a position that was SOLVENT when they
    ///         called (owner 2026-09-17). Healthy position (50% LTV) with venue
    ///         funds, driven through the (Cdp-only, N12) engine entry. Since
    ///         OQ-18 the ask for a position under B is ZERO, so the healthy
    ///         borrower's venue funds are never even asked for (before, they
    ///         were recalled and the cure lane's revert rolled them back). The
    ///         call then takes the engine's ordinary solvent-side lane, as a
    ///         position with no venue does: zero window reverts; the delayed
    ///         regime arms an unpaid timer (pinned by
    ///         `test_Control_NonZeroWindow_SolventSide_ArmsTimer`).
    ///         `Cdp.liquidate`'s solvency gate stops both before the engine.
    function test_SolventBeforeRecall_NeverPaid_NothingRecalled() public {
        view_.setDebt(500e18, 1e18, 0); // 500 debt vs 1000 collateral ⇒ 50% < 90%
        view_.pushVenue(1, address(venue), RECALL);

        _stage(0, 0);
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        vm.expectRevert(LiquidationEngine.InstantModeNotLiquidatable.selector);
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        _stage(4e16, 0);
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);
        (,,,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && timerOnly, "delayed: timer-only lane, nothing settled");

        assertEq(view_.recallHistoryLength(), 0, "no recall against a healthy position");
        assertEq(cdt.balanceOf(address(venue)), RECALL, "venue funds untouched");
    }

    /// @notice A recall that does NOT cure leaves the position past the line:
    ///         the zero-window position proceeds straight into the cascade
    ///         (Immediate), never the early-exit lane.
    function test_ZeroWindow_RecallDoesNotCure_ProceedsToCascade() public {
        view_.setDebt(1500e18, 1e18, 0);
        view_.pushVenue(1, address(venue), RECALL);
        _stage(0, 95e16); // still 95% > 90% after the recall

        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "recall applied");
        assertFalse(engine.hasArmedTimer(POS_OWNER, 1), "no timer");
        (,,,, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid, "cascade result stashed");
        assertFalse(timerOnly, "NOT the early-exit lane: the cascade ran");
        // CONTROL for the no-stamp assertion above: a real cascade DOES stamp.
        assertEq(engine.lastLiquidationTimestampForAsset(ATOM), block.timestamp, "cascade stamps the Disco clock");
    }

    /// @notice TWO-SIDED (N10) for the SC-5 Disco-stamp rule at
    ///         `LiquidationEngine.sol:1193`,
    ///         `if (!p.recallOnly || _lrFullyLiquidated)`. Until this test the
    ///         SECOND disjunct had no coverage at all: every other case here
    ///         (and both `test/regression/StableRecallCureKeeperPaid.t.sol`
    ///         cases) pins the NEGATIVE — a curing recall that leaves
    ///         collateral behind must NOT stamp — and
    ///         `test_ZeroWindow_RecallDoesNotCure_ProceedsToCascade` pins the
    ///         `!recallOnly` disjunct. Nothing pinned
    ///         `recallOnly AND fullyLiquidated => STAMP`, so deleting
    ///         `|| _lrFullyLiquidated` was a silent, green mutation.
    ///
    ///         WHY THE RULE EXISTS (the engine's own SC-5 note, :1176-1184): a
    ///         recall-only cure puts nothing into the cascade and produces no
    ///         bad debt, so there is nothing for the Disco lockout to make
    ///         depositors absorb — and a borrower could otherwise steer it. But
    ///         a DUST-collateral position that the same lane fully closes DOES
    ///         route its residual as bad debt through Steps 7/8, so it must
    ///         stamp like any other close. Which way does an attacker want this
    ///         to move? A BORROWER wants no stamp (Disco depositors stay liquid
    ///         and exit ahead of the loss they are about to absorb); the
    ///         assertion below is what stops that.
    ///
    ///         LEVER: `residualDustValue` is D14's owner-settable, `uint96`-
    ///         bounded field (`setResidualDustValue`, `:962`). Raised above the
    ///         position's post-fee collateral value it makes
    ///         `_lrFullyLiquidated = _collateralValueTotal(p) <= _residualDustValue`
    ///         (`:1158`) true on the recall-only lane, which is exactly the
    ///         "collateral exhausted" shape without needing a second oracle.
    function test_RecallCures_CollateralExhausted_StampsDiscoClock_AndCloses() public {
        vm.warp(1_700_000_000);

        view_.setDebt(DEBT, 1e18, 0);
        view_.pushVenue(1, address(venue), RECALL);
        _stage(0, 45e16); // zero window; post-recall 45% <= 90% => the recall CURES

        // 2000e18 > the ~948e18 of collateral left after the Step-9 fee, and far
        // inside `type(uint96).max` (~7.9e28), so D14's `ConfigValueAboveCap`
        // does not fire and nothing truncates.
        vm.prank(OWNER);
        engine.setResidualDustValue(2 * COLLATERAL);
        assertEq(engine.residualDustValue(), 2 * COLLATERAL, "precondition: dust threshold raised, not truncated");
        assertEq(engine.lastLiquidationTimestampForAsset(ATOM), 0, "vacuity guard: clock unstamped before the call");

        vm.recordLogs();
        vm.prank(address(view_)); // N12: the engine is Cdp-only; the mock view IS the Cdp stand-in
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        // (1) It really is the RECALL-ONLY lane: the cascade never ran, so the
        //     only debt repaid is the venue recall itself.
        assertEq(view_.recallHistoryLength(), 1, "recall committed");
        (,, uint256 repaid, bool fully, bool valid, bool timerOnly,,) = engine.lastLiquidationResult();
        assertTrue(valid && !timerOnly, "settleable result, not the timer-only lane");
        assertApproxEqAbs(repaid, _ask(), 1e6, "debtRepaid is exactly the recall (the ask): Steps 3-5 were skipped");
        assertFalse(engine.hasArmedTimer(POS_OWNER, 1), "no timer armed on a cured position");

        // (2) ... and it hands the CDP a CLOSE. `fullyLiquidated` is the flag
        //     `Cdp` reads back out of `lastLiquidationResult()` to close the
        //     position; the remaining collateral is below the dust threshold.
        assertTrue(fully, "collateral exhausted => fullyLiquidated handoff to the Cdp");
        assertLe(_remaining0(), 2 * COLLATERAL, "consistency: what is left really is <= the dust threshold");

        // (3) THE RULE UNDER TEST — the second disjunct stamped the per-denom
        //     Disco clock, at this instant, exactly once.
        assertEq(
            engine.lastLiquidationTimestampForAsset(ATOM),
            1_700_000_000,
            "recallOnly + fullyLiquidated MUST stamp the Disco clock (LiquidationEngine.sol:1193)"
        );
        assertEq(_stampLogs(vm.getRecordedLogs()), 1, "AssetLiquidationStamped emitted exactly once");
    }
}
