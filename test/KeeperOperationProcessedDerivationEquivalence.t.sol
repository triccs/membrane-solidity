// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {IKeeperExecutionReserveLedger} from "../contracts/interfaces/IKeeperExecutionReserveLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {KeeperExecutionReserveLedger} from "../contracts/vaults/KeeperExecutionReserveLedger.sol";

contract DerivationAsset {
    function decimals() external pure returns (uint8) {
        return 6;
    }
}

contract DerivationFactory {
    address public immutable carryLedgerImplementation;
    address public immutable keeperExecutionReserveLedgerImplementation;

    constructor(address c, address k) {
        carryLedgerImplementation = c;
        keeperExecutionReserveLedgerImplementation = k;
    }

    function carry(address vault, address asset) external returns (address a) {
        a = Clones.clone(carryLedgerImplementation);
        ICuratorCarryLedger(a).initialize(vault, asset, vault);
    }

    function keeper(address vault, address history) external returns (address a) {
        a = Clones.clone(keeperExecutionReserveLedgerImplementation);
        IKeeperExecutionReserveLedger(a).initialize(vault, history);
    }
}

contract KeeperOperationProcessedDerivationEquivalenceTest is Test {
    KeeperExecutionReserveLedger internal ledger;
    CuratorCarryLedger internal history;
    bytes4 constant WITHDRAWAL_FACTS_SELECTOR = 0xcc1c1f17;
    bytes4 constant EXECUTION_FACTS_SELECTOR = 0x82e00331;
    address constant ALICE = address(0xA11CE);

    function setUp() public {
        DerivationFactory factory =
            new DerivationFactory(address(new CuratorCarryLedger()), address(new KeeperExecutionReserveLedger()));
        history = CuratorCarryLedger(factory.carry(address(this), address(new DerivationAsset())));
        ledger = KeeperExecutionReserveLedger(factory.keeper(address(this), address(history)));
        history.recordCurator(ALICE);
    }

    function test_FrozenGetterSelectorsAndDerivedProcessedBit() public {
        assertEq(IKeeperExecutionReserveLedger.withdrawalFacts.selector, WITHDRAWAL_FACTS_SELECTOR);
        assertEq(IKeeperExecutionReserveLedger.executionFacts.selector, EXECUTION_FACTS_SELECTOR);
        assertEq(IKeeperExecutionReserveLedger.recordWithdrawal.selector, bytes4(0x8c094e9f));
        (uint256 amount, bool processed) = ledger.withdrawalFacts(bytes32("w"));
        assertEq(amount, 0);
        assertFalse(processed);
        (amount, processed) = ledger.executionFacts(bytes32("t"), bytes32("e"));
        assertEq(amount, 0);
        assertFalse(processed);

        ledger.recordContribution(bytes32("c"), ALICE, 0, 10);
        ledger.requestWithdrawal(0, 10);
        vm.warp(block.timestamp + 14 days);
        ledger.executeWithdrawal(bytes32("w"), 0, 3);
        ledger.lockBudget(bytes32("t"), bytes32("e"), 4);
        ledger.debitExecution(bytes32("t"), bytes32("e"), 4);
        (amount, processed) = ledger.withdrawalFacts(bytes32("w"));
        assertEq(amount, 3);
        assertTrue(processed);
        (amount, processed) = ledger.executionFacts(bytes32("t"), bytes32("e"));
        assertEq(amount, 4);
        assertTrue(processed);
    }

    function test_OwnerlessLegacySelectorCannotBypassGuardedWithdrawal() public {
        ledger.recordContribution(bytes32("c"), ALICE, 0, 10);
        vm.expectRevert(KeeperExecutionReserveLedger.OwnerlessWithdrawalDisabled.selector);
        ledger.recordWithdrawal(bytes32("w"), 1);
        (uint256 amount, bool processed) = ledger.withdrawalFacts(bytes32("w"));
        assertEq(amount, 0);
        assertFalse(processed);
        assertEq(ledger.availableNative(), 10);
    }
}
