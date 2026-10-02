// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPositionCarryExposureLedger} from "../interfaces/IPositionCarryExposureLedger.sol";

/// @title PositionCarryExposureLedger
/// @notice Dormant exact-fact substrate for position-scoped Transmuter exposure.
/// @dev The immutable coordinator authenticates all external economic facts.
///      This contract has no custody, token calls, owner, upgrade, allocation,
///      or production-wiring behavior. A recovery can retire only the named
///      increment, so value recovered for one position or vault cannot erase
///      another position's exposure.
contract PositionCarryExposureLedger is IPositionCarryExposureLedger {
    address public immutable override coordinator;

    uint256 public override totalOriginalExposure;
    uint256 public override totalRetiredExposure;

    mapping(uint256 positionId => mapping(address sourceVault => uint256 amount))
        public
        override originalByPositionVault;
    mapping(uint256 positionId => mapping(address sourceVault => uint256 amount))
        public
        override retiredByPositionVault;

    mapping(uint256 positionId => uint256 amount) public override originalByPosition;
    mapping(uint256 positionId => uint256 amount) public override retiredByPosition;

    mapping(address sourceVault => uint256 amount) public override originalByVault;
    mapping(address sourceVault => uint256 amount) public override retiredByVault;

    mapping(bytes32 incrementId => ExposureIncrement facts) private _increments;
    mapping(bytes32 incrementId => bytes32 factsHash) private _incrementFacts;
    mapping(bytes32 recoveryId => bytes32 factsHash) private _recoveryFacts;
    mapping(bytes32 incrementId => bool used) public override incrementIdUsed;
    mapping(bytes32 recoveryId => bool used) public override recoveryIdUsed;

    event IncrementRecorded(
        bytes32 indexed incrementId, uint256 indexed positionId, address indexed sourceVault, uint256 exposure
    );
    event RecoveryRecorded(
        bytes32 indexed recoveryId,
        bytes32 indexed incrementId,
        uint256 indexed positionId,
        address sourceVault,
        uint256 recoveredExposure,
        uint256 remainingExposure
    );

    error ZeroAddress();
    error AddressHasNoCode(address account);
    error NotCoordinator(address caller);
    error InvalidIdentity();
    error InvalidAmount();
    error IncrementConflict(bytes32 incrementId);
    error RecoveryConflict(bytes32 recoveryId);
    error UnknownIncrement(bytes32 incrementId);
    error RecoveryExceedsLiveExposure(bytes32 incrementId, uint256 requested, uint256 liveExposure);

    modifier onlyCoordinator() {
        if (msg.sender != coordinator) revert NotCoordinator(msg.sender);
        _;
    }

    constructor(address coordinator_) {
        if (coordinator_ == address(0)) revert ZeroAddress();
        if (coordinator_.code.length == 0) revert AddressHasNoCode(coordinator_);
        coordinator = coordinator_;
    }

    /// @notice Records one authenticated exposure increment exactly once.
    /// @dev An identical retry is idempotent. Reusing the permanent ID for
    ///      different facts reverts without changing any aggregate.
    function recordIncrement(bytes32 incrementId, uint256 positionId, address sourceVault, uint256 exposure)
        external
        override
        onlyCoordinator
        returns (bool applied)
    {
        if (incrementId == bytes32(0) || positionId == 0) revert InvalidIdentity();
        if (sourceVault == address(0)) revert ZeroAddress();
        if (sourceVault.code.length == 0) revert AddressHasNoCode(sourceVault);
        if (exposure == 0) revert InvalidAmount();

        bytes32 factsHash = keccak256(abi.encode(positionId, sourceVault, exposure));
        bytes32 prior = _incrementFacts[incrementId];
        if (incrementIdUsed[incrementId]) {
            if (prior != factsHash) revert IncrementConflict(incrementId);
            return false;
        }

        // Write the permanent identity first. Any checked-arithmetic failure
        // below rolls this write and every aggregate update back atomically.
        _incrementFacts[incrementId] = factsHash;
        incrementIdUsed[incrementId] = true;
        _increments[incrementId] = ExposureIncrement({
            positionId: positionId, sourceVault: sourceVault, originalExposure: exposure, retiredExposure: 0
        });

        totalOriginalExposure += exposure;
        originalByPositionVault[positionId][sourceVault] += exposure;
        originalByPosition[positionId] += exposure;
        originalByVault[sourceVault] += exposure;

        emit IncrementRecorded(incrementId, positionId, sourceVault, exposure);
        return true;
    }

    /// @notice Records positive recovered value applied to one exact increment.
    /// @dev The coordinator must attest that this value was actually recovered
    ///      and applied to the same originating position. This ledger moves no
    ///      assets and cannot retire a different increment implicitly.
    function recordRecovery(bytes32 recoveryId, bytes32 incrementId, uint256 recoveredExposure)
        external
        override
        onlyCoordinator
        returns (bool applied)
    {
        if (recoveryId == bytes32(0) || incrementId == bytes32(0)) revert InvalidIdentity();
        if (recoveredExposure == 0) revert InvalidAmount();

        bytes32 factsHash = keccak256(abi.encode(incrementId, recoveredExposure));
        bytes32 prior = _recoveryFacts[recoveryId];
        if (recoveryIdUsed[recoveryId]) {
            if (prior != factsHash) revert RecoveryConflict(recoveryId);
            return false;
        }

        ExposureIncrement storage facts = _increments[incrementId];
        uint256 original = facts.originalExposure;
        if (original == 0) revert UnknownIncrement(incrementId);
        uint256 live = original - facts.retiredExposure;
        if (recoveredExposure > live) {
            revert RecoveryExceedsLiveExposure(incrementId, recoveredExposure, live);
        }

        _recoveryFacts[recoveryId] = factsHash;
        recoveryIdUsed[recoveryId] = true;
        facts.retiredExposure += recoveredExposure;

        uint256 positionId = facts.positionId;
        address sourceVault = facts.sourceVault;
        totalRetiredExposure += recoveredExposure;
        retiredByPositionVault[positionId][sourceVault] += recoveredExposure;
        retiredByPosition[positionId] += recoveredExposure;
        retiredByVault[sourceVault] += recoveredExposure;

        emit RecoveryRecorded(
            recoveryId, incrementId, positionId, sourceVault, recoveredExposure, live - recoveredExposure
        );
        return true;
    }

    function increment(bytes32 incrementId)
        external
        view
        override
        returns (ExposureIncrement memory facts, uint256 liveExposure)
    {
        facts = _increments[incrementId];
        liveExposure = facts.originalExposure - facts.retiredExposure;
    }

    function incrementFacts(bytes32 incrementId) external view override returns (bytes32) {
        return _incrementFacts[incrementId];
    }

    function recoveryFacts(bytes32 recoveryId) external view override returns (bytes32) {
        return _recoveryFacts[recoveryId];
    }

    function totalLiveExposure() external view override returns (uint256) {
        return totalOriginalExposure - totalRetiredExposure;
    }

    function liveByPositionVault(uint256 positionId, address sourceVault)
        external
        view
        override
        returns (uint256 amount)
    {
        amount =
            originalByPositionVault[positionId][sourceVault] - retiredByPositionVault[positionId][sourceVault];
    }

    function liveByPosition(uint256 positionId) external view override returns (uint256 amount) {
        amount = originalByPosition[positionId] - retiredByPosition[positionId];
    }

    function liveByVault(address sourceVault) external view override returns (uint256 amount) {
        amount = originalByVault[sourceVault] - retiredByVault[sourceVault];
    }

    function incrementConservation(bytes32 incrementId) external view override returns (Conservation memory values) {
        ExposureIncrement storage facts = _increments[incrementId];
        values = _conservation(facts.originalExposure, facts.retiredExposure);
    }

    function positionVaultConservation(uint256 positionId, address sourceVault)
        external
        view
        override
        returns (Conservation memory values)
    {
        values = _conservation(
            originalByPositionVault[positionId][sourceVault], retiredByPositionVault[positionId][sourceVault]
        );
    }

    function positionConservation(uint256 positionId) external view override returns (Conservation memory values) {
        values = _conservation(originalByPosition[positionId], retiredByPosition[positionId]);
    }

    function vaultConservation(address sourceVault) external view override returns (Conservation memory values) {
        values = _conservation(originalByVault[sourceVault], retiredByVault[sourceVault]);
    }

    function globalConservation() external view override returns (Conservation memory values) {
        values = _conservation(totalOriginalExposure, totalRetiredExposure);
    }

    function _conservation(uint256 original, uint256 retired) private pure returns (Conservation memory values) {
        values.originalExposure = original;
        values.retiredExposure = retired;
        if (retired > original) return values;
        values.liveExposure = original - retired;
        values.conserved = true;
    }
}
