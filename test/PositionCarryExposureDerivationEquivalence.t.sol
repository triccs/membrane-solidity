// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {IPositionCarryExposureLedger} from "../contracts/interfaces/IPositionCarryExposureLedger.sol";
import {PositionCarryExposureLedger} from "../contracts/vaults/PositionCarryExposureLedger.sol";

contract DerivationExposureVaultMock {}

/// @dev Independent reference model that retains the four legacy live mirrors.
contract LegacyPositionCarryExposureModel {
    uint256 public totalOriginalExposure;
    uint256 public totalRetiredExposure;
    uint256 public totalLiveExposure;

    mapping(uint256 positionId => mapping(address sourceVault => uint256 amount)) public originalByPositionVault;
    mapping(uint256 positionId => mapping(address sourceVault => uint256 amount)) public retiredByPositionVault;
    mapping(uint256 positionId => mapping(address sourceVault => uint256 amount)) public liveByPositionVault;

    mapping(uint256 positionId => uint256 amount) public originalByPosition;
    mapping(uint256 positionId => uint256 amount) public retiredByPosition;
    mapping(uint256 positionId => uint256 amount) public liveByPosition;

    mapping(address sourceVault => uint256 amount) public originalByVault;
    mapping(address sourceVault => uint256 amount) public retiredByVault;
    mapping(address sourceVault => uint256 amount) public liveByVault;

    mapping(bytes32 incrementId => IPositionCarryExposureLedger.ExposureIncrement facts) private _increments;

    function recordIncrement(bytes32 incrementId, uint256 positionId, address sourceVault, uint256 exposure) external {
        IPositionCarryExposureLedger.ExposureIncrement storage facts = _increments[incrementId];
        require(facts.originalExposure == 0, "MODEL_INCREMENT_REUSE");
        facts.positionId = positionId;
        facts.sourceVault = sourceVault;
        facts.originalExposure = exposure;

        totalOriginalExposure += exposure;
        totalLiveExposure += exposure;
        originalByPositionVault[positionId][sourceVault] += exposure;
        liveByPositionVault[positionId][sourceVault] += exposure;
        originalByPosition[positionId] += exposure;
        liveByPosition[positionId] += exposure;
        originalByVault[sourceVault] += exposure;
        liveByVault[sourceVault] += exposure;
    }

    function recordRecovery(bytes32 incrementId, uint256 recoveredExposure) external {
        IPositionCarryExposureLedger.ExposureIncrement storage facts = _increments[incrementId];
        uint256 live = facts.originalExposure - facts.retiredExposure;
        require(recoveredExposure <= live, "MODEL_OVER_RETIREMENT");

        facts.retiredExposure += recoveredExposure;
        uint256 positionId = facts.positionId;
        address sourceVault = facts.sourceVault;
        totalRetiredExposure += recoveredExposure;
        totalLiveExposure -= recoveredExposure;
        retiredByPositionVault[positionId][sourceVault] += recoveredExposure;
        liveByPositionVault[positionId][sourceVault] -= recoveredExposure;
        retiredByPosition[positionId] += recoveredExposure;
        liveByPosition[positionId] -= recoveredExposure;
        retiredByVault[sourceVault] += recoveredExposure;
        liveByVault[sourceVault] -= recoveredExposure;
    }

    function increment(bytes32 incrementId)
        external
        view
        returns (IPositionCarryExposureLedger.ExposureIncrement memory facts, uint256 liveExposure)
    {
        facts = _increments[incrementId];
        liveExposure = facts.originalExposure - facts.retiredExposure;
    }

    function incrementConservation(bytes32 incrementId)
        external
        view
        returns (IPositionCarryExposureLedger.Conservation memory values)
    {
        IPositionCarryExposureLedger.ExposureIncrement storage facts = _increments[incrementId];
        values = _conservation(facts.originalExposure, facts.retiredExposure);
    }

    function positionVaultConservation(uint256 positionId, address sourceVault)
        external
        view
        returns (IPositionCarryExposureLedger.Conservation memory values)
    {
        values = _conservation(
            originalByPositionVault[positionId][sourceVault], retiredByPositionVault[positionId][sourceVault]
        );
        values.conserved = values.conserved && values.liveExposure == liveByPositionVault[positionId][sourceVault];
    }

    function positionConservation(uint256 positionId)
        external
        view
        returns (IPositionCarryExposureLedger.Conservation memory values)
    {
        values = _conservation(originalByPosition[positionId], retiredByPosition[positionId]);
        values.conserved = values.conserved && values.liveExposure == liveByPosition[positionId];
    }

    function vaultConservation(address sourceVault)
        external
        view
        returns (IPositionCarryExposureLedger.Conservation memory values)
    {
        values = _conservation(originalByVault[sourceVault], retiredByVault[sourceVault]);
        values.conserved = values.conserved && values.liveExposure == liveByVault[sourceVault];
    }

    function globalConservation() external view returns (IPositionCarryExposureLedger.Conservation memory values) {
        values = _conservation(totalOriginalExposure, totalRetiredExposure);
        values.conserved = values.conserved && values.liveExposure == totalLiveExposure;
    }

    function _conservation(uint256 original, uint256 retired)
        private
        pure
        returns (IPositionCarryExposureLedger.Conservation memory values)
    {
        values.originalExposure = original;
        values.retiredExposure = retired;
        if (retired > original) return values;
        values.liveExposure = original - retired;
        values.conserved = true;
    }
}

