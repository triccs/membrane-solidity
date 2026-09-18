// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {StatsAppendedProbe} from "./StatsAppendedProbe.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
// The mocks live at file scope in the engine's own suite; reusing them keeps
// this file from forking a second, divergent fixture.
import {MockPositionView, MockLiqQueue, MockBadDebtSink, MockTransmuterAssign, MockDebtAuction, MockFeeExtractor}
    from "./LiquidationEngine.t.sol";

/// @title  PROPOSAL G4a — `armTimer` / `armTimers`
/// @notice ISOLATED PROPOSAL branch. Everything here tests behaviour the owner
///         has not yet approved.
contract G4ArmTimerTest is Test {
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
    // helpers
    // =================================================================

    /// @dev Strip the 4-byte selector off revert data.
    function _body(bytes memory err) internal pure returns (bytes memory out) {
        out = new bytes(err.length - 4);
        for (uint256 i; i < out.length; ++i) {
            out[i] = err[i + 4];
        }
    }


}
