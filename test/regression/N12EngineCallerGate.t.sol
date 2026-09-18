// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {Cdp} from "../../contracts/Cdp.sol";
import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";
import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";

/// @notice change-control N12 (owner ruling 2026-09-17): a split-off contract
///         inherits the ORIGINAL contract's authorization. In Rust `liquidate`
///         is a CDP entrypoint with the solvency check in front
///         (`liquidations.rs:128-130`) and the liquidation steps are reply
///         handlers. The port made `LiquidationEngine` its own contract and
///         left the solvency gate behind on `Cdp.liquidate`; the engine entry
///         was permissionless, so anyone walked around the gate.
///
///         INSTANCE REGRESSION (bug-to-hardening N1). REAL wiring (real Cdp /
///         Debt / Collateral / engine / LiqQueue / escrow), no mock view. The
///         pre-fix PoC form of this file (previous commit) PASSED on the
///         defect: `test_N12_PoC_arbitraryCaller_armsTimerOnHealthyPosition`
///         and `test_N12_PoC_preConsumedWindow_seizesOnFirstBandEntry`.
///
///         N10 attacker direction: the attacker wants the borrower's 8h delay
///         window to START EARLY (while healthy), so that when the position
///         later enters the band the timer already reads expired and the
///         first in-band `Cdp.liquidate` seizes at the auction fee instead of
///         arming a fresh window. Both bounds are asserted: the attacker's
///         call must REVERT (nothing armed), and the honest path must still
///         ARM (the gate did not sever `Cdp.liquidate`).
contract N12EngineCallerGateTest is RealWiringFixture {
    address internal constant ATTACKER = address(0xBAD);
    address internal constant KEEPER = address(0x4444);
    address internal constant BIDDER = address(0x5555);

    /// @dev Same wiring as `N1CdpThresholdToDelayTest._wireRealEngine`
    ///      (mirrors script/DeployFullSystem.s.sol): Cdp is positionView +
    ///      feeExtractor + badDebtSink; a REAL LiqQueue (+escrow) with a
    ///      seeded bid gives the cascade repayment depth.
    function _wireRealEngine() internal returns (LiqQueue q) {
        LiquidationEscrow esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(q));

        vm.startPrank(OWNER);
        q.initialize(address(engine));
        q.addQueue(WETH, 3, 1_000_000e18, IERC20(address(wethToken)));
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor
            address(q), // liqQueue
            address(cdp), // positionView
            OWNER, // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(WETH, IERC20(address(wethToken)));
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.mint(BIDDER, 10_000e18);
        vm.stopPrank();
        vm.startPrank(BIDDER);
        cdt.approve(address(esc), 10_000e18);
        q.submitBid(WETH, 1, 10_000e18, address(0));
        vm.stopPrank();
    }

    /// @notice HEALTHY position (75% LTV, max 80%). Neither door opens: the
    ///         original entrypoint refuses on solvency, the split-off engine
    ///         refuses on caller. Nothing arms.
    function test_N12_arbitraryCaller_cannotDriveEngine_healthyPosition() public {
        _wireRealEngine();
        uint256 pid = _openBorrow(ALICE, 10e18, 15_000e18);

        vm.prank(ATTACKER);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.liquidate(pid, ALICE);

        vm.prank(ATTACKER);
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engine.liquidate(pid, ALICE, ATTACKER);

        assertFalse(engine.isTimerActive(pid, ALICE), "no timer on a healthy position");
    }

    /// @notice The gate is a CALLER gate, not a solvency gate: even on a
    ///         genuinely in-band position an arbitrary address cannot drive the
    ///         engine, and cannot name itself (or anyone) the fee recipient.
    function test_N12_arbitraryCaller_cannotDriveEngine_inBandPosition() public {
        _wireRealEngine();
        uint256 pid = _openBorrow(ALICE, 10e18, 15_000e18);
        oracle.setPrice(WETH, 1850e18); // LTV 81.08% — inside (80%, 83.2%]

        vm.prank(ATTACKER);
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engine.liquidate(pid, ALICE, ATTACKER);
        assertFalse(engine.isTimerActive(pid, ALICE), "attacker armed nothing");

        // The owner of the position is not the Cdp either.
        vm.prank(ALICE);
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engine.liquidate(pid, ALICE, ALICE);
    }

    /// @notice The consequence the defect had, now closed. The attacker's
    ///         early call reverts; 8h later the position enters the band for
    ///         the FIRST time; the first in-band `Cdp.liquidate` ARMS a fresh
    ///         window and touches nothing. (Pre-fix this exact sequence SEIZED:
    ///         the timer armed while healthy read DelayExpired on band entry.)
    function test_N12_windowNotPreConsumable_firstBandEntryArmsFreshTimer() public {
        _wireRealEngine();
        uint256 pid = _openBorrow(ALICE, 10e18, 15_000e18);

        vm.prank(ATTACKER);
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engine.liquidate(pid, ALICE, ATTACKER);

        // ONE skip only (via_ir warp folding — RealWiringFixture.sol:462).
        skip(8 hours + 1);
        oracle.setPrice(WETH, 1850e18);

        vm.expectEmit(true, true, false, false, address(engine));
        emit LiquidationEngine.LiquidationTimerStarted(pid, ALICE, uint64(block.timestamp));
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        assertTrue(engine.isTimerActive(pid, ALICE), "honest path still arms: the gate did not sever Cdp.liquidate");
        (, uint256[] memory amts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(amts[0], 10e18, "first band entry: collateral untouched, fresh 8h window");
    }

    /// @notice Fails closed while unwired: an engine whose `positionView` was
    ///         never set accepts NO caller (msg.sender can never be address(0)).
    function test_N12_unwiredEngine_failsClosed() public {
        assertEq(address(engine.positionView()), address(0), "fixture: engine not initialized yet");
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engine.liquidate(1, ALICE, address(this));
        vm.prank(OWNER);
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engine.liquidate(1, ALICE, OWNER);
    }
}
