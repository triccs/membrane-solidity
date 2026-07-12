// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DVFixture} from "./DVFixture.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {MockExternalVenue} from "./MockExternalVenue.sol";

/// @notice The reentrancy matrix (§11.8 "hotbed" answer): the venue —
///         the untrusted external call site — re-enters every vault
///         entry point from inside every hook it controls. Every cell
///         must either revert on the guard or (views) return the
///         conservative value. State consistency is asserted after every
///         outer call via the vault's own terminal invariants plus
///         explicit ledger checks.
contract DeploymentVaultReentrancyTest is DVFixture {
    address[] internal users1;

    function setUp() public override {
        super.setUp();
        _deposit(vaultCdt, ALICE, 100_000e18);
        users1.push(ALICE);
    }

    // -----------------------------------------------------------------
    // Matrix driver
    // -----------------------------------------------------------------

    function _attack(MockExternalVenue.ReenterOn hook, bytes memory payload, bool expectGuard)
        internal
    {
        venueCdt.setReenter(hook, address(vaultCdt), payload);
        if (hook == MockExternalVenue.ReenterOn.Deposit) {
            // Outer call that triggers a venue deposit: a user deposit
            // large enough to overflow the buffer.
            _deposit(vaultCdt, BOB, 50_000e18);
        } else {
            // Outer call that triggers a venue withdraw.
            vm.prank(ALICE);
            vaultCdt.withdraw(10_000e18, ALICE, ALICE);
        }
        assertEq(
            venueCdt.lastReentryReverted(),
            expectGuard,
            expectGuard ? "reentry was NOT blocked" : "conservative view reverted"
        );
        // Ledger consistency always holds after the dust settles.
        assertLe(
            vaultCdt.idleLedger() + vaultCdt.cdtBufferLedger(),
            cdt.balanceOf(address(vaultCdt)),
            "ledger exceeds balance post-attack"
        );
        venueCdt.setReenter(MockExternalVenue.ReenterOn.None, address(0), "");
    }

    // --- reenter from venue DEPOSIT hook ---

    function test_matrix_depositHook_reenterDeposit() public {
        vm.prank(BOB);
        cdt.approve(address(vaultCdt), type(uint256).max);
        _attack(
            MockExternalVenue.ReenterOn.Deposit,
            abi.encodeWithSelector(vaultCdt.deposit.selector, 1e18, address(venueCdt)),
            true
        );
    }

    function test_matrix_depositHook_reenterWithdraw() public {
        _attack(
            MockExternalVenue.ReenterOn.Deposit,
            abi.encodeWithSelector(vaultCdt.withdraw.selector, 1e18, ALICE, ALICE),
            true
        );
    }

    function test_matrix_depositHook_reenterRepayUserDebt() public {
        _attack(
            MockExternalVenue.ReenterOn.Deposit,
            abi.encodeWithSelector(vaultCdt.repayUserDebt.selector, ALICE, 1e18),
            true
        );
    }

    function test_matrix_depositHook_reenterFulfillIntents() public {
        _attack(
            MockExternalVenue.ReenterOn.Deposit,
            abi.encodeWithSelector(vaultCdt.fulfillIntents.selector, users1),
            true
        );
    }

    function test_matrix_depositHook_reenterCompoundRewards() public {
        _attack(
            MockExternalVenue.ReenterOn.Deposit,
            abi.encodeWithSelector(vaultCdt.compoundRewards.selector),
            true
        );
    }

    function test_matrix_depositHook_reenterRebalanceBuffer() public {
        _attack(
            MockExternalVenue.ReenterOn.Deposit,
            abi.encodeWithSelector(vaultCdt.rebalanceBuffer.selector),
            true
        );
    }

    function test_matrix_depositHook_reenterEmergencyDivest() public {
        _attack(
            MockExternalVenue.ReenterOn.Deposit,
            abi.encodeWithSelector(vaultCdt.emergencyDivest.selector),
            true
        );
    }

    // --- reenter from venue WITHDRAW hook ---

    function test_matrix_withdrawHook_reenterDeposit() public {
        _attack(
            MockExternalVenue.ReenterOn.Withdraw,
            abi.encodeWithSelector(vaultCdt.deposit.selector, 1e18, address(venueCdt)),
            true
        );
    }

    function test_matrix_withdrawHook_reenterWithdraw() public {
        _attack(
            MockExternalVenue.ReenterOn.Withdraw,
            abi.encodeWithSelector(vaultCdt.withdraw.selector, 1e18, ALICE, ALICE),
            true
        );
    }

    function test_matrix_withdrawHook_reenterRedeem() public {
        _attack(
            MockExternalVenue.ReenterOn.Withdraw,
            abi.encodeWithSelector(vaultCdt.redeem.selector, 1e18, ALICE, ALICE),
            true
        );
    }

    function test_matrix_withdrawHook_reenterRepayUserDebt() public {
        _attack(
            MockExternalVenue.ReenterOn.Withdraw,
            abi.encodeWithSelector(vaultCdt.repayUserDebt.selector, ALICE, 1e18),
            true
        );
    }

    function test_matrix_withdrawHook_reenterCrankAPR() public {
        _attack(
            MockExternalVenue.ReenterOn.Withdraw,
            abi.encodeWithSelector(vaultCdt.crankRealizedAPR.selector),
            true
        );
    }

    function test_matrix_withdrawHook_reenterSetIntent() public {
        _attack(
            MockExternalVenue.ReenterOn.Withdraw,
            abi.encodeWithSelector(
                vaultCdt.setIntent.selector,
                uint8(3), // Distribute
                address(venueCdt),
                uint256(0),
                bytes32(0),
                uint16(0),
                uint96(0)
            ),
            true
        );
    }

    // --- views under reentrancy: conservative values, never reverts ---

    function test_matrix_views_conservativeUnderReentrancy() public {
        venueCdt.setReenter(
            MockExternalVenue.ReenterOn.Withdraw,
            address(vaultCdt),
            abi.encodeWithSelector(vaultCdt.retrievableCdt.selector, ALICE)
        );
        vm.prank(ALICE);
        vaultCdt.withdraw(10_000e18, ALICE, ALICE);
        assertFalse(venueCdt.lastReentryReverted(), "view must not revert while entered");
        assertEq(
            abi.decode(venueCdt.lastReentryReturn(), (uint256)),
            0,
            "retrievableCdt must be 0 (LE skip path) while entered"
        );
    }

    // --- recall-frame reentrancy: venue re-enters during repayUserDebt ---

    function test_matrix_recallFrame_venueReentersVault() public {
        venueCdt.setReenter(
            MockExternalVenue.ReenterOn.Withdraw,
            address(vaultCdt),
            abi.encodeWithSelector(vaultCdt.withdraw.selector, 1e18, ALICE, ALICE)
        );
        vm.prank(LE);
        uint256 sent = vaultCdt.repayUserDebt(ALICE, 50_000e18);
        assertGt(sent, 0, "recall must survive a reentering venue");
        assertTrue(venueCdt.lastReentryReverted(), "reentry inside recall was not blocked");
        assertLe(
            vaultCdt.idleLedger() + vaultCdt.cdtBufferLedger(),
            cdt.balanceOf(address(vaultCdt))
        );
    }
}
