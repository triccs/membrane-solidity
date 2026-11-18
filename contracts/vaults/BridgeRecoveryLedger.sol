// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IBridgeRecoveryLedger} from "../interfaces/IBridgeRecoveryLedger.sol";

interface IBridgeRecoveryLedgerFactoryIdentity {
    function bridgeRecoveryLedgerImplementation() external view returns (address);
}

/// @title BridgeRecoveryLedger
/// @notice Dormant no-custody journal for BO1 historical bridge recovery facts.
/// @dev This contract deliberately cannot receive, transfer, or pay assets. A
///      future atomic coordinator must authenticate custody before recording
///      facts here. No production contract constructs or calls this ledger.
contract BridgeRecoveryLedger is IBridgeRecoveryLedger {
    uint256 public constant override MAX_LOTS_PER_CALL = 32;

    address public immutable override implementationSelf = address(this);
    address public override factory;
    address public override vault;
    address public override authorized;
    bool public override initialized;

    uint256 public override ownershipEpoch;
    uint256 public override ownershipCheckpointCount;
    uint256 public override currentTotalShares;
    uint256 public override lotCount;
    uint256 public override recoveryDueNative;
    uint256 public override recoveryBackingNative;

    mapping(uint256 epoch => mapping(address owner => uint256 shares)) private _currentShares;
    mapping(uint256 epoch => mapping(address owner => OwnerCheckpoint[] history)) private _ownerHistory;
    mapping(bytes32 mutationKey => bytes32 factsHash) private _ownershipMutationFacts;
    mapping(bytes32 mutationKey => uint256 checkpointId) private _ownershipMutationCheckpoint;
    mapping(uint256 lotId => RecoveryLot facts) private _recoveryLots;
    mapping(bytes32 sourceKey => bytes32 factsHash) private _debitSourceFacts;
    mapping(bytes32 sourceKey => uint256 lotId) private _lotIdForSource;
    mapping(bytes32 repaymentKey => bytes32 factsHash) private _repaymentFacts;

    modifier onlyAuthorized() {
        if (msg.sender != authorized) revert NotAuthorized(msg.sender);
        _;
    }

    function initialize(address vault_, address authorized_) external override {
        if (initialized) revert AlreadyInitialized();
        if (address(this) == implementationSelf) revert DirectImplementationCall();
        if (vault_ == address(0) || authorized_ == address(0)) revert ZeroAddress();
        if (vault_.code.length == 0) revert NotContract(vault_);
        if (authorized_.code.length == 0) revert NotContract(authorized_);

        (bool ok, bytes memory ret) = msg.sender
            .staticcall(abi.encodeCall(IBridgeRecoveryLedgerFactoryIdentity.bridgeRecoveryLedgerImplementation, ()));
        if (!ok || ret.length != 32 || abi.decode(ret, (address)) != implementationSelf) {
            revert UnauthorizedFactory();
        }

        initialized = true;
        factory = msg.sender;
        vault = vault_;
        authorized = authorized_;
        ownershipEpoch = 1;
        emit Initialized(msg.sender, vault_, authorized_);
    }

    function recordBridgeOwnershipChange(
        bytes32 mutationKey,
        address owner,
        uint256 nextOwnerShares,
        uint256 nextTotalShares
    ) external override onlyAuthorized returns (bool applied, uint256 checkpointId) {
        if (mutationKey == bytes32(0) || owner == address(0)) revert InvalidIdentity();
        bytes32 factsHash = keccak256(abi.encode(owner, nextOwnerShares, nextTotalShares));
        bytes32 prior = _ownershipMutationFacts[mutationKey];
        if (prior != bytes32(0)) {
            if (prior != factsHash) revert OwnershipMutationConflict(mutationKey);
            return (false, _ownershipMutationCheckpoint[mutationKey]);
        }

        uint256 epoch = ownershipEpoch;
        uint256 previousOwnerShares = _currentShares[epoch][owner];
        uint256 previousTotalShares = currentTotalShares;
        if (!_sameSingleOwnerDelta(previousOwnerShares, nextOwnerShares, previousTotalShares, nextTotalShares)) {
            revert InvalidOwnershipDelta(previousOwnerShares, nextOwnerShares, previousTotalShares, nextTotalShares);
        }

        checkpointId = ownershipCheckpointCount + 1;
        ownershipCheckpointCount = checkpointId;
        _ownershipMutationFacts[mutationKey] = factsHash;
        _ownershipMutationCheckpoint[mutationKey] = checkpointId;
        _currentShares[epoch][owner] = nextOwnerShares;
        currentTotalShares = nextTotalShares;
        _ownerHistory[epoch][owner].push(OwnerCheckpoint(checkpointId, nextOwnerShares));

        emit OwnershipChanged(
            mutationKey,
            epoch,
            owner,
            checkpointId,
            previousOwnerShares,
            nextOwnerShares,
            previousTotalShares,
            nextTotalShares
        );

        if (nextTotalShares == 0) _closeOwnershipEpoch(epoch, checkpointId);
        return (true, checkpointId);
    }

    function recordBridgeDebit(bytes32 sourceKey, uint256 debitedNative, bool closesOwnershipEpoch)
        external
        override
        onlyAuthorized
        returns (bool applied, uint256 lotId)
    {
        if (sourceKey == bytes32(0)) revert InvalidIdentity();
        bytes32 factsHash = keccak256(abi.encode(debitedNative, closesOwnershipEpoch));
        bytes32 prior = _debitSourceFacts[sourceKey];
        if (prior != bytes32(0)) {
            if (prior != factsHash) revert DebitSourceConflict(sourceKey);
            return (false, _lotIdForSource[sourceKey]);
        }

        if (debitedNative == 0) {
            if (closesOwnershipEpoch) revert ZeroDebitCannotCloseEpoch();
            _debitSourceFacts[sourceKey] = factsHash;
            emit ZeroDebitRecorded(sourceKey);
            return (true, 0);
        }

        uint256 totalShares = currentTotalShares;
        if (totalShares == 0) revert MissingOwnership();
        uint256 epoch = ownershipEpoch;
        uint256 checkpointId = ownershipCheckpointCount;
        lotId = lotCount + 1;
        lotCount = lotId;
        _debitSourceFacts[sourceKey] = factsHash;
        _lotIdForSource[sourceKey] = lotId;
        _recoveryLots[lotId] = RecoveryLot({
            sourceKey: sourceKey,
            ownershipEpoch: epoch,
            ownershipCheckpointId: checkpointId,
            totalSharesAtCheckpoint: totalShares,
            debitedNative: debitedNative,
            fundedNative: 0
        });
        recoveryDueNative += debitedNative;

        emit RecoveryLotRecorded(
            lotId, sourceKey, epoch, checkpointId, totalShares, debitedNative, closesOwnershipEpoch
        );

        if (closesOwnershipEpoch) _closeOwnershipEpoch(epoch, checkpointId);
        return (true, lotId);
    }

    function recordBridgeRecoveryFunding(
        bytes32 repaymentKey,
        FundingAllocation[] calldata allocations,
        uint256 maxLots
    ) external override onlyAuthorized returns (bool applied, uint256 fundedNative) {
        _validatePage(allocations.length, maxLots);
        if (repaymentKey == bytes32(0)) revert InvalidIdentity();
        bytes32 factsHash = keccak256(abi.encode(allocations));
        bytes32 prior = _repaymentFacts[repaymentKey];
        if (prior != bytes32(0)) {
            if (prior != factsHash) revert RepaymentConflict(repaymentKey);
            return (false, 0);
        }

        uint256 count = allocations.length;
        for (uint256 i; i < count; ++i) {
            FundingAllocation calldata allocation = allocations[i];
            if (allocation.amountNative == 0) revert InvalidAmount();
            RecoveryLot storage lot = _lot(allocation.lotId);
            uint256 remaining = lot.debitedNative - lot.fundedNative;
            if (allocation.amountNative > remaining) {
                revert LotFundingExceedsDebit(allocation.lotId, allocation.amountNative, remaining);
            }
            lot.fundedNative += allocation.amountNative;
            fundedNative += allocation.amountNative;
        }

        uint256 due = recoveryDueNative;
        if (fundedNative > due) revert FundingExceedsRecoveryDue(fundedNative, due);
        _repaymentFacts[repaymentKey] = factsHash;
        recoveryDueNative = due - fundedNative;
        recoveryBackingNative += fundedNative;
        emit RecoveryFundingRecorded(repaymentKey, fundedNative, due - fundedNative, recoveryBackingNative);
        return (true, fundedNative);
    }

    function recoveryLot(uint256 lotId) external view override returns (RecoveryLot memory) {
        return _lot(lotId);
    }

    function lotIdForSource(bytes32 sourceKey) external view override returns (uint256) {
        return _lotIdForSource[sourceKey];
    }

    function debitSourceUsed(bytes32 sourceKey) external view override returns (bool) {
        return _debitSourceFacts[sourceKey] != bytes32(0);
    }

    function currentOwnerShares(address owner) external view override returns (uint256) {
        return _currentShares[ownershipEpoch][owner];
    }

    function ownerSharesAtLot(uint256 lotId, address owner) public view override returns (uint256) {
        RecoveryLot storage lot = _lot(lotId);
        OwnerCheckpoint[] storage history = _ownerHistory[lot.ownershipEpoch][owner];
        uint256 high = history.length;
        uint256 low;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            if (history[mid].checkpointId <= lot.ownershipCheckpointId) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        return low == 0 ? 0 : history[low - 1].shares;
    }

    function ownerFundedTarget(uint256 lotId, address owner) public view override returns (uint256) {
        RecoveryLot storage lot = _lot(lotId);
        return Math.mulDiv(lot.fundedNative, ownerSharesAtLot(lotId, owner), lot.totalSharesAtCheckpoint);
    }

    function ownerFundedTargets(address owner, uint256[] calldata lotIds, uint256 maxLots)
        external
        view
        override
        returns (uint256[] memory targets)
    {
        _validatePage(lotIds.length, maxLots);
        targets = new uint256[](lotIds.length);
        for (uint256 i; i < lotIds.length; ++i) {
            targets[i] = ownerFundedTarget(lotIds[i], owner);
        }
    }

    function _closeOwnershipEpoch(uint256 epoch, uint256 checkpointId) private {
        currentTotalShares = 0;
        ownershipEpoch = epoch + 1;
        emit OwnershipEpochClosed(epoch, checkpointId);
    }

    function _lot(uint256 lotId) private view returns (RecoveryLot storage lot) {
        if (lotId == 0 || lotId > lotCount) revert InvalidLotId(lotId);
        return _recoveryLots[lotId];
    }

    function _validatePage(uint256 count, uint256 maxLots) private pure {
        if (maxLots == 0 || maxLots > MAX_LOTS_PER_CALL) revert InvalidMaxLots(maxLots);
        if (count == 0 || count > maxLots) revert InvalidLotCount(count, maxLots);
    }

    function _sameSingleOwnerDelta(
        uint256 previousOwnerShares,
        uint256 nextOwnerShares,
        uint256 previousTotalShares,
        uint256 nextTotalShares
    ) private pure returns (bool) {
        if (nextOwnerShares >= previousOwnerShares) {
            uint256 deltaUp = nextOwnerShares - previousOwnerShares;
            return
                deltaUp != 0 && nextTotalShares >= previousTotalShares
                    && nextTotalShares - previousTotalShares == deltaUp;
        }
        uint256 deltaDown = previousOwnerShares - nextOwnerShares;
        return previousTotalShares >= nextTotalShares && previousTotalShares - nextTotalShares == deltaDown;
    }
}
