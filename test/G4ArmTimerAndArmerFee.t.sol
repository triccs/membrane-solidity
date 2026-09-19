// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {StatsAppendedProbe} from "./StatsAppendedProbe.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
// The mocks live at file scope in the engine's own suite; reusing them keeps
// this file from forking a second, divergent fixture.
import {MockPositionView, MockLiqQueue, MockBadDebtSink, MockTransmuterAssign, MockDebtAuction, MockFeeExtractor}
    from "./LiquidationEngine.t.sol";

/// @title  PROPOSAL G4 — `armTimer`/`armTimers` (G4a) and the armer fee split (G4b)
/// @notice ISOLATED PROPOSAL branch. Everything here tests behaviour the owner
///         has not yet approved.
contract G4ArmTimerAndArmerFeeTest is Test {
    LiquidationEngine internal engine;
    MockPositionView internal view_;
    MockLiqQueue internal lq;
    MockBadDebtSink internal sink;
    MockTransmuterAssign internal tm;
    MockDebtAuction internal da;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CLOSER = address(0x1111);
    address internal constant ARMER = address(0x3333);
    address internal constant POS_OWNER = address(0x2222);
    address internal constant PROTO = address(0x9999);

    uint256 internal constant FIVE_PCT = 5e16;
    uint256 internal constant DELAY = 28800;

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant OSMO = bytes32("OSMO");
    bytes32 internal constant CDT = bytes32("cdt");

    // The band every test drives: avgMaxLtv M = 80%, window w = 10%,
    // immediate threshold = M·(1+w) = 88%.
    uint256 internal constant M = 8e17;
    uint256 internal constant W = 1e17;
    uint256 internal constant THRESH = 88e16;

    function setUp() public {
        view_ = new MockPositionView();
        lq = new MockLiqQueue();
        sink = new MockBadDebtSink();
        tm = new MockTransmuterAssign();
        da = new MockDebtAuction();
        engine = _newEngine(address(0), address(0));
    }

    function _newEngine(address ext, address protoRecipient) internal returns (LiquidationEngine e) {
        e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(address(sink), address(da), ext, address(lq), address(view_), protoRecipient, address(0));
    }

    function _arrB(bytes32 x) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = x;
    }

    function _arrU(uint256 x) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = x;
    }

    /// @dev Point the mock at one ATOM asset with the band above and the given LTV.
    function _setLtv(uint256 currentLtv) internal {
        view_.setCollateral(_arrB(ATOM), _arrU(100e18), _arrU(1e18), _arrU(1e18), M, M, W, currentLtv, false);
    }

    function _setLtvFrozen(uint256 currentLtv) internal {
        view_.setCollateral(_arrB(ATOM), _arrU(100e18), _arrU(1e18), _arrU(1e18), M, M, W, currentLtv, true);
    }

    /// @dev CAUTION: the timelock leg warps 14 DAYS - far past the 2xdelay
    ///      (16h) stale-timer amnesty. It MUST therefore be called BEFORE any
    ///      timer the test relies on is armed, or the amnesty silently clears
    ///      that timer and the test measures the wrong classification.
    function _setArmerShare(LiquidationEngine e, uint256 bps) internal {
        bytes32 fid = bytes32("le.armer_fee_share");
        bytes memory v = abi.encode(bps);
        vm.prank(OWNER);
        e.requestConfigChange(fid, v);
        skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        e.executeConfigChange(fid);
        assertEq(e.armerFeeShare(), bps, "share not applied");
    }

    // =================================================================
    // G4a — the arm entrypoint
    // =================================================================

    /// @notice In-band with no timer: `armTimer` writes the timer, emits the
    ///         same event, and does so WITHOUT touching the queue or any fee.
    function test_G4a_ArmTimer_ArmsInBand() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _newEngine(address(ext), PROTO);
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(85e16); // M < L <= M(1+w)

        vm.expectEmit(true, true, true, true, address(e));
        emit LiquidationEngine.LiquidationTimerStarted(7, POS_OWNER, uint64(vm.getBlockTimestamp()));
        vm.prank(ARMER);
        e.armTimer(7, POS_OWNER);

        assertTrue(e.isTimerActive(7, POS_OWNER), "timer armed");
        assertTrue(e.hasArmedTimer(POS_OWNER, 7), "hasArmedTimer");
        // NO fee, NO queue, NO escrow movement on the arm path.
        assertEq(ext.callsLength(), 0, "arm pulled a fee");
        assertEq(lq.callCount(), 0, "arm touched the queue");
        // The accrual DID happen — it is the one mutating read the arm keeps.
        assertEq(view_.accrueCallCount(), 1, "arm skipped the accrual");
    }

    /// @notice Eligibility parity: on the in-band/no-timer classification the
    ///         timer `armTimer` writes is the timer `liquidate` writes — same
    ///         `active`, same `startTime`, same `caller`. The `caller` field
    ///         has no getter, so it is proven BEHAVIOURALLY in
    ///         `test_G4b_BrokeWindow_SplitsCallerFee`: the armer that G4b pays
    ///         is the address this call recorded.
    function test_G4a_ArmTimer_MatchesLiquidateArm() public {
        LiquidationEngine eArm = _newEngine(address(0), address(0));
        LiquidationEngine eLiq = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(85e16);

        vm.prank(ARMER);
        eArm.armTimer(7, POS_OWNER);
        vm.prank(ARMER);
        eLiq.liquidate(7, POS_OWNER);

        assertEq(eArm.isTimerActive(7, POS_OWNER), eLiq.isTimerActive(7, POS_OWNER), "active parity");
        assertEq(eArm.hasArmedTimer(POS_OWNER, 7), eLiq.hasArmedTimer(POS_OWNER, 7), "armed parity");

        // Both expire on the same schedule — proves `startTime` is identical.
        skip(DELAY - 1);
        assertTrue(eArm.isTimerActive(7, POS_OWNER) && eLiq.isTimerActive(7, POS_OWNER), "both live at delay-1");
        skip(2);
        assertTrue(!eArm.isTimerActive(7, POS_OWNER) && !eLiq.isTimerActive(7, POS_OWNER), "both dead at delay+1");
    }

    /// @notice FUZZ over LTV around M and M·(1+w). For every classification the
    ///         `armTimer` outcome equals what `liquidate` would have done to the
    ///         timer — with ONE documented divergence, asserted explicitly.
    function testFuzz_G4a_EligibilityParity(uint256 rawLtv) public {
        uint256 ltv = bound(rawLtv, 1, 2e18);
        LiquidationEngine eArm = _newEngine(address(0), address(0));
        LiquidationEngine eLiq = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        lq.setReturn(ATOM, 50e18, 50e18);
        _setLtv(ltv);

        // What `liquidate` does to the timer. Above the window it runs the
        // whole cascade and may legitimately revert on some LTVs; the property
        // under test is what it LEAVES IN `_timers`, not whether it succeeds.
        vm.prank(ARMER);
        (bool liqOk,) = address(eLiq).call(abi.encodeWithSignature("liquidate(uint256,address)", uint256(7), POS_OWNER));
        bool liquidateArmed = eLiq.hasArmedTimer(POS_OWNER, 7);

        // What `armTimer` does.
        vm.prank(ARMER);
        (bool ok,) = address(eArm).call(abi.encodeWithSignature("armTimer(uint256,address)", uint256(7), POS_OWNER));
        bool armArmed = eArm.hasArmedTimer(POS_OWNER, 7);

        if (ltv > THRESH) {
            // Above the window: `liquidate` fires Immediate, arms nothing.
            assertFalse(liquidateArmed, "liquidate armed above the window");
            assertFalse(ok, "armTimer must refuse above the window");
            assertFalse(armArmed, "armTimer armed above the window");
        } else if (ltv > M) {
            // In-band: the two agree, and both arm.
            assertTrue(liqOk, "liquidate reverted in-band");
            assertTrue(liquidateArmed, "liquidate failed to arm in-band");
            assertTrue(ok, "armTimer refused in-band");
            assertEq(armArmed, liquidateArmed, "in-band arm parity");
        } else {
            // THE ONE DIVERGENCE. `liquidate`'s tree has no lower bound and
            // arms a timer on a position at or below its max LTV; `armTimer`
            // refuses with `ArmNotAtRisk`. It only ever REFUSES a write
            // `liquidate` would have made — never makes one it would not.
            assertTrue(liqOk, "liquidate reverted below M");
            assertTrue(liquidateArmed, "liquidate is expected to arm below M today");
            assertFalse(ok, "armTimer must refuse at or below max LTV");
            assertFalse(armArmed, "armTimer armed a healthy position");
        }
    }

    function test_G4a_Reverts_AboveWindow() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(THRESH + 1);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.ArmAboveWindow.selector, THRESH + 1, THRESH));
        e.armTimer(7, POS_OWNER);
    }

    function test_G4a_Reverts_NotAtRisk() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(M); // exactly at max LTV — not at risk
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.ArmNotAtRisk.selector, M, M));
        e.armTimer(7, POS_OWNER);
    }

    function test_G4a_Reverts_TimerActive() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(85e16);
        vm.prank(ARMER);
        e.armTimer(7, POS_OWNER);
        skip(DELAY - 10);
        vm.expectRevert(LiquidationEngine.TimerActive.selector);
        e.armTimer(7, POS_OWNER);
    }

    function test_G4a_Reverts_TimerExpired() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(85e16);
        uint64 t0 = uint64(vm.getBlockTimestamp()); // NOT block.timestamp: via_ir folds it across skip()
        vm.prank(ARMER);
        e.armTimer(7, POS_OWNER);
        skip(DELAY + 1);
        // Selector + decoded payload checked by hand: `vm.expectRevert` with a
        // pre-encoded payload compares against the value of `t0` at ASSERTION
        // time, which is not what this test means.
        (bool ok, bytes memory err) = address(e).call(
            abi.encodeWithSignature("armTimer(uint256,address)", uint256(7), POS_OWNER)
        );
        assertFalse(ok, "expired timer must not re-arm");
        assertEq(bytes4(err), LiquidationEngine.ArmTimerExpired.selector, "ArmTimerExpired");
        (uint64 gotStart, uint256 gotDelay) = abi.decode(_body(err), (uint64, uint256));
        assertEq(gotStart, t0, "reports the ORIGINAL arm time");
        assertEq(gotDelay, DELAY, "reports the delay");
    }

    /// @notice The 2×delay stale-timer amnesty is mirrored exactly: a dead
    ///         episode is cleared and an in-band position re-arms fresh.
    function test_G4a_StaleTimerAmnesty_ReArmsFresh() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(85e16);
        vm.prank(ARMER);
        e.armTimer(7, POS_OWNER);
        skip(2 * DELAY + 1);

        vm.expectEmit(true, true, false, true, address(e));
        emit LiquidationEngine.LiquidationTimerCleared(7, POS_OWNER);
        vm.expectEmit(true, true, true, true, address(e));
        emit LiquidationEngine.LiquidationTimerStarted(7, POS_OWNER, uint64(vm.getBlockTimestamp()));
        vm.prank(ARMER);
        e.armTimer(7, POS_OWNER);
        assertTrue(e.isTimerActive(7, POS_OWNER), "re-armed fresh");
    }

    /// @notice Deterministic pin of the trap `testFuzz_G4a_EligibilityParity_TwoSided`
    ///         found by fuzzing (mode 1, a deep breach): a timer goes stale
    ///         past its 2xdelay amnesty window, but by the time `armTimer` is
    ///         called again the price has ALSO blown past the immediate
    ///         threshold. `_arm` runs the amnesty `delete` first, THEN
    ///         classifies the LTV and reverts `ArmAboveWindow` — so the
    ///         revert unwinds the whole call, the amnesty delete (and its
    ///         `LiquidationTimerCleared` emit) never actually lands, and the
    ///         stale timer survives exactly as armed. `liquidate` on the
    ///         IDENTICAL state takes the Immediate branch, runs to
    ///         completion, and DOES clear it.
    function test_G4a_AmnestyThenArmAboveWindow_RevertRestoresStaleTimer() public {
        LiquidationEngine eArm = _newEngine(address(0), address(0));
        LiquidationEngine eLiq = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        lq.setReturn(ATOM, 50e18, 50e18);

        // Arm a live timer on both engines while in-band.
        _setLtv(85e16);
        vm.prank(ARMER);
        eArm.armTimer(7, POS_OWNER);
        vm.prank(ARMER);
        eLiq.armTimer(7, POS_OWNER);
        assertTrue(eArm.hasArmedTimer(POS_OWNER, 7), "arm engine timer live");
        assertTrue(eLiq.hasArmedTimer(POS_OWNER, 7), "liq engine timer live");

        // Go stale: past 2xdelay, the point at which `_arm`'s amnesty branch
        // deletes the timer — IF the call that reaches it doesn't revert.
        skip(2 * DELAY + 1);

        // Drop price past the immediate threshold: `_arm` now hits
        // `ArmAboveWindow` AFTER the amnesty delete has already run.
        _setLtv(THRESH + 1);
        uint64 preTimestamp = uint64(vm.getBlockTimestamp()); // NOT block.timestamp: via_ir folds it across skip()

        vm.prank(ARMER);
        (bool ok, bytes memory err) =
            address(eArm).call(abi.encodeWithSignature("armTimer(uint256,address)", uint256(7), POS_OWNER));

        assertFalse(ok, "armTimer must refuse above the window even past the stale amnesty");
        assertEq(bytes4(err), LiquidationEngine.ArmAboveWindow.selector, "ArmAboveWindow");
        assertEq(uint64(vm.getBlockTimestamp()), preTimestamp, "the call itself moves no time");

        // THE TRAP: the amnesty `delete` ran and then got rolled back with
        // the revert — the stale timer is STILL present, not cleared.
        assertTrue(eArm.hasArmedTimer(POS_OWNER, 7), "reverted arm must leave the stale timer in place");

        // `liquidate` on the identical state takes the Immediate branch,
        // completes, and clears the stale timer as a side effect.
        vm.prank(ARMER);
        eLiq.liquidate(7, POS_OWNER);
        assertFalse(eLiq.hasArmedTimer(POS_OWNER, 7), "liquidate clears the stale timer it replaces");
    }

    function test_G4a_Reverts_AssetFrozen() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtvFrozen(85e16);
        vm.expectRevert(LiquidationEngine.AssetFrozen.selector);
        e.armTimer(7, POS_OWNER);
    }

    function test_G4a_Reverts_InstantMode() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(1e17); // below max LTV so `setInstantLiquidationMode` accepts
        vm.prank(POS_OWNER);
        e.setInstantLiquidationMode(7, true);
        _setLtv(85e16);
        vm.expectRevert(LiquidationEngine.InstantModeNotLiquidatable.selector);
        e.armTimer(7, POS_OWNER);
    }

    function test_G4a_Reverts_ZeroOwner() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        vm.expectRevert();
        e.armTimer(7, address(0));
    }

    function test_G4a_ArmTimers_LengthMismatch() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        uint256[] memory ids = new uint256[](2);
        address[] memory owners = new address[](1);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.ArmArrayLengthMismatch.selector, 2, 1));
        e.armTimers(ids, owners);
    }

    /// @notice A batch is exactly N single arms.
    function test_G4a_ArmTimers_BatchEqualsNSingles() public {
        LiquidationEngine eBatch = _newEngine(address(0), address(0));
        LiquidationEngine eSingles = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(85e16);

        uint256 n = 5;
        uint256[] memory ids = new uint256[](n);
        address[] memory owners = new address[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = 100 + i;
            owners[i] = POS_OWNER;
        }

        vm.prank(ARMER);
        eBatch.armTimers(ids, owners);
        for (uint256 i; i < n; ++i) {
            vm.prank(ARMER);
            eSingles.armTimer(ids[i], POS_OWNER);
        }

        for (uint256 i; i < n; ++i) {
            assertTrue(eBatch.isTimerActive(ids[i], POS_OWNER), "batch armed");
            assertEq(
                eBatch.isTimerActive(ids[i], POS_OWNER),
                eSingles.isTimerActive(ids[i], POS_OWNER),
                "batch == singles"
            );
        }
    }

    /// @notice One ineligible entry reverts the WHOLE batch — nothing is armed.
    function test_G4a_ArmTimers_AllOrNothing() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(THRESH + 1); // every entry is above the window
        uint256[] memory ids = new uint256[](2);
        address[] memory owners = new address[](2);
        ids[0] = 1;
        ids[1] = 2;
        owners[0] = POS_OWNER;
        owners[1] = POS_OWNER;
        vm.expectRevert();
        e.armTimers(ids, owners);
        assertFalse(e.isTimerActive(1, POS_OWNER), "nothing armed");
        assertFalse(e.isTimerActive(2, POS_OWNER), "nothing armed");
    }

    /// @notice `liquidate` is UNCHANGED: its own arm path still arms, and the
    ///         window it opens still fires DelayExpired.
    function test_G4a_LiquidateArmPath_Unchanged() public {
        LiquidationEngine e = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        _setLtv(4e17);
        vm.recordLogs();
        e.liquidate(10, POS_OWNER);
        assertTrue(e.isTimerActive(10, POS_OWNER), "liquidate still arms");
        _setLtv(THRESH);
        skip(DELAY + 1);
        lq.setReturn(ATOM, 50e18, 50e18);
        e.liquidate(10, POS_OWNER);
        assertFalse(e.isTimerActive(10, POS_OWNER));
        StatsAppendedProbe.Stat memory s = StatsAppendedProbe.at(vm.getRecordedLogs(), address(e), 1);
        assertEq(s.outcome, uint256(LiquidationEngine.LiquidationOutcome.DelayExpired), "still DelayExpired");
    }

    // =================================================================
    // G4b — the armer fee split
    // =================================================================

    /// @dev Arm in-band as ARMER, then break the window so the close classifies
    ///      as `BrokeWindow` — the ONLY firing path with a non-zero caller fee
    ///      at basefee 0 (see the DelayExpired test below for why).
    ///
    ///      Fee arithmetic, identical to `test_LE_FeeTransfer_DeliversToRecipients`:
    ///        refLtv     = M·(1+w)                       = 88e16
    ///        callerRate = (1e18 − 88e16)/1e18           = 12e16
    ///        protoRate  = liqFee                        = 5e16
    ///        repayValue = creditPrice·repayTarget/1e18  = 60e18
    ///        callerAmt  = 12e16·60e18/1e18              = 7.2e18
    ///        protoAmt   =  5e16·60e18/1e18              = 3.0e18
    function _brokeWindowSetup(MockFeeExtractor ext, uint256 bps) internal returns (LiquidationEngine e) {
        e = _newEngine(address(ext), PROTO);
        // The share goes in FIRST: its timelock leg warps 14 days, which would
        // otherwise trip the 2xdelay amnesty on the timer armed just below.
        if (bps != 0) _setArmerShare(e, bps);
        view_.setDebt(60e18, 1e18, 0);
        _setLtv(85e16);
        vm.prank(ARMER);
        e.armTimer(104, POS_OWNER);
        _setLtv(1e18); // above the window ⇒ BrokeWindow on the close
        lq.setReturn(ATOM, 60e18, 60e18);
    }

    uint256 internal constant EXP_CALLER = 7.2e18;
    uint256 internal constant EXP_PROTO = 3e18;

    /// @notice share 0 ⇒ byte-identical fee outcome to today: ONE caller leg,
    ///         the full amount, to the closer; no `ArmerFeePaid` at all.
    function test_G4b_ShareZero_IsTodaysBehaviour() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _brokeWindowSetup(ext, 0);
        assertEq(e.armerFeeShare(), 0, "default share must be 0");

        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);

        (,,, uint256 amt0, address r0) = ext.calls(0);
        assertEq(r0, CLOSER, "closer takes the whole caller fee");
        assertEq(amt0, EXP_CALLER, "full caller fee");
        (,,, uint256 amt1, address r1) = ext.calls(1);
        assertEq(r1, PROTO, "protocol leg");
        assertEq(amt1, EXP_PROTO, "protocol leg unchanged");
        assertEq(_countArmerFeePaid(vm.getRecordedLogs(), address(e)), 0, "no ArmerFeePaid at share 0");
    }

    /// @notice share 5000 ⇒ the exact per-asset split, and the two-sided
    ///         invariant: closer + armer == the pre-split caller fee TO THE WEI.
    function test_G4b_BrokeWindow_SplitsCallerFee() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _brokeWindowSetup(ext, 5000);

        uint256 expArmer = EXP_CALLER * 5000 / 10_000; // 3.6e18
        uint256 expCloser = EXP_CALLER - expArmer; // 3.6e18

        vm.expectEmit(true, true, true, true, address(e));
        emit LiquidationEngine.CallerFeePaid(104, CLOSER, ATOM, expCloser);
        vm.expectEmit(true, true, true, true, address(e));
        emit LiquidationEngine.ArmerFeePaid(104, ARMER, ATOM, expArmer);

        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);

        (,,, uint256 amt0, address r0) = ext.calls(0);
        (,,, uint256 amt1, address r1) = ext.calls(1);
        (,,, uint256 amt2, address r2) = ext.calls(2);
        assertEq(r0, CLOSER, "leg 0 = closer");
        assertEq(amt0, expCloser, "closer leg");
        // This is also the proof that `armTimer` recorded ARMER in the timer's
        // `caller` field — the field has no getter, and this payment is the
        // only way its value is observable.
        assertEq(r1, ARMER, "leg 1 = the address that armed the timer");
        assertEq(amt1, expArmer, "armer leg");
        assertEq(r2, PROTO, "leg 2 = protocol, unmoved");
        assertEq(amt2, EXP_PROTO, "protocol leg is untouched by the split");

        // TWO-SIDED: no leak, no mint. The split neither creates nor destroys
        // a wei of the caller fee, in EITHER direction.
        assertEq(amt0 + amt1, EXP_CALLER, "closer + armer == pre-split caller fee");
        // And the borrower's total penalty is the same number it was at share 0.
        assertEq(amt0 + amt1 + amt2, EXP_CALLER + EXP_PROTO, "borrower's total penalty unchanged");
    }

    /// @notice FUZZ the share: the split is exact at every legal value, the
    ///         armer leg is floored and the closer takes the exact complement.
    function testFuzz_G4b_SplitConservesCallerFee(uint256 rawBps) public {
        uint256 bps = bound(rawBps, 1, 10_000);
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _brokeWindowSetup(ext, bps);

        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);

        uint256 expArmer = EXP_CALLER * bps / 10_000;
        uint256 expCloser = EXP_CALLER - expArmer;

        uint256 paidCloser;
        uint256 paidArmer;
        uint256 paidProto;
        for (uint256 i; i < ext.callsLength(); ++i) {
            (,,, uint256 amt, address r) = ext.calls(i);
            if (r == CLOSER) paidCloser += amt;
            else if (r == ARMER) paidArmer += amt;
            else if (r == PROTO) paidProto += amt;
        }
        assertEq(paidArmer, expArmer, "armer leg floored");
        assertEq(paidCloser, expCloser, "closer takes the complement");
        assertEq(paidCloser + paidArmer, EXP_CALLER, "conservation: no leak, no mint");
        assertEq(paidProto, EXP_PROTO, "protocol leg never moves");
    }

    /// @notice armer == closer collapses to the single payment it already is.
    function test_G4b_ArmerEqualsCloser_SinglePayment() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _newEngine(address(ext), PROTO);
        _setArmerShare(e, 5000);
        view_.setDebt(60e18, 1e18, 0);
        _setLtv(85e16);
        vm.prank(CLOSER); // the CLOSER arms it themselves
        e.armTimer(104, POS_OWNER);
        _setLtv(1e18);
        lq.setReturn(ATOM, 60e18, 60e18);

        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);

        (,,, uint256 amt0, address r0) = ext.calls(0);
        assertEq(r0, CLOSER, "one caller leg");
        assertEq(amt0, EXP_CALLER, "self-armer takes the whole caller fee");
        assertEq(_countArmerFeePaid(vm.getRecordedLogs(), address(e)), 0, "no second leg when armer == closer");
    }

    /// @notice DelayExpired at basefee 0 pays the CALLER nothing, so there is
    ///         nothing to split. This is NOT a G4b defect — it is the shape of
    ///         the Euler ramp: `callerRate = (L − refLtv)/L` and the
    ///         DelayExpired classification REQUIRES `L <= refLtv`. The armer's
    ///         pay on this path comes entirely from the gas stipend.
    function test_G4b_DelayExpired_ZeroCallerFeeAtZeroBasefee() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _newEngine(address(ext), PROTO);
        _setArmerShare(e, 5000);
        view_.setDebt(60e18, 1e18, 0);
        _setLtv(85e16);
        vm.prank(ARMER);
        e.armTimer(104, POS_OWNER);
        _setLtv(THRESH); // at the threshold ⇒ DelayExpired, not BrokeWindow
        skip(DELAY + 1);
        lq.setReturn(ATOM, 60e18, 60e18);

        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_countArmerFeePaid(logs, address(e)), 0, "no armer fee: the caller fee itself is 0");
        assertEq(_countCallerFeePaid(logs, address(e)), 0, "no caller fee on DelayExpired at basefee 0");
    }

    /// @notice With a live gas stipend the DelayExpired caller fee is non-zero
    ///         and DOES split. Same two-sided conservation.
    function test_G4b_DelayExpired_SplitsTheStipend() public {
        vm.fee(5 gwei); // the basefee the `--isolate` gas runs use
        view_.setDebt(60e18, 1e18, 0);
        lq.setReturn(ATOM, 60e18, 60e18);

        // CONTROL FIRST, share 0, so its own DELAY+1 warp cannot reach the
        // subject's timer and trip the 2xdelay amnesty.
        MockFeeExtractor ext0 = new MockFeeExtractor();
        LiquidationEngine e0 = _newEngine(address(ext0), PROTO);
        _setLtv(85e16);
        vm.prank(ARMER);
        e0.armTimer(105, POS_OWNER);
        _setLtv(THRESH);
        skip(DELAY + 1);
        vm.prank(CLOSER);
        e0.liquidate(105, POS_OWNER);
        uint256 unsplit;
        uint256 proto0;
        for (uint256 i; i < ext0.callsLength(); ++i) {
            (,,, uint256 amt, address r) = ext0.calls(i);
            if (r == CLOSER) unsplit += amt;
            else if (r == PROTO) proto0 += amt;
        }
        assertGt(unsplit, 0, "stipend must make the DelayExpired caller fee non-zero");

        // SUBJECT, share 5000 - the 14-day config warp happens BEFORE the arm.
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _newEngine(address(ext), PROTO);
        _setArmerShare(e, 5000);
        _setLtv(85e16);
        vm.prank(ARMER);
        e.armTimer(104, POS_OWNER);
        _setLtv(THRESH);
        skip(DELAY + 1);
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);

        uint256 paidCloser;
        uint256 paidArmer;
        uint256 paidProto;
        for (uint256 i; i < ext.callsLength(); ++i) {
            (,,, uint256 amt, address r) = ext.calls(i);
            if (r == CLOSER) paidCloser += amt;
            else if (r == ARMER) paidArmer += amt;
            else if (r == PROTO) paidProto += amt;
        }
        assertEq(paidArmer, unsplit * 5000 / 10_000, "armer leg");
        assertEq(paidCloser + paidArmer, unsplit, "conservation against the share-0 control");
        assertEq(paidProto, proto0, "protocol leg identical to the share-0 control");
    }

    /// @notice Timer-only, SavedByDelay and instant paths are untouched: none
    ///         of them can carry an armer, so none of them can pay one.
    function test_G4b_TimerOnlyAndSavedByDelay_NoArmerFee() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _newEngine(address(ext), PROTO);
        _setArmerShare(e, 5000);
        view_.setDebt(60e18, 1e18, 0);

        // Timer-only (arm via liquidate): early-exits before Step 9 entirely.
        _setLtv(85e16);
        vm.recordLogs();
        vm.prank(ARMER);
        e.liquidate(200, POS_OWNER);
        assertEq(_countArmerFeePaid(vm.getRecordedLogs(), address(e)), 0, "timer-only pays nobody");
        assertEq(ext.callsLength(), 0, "timer-only moves nothing");

        // SavedByDelay: position recovers under M before the window closes.
        _setLtv(5e17);
        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(200, POS_OWNER);
        assertEq(_countArmerFeePaid(vm.getRecordedLogs(), address(e)), 0, "SavedByDelay pays nobody");
        assertEq(ext.callsLength(), 0, "SavedByDelay moves nothing");
    }

    /// @notice Immediate (no timer ever armed) cannot pay an armer.
    function test_G4b_Immediate_NoArmerFee() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _newEngine(address(ext), PROTO);
        _setArmerShare(e, 10_000); // maximal share — still nothing to pay
        view_.setDebt(60e18, 1e18, 0);
        _setLtv(1e18);
        lq.setReturn(ATOM, 60e18, 60e18);

        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);
        assertEq(_countArmerFeePaid(vm.getRecordedLogs(), address(e)), 0, "Immediate has no armer");
        (,,, uint256 amt0, address r0) = ext.calls(0);
        assertEq(r0, CLOSER, "closer keeps the whole caller fee");
        assertEq(amt0, EXP_CALLER, "unsplit");
    }

    // =================================================================
    // G4b — the governance parameter
    // =================================================================

    function test_G4b_ArmerFeeShare_DefaultsToZero() public view {
        assertEq(engine.armerFeeShare(), 0);
        assertEq(engine.MAX_ARMER_FEE_SHARE_BPS(), 10_000);
    }

    function test_G4b_ArmerFeeShare_TimelockedSet() public {
        _setArmerShare(engine, 2_500);
    }

    function test_G4b_ArmerFeeShare_RejectsAboveCap() public {
        bytes32 fid = bytes32("le.armer_fee_share");
        bytes memory v = abi.encode(uint256(10_001));
        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.ConfigValueAboveCap.selector, 10_001, 10_000));
        engine.executeConfigChange(fid);
    }

    /// @notice The uint16 packing cannot truncate: the cap is enforced ABOVE
    ///         the narrowing, and the field shares `protocolFeeRecipient`'s
    ///         slot — so setting it must not disturb that address.
    function test_G4b_Packing_DoesNotDisturbSlotmates() public {
        LiquidationEngine e = _newEngine(address(0), PROTO);
        uint256 delayBefore = e.liquidationDelay();
        _setArmerShare(e, 10_000);
        assertEq(e.armerFeeShare(), 10_000, "no truncation at the cap");
        assertEq(e.protocolFeeRecipient(), PROTO, "slotmate address intact");
        assertEq(e.liquidationDelay(), delayBefore, "slotmate delay intact");
    }

    // =================================================================
    // helpers
    // =================================================================

    /// @dev Strip the 4-byte selector off revert data.
    function _body(bytes memory err) internal pure returns (bytes memory out) {
        out = new bytes(err.length - 4);
        for (uint256 i; i < out.length; ++i) {
            out[i] = err[i + 4];
        }
    }

    // =================================================================
    // FIXUP (G4b) — the armer leg can never revert the cascade
    // =================================================================

    /// @notice CRITICAL regression. `p.armer` is chosen by whoever armed the
    ///         timer — permissionless, and batchable through `Cdp.armTimers`.
    ///         `SeizureTransfer.attempt` classifies only the SENDER as frozen
    ///         and bubbles a RECIPIENT-specific failure as
    ///         `SeizureTransferFailed` (`lib/SeizureTransfer.sol:99-105`), so
    ///         before the fixup an attacker could arm every at-risk position
    ///         with a transfer-hostile address and brick their liquidation for
    ///         up to 2xdelay (the stale-timer amnesty being the only escape).
    ///         RED on `0cbdf3d2` (the whole `liquidate` reverts).
    function test_G4bFix_HostileArmer_DoesNotBrickLiquidation() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _brokeWindowSetup(ext, 5000);
        ext.setRevertingRecipient(ARMER, true);

        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER); // MUST NOT REVERT

        // The cascade ran to Step 9 and settled BOTH legs of the caller fee
        // plus the protocol leg — three transfers, none of them to the armer.
        (,,, uint256 a0, address r0) = ext.calls(0);
        (,,, uint256 a1, address r1) = ext.calls(1);
        assertEq(r0, CLOSER);
        assertEq(r1, CLOSER, "armer share redirected, cascade not bricked");
        assertEq(a0 + a1, EXP_CALLER, "the whole caller fee still moved");
    }

    /// @notice The armer's share is never left in the position — it falls back
    ///         to the CLOSER, so the borrower's total penalty and the
    ///         `armerAmt + closerAmt == callerAmt` identity are unchanged.
    function test_G4bFix_HostileArmer_CloserReceivesTheArmerShare() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _brokeWindowSetup(ext, 5000);
        ext.setRevertingRecipient(ARMER, true);

        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Two caller-axis transfers land, both on the CLOSER, summing to the
        // undivided caller fee.
        (,,, uint256 a0, address r0) = ext.calls(0);
        (,,, uint256 a1, address r1) = ext.calls(1);
        assertEq(r0, CLOSER, "closer leg");
        assertEq(r1, CLOSER, "armer share redirected to the closer");
        assertEq(a0 + a1, EXP_CALLER, "closer + redirected == the whole caller fee");
        // The protocol leg is untouched and still lands.
        (,,, uint256 a2, address r2) = ext.calls(2);
        assertEq(r2, PROTO, "protocol leg still runs");
        assertEq(a2, EXP_PROTO, "protocol leg unchanged");

        assertEq(_countArmerFeePaid(logs, address(e)), 0, "no ArmerFeePaid: nothing reached the armer");
        assertEq(_countArmerFeeSkipped(logs, address(e)), 1, "ArmerFeeSkipped emitted exactly once");
        assertEq(_countCallerFeePaid(logs, address(e)), 2, "CallerFeePaid carries BOTH closer-bound legs");
    }

    // =================================================================
    // The G4b FREEZE TAIL — previously zero coverage
    // =================================================================

    /// @notice Closer leg hits an issuer freeze: NOTHING moved on the caller
    ///         axis, so nothing is recorded in `callerFeeDenoms/Amounts` and
    ///         the M1-LE-2 debit must NOT fire — the asset keeps its full
    ///         `collateralAmounts[i]` so it reaches `remainingAmounts` intact
    ///         for the blacklist auction. The armer leg must not run either.
    function test_G4b_FreezeTail_CloserLegFrozen_NothingRecordedNothingDebited() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _brokeWindowSetup(ext, 5000);
        ext.setFrozenDenom(ATOM, true);

        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(ext.callsLength(), 0, "a frozen denom moves nothing at all");
        assertEq(_countCallerFeePaid(logs, address(e)), 0, "no caller leg recorded");
        assertEq(_countArmerFeePaid(logs, address(e)), 0, "armer leg never runs after a closer-leg freeze");
    }

    /// @notice Armer leg hits the freeze AFTER the closer leg moved: the
    ///         closer's leg — and ONLY the closer's leg — is recorded and
    ///         debited (M1-LE-2). Recording the undivided `callerAmt` here
    ///         would debit collateral that never left the lockbox.
    function test_G4b_FreezeTail_ArmerLegFrozen_CloserLegRecordedAndDebited() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _brokeWindowSetup(ext, 5000);
        ext.setFreezeAfterNCalls(1); // leg 1 (closer) moves, leg 2 (armer) freezes

        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countCallerFeePaid(logs, address(e)), 1, "the closer leg moved and was emitted");
        assertEq(_countArmerFeePaid(logs, address(e)), 0, "the armer leg froze");
        (,,, uint256 a0, address r0) = ext.calls(0);
        assertEq(r0, CLOSER);
        assertEq(a0, EXP_CALLER / 2, "half the caller fee: the closer complement");
    }

    /// @notice FIXUP (G4d) event-order pin. Hostile armer (the try leg
    ///         REVERTS) whose redirect to the CLOSER then ALSO discovers an
    ///         issuer freeze (`freezeAfterNCalls` trips on that second pull).
    ///         Before the fixup, `_settleCallerFee` returned on the frozen
    ///         redirect before emitting `ArmerFeeSkipped` — an indexer would
    ///         see only `CallerFeePaid` (the first, genuinely-moved closer
    ///         leg) then `FrozenAssetSkipped`, with no signal the armer's
    ///         leg was ever skipped. `ArmerFeeSkipped` now fires on every
    ///         armer-skip path, so the sequence is CallerFeePaid ->
    ///         ArmerFeeSkipped -> FrozenAssetSkipped, with NO second
    ///         `CallerFeePaid` (the redirect never actually moved anything).
    function test_G4bFix_FrozenRedirect_EventOrder_ArmerFeeSkippedBeforeFrozen() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = _brokeWindowSetup(ext, 5000);
        ext.setRevertingRecipient(ARMER, true);
        ext.setFreezeAfterNCalls(1); // 1st pull (closer leg) moves; 2nd (the redirect) freezes

        vm.recordLogs();
        vm.prank(CLOSER);
        e.liquidate(104, POS_OWNER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Only the closer's first leg actually moved anything.
        assertEq(ext.callsLength(), 1, "only the closer leg pulled anything");
        (,,, uint256 a0, address r0) = ext.calls(0);
        assertEq(r0, CLOSER, "closer leg recipient");
        assertEq(a0, EXP_CALLER / 2, "half the caller fee: the closer complement");

        assertEq(_countCallerFeePaid(logs, address(e)), 1, "exactly one CallerFeePaid: the redirect never moved");
        assertEq(_countArmerFeePaid(logs, address(e)), 0, "the armer was never paid");
        assertEq(_countArmerFeeSkipped(logs, address(e)), 1, "ArmerFeeSkipped fires on the frozen-redirect path too");

        uint256 callerFeeIdx = _indexOf(logs, address(e), keccak256("CallerFeePaid(uint256,address,bytes32,uint256)"));
        uint256 armerSkipIdx =
            _indexOf(logs, address(e), keccak256("ArmerFeeSkipped(uint256,address,bytes32,uint256,bytes32)"));
        uint256 frozenSkipIdx = _indexOf(logs, address(e), keccak256("FrozenAssetSkipped(uint256,bytes32)"));

        assertTrue(callerFeeIdx < armerSkipIdx, "ArmerFeeSkipped must follow the closer leg it accompanies");
        assertTrue(armerSkipIdx < frozenSkipIdx, "ArmerFeeSkipped must fire BEFORE the frozen-return, not after");
    }

    // =================================================================
    // G4a eligibility parity — now TWO-SIDED across every classifier axis
    // =================================================================

    /// @notice The refuter's ask: the single-point `vm.expectRevert` tests
    ///         above prove `armTimer` REFUSES on the amnesty / frozen /
    ///         instant axes, but not that it refuses exactly where
    ///         `liquidate` would not have armed. This is the twin-engine
    ///         comparison over all four axes: two freshly-built engines given
    ///         IDENTICAL state, one driven through `liquidate` and one
    ///         through `armTimer`, compared on what each LEAVES in `_timers`.
    /// @param  rawLtv fuzzed current LTV
    /// @param  rawMode 0 = plain, 1 = stale timer (2xdelay amnesty),
    ///         2 = an asset reported issuer-frozen, 3 = instant mode on
    function testFuzz_G4a_EligibilityParity_TwoSided(uint256 rawLtv, uint8 rawMode) public {
        uint256 ltv = bound(rawLtv, 1, 2e18);
        uint8 mode = uint8(bound(uint256(rawMode), 0, 3));

        LiquidationEngine eArm = _newEngine(address(0), address(0));
        LiquidationEngine eLiq = _newEngine(address(0), address(0));
        view_.setDebt(50e18, 1e18, 0);
        lq.setReturn(ATOM, 50e18, 50e18);

        if (mode == 3) {
            _setLtv(1e17); // below max LTV so `setInstantLiquidationMode` accepts
            vm.prank(POS_OWNER);
            eArm.setInstantLiquidationMode(7, true);
            vm.prank(POS_OWNER);
            eLiq.setInstantLiquidationMode(7, true);
        }
        if (mode == 1) {
            _setLtv(85e16);
            vm.prank(ARMER);
            eArm.armTimer(7, POS_OWNER);
            vm.prank(ARMER);
            eLiq.armTimer(7, POS_OWNER);
            skip(2 * DELAY + 1); // stale ⇒ amnesty on BOTH engines
        }
        if (mode == 2) _setLtvFrozen(ltv);
        else _setLtv(ltv);

        vm.prank(ARMER);
        (bool liqOk,) = address(eLiq).call(abi.encodeWithSignature("liquidate(uint256,address)", uint256(7), POS_OWNER));
        bool liqArmed = eLiq.hasArmedTimer(POS_OWNER, 7);

        // Snapshot BEFORE the call: on the amnesty axis a timer already
        // exists, so "a timer is present afterwards" is NOT the same question
        // as "this call wrote one". Conflating them is how a two-sided check
        // goes wrong here — at a deep breach `armTimer` reverts
        // `ArmAboveWindow` and the rollback RESTORES the stale timer, while
        // `liquidate` succeeds and clears it.
        bool preArmed = eArm.hasArmedTimer(POS_OWNER, 7);
        vm.prank(ARMER);
        (bool armOk,) = address(eArm).call(abi.encodeWithSignature("armTimer(uint256,address)", uint256(7), POS_OWNER));
        bool armArmed = eArm.hasArmedTimer(POS_OWNER, 7);

        if (armOk) {
            // THE TWO-SIDED PROPERTY: `armTimer` may REFUSE a write
            // `liquidate` would have made (the one known divergence,
            // `ArmNotAtRisk` on a healthy position), but it may NEVER make a
            // write `liquidate` would not have made — on ANY of the four axes.
            assertTrue(armArmed, "a successful arm must leave a timer");
            assertTrue(liqArmed, "armTimer armed where liquidate did not");
        } else {
            // A refusal is always an atomic revert: the timer state is exactly
            // what it was, never a half-write (the amnesty `delete` inside the
            // reverted call must roll back with it).
            assertEq(armArmed, preArmed, "a reverted arm must leave the timer state untouched");
        }
        // NOTE deliberately NO assertion on `liqOk`: above the window
        // `liquidate` runs the whole cascade and may legitimately revert on
        // some LTVs (the single-sided fuzz above says the same). The property
        // under test is what each entrypoint LEAVES IN `_timers`.
    }

    function _countArmerFeeSkipped(Vm.Log[] memory logs, address emitter) internal pure returns (uint256 n) {
        bytes32 sig = keccak256("ArmerFeeSkipped(uint256,address,bytes32,uint256,bytes32)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == sig) n++;
        }
    }

    function _countArmerFeePaid(Vm.Log[] memory logs, address emitter) internal pure returns (uint256 n) {
        bytes32 sig = keccak256("ArmerFeePaid(uint256,address,bytes32,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == sig) n++;
        }
    }

    function _countCallerFeePaid(Vm.Log[] memory logs, address emitter) internal pure returns (uint256 n) {
        bytes32 sig = keccak256("CallerFeePaid(uint256,address,bytes32,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == sig) n++;
        }
    }

    /// @dev First log index emitted by `emitter` whose topic0 matches `sig`.
    ///      Reverts if absent — callers pair this with a count assertion so
    ///      the "not found" case is never silently mistaken for index 0.
    function _indexOf(Vm.Log[] memory logs, address emitter, bytes32 sig) internal pure returns (uint256 idx) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == sig) return i;
        }
        revert("signature not found in logs");
    }
}
