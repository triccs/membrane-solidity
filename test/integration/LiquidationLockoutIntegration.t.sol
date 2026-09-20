// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {ILiquidationEngineLastLiq} from "../../contracts/interfaces/IPhaseD.sol";

// Reuse the ESTABLISHED LiquidationEngine test doubles rather than minting a
// fresh set. These are position-view / queue / sink doubles for organs that
// sit OUTSIDE the contract pair under test — the engine and Disco themselves
// are the REAL production contracts.
import {MockPositionView, MockLiqQueue, MockBadDebtSink, MockDebtAuction} from "../LiquidationEngine.t.sol";
// PROPOSAL D1: `statAt()`/`statsLength()` are gone; the outcome comes from the
// StatsAppended log.
import {StatsAppendedProbe} from "../StatsAppendedProbe.sol";

/// @title  LiquidationLockoutIntegrationTest — SC-5 / LTVP-M-02 regression
/// @notice Wires a REAL `LiquidationEngine` to a REAL `LtvDisco` and proves the
///         post-liquidation unstake lockout actually engages.
///
/// @dev WHY THIS FILE EXISTS (SC-5, fail-open):
///      `LtvDisco.completeUnstake` (contracts/LtvDisco.sol:971-991) enforces the
///      LTVP-M-02 cooldown through
///      `ILiquidationEngineLastLiq.getLastLiquidationTimestampForAsset`
///      (contracts/interfaces/IPhaseD.sol:290) inside a `try/catch` whose
///      `catch` treats failure as "no recent liquidation". Until this fix NO
///      contract implemented that selector, so the `try` reverted on EVERY
///      call, the `catch` swallowed it, and the lockout was a permanent no-op:
///      a Disco depositor could complete an unstake and exit ahead of the
///      bad-debt cascade that was meant to reach them.
///
///      The bug survived earlier test passes because every prior test of this
///      interface supplied its OWN mock implementing it — which no production
///      contract did. Hence the hard rule here: NO mock of
///      `ILiquidationEngineLastLiq`. The lockout is driven by a genuine
///      `engine.liquidate()` cascade against the real engine that Disco is
///      wired to. The engine is read back through the INTERFACE cast (not the
///      concrete type) so this file still compiles against an unfixed engine
///      and fails at RUNTIME — a compile error would be a weaker signal.
///
///      Rust parity: `LiquidationEngine::GetLastLiquidationTimestampForAsset`
///      consumed at
///      `membrane-core/contracts/ltv_disco/src/execute.rs:751-762`.
contract LiquidationLockoutIntegrationTest is Test {
    // Real contracts under test.
    LiquidationEngine internal engine;
    LtvDisco internal disco;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;

    // Out-of-scope organ doubles (reused from test/LiquidationEngine.t.sol).
    MockPositionView internal view_;
    MockLiqQueue internal lq;
    MockBadDebtSink internal sink;
    MockDebtAuction internal da;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB2);
    address internal constant CAROL = address(0xC3);
    address internal constant REVDIST = address(0xDEC);
    address internal constant ACQ = address(0xACC);
    address internal constant LIQUIDATOR = address(0x1111);
    address internal constant POS_OWNER = address(0x2222);

    /// @dev Denom the liquidated position holds — the one that MUST lock out.
    bytes32 internal constant ATOM = bytes32("uatom");
    /// @dev Denom never touched by any liquidation — MUST NOT lock out.
    bytes32 internal constant OSMO = bytes32("uosmo");
    /// @dev Denom used only for the timer-only / SavedByDelay lanes.
    bytes32 internal constant STARS = bytes32("ustars");
    bytes32 internal constant CDT_DENOM = bytes32("cdt");

    uint256 internal constant FIVE_PCT = 5e16; // == MAX_LIQ_FEE_LE
    uint256 internal constant ENGINE_DELAY = 28800; // 8h liquidation delay
    uint256 internal constant UNSTAKING_PERIOD = 14 days;
    uint256 internal constant EXEC_WINDOW = 7 days;

    /// @dev Deterministic epoch so `block.timestamp` arithmetic never underflows.
    uint256 internal constant T0 = 1_700_000_000;

    function setUp() public {
        vm.warp(T0);

        // [STEP 1: real tokens]
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        // [/STEP 1]

        // [STEP 2: REAL LiquidationEngine + out-of-scope organ doubles.
        //          `feeExtractor` left zero ⇒ accounting-only cascade
        //          (contracts/LiquidationEngine.sol accounting-only mode), so
        //          no lockbox funding is needed to drive a completed
        //          liquidation.]
        engine = new LiquidationEngine(OWNER, GOV, FIVE_PCT, ENGINE_DELAY, CDT_DENOM);
        view_ = new MockPositionView();
        lq = new MockLiqQueue();
        sink = new MockBadDebtSink();
        da = new MockDebtAuction();

        vm.prank(OWNER);
        engine.initialize(
            address(sink),  // badDebtSink
            address(da),    // debtAuction
            address(0),     // feeExtractor
            address(lq),    // liqQueue
            address(view_), // positionView
            address(0),     // protocolFeeRecipient
            address(0)      // transmuterAssign
        );
        // [/STEP 2]

        // [STEP 3: REAL LtvDisco wired to the REAL engine.
        //          `liquidationEngineContract` has no standalone setter — the
        //          one-shot `initialize` is the only way in.]
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: UNSTAKING_PERIOD,
            unstakeExecutionWindow: EXEC_WINDOW,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);

        vm.startPrank(OWNER);
        address[] memory emptyQuotes;
        disco.initialize(
            ACQ,             // acquisition
            address(0),      // auction
            address(0),      // cdp
            address(0),      // collateralStream1
            address(0),      // emissionsVoting
            address(engine), // liquidationEngine  <-- THE REAL ENGINE
            address(0),      // oracleStream1
            address(0),      // pointsSystem
            emptyQuotes,     // quoteTokens
            REVDIST,         // revenueDistributor
            address(0),      // v3FactoryStream1
            address(0)       // wethStream1
        );

        bytes32 minter = mbrn.MINTER_ROLE();
        mbrn.grantRole(minter, OWNER);
        mbrn.mint(ALICE, 1_000_000e18);
        mbrn.mint(BOB, 1_000_000e18);
        mbrn.mint(CAROL, 1_000_000e18);
        vm.stopPrank();

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(CAROL);
        mbrn.approve(address(disco), type(uint256).max);
        // [/STEP 3]

        assertEq(
            disco.liquidationEngineContract(),
            address(engine),
            "setUp: Disco must be wired to the REAL LiquidationEngine, not a mock"
        );
    }

    // =================================================================
    // A. Engine-level: the stamp exists and is per-denom
    // =================================================================

    function test_SC5_completedLiquidation_stampsOnlyThatDenom() public {
        assertEq(_lastLiq(ATOM), 0, "precondition: ATOM must start unstamped");

        _liquidateCompleted(ATOM, 1);

        assertEq(
            _lastLiq(ATOM),
            block.timestamp,
            "a COMPLETED liquidation must stamp the seized denom with block.timestamp"
        );
        assertEq(_lastLiq(OSMO), 0, "an untouched denom must never be stamped");
    }

    // =================================================================
    // B. The lockout actually engages (this is the SC-5 regression)
    // =================================================================

    /// @dev Timing: request at T0 ⇒ window [T0+14d, T0+21d]. Liquidate at
    ///      T0+1d ⇒ lockoutEnd = T0+15d. T0+14d+1 is INSIDE the unstake window
    ///      but BEFORE lockoutEnd, which is exactly the exploit instant.
    function test_SC5_completeUnstake_revertsInsideLiquidationCooldown() public {
        bytes32 reqKey = _seedAndRequest(ALICE, ATOM, 100e18, 60e18);

        vm.warp(T0 + 1 days);
        _liquidateCompleted(ATOM, 1);
        uint256 lockoutEnd = block.timestamp + UNSTAKING_PERIOD; // T0 + 15d

        vm.warp(T0 + UNSTAKING_PERIOD + 1); // inside unstake window, inside lockout
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.LiquidationLockout.selector, lockoutEnd));
        disco.completeUnstake(reqKey);
    }

    function test_SC5_completeUnstake_succeedsAfterCooldownElapses() public {
        bytes32 reqKey = _seedAndRequest(ALICE, ATOM, 100e18, 60e18);
        uint256 prevBal = mbrn.balanceOf(ALICE);

        vm.warp(T0 + 1 days);
        _liquidateCompleted(ATOM, 1);

        // Past lockoutEnd (T0+15d) yet still inside the execution window
        // (expires T0+21d).
        vm.warp(T0 + UNSTAKING_PERIOD + 1 days + 1);
        disco.completeUnstake(reqKey);

        assertEq(
            mbrn.balanceOf(ALICE) - prevBal,
            60e18,
            "unstake must pay out once the liquidation cooldown has elapsed"
        );
    }

    function test_SC5_unrelatedDenomIsNotLockedOut() public {
        bytes32 aliceReq = _seedAndRequest(ALICE, ATOM, 100e18, 60e18);
        bytes32 bobReq = _seedAndRequest(BOB, OSMO, 100e18, 60e18);
        uint256 bobPrev = mbrn.balanceOf(BOB);

        vm.warp(T0 + 1 days);
        _liquidateCompleted(ATOM, 1); // only ATOM is seized

        vm.warp(T0 + UNSTAKING_PERIOD + 1);

        // BOB (denom OSMO) is untouched by the ATOM liquidation.
        disco.completeUnstake(bobReq);
        assertEq(
            mbrn.balanceOf(BOB) - bobPrev,
            60e18,
            "a depositor in an UNRELATED denom must not be locked out"
        );

        // ALICE (denom ATOM) is still locked out at the same instant — proves
        // the lockout is denom-scoped, not a global freeze.
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.LiquidationLockout.selector, T0 + 1 days + UNSTAKING_PERIOD)
        );
        disco.completeUnstake(aliceReq);
    }

    // =================================================================
    // C. Non-liquidating lanes MUST NOT stamp (grief-resistance)
    // =================================================================

    /// @dev Timer-only lane: `_step2_collateralAssess` arms the delay window
    ///      and short-circuits before any collateral is seized. Stamping here
    ///      would let anyone poke `liquidate()` on a healthy position to freeze
    ///      every Disco depositor in that denom for a full `unstakingPeriod`.
    function test_SC5_timerOnlyPath_doesNotStamp_soUnstakeSucceeds() public {
        bytes32 reqKey = _seedAndRequest(CAROL, STARS, 100e18, 60e18);
        uint256 prevBal = mbrn.balanceOf(CAROL);

        vm.warp(T0 + 1 days);
        _liquidateTimerOnly(STARS, 42);

        assertTrue(engine.isTimerActive(42, POS_OWNER), "timer-only lane must have armed the timer");
        assertEq(_lastLiq(STARS), 0, "timer-only lane seizes nothing and MUST NOT stamp");

        vm.warp(T0 + UNSTAKING_PERIOD + 1);
        disco.completeUnstake(reqKey);
        assertEq(
            mbrn.balanceOf(CAROL) - prevBal,
            60e18,
            "an armed timer alone must not block completeUnstake"
        );
    }

    /// @dev SavedByDelay lane (LE-D-05): the position recovered to solvency,
    ///      the timer is cleared and nothing is seized.
    function test_SC5_savedByDelayPath_doesNotStamp_soUnstakeSucceeds() public {
        bytes32 reqKey = _seedAndRequest(CAROL, STARS, 100e18, 60e18);
        uint256 prevBal = mbrn.balanceOf(CAROL);

        // Pass 1 — arm the timer (TimerStarted).
        vm.warp(T0 + 1 days);
        _liquidateTimerOnly(STARS, 43);
        assertTrue(engine.isTimerActive(43, POS_OWNER), "pass 1 must arm the timer");

        // Pass 2 — currentLtv <= avgMaxLtv with a live timer ⇒ SavedByDelay.
        vm.warp(T0 + 1 days + 1 hours);
        vm.recordLogs();
        _liquidateTimerOnly(STARS, 43);

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.last(vm.getRecordedLogs(), address(engine));
        assertEq(
            e.outcome,
            uint256(LiquidationEngine.LiquidationOutcome.SavedByDelay),
            "pass 2 must classify as SavedByDelay"
        );
        assertEq(_lastLiq(STARS), 0, "SavedByDelay seizes nothing and MUST NOT stamp");

        vm.warp(T0 + UNSTAKING_PERIOD + 1);
        disco.completeUnstake(reqKey);
        assertEq(
            mbrn.balanceOf(CAROL) - prevBal,
            60e18,
            "a SavedByDelay outcome must not block completeUnstake"
        );
    }

    // =================================================================
    // Helpers
    // =================================================================

    /// @dev Read the engine through the INTERFACE, exactly as
    ///      `LtvDisco.completeUnstake` does. Deliberately NOT via the concrete
    ///      `LiquidationEngine` type: this file must still compile against an
    ///      engine that lacks the selector so the failure is a runtime red,
    ///      not a build error.
    function _lastLiq(bytes32 denom) internal view returns (uint256) {
        return ILiquidationEngineLastLiq(address(engine)).getLastLiquidationTimestampForAsset(denom);
    }

    /// @dev Drives a REAL, fully-settled cascade against `denom`.
    ///      currentLtv 0.7 > threshold (0.5 + 0.5*0.1 = 0.55) and no prior
    ///      timer ⇒ `LiquidationOutcome.Immediate`; the LiqQueue covers the
    ///      whole debt so no bad-debt routing is needed.
    function _liquidateCompleted(bytes32 denom, uint256 positionId) internal {
        view_.setDebt(60e18, 1e18, 0);
        view_.setCollateral(
            _b1(denom), _u1(100e18), _u1(1e18), _u1(1e18), 5e17, 5e17, 1e17, 7e17, false
        );
        lq.setReturn(denom, 60e18, 60e18);

        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView and forward the original caller as the keeper.
        vm.prank(address(view_));
        engine.liquidate(positionId, POS_OWNER, LIQUIDATOR);
    }

    /// @dev currentLtv 0.4 <= threshold 0.55 ⇒ TimerStarted on the first call
    ///      (short-circuit, nothing seized); on a second call with a live timer
    ///      and currentLtv (0.4) <= avgMaxLtv (0.5) ⇒ SavedByDelay.
    function _liquidateTimerOnly(bytes32 denom, uint256 positionId) internal {
        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(
            _b1(denom), _u1(100e18), _u1(1e18), _u1(1e18), 5e17, 5e17, 1e17, 4e17, false
        );

        vm.prank(address(view_));
        engine.liquidate(positionId, POS_OWNER, LIQUIDATOR);
    }

    function _seedAndRequest(address who, bytes32 asset, uint256 amount, uint256 vt)
        internal
        returns (bytes32 reqKey)
    {
        vm.prank(who);
        bytes32 key = disco.submitDeposit(asset, 0, amount, address(0), address(0));
        vm.prank(who);
        reqKey = disco.requestUnstake(key, vt);
    }

    function _b1(bytes32 x) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = x;
    }

    function _u1(uint256 x) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = x;
    }
}
