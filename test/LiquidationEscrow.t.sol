// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @title LiquidationEscrowTest
/// @notice PORT-ONLY (N4) — the custody half of the liquidation queue. These
///         tests cover the two things the queue could NOT carry itself:
///         the `onlyQueue` auth model and the held-balance-vs-ledger runtime
///         tripwire (HP-A13). The end-to-end money flows are covered by the
///         LiqQueue / Hp50 / W6 suites, which now assert against this contract.
contract LiquidationEscrowTest is Test {
    LiquidationEscrow internal esc;
    MembraneToken internal cdt;
    MembraneToken internal coll;

    address internal constant OWNER = address(0xA11CE);
    address internal constant WIRER = address(0xC0FFEE);
    address internal constant QUEUE = address(0x0111E);
    address internal constant STRANGER = address(0xBAD);
    address internal constant PAYER = address(0xBEEF);

    uint8 internal constant OP_PULL_ORDINARY = 0;
    uint8 internal constant OP_PAY_ORDINARY = 1;
    uint8 internal constant OP_PULL_BIDDING = 2;
    uint8 internal constant OP_PAY_BIDDING = 3;
    uint8 internal constant OP_RECEIVE_COLLATERAL = 4;
    uint8 internal constant OP_PAY_COLLATERAL = 5;
    uint8 internal constant OP_BURN_CONSUMED = 6;

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        coll = new MembraneToken("ATOM", "ATOM", OWNER);
        esc = new LiquidationEscrow(IERC20(address(cdt)), WIRER);

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        coll.grantRole(coll.MINTER_ROLE(), OWNER);
        vm.stopPrank();

        vm.startPrank(OWNER);
        cdt.mint(PAYER, 1e24);
        cdt.mint(QUEUE, 1e24);
        vm.stopPrank();

        vm.prank(PAYER);
        cdt.approve(address(esc), type(uint256).max);
    }

    function _wire() internal {
        vm.prank(WIRER);
        esc.setQueue(QUEUE);
    }

    // =================================================================
    // Wiring — SET-ONCE, wirer-only, non-zero.
    // =================================================================

    function test_SetQueue_OnlyWirer() public {
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEscrow.NotWirer.selector, STRANGER));
        esc.setQueue(QUEUE);
    }

    function test_SetQueue_RejectsZero() public {
        vm.prank(WIRER);
        vm.expectRevert(LiquidationEscrow.ZeroAddress.selector);
        esc.setQueue(address(0));
    }

    function test_SetQueue_IsSetOnce() public {
        _wire();
        assertEq(esc.queue(), QUEUE);
        vm.prank(WIRER);
        vm.expectRevert(LiquidationEscrow.AlreadyWired.selector);
        esc.setQueue(STRANGER);
    }

    function test_Constructor_RejectsZeroArgs() public {
        vm.expectRevert(LiquidationEscrow.ZeroAddress.selector);
        new LiquidationEscrow(IERC20(address(0)), WIRER);
        vm.expectRevert(LiquidationEscrow.ZeroAddress.selector);
        new LiquidationEscrow(IERC20(address(cdt)), address(0));
    }

    // =================================================================
    // Auth — ONLY the wired queue moves money. No owner drain path.
    // =================================================================

    /// @notice While UNWIRED nobody at all can move money — `onlyQueue` compares
    ///         against `address(0)`.
    function test_Move_RevertsWhileUnwired() public {
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEscrow.NotQueue.selector, STRANGER));
        esc.move(OP_PULL_ORDINARY, uint256(uint160(PAYER)), 0, 1e18);
    }

    /// @notice THE AUTH MODEL. Not the wirer, not this test contract, not any
    ///         EOA — only the queue. There is no owner, sweep or rescue path in
    ///         this contract at all.
    function test_Move_OnlyQueue() public {
        _wire();
        address[3] memory outsiders = [STRANGER, WIRER, address(this)];
        for (uint256 i = 0; i < outsiders.length; ++i) {
            vm.prank(outsiders[i]);
            vm.expectRevert(abi.encodeWithSelector(LiquidationEscrow.NotQueue.selector, outsiders[i]));
            esc.move(OP_PAY_ORDINARY, uint256(uint160(STRANGER)), 0, 1);
        }
    }

    function test_Move_UnknownOpReverts() public {
        _wire();
        vm.prank(QUEUE);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEscrow.UnknownOp.selector, uint8(7)));
        esc.move(7, 0, 0, 0);
    }

    // =================================================================
    // The two DISJOINT ledgers.
    // =================================================================

    function test_TwoLedgers_AreDisjoint() public {
        _wire();
        vm.startPrank(QUEUE);
        esc.move(OP_PULL_ORDINARY, uint256(uint160(PAYER)), 0, 70e18);
        esc.move(OP_PULL_BIDDING, uint256(uint160(PAYER)), 0, 30e18);
        vm.stopPrank();

        assertEq(esc.ordinaryEscrowTotal(), 70e18, "ordinary ledger");
        assertEq(esc.biddingEscrowTotal(), 30e18, "bidding ledger");
        assertEq(esc.totalCdtLedger(), 100e18);
        assertEq(cdt.balanceOf(address(esc)), 100e18, "balance covers both, exactly once");
        esc.assertBacked();

        // Paying one ledger never touches the other.
        vm.prank(QUEUE);
        esc.move(OP_PAY_ORDINARY, uint256(uint160(PAYER)), 0, 20e18);
        assertEq(esc.ordinaryEscrowTotal(), 50e18);
        assertEq(esc.biddingEscrowTotal(), 30e18, "the PHY ledger did not move");
        esc.assertBacked();
    }

    // =================================================================
    // THE RUNTIME TRIPWIRE (HP-A13) — the main deliverable.
    // =================================================================

    /// @notice If held CDT ever stops covering the two ledgers, the NEXT money
    ///         path reverts `HeldLedgerMismatch`. Simulated by draining the
    ///         escrow behind its back (what a malicious/buggy token, or an
    ///         accounting bug, would look like from the escrow's point of view).
    function test_Tripwire_FiresWhenHeldStopsCoveringLedgers() public {
        _wire();
        vm.prank(QUEUE);
        esc.move(OP_PULL_ORDINARY, uint256(uint160(PAYER)), 0, 100e18);
        esc.assertBacked();

        // Drain 60 behind the ledger's back → held 40, ledger 100.
        vm.prank(address(esc));
        cdt.transfer(STRANGER, 60e18);

        vm.expectRevert(LiquidationEscrow.HeldLedgerMismatch.selector);
        esc.assertBacked();

        // Any further money path trips it too: paying 10 leaves ledger 90 > 40.
        vm.prank(QUEUE);
        vm.expectRevert(LiquidationEscrow.HeldLedgerMismatch.selector);
        esc.move(OP_PAY_ORDINARY, uint256(uint160(PAYER)), 0, 10e18);
    }

    /// @notice The tripwire is ONE-SIDED: surplus is fine. An in-flight VIRT
    ///         draw (or a plain donation) leaves held > ledgers and must not
    ///         revert anything.
    function test_Tripwire_ToleratesSurplus() public {
        _wire();
        vm.prank(QUEUE);
        esc.move(OP_PULL_ORDINARY, uint256(uint160(PAYER)), 0, 10e18);
        vm.prank(PAYER);
        cdt.transfer(address(esc), 5e18); // donation / in-flight draw
        esc.assertBacked();
        vm.prank(QUEUE);
        esc.move(OP_PAY_ORDINARY, uint256(uint160(PAYER)), 0, 10e18);
        assertEq(esc.totalCdtLedger(), 0);
        assertEq(cdt.balanceOf(address(esc)), 5e18, "the surplus is untouched, not swept");
    }

    // =================================================================
    // Collateral custody.
    // =================================================================

    /// @notice `OP_RECEIVE_COLLATERAL` books an obligation and asserts the
    ///         escrow really received it. Registering collateral that never
    ///         arrived reverts — that post-condition is what makes the queue's
    ///         relay honest.
    function test_Collateral_ReceiveRequiresRealDelivery() public {
        _wire();
        vm.prank(QUEUE);
        vm.expectRevert(LiquidationEscrow.CollateralLedgerMismatch.selector);
        esc.move(OP_RECEIVE_COLLATERAL, uint256(uint160(address(coll))), 0, 5e18);

        vm.prank(OWNER);
        coll.mint(address(esc), 5e18);
        vm.prank(QUEUE);
        esc.move(OP_RECEIVE_COLLATERAL, uint256(uint160(address(coll))), 0, 5e18);
        assertEq(esc.collateralHeld(address(coll)), 5e18);
    }

    function test_Collateral_PayCannotExceedTheObligationLedger() public {
        _wire();
        vm.prank(OWNER);
        coll.mint(address(esc), 5e18);
        vm.startPrank(QUEUE);
        esc.move(OP_RECEIVE_COLLATERAL, uint256(uint160(address(coll))), 0, 5e18);
        vm.expectRevert(LiquidationEscrow.CollateralLedgerMismatch.selector);
        esc.move(OP_PAY_COLLATERAL, uint256(uint160(address(coll))), uint256(uint160(STRANGER)), 5e18 + 1);

        esc.move(OP_PAY_COLLATERAL, uint256(uint160(address(coll))), uint256(uint160(STRANGER)), 2e18);
        vm.stopPrank();
        assertEq(coll.balanceOf(STRANGER), 2e18);
        assertEq(esc.collateralHeld(address(coll)), 3e18);
        assertEq(coll.balanceOf(address(esc)), 3e18);
    }

    // =================================================================
    // The liquidation burn.
    // =================================================================

    /// @notice The burn debits BOTH CDT ledgers by their own separately-sourced
    ///         numbers, and burns the VIRT share out of the QUEUE's transient
    ///         balance (the Transmuter delivers a virtual draw to the queue,
    ///         which is frozen wiring). Net: the queue ends holding nothing.
    function test_Burn_DebitsEachLedgerAndBurnsTheVirtShareFromTheQueue() public {
        _wire();
        vm.startPrank(QUEUE);
        esc.move(OP_PULL_ORDINARY, uint256(uint160(PAYER)), 0, 40e18);
        esc.move(OP_PULL_BIDDING, uint256(uint160(PAYER)), 0, 30e18);
        vm.stopPrank();

        uint256 supplyBefore = cdt.totalSupply();
        uint256 queueHeld = cdt.balanceOf(QUEUE); // stands in for the VIRT draw

        vm.prank(QUEUE);
        esc.move(OP_BURN_CONSUMED, 25e18, 10e18, 7e18);

        assertEq(esc.ordinaryEscrowTotal(), 15e18, "ordinary ledger debited by its own share");
        assertEq(esc.biddingEscrowTotal(), 20e18, "PHY ledger debited by its own share");
        assertEq(cdt.balanceOf(address(esc)), 35e18, "escrow burned exactly ordinary + PHY");
        assertEq(cdt.balanceOf(QUEUE), queueHeld - 7e18, "the VIRT share was burned FROM THE QUEUE");
        assertEq(cdt.totalSupply(), supplyBefore - 42e18, "total burn == all three shares");
        esc.assertBacked();
    }

    /// @notice A burn that is not backed by held CDT trips the tripwire rather
    ///         than silently under-burning.
    function test_Burn_TripwireCatchesAnUnbackedBurn() public {
        _wire();
        vm.prank(QUEUE);
        esc.move(OP_PULL_ORDINARY, uint256(uint160(PAYER)), 0, 10e18);
        vm.prank(address(esc));
        cdt.transfer(STRANGER, 4e18);

        vm.prank(QUEUE);
        vm.expectRevert(LiquidationEscrow.HeldLedgerMismatch.selector);
        esc.move(OP_BURN_CONSUMED, 1e18, 0, 0);
    }
}
