// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";

import {IPositionCarryExposureLedger} from "../contracts/interfaces/IPositionCarryExposureLedger.sol";
import {PositionCarryExposureLedger} from "../contracts/vaults/PositionCarryExposureLedger.sol";

contract PositionExposureVaultMock {
    fallback() external payable {
        revert("NO_CALLS");
    }
}

contract PositionCarryExposureLedgerTest is Test {
    PositionCarryExposureLedger internal ledger;
    PositionExposureVaultMock internal vaultA;
    PositionExposureVaultMock internal vaultB;

    address internal constant STRANGER = address(0xBAD);
    uint256 internal constant POSITION_A = 11;
    uint256 internal constant POSITION_B = 22;

    function setUp() public {
        ledger = new PositionCarryExposureLedger(address(this));
        vaultA = new PositionExposureVaultMock();
        vaultB = new PositionExposureVaultMock();
    }

    function _add(bytes32 incrementId, uint256 positionId, address vault, uint256 amount) internal {
        assertTrue(ledger.recordIncrement(incrementId, positionId, vault, amount));
    }

    function _recover(bytes32 recoveryId, bytes32 incrementId, uint256 amount) internal {
        assertTrue(ledger.recordRecovery(recoveryId, incrementId, amount));
    }

    function _assertConservation(IPositionCarryExposureLedger.Conservation memory values) internal pure {
        assertTrue(values.conserved);
        assertEq(values.originalExposure, values.retiredExposure + values.liveExposure);
    }

    function test_ConstructorBindsImmutableCodeCoordinatorAndRejectsInvalidCoordinator() public {
        assertEq(ledger.coordinator(), address(this));

        vm.expectRevert(PositionCarryExposureLedger.ZeroAddress.selector);
        new PositionCarryExposureLedger(address(0));

        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.AddressHasNoCode.selector, STRANGER));
        new PositionCarryExposureLedger(STRANGER);
    }

    function test_AllMutationsAreCoordinatorBound() public {
        vm.startPrank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.NotCoordinator.selector, STRANGER));
        ledger.recordIncrement(bytes32("increment"), POSITION_A, address(vaultA), 1);
        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.NotCoordinator.selector, STRANGER));
        ledger.recordRecovery(bytes32("recovery"), bytes32("increment"), 1);
        vm.stopPrank();
    }

    function test_IncrementGuardsZeroIdentityAmountAndVaultCode() public {
        vm.expectRevert(PositionCarryExposureLedger.InvalidIdentity.selector);
        ledger.recordIncrement(bytes32(0), POSITION_A, address(vaultA), 1);
        vm.expectRevert(PositionCarryExposureLedger.InvalidIdentity.selector);
        ledger.recordIncrement(bytes32("id"), 0, address(vaultA), 1);
        vm.expectRevert(PositionCarryExposureLedger.ZeroAddress.selector);
        ledger.recordIncrement(bytes32("id"), POSITION_A, address(0), 1);
        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.AddressHasNoCode.selector, STRANGER));
        ledger.recordIncrement(bytes32("id"), POSITION_A, STRANGER, 1);
        vm.expectRevert(PositionCarryExposureLedger.InvalidAmount.selector);
        ledger.recordIncrement(bytes32("id"), POSITION_A, address(vaultA), 0);
    }

    function test_RecoveryGuardsZeroIdentityAmountAndUnknownIncrement() public {
        vm.expectRevert(PositionCarryExposureLedger.InvalidIdentity.selector);
        ledger.recordRecovery(bytes32(0), bytes32("increment"), 1);
        vm.expectRevert(PositionCarryExposureLedger.InvalidIdentity.selector);
        ledger.recordRecovery(bytes32("recovery"), bytes32(0), 1);
        vm.expectRevert(PositionCarryExposureLedger.InvalidAmount.selector);
        ledger.recordRecovery(bytes32("recovery"), bytes32("increment"), 0);
        vm.expectRevert(
            abi.encodeWithSelector(PositionCarryExposureLedger.UnknownIncrement.selector, bytes32("missing"))
        );
        ledger.recordRecovery(bytes32("recovery"), bytes32("missing"), 1);
        assertFalse(ledger.recoveryIdUsed(bytes32("recovery")));
    }

    function test_IncrementReplayIsIdempotentAndConflictingReuseReverts() public {
        bytes32 id = bytes32("permanent-increment");
        assertTrue(ledger.recordIncrement(id, POSITION_A, address(vaultA), 100));
        assertFalse(ledger.recordIncrement(id, POSITION_A, address(vaultA), 100));

        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.IncrementConflict.selector, id));
        ledger.recordIncrement(id, POSITION_A, address(vaultA), 101);
        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.IncrementConflict.selector, id));
        ledger.recordIncrement(id, POSITION_B, address(vaultA), 100);
        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.IncrementConflict.selector, id));
        ledger.recordIncrement(id, POSITION_A, address(vaultB), 100);

        assertTrue(ledger.incrementIdUsed(id));
        assertEq(ledger.totalOriginalExposure(), 100);
        assertEq(ledger.totalLiveExposure(), 100);
    }

    function test_RecoveryReplayIsIdempotentAndCannotMoveAcrossIncrement() public {
        bytes32 lotA = bytes32("lot-a");
        bytes32 lotB = bytes32("lot-b");
        bytes32 recovery = bytes32("permanent-recovery");
        _add(lotA, POSITION_A, address(vaultA), 100);
        _add(lotB, POSITION_B, address(vaultB), 100);

        assertTrue(ledger.recordRecovery(recovery, lotA, 40));
        assertFalse(ledger.recordRecovery(recovery, lotA, 40));
        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.RecoveryConflict.selector, recovery));
        ledger.recordRecovery(recovery, lotA, 41);
        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.RecoveryConflict.selector, recovery));
        ledger.recordRecovery(recovery, lotB, 40);

        assertTrue(ledger.recoveryIdUsed(recovery));
        assertEq(ledger.liveByPosition(POSITION_A), 60);
        assertEq(ledger.liveByPosition(POSITION_B), 100);
    }

    function test_TwoPositionsInSameVaultRemainIsolated() public {
        bytes32 lotA = bytes32("position-a");
        bytes32 lotB = bytes32("position-b");
        _add(lotA, POSITION_A, address(vaultA), 90);
        _add(lotB, POSITION_B, address(vaultA), 110);
        _recover(bytes32("recover-a"), lotA, 35);

        assertEq(ledger.liveByPositionVault(POSITION_A, address(vaultA)), 55);
        assertEq(ledger.retiredByPositionVault(POSITION_A, address(vaultA)), 35);
        assertEq(ledger.liveByPositionVault(POSITION_B, address(vaultA)), 110);
        assertEq(ledger.retiredByPositionVault(POSITION_B, address(vaultA)), 0);
        assertEq(ledger.liveByVault(address(vaultA)), 165);
        assertEq(ledger.retiredByVault(address(vaultA)), 35);
        _assertConservation(ledger.positionConservation(POSITION_A));
        _assertConservation(ledger.positionConservation(POSITION_B));
        _assertConservation(ledger.vaultConservation(address(vaultA)));
        _assertConservation(ledger.globalConservation());
    }

    function test_OnePositionAcrossMultipleVaultsAndLotsRemainsExact() public {
        bytes32 a1 = bytes32("a-1");
        bytes32 a2 = bytes32("a-2");
        bytes32 b1 = bytes32("b-1");
        _add(a1, POSITION_A, address(vaultA), 30);
        _add(a2, POSITION_A, address(vaultA), 70);
        _add(b1, POSITION_A, address(vaultB), 50);
        _recover(bytes32("ra1"), a1, 10);
        _recover(bytes32("ra2"), a2, 60);
        _recover(bytes32("rb1"), b1, 5);

        assertEq(ledger.originalByPosition(POSITION_A), 150);
        assertEq(ledger.retiredByPosition(POSITION_A), 75);
        assertEq(ledger.liveByPosition(POSITION_A), 75);
        assertEq(ledger.liveByPositionVault(POSITION_A, address(vaultA)), 30);
        assertEq(ledger.liveByPositionVault(POSITION_A, address(vaultB)), 45);

        (IPositionCarryExposureLedger.ExposureIncrement memory first, uint256 firstLive) = ledger.increment(a1);
        assertEq(first.positionId, POSITION_A);
        assertEq(first.sourceVault, address(vaultA));
        assertEq(first.originalExposure, 30);
        assertEq(first.retiredExposure, 10);
        assertEq(firstLive, 20);
        _assertConservation(ledger.incrementConservation(a1));
        _assertConservation(ledger.positionVaultConservation(POSITION_A, address(vaultA)));
        _assertConservation(ledger.positionVaultConservation(POSITION_A, address(vaultB)));
        _assertConservation(ledger.positionConservation(POSITION_A));
        _assertConservation(ledger.globalConservation());
    }

    function test_PartialThenFullRetirementNeverDeletesOrReassignsLot() public {
        bytes32 id = bytes32("immutable-lot");
        _add(id, POSITION_A, address(vaultA), 73);
        _recover(bytes32("partial"), id, 13);
        _recover(bytes32("final"), id, 60);

        (IPositionCarryExposureLedger.ExposureIncrement memory facts, uint256 live) = ledger.increment(id);
        assertEq(facts.positionId, POSITION_A);
        assertEq(facts.sourceVault, address(vaultA));
        assertEq(facts.originalExposure, 73);
        assertEq(facts.retiredExposure, 73);
        assertEq(live, 0);
        assertTrue(ledger.incrementIdUsed(id));
        assertEq(ledger.totalOriginalExposure(), 73);
        assertEq(ledger.totalRetiredExposure(), 73);
        assertEq(ledger.totalLiveExposure(), 0);

        assertFalse(ledger.recordIncrement(id, POSITION_A, address(vaultA), 73));
        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.IncrementConflict.selector, id));
        ledger.recordIncrement(id, POSITION_B, address(vaultB), 73);
        _assertConservation(ledger.incrementConservation(id));
        _assertConservation(ledger.globalConservation());
    }

    function test_FailedAndZeroRecoveryPreserveEveryFactAndAggregate() public {
        bytes32 id = bytes32("preserved-lot");
        _add(id, POSITION_A, address(vaultA), 50);

        vm.expectRevert(PositionCarryExposureLedger.InvalidAmount.selector);
        ledger.recordRecovery(bytes32("zero"), id, 0);
        vm.expectRevert(
            abi.encodeWithSelector(PositionCarryExposureLedger.RecoveryExceedsLiveExposure.selector, id, 51, 50)
        );
        ledger.recordRecovery(bytes32("too-much"), id, 51);

        (, uint256 live) = ledger.increment(id);
        assertEq(live, 50);
        assertEq(ledger.totalRetiredExposure(), 0);
        assertEq(ledger.totalLiveExposure(), 50);
        assertFalse(ledger.recoveryIdUsed(bytes32("zero")));
        assertFalse(ledger.recoveryIdUsed(bytes32("too-much")));
        _assertConservation(ledger.globalConservation());
    }

    function test_OverRetirementAfterPartialRecoveryRollsBack() public {
        bytes32 id = bytes32("partial-lot");
        _add(id, POSITION_A, address(vaultA), 50);
        _recover(bytes32("first"), id, 20);

        vm.expectRevert(
            abi.encodeWithSelector(PositionCarryExposureLedger.RecoveryExceedsLiveExposure.selector, id, 31, 30)
        );
        ledger.recordRecovery(bytes32("failed"), id, 31);
        assertFalse(ledger.recoveryIdUsed(bytes32("failed")));
        assertEq(ledger.totalRetiredExposure(), 20);
        assertEq(ledger.totalLiveExposure(), 30);
        assertEq(ledger.retiredByPositionVault(POSITION_A, address(vaultA)), 20);
        assertEq(ledger.liveByPositionVault(POSITION_A, address(vaultA)), 30);
    }

    function test_AmountsAreOpaqueNativeUnitsWithNoDecimalAssumption() public {
        // Representative 0-, 2-, 6-, 8-, 18-, and 30-decimal-scale units.
        uint256[6] memory amounts = [uint256(1), 123, 1_234_567, 123_456_789, 1.23456789e18, 1.23456789e30];
        uint256 total;
        for (uint256 i; i < amounts.length; ++i) {
            bytes32 id = bytes32(i + 1);
            _add(id, POSITION_A, address(vaultA), amounts[i]);
            uint256 retired = amounts[i] / 3;
            if (retired != 0) _recover(bytes32(i + 101), id, retired);
            total += amounts[i];
        }
        assertEq(ledger.totalOriginalExposure(), total);
        assertEq(ledger.originalByPosition(POSITION_A), total);
        _assertConservation(ledger.globalConservation());
    }

    function test_OverflowRevertsAllPermanentIdentityAndAggregateWrites() public {
        _add(bytes32("max"), POSITION_A, address(vaultA), type(uint256).max);

        vm.expectRevert(stdError.arithmeticError);
        ledger.recordIncrement(bytes32("overflow"), POSITION_B, address(vaultB), 1);

        assertFalse(ledger.incrementIdUsed(bytes32("overflow")));
        (IPositionCarryExposureLedger.ExposureIncrement memory failed, uint256 failedLive) =
            ledger.increment(bytes32("overflow"));
        assertEq(failed.positionId, 0);
        assertEq(failed.sourceVault, address(0));
        assertEq(failed.originalExposure, 0);
        assertEq(failed.retiredExposure, 0);
        assertEq(failedLive, 0);
        assertEq(ledger.originalByPosition(POSITION_B), 0);
        assertEq(ledger.originalByVault(address(vaultB)), 0);
        assertEq(ledger.totalOriginalExposure(), type(uint256).max);
        assertEq(ledger.totalLiveExposure(), type(uint256).max);
        _assertConservation(ledger.globalConservation());
    }

    function test_ClearedMaxCycleLeavesLaterPositionAndVaultBlockedByLifetimeOriginalTotal() public {
        _add(bytes32("max-cycle"), POSITION_A, address(vaultA), type(uint256).max);
        _recover(bytes32("clear-max-cycle"), bytes32("max-cycle"), type(uint256).max);
        assertEq(ledger.totalLiveExposure(), 0);

        vm.expectRevert(stdError.arithmeticError);
        ledger.recordIncrement(bytes32("later"), POSITION_B, address(vaultB), 1);

        assertFalse(ledger.incrementIdUsed(bytes32("later")), "failed identity persisted");
        (IPositionCarryExposureLedger.ExposureIncrement memory failed, uint256 failedLive) =
            ledger.increment(bytes32("later"));
        assertEq(failed.positionId, 0);
        assertEq(failed.sourceVault, address(0));
        assertEq(failed.originalExposure, 0);
        assertEq(failed.retiredExposure, 0);
        assertEq(failedLive, 0);
        assertEq(ledger.originalByPosition(POSITION_B), 0, "failed position original persisted");
        assertEq(ledger.originalByVault(address(vaultB)), 0, "failed vault original persisted");
        assertEq(ledger.totalOriginalExposure(), type(uint256).max);
        assertEq(ledger.totalRetiredExposure(), type(uint256).max);
        assertEq(ledger.totalLiveExposure(), 0);
        _assertConservation(ledger.globalConservation());
    }

    function test_LedgerNeverCallsVaultAndHasNoCustodyOrArbitraryCallSurface() public {
        // The vault reverts on every call, but code-presence validation and fact
        // recording succeed because the ledger never invokes it.
        _add(bytes32("no-call"), POSITION_A, address(vaultA), 10);
        _recover(bytes32("no-call-recovery"), bytes32("no-call"), 4);
        assertEq(address(ledger).balance, 0);

        vm.deal(address(this), 1 ether);
        (bool paid,) = address(ledger).call{value: 1}("");
        assertFalse(paid, "ledger unexpectedly accepted native custody");
        assertEq(address(ledger).balance, 0);

        (bool arbitrary,) =
            address(ledger).call(abi.encodeWithSignature("execute(address,bytes)", address(vaultA), hex"1234"));
        assertFalse(arbitrary, "ledger unexpectedly exposed arbitrary calls");
    }

    function testFuzz_FragmentationAndPartitionPreserveAggregates(
        uint128 totalSeed,
        uint128 splitSeed,
        uint128 retiredSeed
    ) public {
        uint256 total = bound(uint256(totalSeed), 2, type(uint128).max);
        uint256 first = bound(uint256(splitSeed), 1, total - 1);
        uint256 second = total - first;
        uint256 retired = bound(uint256(retiredSeed), 0, total);

        PositionCarryExposureLedger whole = new PositionCarryExposureLedger(address(this));
        PositionCarryExposureLedger fragmented = new PositionCarryExposureLedger(address(this));
        assertTrue(whole.recordIncrement(bytes32("whole"), POSITION_A, address(vaultA), total));
        assertTrue(fragmented.recordIncrement(bytes32("first"), POSITION_A, address(vaultA), first));
        assertTrue(fragmented.recordIncrement(bytes32("second"), POSITION_A, address(vaultA), second));

        if (retired != 0) {
            whole.recordRecovery(bytes32("whole-r"), bytes32("whole"), retired);
            uint256 fromFirst = retired > first ? first : retired;
            if (fromFirst != 0) {
                fragmented.recordRecovery(bytes32("first-r"), bytes32("first"), fromFirst);
            }
            uint256 fromSecond = retired - fromFirst;
            if (fromSecond != 0) {
                fragmented.recordRecovery(bytes32("second-r"), bytes32("second"), fromSecond);
            }
        }

        assertEq(fragmented.totalOriginalExposure(), whole.totalOriginalExposure());
        assertEq(fragmented.totalRetiredExposure(), whole.totalRetiredExposure());
        assertEq(fragmented.totalLiveExposure(), whole.totalLiveExposure());
        assertEq(fragmented.originalByPosition(POSITION_A), whole.originalByPosition(POSITION_A));
        assertEq(fragmented.retiredByPosition(POSITION_A), whole.retiredByPosition(POSITION_A));
        assertEq(fragmented.liveByPosition(POSITION_A), whole.liveByPosition(POSITION_A));
        _assertConservation(whole.globalConservation());
        _assertConservation(fragmented.globalConservation());
    }

    function testFuzz_MultiPositionVaultSequenceConserves(bytes32 seed) public {
        uint256[4] memory original;
        uint256[4] memory retired;
        address[2] memory vaults = [address(vaultA), address(vaultB)];

        for (uint256 i; i < 24; ++i) {
            uint256 random = uint256(keccak256(abi.encode(seed, i)));
            uint256 positionIndex = random & 1;
            uint256 vaultIndex = (random >> 1) & 1;
            uint256 aggregateIndex = positionIndex * 2 + vaultIndex;
            uint256 amount = ((random >> 32) % 1e30) + 1;
            uint256 recovered = (random >> 160) % (amount + 1);
            uint256 positionId = positionIndex == 0 ? POSITION_A : POSITION_B;
            bytes32 incrementId = bytes32(i + 1);

            _add(incrementId, positionId, vaults[vaultIndex], amount);
            original[aggregateIndex] += amount;
            if (recovered != 0) {
                _recover(bytes32(i + 101), incrementId, recovered);
                retired[aggregateIndex] += recovered;
            }

            _assertConservation(ledger.incrementConservation(incrementId));
            _assertConservation(ledger.globalConservation());
        }

        uint256 expectedOriginal;
        uint256 expectedRetired;
        for (uint256 p; p < 2; ++p) {
            uint256 positionId = p == 0 ? POSITION_A : POSITION_B;
            uint256 positionOriginal;
            uint256 positionRetired;
            for (uint256 v; v < 2; ++v) {
                uint256 index = p * 2 + v;
                assertEq(ledger.originalByPositionVault(positionId, vaults[v]), original[index]);
                assertEq(ledger.retiredByPositionVault(positionId, vaults[v]), retired[index]);
                assertEq(ledger.liveByPositionVault(positionId, vaults[v]), original[index] - retired[index]);
                _assertConservation(ledger.positionVaultConservation(positionId, vaults[v]));
                positionOriginal += original[index];
                positionRetired += retired[index];
            }
            assertEq(ledger.originalByPosition(positionId), positionOriginal);
            assertEq(ledger.retiredByPosition(positionId), positionRetired);
            assertEq(ledger.liveByPosition(positionId), positionOriginal - positionRetired);
            _assertConservation(ledger.positionConservation(positionId));
            expectedOriginal += positionOriginal;
            expectedRetired += positionRetired;
        }

        for (uint256 v; v < 2; ++v) {
            uint256 vaultOriginal = original[v] + original[2 + v];
            uint256 vaultRetired = retired[v] + retired[2 + v];
            assertEq(ledger.originalByVault(vaults[v]), vaultOriginal);
            assertEq(ledger.retiredByVault(vaults[v]), vaultRetired);
            assertEq(ledger.liveByVault(vaults[v]), vaultOriginal - vaultRetired);
            _assertConservation(ledger.vaultConservation(vaults[v]));
        }

        assertEq(ledger.totalOriginalExposure(), expectedOriginal);
        assertEq(ledger.totalRetiredExposure(), expectedRetired);
        assertEq(ledger.totalLiveExposure(), expectedOriginal - expectedRetired);
    }

    function testGas_ColdIncrementAndRecovery() public {
        uint256 beforeIncrement = gasleft();
        ledger.recordIncrement(bytes32("gas-lot"), POSITION_A, address(vaultA), 1e18);
        emit log_named_uint("cold increment gas", beforeIncrement - gasleft());

        uint256 beforeRecovery = gasleft();
        ledger.recordRecovery(bytes32("gas-recovery"), bytes32("gas-lot"), 1e17);
        emit log_named_uint("cold recovery gas", beforeRecovery - gasleft());
    }
}