contract PositionCarryExposureDerivationEquivalenceTest is Test {
    PositionCarryExposureLedger internal ledger;
    LegacyPositionCarryExposureModel internal legacy;
    DerivationExposureVaultMock internal vaultA;
    DerivationExposureVaultMock internal vaultB;

    uint256 internal constant POSITION_A = 11;
    uint256 internal constant POSITION_B = 22;

    function setUp() public {
        ledger = new PositionCarryExposureLedger(address(this));
        legacy = new LegacyPositionCarryExposureModel();
        vaultA = new DerivationExposureVaultMock();
        vaultB = new DerivationExposureVaultMock();
    }

    function testFuzz_AllFiveDerivedViewsMatchLegacyMirrorsAfterEveryMutation(bytes32 seed) public {
        bytes32[12] memory incrementIds;

        for (uint256 i; i < incrementIds.length; ++i) {
            uint256 random = uint256(keccak256(abi.encode(seed, i)));
            uint256 positionId = random & 1 == 0 ? POSITION_A : POSITION_B;
            address sourceVault = random >> 1 & 1 == 0 ? address(vaultA) : address(vaultB);
            uint256 exposure = (random >> 32) % 1e24 + 1;
            bytes32 incrementId = keccak256(abi.encode("increment", seed, i));
            incrementIds[i] = incrementId;

            _recordIncrement(incrementId, positionId, sourceVault, exposure);
            _assertAllDerivedViews(incrementIds, i + 1);

            uint256 firstRecovery = (random >> 128) % (exposure + 1);
            if (firstRecovery != 0) {
                _recordRecovery(keccak256(abi.encode("first", seed, i)), incrementId, firstRecovery);
                _assertAllDerivedViews(incrementIds, i + 1);
            }

            uint256 remaining = exposure - firstRecovery;
            uint256 secondRecovery = remaining == 0 ? 0 : (random >> 192) % (remaining + 1);
            if (secondRecovery != 0) {
                _recordRecovery(keccak256(abi.encode("second", seed, i)), incrementId, secondRecovery);
                _assertAllDerivedViews(incrementIds, i + 1);
            }
        }
    }

    function test_OrdinaryClearThenLaterIncrementKeepsClearedHistoryAndDerivesNewLiveExposure() public {
        bytes32 first = bytes32("ordinary-clear");
        bytes32 later = bytes32("later-increment");
        bytes32[12] memory incrementIds;
        incrementIds[0] = first;
        incrementIds[1] = later;

        _recordIncrement(first, POSITION_A, address(vaultA), 100);
        _assertAllDerivedViews(incrementIds, 1);
        _recordRecovery(bytes32("clear"), first, 100);
        _assertAllDerivedViews(incrementIds, 1);
        _recordIncrement(later, POSITION_A, address(vaultA), 7);
        _assertAllDerivedViews(incrementIds, 2);

        assertEq(ledger.totalOriginalExposure(), 107);
        assertEq(ledger.totalRetiredExposure(), 100);
        assertEq(ledger.totalLiveExposure(), 7);
        assertEq(ledger.liveByPositionVault(POSITION_A, address(vaultA)), 7);
        assertEq(ledger.liveByPosition(POSITION_A), 7);
        assertEq(ledger.liveByVault(address(vaultA)), 7);
        (, uint256 firstLive) = ledger.increment(first);
        (, uint256 laterLive) = ledger.increment(later);
        assertEq(firstLive, 0);
        assertEq(laterLive, 7);
    }

    function test_NearMaxPartialRetirementDerivesEveryLiveViewWithoutSaturationRepair() public {
        bytes32 incrementId = bytes32("near-max");
        bytes32[12] memory incrementIds;
        incrementIds[0] = incrementId;

        _recordIncrement(incrementId, POSITION_A, address(vaultA), type(uint256).max);
        _assertAllDerivedViews(incrementIds, 1);
        _recordRecovery(bytes32("near-max-recovery"), incrementId, type(uint256).max - 1);
        _assertAllDerivedViews(incrementIds, 1);

        (, uint256 incrementLive) = ledger.increment(incrementId);
        assertEq(incrementLive, 1);
        assertEq(ledger.liveByPositionVault(POSITION_A, address(vaultA)), 1);
        assertEq(ledger.liveByPosition(POSITION_A), 1);
        assertEq(ledger.liveByVault(address(vaultA)), 1);
        assertEq(ledger.totalLiveExposure(), 1);
        assertEq(ledger.totalOriginalExposure(), type(uint256).max);
        assertEq(ledger.totalRetiredExposure(), type(uint256).max - 1);
    }

    function test_ReplayConflictAndFailedOverRetirementPreserveCompleteSnapshot() public {
        bytes32 incrementA = bytes32("snapshot-a");
        bytes32 incrementB = bytes32("snapshot-b");
        bytes32 recovery = bytes32("snapshot-recovery");
        bytes32 failedRecovery = bytes32("failed-over-retirement");
        _recordIncrement(incrementA, POSITION_A, address(vaultA), 100);
        _recordIncrement(incrementB, POSITION_B, address(vaultB), 80);
        _recordRecovery(recovery, incrementA, 40);

        bytes32 beforeState = _completeSnapshot(incrementA, incrementB, recovery, failedRecovery);
        assertFalse(ledger.recordIncrement(incrementA, POSITION_A, address(vaultA), 100));
        assertEq(_completeSnapshot(incrementA, incrementB, recovery, failedRecovery), beforeState);

        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.IncrementConflict.selector, incrementA));
        ledger.recordIncrement(incrementA, POSITION_A, address(vaultA), 101);
        assertEq(_completeSnapshot(incrementA, incrementB, recovery, failedRecovery), beforeState);

        assertFalse(ledger.recordRecovery(recovery, incrementA, 40));
        assertEq(_completeSnapshot(incrementA, incrementB, recovery, failedRecovery), beforeState);

        vm.expectRevert(abi.encodeWithSelector(PositionCarryExposureLedger.RecoveryConflict.selector, recovery));
        ledger.recordRecovery(recovery, incrementB, 40);
        assertEq(_completeSnapshot(incrementA, incrementB, recovery, failedRecovery), beforeState);

        vm.expectRevert(
            abi.encodeWithSelector(PositionCarryExposureLedger.RecoveryExceedsLiveExposure.selector, incrementA, 61, 60)
        );
        ledger.recordRecovery(failedRecovery, incrementA, 61);
        assertEq(_completeSnapshot(incrementA, incrementB, recovery, failedRecovery), beforeState);
    }

    function test_UnknownScopesReturnZeroForAllFiveDerivedViews() public view {
        bytes32 unknownIncrement = bytes32("unknown");
        uint256 unknownPosition = 999;
        address unknownVault = address(0xBEEF);

        (IPositionCarryExposureLedger.ExposureIncrement memory facts, uint256 incrementLive) =
            ledger.increment(unknownIncrement);
        assertEq(facts.positionId, 0);
        assertEq(facts.sourceVault, address(0));
        assertEq(facts.originalExposure, 0);
        assertEq(facts.retiredExposure, 0);
        assertEq(incrementLive, 0);
        assertEq(ledger.liveByPositionVault(unknownPosition, unknownVault), 0);
        assertEq(ledger.liveByPosition(unknownPosition), 0);
        assertEq(ledger.liveByVault(unknownVault), 0);
        assertEq(ledger.totalLiveExposure(), 0);
        _assertConserved(ledger.incrementConservation(unknownIncrement));
        _assertConserved(ledger.positionVaultConservation(unknownPosition, unknownVault));
        _assertConserved(ledger.positionConservation(unknownPosition));
        _assertConserved(ledger.vaultConservation(unknownVault));
        _assertConserved(ledger.globalConservation());
    }

    function test_ConservationViewsCannotSwapScopesOrZeroDerivedFields() public {
        bytes32[12] memory incrementIds;
        incrementIds[0] = bytes32("a-a");
        incrementIds[1] = bytes32("a-b");
        incrementIds[2] = bytes32("b-a");
        incrementIds[3] = bytes32("b-b");

        _recordIncrement(incrementIds[0], POSITION_A, address(vaultA), 100);
        _assertAllDerivedViews(incrementIds, 1);
        _recordRecovery(bytes32("r-a-a"), incrementIds[0], 10);
        _assertAllDerivedViews(incrementIds, 1);
        _recordIncrement(incrementIds[1], POSITION_A, address(vaultB), 40);
        _assertAllDerivedViews(incrementIds, 2);
        _recordRecovery(bytes32("r-a-b"), incrementIds[1], 20);
        _assertAllDerivedViews(incrementIds, 2);
        _recordIncrement(incrementIds[2], POSITION_B, address(vaultA), 70);
        _assertAllDerivedViews(incrementIds, 3);
        _recordRecovery(bytes32("r-b-a"), incrementIds[2], 30);
        _assertAllDerivedViews(incrementIds, 3);
        _recordIncrement(incrementIds[3], POSITION_B, address(vaultB), 9);
        _assertAllDerivedViews(incrementIds, 4);

        _assertConservationValues(ledger.incrementConservation(incrementIds[0]), 100, 10, 90);
        _assertConservationValues(ledger.positionVaultConservation(POSITION_A, address(vaultA)), 100, 10, 90);
        _assertConservationValues(ledger.positionVaultConservation(POSITION_A, address(vaultB)), 40, 20, 20);
        _assertConservationValues(ledger.positionVaultConservation(POSITION_B, address(vaultA)), 70, 30, 40);
        _assertConservationValues(ledger.positionVaultConservation(POSITION_B, address(vaultB)), 9, 0, 9);
        _assertConservationValues(ledger.positionConservation(POSITION_A), 140, 30, 110);
        _assertConservationValues(ledger.positionConservation(POSITION_B), 79, 30, 49);
        _assertConservationValues(ledger.vaultConservation(address(vaultA)), 170, 40, 130);
        _assertConservationValues(ledger.vaultConservation(address(vaultB)), 49, 20, 29);
        _assertConservationValues(ledger.globalConservation(), 219, 60, 159);
    }

    function _recordIncrement(bytes32 incrementId, uint256 positionId, address sourceVault, uint256 exposure) internal {
        assertTrue(ledger.recordIncrement(incrementId, positionId, sourceVault, exposure));
        legacy.recordIncrement(incrementId, positionId, sourceVault, exposure);
    }

    function _recordRecovery(bytes32 recoveryId, bytes32 incrementId, uint256 recoveredExposure) internal {
        assertTrue(ledger.recordRecovery(recoveryId, incrementId, recoveredExposure));
        legacy.recordRecovery(incrementId, recoveredExposure);
    }

    function _assertAllDerivedViews(bytes32[12] memory incrementIds, uint256 incrementCount) internal view {
        for (uint256 i; i < incrementCount; ++i) {
            (IPositionCarryExposureLedger.ExposureIncrement memory actual, uint256 actualLive) =
                ledger.increment(incrementIds[i]);
            (IPositionCarryExposureLedger.ExposureIncrement memory expected, uint256 expectedLive) =
                legacy.increment(incrementIds[i]);
            assertEq(actual.positionId, expected.positionId);
            assertEq(actual.sourceVault, expected.sourceVault);
            assertEq(actual.originalExposure, expected.originalExposure);
            assertEq(actual.retiredExposure, expected.retiredExposure);
            assertEq(actualLive, expectedLive);
            _assertConservationEqual(
                ledger.incrementConservation(incrementIds[i]), legacy.incrementConservation(incrementIds[i])
            );
        }

        address[2] memory vaults = [address(vaultA), address(vaultB)];
        for (uint256 p; p < 2; ++p) {
            uint256 positionId = p == 0 ? POSITION_A : POSITION_B;
            for (uint256 v; v < 2; ++v) {
                assertEq(
                    ledger.liveByPositionVault(positionId, vaults[v]), legacy.liveByPositionVault(positionId, vaults[v])
                );
                _assertConservationEqual(
                    ledger.positionVaultConservation(positionId, vaults[v]),
                    legacy.positionVaultConservation(positionId, vaults[v])
                );
            }
            assertEq(ledger.liveByPosition(positionId), legacy.liveByPosition(positionId));
            _assertConservationEqual(ledger.positionConservation(positionId), legacy.positionConservation(positionId));
        }
        for (uint256 v; v < 2; ++v) {
            assertEq(ledger.liveByVault(vaults[v]), legacy.liveByVault(vaults[v]));
            _assertConservationEqual(ledger.vaultConservation(vaults[v]), legacy.vaultConservation(vaults[v]));
        }
        assertEq(ledger.totalLiveExposure(), legacy.totalLiveExposure());
        _assertConservationEqual(ledger.globalConservation(), legacy.globalConservation());
    }

    function _completeSnapshot(bytes32 incrementA, bytes32 incrementB, bytes32 recovery, bytes32 failedRecovery)
        internal
        view
        returns (bytes32 stateHash)
    {
        stateHash = keccak256(
            abi.encode(
                ledger.totalOriginalExposure(),
                ledger.totalRetiredExposure(),
                ledger.totalLiveExposure(),
                ledger.incrementIdUsed(incrementA),
                ledger.incrementIdUsed(incrementB),
                ledger.recoveryIdUsed(recovery),
                ledger.recoveryIdUsed(failedRecovery),
                ledger.incrementFacts(incrementA),
                ledger.incrementFacts(incrementB),
                ledger.recoveryFacts(recovery),
                ledger.recoveryFacts(failedRecovery),
                ledger.globalConservation()
            )
        );
        stateHash = keccak256(abi.encode(stateHash, _incrementSnapshot(incrementA), _incrementSnapshot(incrementB)));
        stateHash = keccak256(abi.encode(stateHash, _scopeSnapshot(POSITION_A, address(vaultA))));
        stateHash = keccak256(abi.encode(stateHash, _scopeSnapshot(POSITION_A, address(vaultB))));
        stateHash = keccak256(abi.encode(stateHash, _scopeSnapshot(POSITION_B, address(vaultA))));
        stateHash = keccak256(abi.encode(stateHash, _scopeSnapshot(POSITION_B, address(vaultB))));
    }

    function _incrementSnapshot(bytes32 incrementId) internal view returns (bytes32) {
        (IPositionCarryExposureLedger.ExposureIncrement memory facts, uint256 liveExposure) =
            ledger.increment(incrementId);
        return keccak256(abi.encode(facts, liveExposure, ledger.incrementConservation(incrementId)));
    }

    function _scopeSnapshot(uint256 positionId, address sourceVault) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                ledger.originalByPositionVault(positionId, sourceVault),
                ledger.retiredByPositionVault(positionId, sourceVault),
                ledger.liveByPositionVault(positionId, sourceVault),
                ledger.originalByPosition(positionId),
                ledger.retiredByPosition(positionId),
                ledger.liveByPosition(positionId),
                ledger.originalByVault(sourceVault),
                ledger.retiredByVault(sourceVault),
                ledger.liveByVault(sourceVault),
                ledger.positionVaultConservation(positionId, sourceVault),
                ledger.positionConservation(positionId),
                ledger.vaultConservation(sourceVault)
            )
        );
    }

    function _assertConserved(IPositionCarryExposureLedger.Conservation memory values) internal pure {
        assertTrue(values.conserved);
        assertEq(values.originalExposure, values.retiredExposure + values.liveExposure);
    }

    function _assertConservationEqual(
        IPositionCarryExposureLedger.Conservation memory actual,
        IPositionCarryExposureLedger.Conservation memory expected
    ) internal pure {
        assertEq(actual.originalExposure, expected.originalExposure);
        assertEq(actual.retiredExposure, expected.retiredExposure);
        assertEq(actual.liveExposure, expected.liveExposure);
        assertEq(actual.conserved, expected.conserved);
    }

    function _assertConservationValues(
        IPositionCarryExposureLedger.Conservation memory values,
        uint256 original,
        uint256 retired,
        uint256 live
    ) internal pure {
        assertEq(values.originalExposure, original);
        assertEq(values.retiredExposure, retired);
        assertEq(values.liveExposure, live);
        assertTrue(values.conserved);
    }
}
