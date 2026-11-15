// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {IPairedRevenueCreditLedger} from "../contracts/interfaces/IPairedRevenueCreditLedger.sol";
import {PairedRevenueCreditLedger} from "../contracts/vaults/PairedRevenueCreditLedger.sol";

contract PairedRevenueCreditFactory {
    address public immutable pairedRevenueCreditLedgerImplementation;

    constructor(address implementation_) {
        pairedRevenueCreditLedgerImplementation = implementation_;
    }

    function deploy(address authority, bytes32 salt) external returns (address deployed) {
        deployed = Clones.cloneDeterministic(pairedRevenueCreditLedgerImplementation, salt);
        PairedRevenueCreditLedger(deployed).initialize(authority);
    }

    function predict(bytes32 salt) external view returns (address) {
        return Clones.predictDeterministicAddress(
            pairedRevenueCreditLedgerImplementation, salt, address(this)
        );
    }
}

contract PairedRevenueCreditLedgerTest is Test {
    PairedRevenueCreditLedger internal implementation;
    PairedRevenueCreditLedger internal ledger;
    PairedRevenueCreditFactory internal factory;

    address internal constant VAULT_A = address(0xA11CE);
    address internal constant VAULT_B = address(0xB0B);
    address internal constant STRANGER = address(0xBAD);

    function setUp() public {
        implementation = new PairedRevenueCreditLedger();
        factory = new PairedRevenueCreditFactory(address(implementation));
        ledger = PairedRevenueCreditLedger(factory.deploy(address(this), bytes32("revenue-credit")));
    }

    function _credit(address origin, bytes32 settlement, uint256 amount) internal {
        assertTrue(ledger.recordCredit(origin, settlement, amount));
    }

    function _assertConserved() internal view {
        (uint256 credited, uint256 consumed, uint256 outstanding, bool conserved) = ledger.conservation();
        assertTrue(conserved);
        assertEq(credited, consumed + outstanding);
    }

    function test_DeterministicCloneInitializationBindsImplementationAndAuthority() public {
        assertEq(address(ledger), factory.predict(bytes32("revenue-credit")));
        assertEq(address(ledger).code.length, 45, "not EIP-1167 runtime");
        assertEq(ledger.implementationSelf(), address(implementation));
        assertEq(ledger.factory(), address(factory));
        assertEq(ledger.authority(), address(this));

        vm.expectRevert(PairedRevenueCreditLedger.DirectImplementationCall.selector);
        implementation.initialize(address(this));
        vm.expectRevert(PairedRevenueCreditLedger.AlreadyInitialized.selector);
        ledger.initialize(address(this));

        address foreign = Clones.clone(address(implementation));
        vm.expectRevert(PairedRevenueCreditLedger.UnauthorizedFactory.selector);
        PairedRevenueCreditLedger(foreign).initialize(address(this));
    }

    function test_InitializationRejectsZeroAndNoCodeAuthority() public {
        vm.expectRevert(PairedRevenueCreditLedger.ZeroAddress.selector);
        factory.deploy(address(0), bytes32("zero"));
        vm.expectRevert(PairedRevenueCreditLedger.ZeroAddress.selector);
        factory.deploy(STRANGER, bytes32("eoa"));
    }

    function test_AllMutationsAreAuthorityBound() public {
        vm.startPrank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PairedRevenueCreditLedger.NotAuthority.selector, STRANGER));
        ledger.recordCredit(VAULT_A, bytes32("settlement"), 1);
        vm.expectRevert(abi.encodeWithSelector(PairedRevenueCreditLedger.NotAuthority.selector, STRANGER));
        ledger.consumeCredit(VAULT_A, bytes32("settlement"), bytes32("consume"), 1);
        vm.stopPrank();
    }

    function test_DuplicateSettlementCannotDoubleCredit() public {
        assertTrue(ledger.recordCredit(VAULT_A, bytes32("settlement"), 100));
        assertFalse(ledger.recordCredit(VAULT_A, bytes32("settlement"), 100));
        vm.expectRevert(
            abi.encodeWithSelector(
                PairedRevenueCreditLedger.CreditConflict.selector, VAULT_A, bytes32("settlement")
            )
        );
        ledger.recordCredit(VAULT_A, bytes32("settlement"), 101);

        assertEq(ledger.totalCreditedNative(), 100);
        assertEq(ledger.totalOutstandingNative(), 100);
        assertEq(ledger.outstandingByOrigin(VAULT_A), 100);
        _assertConserved();
    }

    function test_SameSettlementKeyAtDifferentOriginsRemainsIsolated() public {
        bytes32 settlement = bytes32("shared-upstream-id");
        _credit(VAULT_A, settlement, 40);
        _credit(VAULT_B, settlement, 60);

        ledger.consumeCredit(VAULT_A, settlement, bytes32("consume-a"), 25);
        (IPairedRevenueCreditLedger.Credit memory a, uint256 outstandingA) = ledger.creditOf(VAULT_A, settlement);
        (IPairedRevenueCreditLedger.Credit memory b, uint256 outstandingB) = ledger.creditOf(VAULT_B, settlement);
        assertEq(a.creditedNative, 40);
        assertEq(a.consumedNative, 25);
        assertEq(outstandingA, 15);
        assertEq(b.creditedNative, 60);
        assertEq(b.consumedNative, 0);
        assertEq(outstandingB, 60);
        assertEq(ledger.outstandingByOrigin(VAULT_A), 15);
        assertEq(ledger.outstandingByOrigin(VAULT_B), 60);
        assertEq(ledger.totalOutstandingNative(), 75);
        _assertConserved();
    }

    function test_ConsumptionOnlyDecrementsExactOriginSettlementKey() public {
        _credit(VAULT_A, bytes32("one"), 30);
        _credit(VAULT_A, bytes32("two"), 70);

        ledger.consumeCredit(VAULT_A, bytes32("one"), bytes32("consume-one"), 20);
        (, uint256 one) = ledger.creditOf(VAULT_A, bytes32("one"));
        (, uint256 two) = ledger.creditOf(VAULT_A, bytes32("two"));
        assertEq(one, 10);
        assertEq(two, 70);
        assertEq(ledger.outstandingByOrigin(VAULT_A), 80);

        vm.expectRevert(
            abi.encodeWithSelector(
                PairedRevenueCreditLedger.UnknownCredit.selector, VAULT_B, bytes32("one")
            )
        );
        ledger.consumeCredit(VAULT_B, bytes32("one"), bytes32("wrong-origin"), 1);
        _assertConserved();
    }

    function test_ConsumptionReplayIsIdempotentAndConflictsFail() public {
        _credit(VAULT_A, bytes32("settlement"), 100);
        assertTrue(ledger.consumeCredit(VAULT_A, bytes32("settlement"), bytes32("use"), 40));
        assertFalse(ledger.consumeCredit(VAULT_A, bytes32("settlement"), bytes32("use"), 40));
        vm.expectRevert(
            abi.encodeWithSelector(PairedRevenueCreditLedger.ConsumptionConflict.selector, bytes32("use"))
        );
        ledger.consumeCredit(VAULT_A, bytes32("settlement"), bytes32("use"), 41);

        assertTrue(ledger.consumptionFacts(bytes32("use")) != bytes32(0));
        assertEq(ledger.totalConsumedNative(), 40);
        assertEq(ledger.totalOutstandingNative(), 60);
        _assertConserved();
    }

    function test_ConsumptionIdentityCannotMoveAcrossSourceKeys() public {
        _credit(VAULT_A, bytes32("one"), 50);
        _credit(VAULT_B, bytes32("two"), 50);
        ledger.consumeCredit(VAULT_A, bytes32("one"), bytes32("global-use"), 10);

        vm.expectRevert(
            abi.encodeWithSelector(
                PairedRevenueCreditLedger.ConsumptionConflict.selector, bytes32("global-use")
            )
        );
        ledger.consumeCredit(VAULT_B, bytes32("two"), bytes32("global-use"), 10);
        assertEq(ledger.outstandingByOrigin(VAULT_A), 40);
        assertEq(ledger.outstandingByOrigin(VAULT_B), 50);
        _assertConserved();
    }

    function test_ConsumptionIsCappedByExactCredit() public {
        _credit(VAULT_A, bytes32("settlement"), 10);
        vm.expectRevert(
            abi.encodeWithSelector(PairedRevenueCreditLedger.InsufficientCredit.selector, 11, 10)
        );
        ledger.consumeCredit(VAULT_A, bytes32("settlement"), bytes32("too-much"), 11);
        assertEq(ledger.totalConsumedNative(), 0);
        assertEq(ledger.totalOutstandingNative(), 10);
        assertEq(ledger.consumptionFacts(bytes32("too-much")), bytes32(0));
        _assertConserved();
    }

    function test_InvalidIdentitiesAndAmountsRevert() public {
        vm.expectRevert(PairedRevenueCreditLedger.InvalidIdentity.selector);
        ledger.recordCredit(address(0), bytes32("settlement"), 1);
        vm.expectRevert(PairedRevenueCreditLedger.InvalidIdentity.selector);
        ledger.recordCredit(VAULT_A, bytes32(0), 1);
        vm.expectRevert(PairedRevenueCreditLedger.InvalidAmount.selector);
        ledger.recordCredit(VAULT_A, bytes32("settlement"), 0);

        vm.expectRevert(PairedRevenueCreditLedger.InvalidIdentity.selector);
        ledger.consumeCredit(address(0), bytes32("settlement"), bytes32("consume"), 1);
        vm.expectRevert(PairedRevenueCreditLedger.InvalidIdentity.selector);
        ledger.consumeCredit(VAULT_A, bytes32(0), bytes32("consume"), 1);
        vm.expectRevert(PairedRevenueCreditLedger.InvalidIdentity.selector);
        ledger.consumeCredit(VAULT_A, bytes32("settlement"), bytes32(0), 1);
        vm.expectRevert(PairedRevenueCreditLedger.InvalidAmount.selector);
        ledger.consumeCredit(VAULT_A, bytes32("settlement"), bytes32("consume"), 0);
    }

    function test_MaxLifetimeCreditSupportsFullConsumptionButNoFurtherCredit() public {
        _credit(VAULT_A, bytes32("max"), type(uint256).max);
        assertTrue(
            ledger.consumeCredit(VAULT_A, bytes32("max"), bytes32("consume-max"), type(uint256).max)
        );
        assertEq(ledger.totalCreditedNative(), type(uint256).max);
        assertEq(ledger.totalConsumedNative(), type(uint256).max);
        assertEq(ledger.totalOutstandingNative(), 0);
        _assertConserved();

        vm.expectRevert(stdError.arithmeticError);
        ledger.recordCredit(VAULT_B, bytes32("after-lifetime-max"), 1);

        (IPairedRevenueCreditLedger.Credit memory later, uint256 laterOutstanding) =
            ledger.creditOf(VAULT_B, bytes32("after-lifetime-max"));
        assertEq(later.creditedNative, 0, "reverting credit persisted");
        assertEq(later.consumedNative, 0, "reverting consumption persisted");
        assertEq(laterOutstanding, 0);
        assertEq(ledger.totalCreditedNative(), type(uint256).max);
        assertEq(ledger.totalConsumedNative(), type(uint256).max);
        assertEq(ledger.totalOutstandingNative(), 0);
        assertEq(ledger.outstandingByOrigin(VAULT_B), 0);
        _assertConserved();
    }

    function testFuzz_CreditConsumptionConserves(uint128 creditedSeed, uint128 consumedSeed) public {
        uint256 credited = bound(uint256(creditedSeed), 1, type(uint128).max);
        uint256 consumed = bound(uint256(consumedSeed), 0, credited);
        _credit(VAULT_A, bytes32("settlement"), credited);
        if (consumed != 0) {
            ledger.consumeCredit(VAULT_A, bytes32("settlement"), bytes32("consume"), consumed);
        }
        assertEq(ledger.outstandingByOrigin(VAULT_A), credited - consumed);
        assertEq(ledger.totalOutstandingNative(), credited - consumed);
        _assertConserved();
    }

    function testFuzz_MultiOriginSequencePreservesChecksums(bytes32 seed) public {
        uint256[4] memory expected;
        address[4] memory origins = [VAULT_A, VAULT_B, address(0xCA1), address(0xDAD)];
        for (uint256 i; i < 32; ++i) {
            uint256 random = uint256(keccak256(abi.encode(seed, i)));
            uint256 originIndex = random % origins.length;
            uint256 amount = ((random >> 16) % 1e24) + 1;
            bytes32 settlement = keccak256(abi.encode("settlement", i));
            _credit(origins[originIndex], settlement, amount);
            expected[originIndex] += amount;
            if ((random >> 8) & 1 == 1) {
                uint256 consumed = ((random >> 64) % amount) + 1;
                ledger.consumeCredit(
                    origins[originIndex], settlement, keccak256(abi.encode("consume", i)), consumed
                );
                expected[originIndex] -= consumed;
            }
            _assertConserved();
        }
        uint256 expectedGlobal;
        for (uint256 i; i < origins.length; ++i) {
            assertEq(ledger.outstandingByOrigin(origins[i]), expected[i]);
            expectedGlobal += expected[i];
        }
        assertEq(ledger.totalOutstandingNative(), expectedGlobal);
    }
}
