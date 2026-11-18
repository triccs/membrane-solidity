// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IKeeperExecutionReserveLedger} from "../interfaces/IKeeperExecutionReserveLedger.sol";
import {ICuratorCarryLedger} from "../interfaces/ICuratorCarryLedger.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IReserveCuratorTenures {
    function currentCurator() external view returns (address);
    function curatorTenureCount() external view returns (uint256);
    function curatorTenureAt(uint256 index) external view returns (address curator, uint64 startedAt, uint64 endedAt);
}

interface IKeeperExecutionReserveLedgerFactoryIdentity {
    function keeperExecutionReserveLedgerImplementation() external view returns (address);
}

/// @title KeeperExecutionReserveLedger
/// @notice Dormant, no-custody accounting ledger for one CuratorVault's
///         optional keeper execution reserve.
/// @dev The reserve is segregated from every bond, bridge, principal, pending
///      user-yield, and earned-fee balance. This contract records facts only:
///      the bound vault remains responsible for authenticating actual funding,
///      withdrawals, and keeper execution. Contributor and curator-tenure
///      totals preserve provenance. Shares belong to immutable curator tenures.
contract KeeperExecutionReserveLedger is IKeeperExecutionReserveLedger {
    address public immutable override implementationSelf = address(this);
    address public override factory;
    address public override vault;
    address public override carryLedger;
    bool public override initialized;

    uint256 public override availableNative;
    uint256 public override totalContributedNative;
    uint256 public override totalSpentNative;
    uint256 public override totalWithdrawnNative;
    uint256 public override shareEpoch;
    uint256 public override totalShares;
    uint256 public override totalLockedNative;
    uint256 public override reserveFloorNative;
    bool public override automationEnabled;

    struct OwnerCheckpoint {
        uint256 sequence;
        uint256 shares;
    }

    struct ExecutionSnapshot {
        uint256 epoch;
        uint256 sequence;
        uint256 totalSharesAtDebit;
        uint256 amountNative;
    }

    struct WithdrawalRequest {
        uint256 epoch;
        uint256 shares;
        uint256 nativeCap;
        uint64 requestedAt;
    }
    uint256 private _sequence;
    mapping(uint256 epoch => mapping(uint256 tenure => uint256 shares)) private _shares;
    mapping(uint256 epoch => mapping(uint256 tenure => OwnerCheckpoint[])) private _ownerHistory;
    mapping(uint256 tenure => WithdrawalRequest) private _requests;
    mapping(bytes32 key => uint256 amountNative) private _lockedBudgets;
    mapping(bytes32 key => uint256 amountNative) private _originalBudgets;
    mapping(bytes32 key => ExecutionSnapshot snapshot) private _executionSnapshots;

    mapping(address contributor => uint256 amountNative) public override contributedBy;
    mapping(uint256 curatorTenureId => uint256 amountNative) public override contributedInTenure;
    mapping(bytes32 contributionId => bytes32 factsHash) private _contributionFacts;
    mapping(bytes32 withdrawalId => uint256 amountNative) private _withdrawalFacts;
    mapping(bytes32 withdrawalId => uint256 tenureId) private _withdrawalTenures;
    mapping(bytes32 executionKey => uint256 amountNative) private _executionFacts;

    event Initialized(address indexed factory, address indexed vault);
    event ContributionRecorded(
        bytes32 indexed contributionId,
        address indexed contributor,
        uint256 indexed curatorTenureId,
        uint256 amountNative
    );
    event WithdrawalRecorded(bytes32 indexed withdrawalId, uint256 amountNative);
    event ExecutionDebited(
        bytes32 indexed ticketId, bytes32 indexed executionId, uint256 amountNative, uint256 remainingNative
    );

    error AlreadyInitialized();
    error DirectImplementationCall();
    error UnauthorizedFactory();
    error CarryLedgerFactoryMismatch(address expectedFactory, address actualFactory);
    error CarryLedgerVaultMismatch(address expectedVault, address actualVault);
    error ZeroAddress();
    error NotVault(address caller);
    error InvalidIdentity();
    error InvalidAmount();
    error ContributionConflict(bytes32 contributionId);
    error WithdrawalConflict(bytes32 withdrawalId);
    error ExecutionConflict(bytes32 ticketId, bytes32 executionId);
    error InsufficientReserve(uint256 requestedNative, uint256 availableNative);
    error OwnerlessWithdrawalDisabled();
    error InvalidTenure(uint256 tenureId);
    error NoSharesMinted();
    error BudgetConflict(bytes32 ticketId, bytes32 executionId);
    error UnfundedBudget(bytes32 ticketId, bytes32 executionId);
    error WithdrawalUnavailable();
    error WithdrawalExceedsOwner();
    error WithdrawalExceedsExcess();

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault(msg.sender);
        _;
    }

    /// @notice One-shot clone initialization by a factory advertising this
    ///         exact shared implementation.
    function initialize(address vault_, address carryLedger_) external override {
        if (initialized) revert AlreadyInitialized();
        if (address(this) == implementationSelf) revert DirectImplementationCall();
        if (
            vault_ == address(0) || vault_.code.length == 0 || carryLedger_ == address(0)
                || carryLedger_.code.length == 0
        ) revert ZeroAddress();

        (bool ok, bytes memory ret) = msg.sender
            .staticcall(
                abi.encodeCall(
                    IKeeperExecutionReserveLedgerFactoryIdentity.keeperExecutionReserveLedgerImplementation, ()
                )
            );
        if (!ok || ret.length != 32 || abi.decode(ret, (address)) != implementationSelf) {
            revert UnauthorizedFactory();
        }
        address historyFactory = ICuratorCarryLedger(carryLedger_).factory();
        if (historyFactory != msg.sender) revert CarryLedgerFactoryMismatch(msg.sender, historyFactory);
        address historyVault = ICuratorCarryLedger(carryLedger_).vault();
        if (historyVault != vault_) revert CarryLedgerVaultMismatch(vault_, historyVault);

        initialized = true;
        factory = msg.sender;
        vault = vault_;
        carryLedger = carryLedger_;
        emit Initialized(msg.sender, vault_);
    }

    /// @notice Records authenticated native-unit funding exactly once.
    /// @dev Contributor totals are provenance only. Third-party sponsorship
    ///      mints shares to the active curator tenure, never the contributor.
    function recordContribution(
        bytes32 contributionId,
        address contributor,
        uint256 curatorTenureId,
        uint256 amountNative
    ) external override onlyVault returns (bool applied) {
        if (contributionId == bytes32(0) || contributor == address(0)) {
            revert InvalidIdentity();
        }
        if (amountNative == 0) revert InvalidAmount();
        bytes32 factsHash = keccak256(abi.encode(contributor, curatorTenureId, amountNative));
        bytes32 prior = _contributionFacts[contributionId];
        if (prior != bytes32(0)) {
            if (prior != factsHash) revert ContributionConflict(contributionId);
            return false;
        }
        IReserveCuratorTenures history = IReserveCuratorTenures(carryLedger);
        uint256 count = history.curatorTenureCount();
        if (count == 0 || curatorTenureId != count - 1) revert InvalidTenure(curatorTenureId);
        (address curator,, uint64 endedAt) = history.curatorTenureAt(curatorTenureId);
        if (curator == address(0) || endedAt != 0 || history.currentCurator() != curator) {
            revert InvalidTenure(curatorTenureId);
        }

        uint256 supply = totalShares;
        uint256 available = availableNative;
        uint256 minted = supply == 0 ? amountNative : Math.mulDiv(amountNative, supply, available);
        if (minted == 0) revert NoSharesMinted();
        _contributionFacts[contributionId] = factsHash;
        totalContributedNative += amountNative;
        availableNative += amountNative;
        totalShares = supply + minted;
        _shares[shareEpoch][curatorTenureId] += minted;
        _checkpoint(curatorTenureId);
        contributedBy[contributor] += amountNative;
        contributedInTenure[curatorTenureId] += amountNative;
        emit ContributionRecorded(contributionId, contributor, curatorTenureId, amountNative);
        return true;
    }

    /// @notice Legacy selector remains present but cannot withdraw ownerless capital.
    function recordWithdrawal(bytes32 withdrawalId, uint256 amountNative)
        external
        override
        onlyVault
        returns (bool applied)
    {
        withdrawalId;
        amountNative;
        revert OwnerlessWithdrawalDisabled();
    }

    function configureReserve(bool enabled, uint256 floorNative) external override onlyVault {
        automationEnabled = enabled;
        reserveFloorNative = floorNative;
    }

    function _budgetKey(bytes32 ticketId, bytes32 executionId) private pure returns (bytes32) {
        return keccak256(abi.encode(ticketId, executionId));
    }

    function lockBudget(bytes32 ticketId, bytes32 executionId, uint256 amountNative)
        external
        override
        onlyVault
        returns (bool applied)
    {
        if (ticketId == bytes32(0) || executionId == bytes32(0)) revert InvalidIdentity();
        if (amountNative == 0) revert InvalidAmount();
        bytes32 key = _budgetKey(ticketId, executionId);
        uint256 prior = _originalBudgets[key];
        if (prior != 0) {
            if (prior != amountNative) revert BudgetConflict(ticketId, executionId);
            return false;
        }
        uint256 free = availableNative - totalLockedNative;
        if (amountNative > free) revert InsufficientReserve(amountNative, free);
        _originalBudgets[key] = amountNative;
        _lockedBudgets[key] = amountNative;
        totalLockedNative += amountNative;
        return true;
    }

    function releaseBudget(bytes32 ticketId, bytes32 executionId) external override onlyVault returns (bool applied) {
        if (ticketId == bytes32(0) || executionId == bytes32(0)) revert InvalidIdentity();
        bytes32 key = _budgetKey(ticketId, executionId);
        uint256 locked = _lockedBudgets[key];
        if (locked == 0) return false;
        _lockedBudgets[key] = 0;
        totalLockedNative -= locked;
        return true;
    }

    function lockedBudget(bytes32 ticketId, bytes32 executionId) external view override returns (uint256) {
        return _lockedBudgets[_budgetKey(ticketId, executionId)];
    }

    function tenureShares(uint256 tenureId) public view override returns (uint256) {
        return _shares[shareEpoch][tenureId];
    }

    function tenureValue(uint256 tenureId) public view override returns (uint256) {
        uint256 supply = totalShares;
        return supply == 0 ? 0 : Math.mulDiv(tenureShares(tenureId), availableNative, supply);
    }

    function requestWithdrawal(uint256 tenureId, uint256 shares) external override onlyVault {
        if (shares == 0) revert InvalidAmount();
        _assertTenure(tenureId);
        if (shares > tenureShares(tenureId)) revert WithdrawalExceedsOwner();
        uint256 nativeCap = Math.mulDiv(shares, availableNative, totalShares);
        _requests[tenureId] = WithdrawalRequest(shareEpoch, shares, nativeCap, uint64(block.timestamp));
    }

    function withdrawalRequest(uint256 tenureId) external view override returns (uint256 shares, uint64 requestedAt) {
        WithdrawalRequest memory request = _requests[tenureId];
        if (
            request.epoch == shareEpoch && request.shares != 0
                && block.timestamp < uint256(request.requestedAt) + 16 days
        ) {
            return (request.shares, request.requestedAt);
        }
    }

    function executeWithdrawal(bytes32 withdrawalId, uint256 tenureId, uint256 amountNative)
        external
        override
        onlyVault
        returns (bool applied)
    {
        if (withdrawalId == bytes32(0)) revert InvalidIdentity();
        if (amountNative == 0) revert InvalidAmount();
        uint256 prior = _withdrawalFacts[withdrawalId];
        if (prior != 0) {
            if (prior != amountNative || _withdrawalTenures[withdrawalId] != tenureId) {
                revert WithdrawalConflict(withdrawalId);
            }
            return false;
        }
        _assertTenure(tenureId);
        WithdrawalRequest memory request = _requests[tenureId];
        uint256 elapsed = block.timestamp - uint256(request.requestedAt);
        if (request.shares == 0 || request.epoch != shareEpoch || elapsed < 14 days || elapsed >= 16 days) {
            revert WithdrawalUnavailable();
        }
        if (amountNative > request.nativeCap) revert WithdrawalExceedsOwner();
        uint256 available = availableNative;
        uint256 supply = totalShares;
        uint256 burned = Math.mulDiv(amountNative, supply, available, Math.Rounding.Ceil);
        if (burned > request.shares || burned > tenureShares(tenureId)) revert WithdrawalExceedsOwner();
        uint256 locked = totalLockedNative;
        uint256 floor = automationEnabled ? reserveFloorNative : 0;
        uint256 free = available - locked;
        uint256 excess = free > floor ? free - floor : 0;
        if (amountNative > excess) revert WithdrawalExceedsExcess();
        _withdrawalFacts[withdrawalId] = amountNative;
        _withdrawalTenures[withdrawalId] = tenureId;
        if (burned == request.shares) {
            delete _requests[tenureId];
        } else {
            _requests[tenureId].shares = request.shares - burned;
            _requests[tenureId].nativeCap = request.nativeCap - amountNative;
        }
        _shares[shareEpoch][tenureId] -= burned;
        totalShares = supply - burned;
        availableNative = available - amountNative;
        totalWithdrawnNative += amountNative;
        _checkpoint(tenureId);
        if (totalShares == 0) _advanceEpoch();
        emit WithdrawalRecorded(withdrawalId, amountNative);
        return true;
    }

    function _assertTenure(uint256 tenureId) private view {
        if (tenureId >= IReserveCuratorTenures(carryLedger).curatorTenureCount()) revert InvalidTenure(tenureId);
    }

    function _checkpoint(uint256 tenureId) private {
        _ownerHistory[shareEpoch][tenureId].push(OwnerCheckpoint(++_sequence, _shares[shareEpoch][tenureId]));
    }

    function _advanceEpoch() private {
        if (availableNative != 0) revert WithdrawalExceedsOwner();
        ++shareEpoch;
    }

    /// @notice Debits one authenticated ticket/execution pair exactly once.
    function debitExecution(bytes32 ticketId, bytes32 executionId, uint256 amountNative)
        external
        override
        onlyVault
        returns (bool applied)
    {
        if (ticketId == bytes32(0) || executionId == bytes32(0)) revert InvalidIdentity();
        if (amountNative == 0) revert InvalidAmount();
        bytes32 key = _budgetKey(ticketId, executionId);
        uint256 prior = _executionFacts[key];
        if (prior != 0) {
            if (prior != amountNative) revert ExecutionConflict(ticketId, executionId);
            return false;
        }
        uint256 available = availableNative;
        if (amountNative > available) revert InsufficientReserve(amountNative, available);
        uint256 locked = _lockedBudgets[key];
        if (amountNative > locked) revert UnfundedBudget(ticketId, executionId);

        _executionFacts[key] = amountNative;
        _executionSnapshots[key] = ExecutionSnapshot(shareEpoch, _sequence, totalShares, amountNative);
        _lockedBudgets[key] = 0;
        totalLockedNative -= locked;
        availableNative = available - amountNative;
        totalSpentNative += amountNative;
        if (availableNative == 0) {
            totalShares = 0;
            _advanceEpoch();
        }
        emit ExecutionDebited(ticketId, executionId, amountNative, available - amountNative);
        return true;
    }

    function executionOwnerLoss(bytes32 ticketId, bytes32 executionId, uint256 tenureId)
        external
        view
        override
        returns (uint256)
    {
        ExecutionSnapshot memory snap = _executionSnapshots[_budgetKey(ticketId, executionId)];
        if (snap.amountNative == 0 || snap.totalSharesAtDebit == 0) return 0;
        OwnerCheckpoint[] storage history = _ownerHistory[snap.epoch][tenureId];
        uint256 low;
        uint256 high = history.length;
        while (low < high) {
            uint256 mid = low + (high - low) / 2;
            if (history[mid].sequence <= snap.sequence) low = mid + 1;
            else high = mid;
        }
        if (low == 0) return 0;
        return Math.mulDiv(snap.amountNative, history[low - 1].shares, snap.totalSharesAtDebit);
    }

    function contributionFacts(bytes32 contributionId) external view override returns (bytes32) {
        return _contributionFacts[contributionId];
    }

    function withdrawalFacts(bytes32 withdrawalId)
        external
        view
        override
        returns (uint256 amountNative, bool processed)
    {
        amountNative = _withdrawalFacts[withdrawalId];
        processed = amountNative != 0;
    }

    function executionFacts(bytes32 ticketId, bytes32 executionId)
        external
        view
        override
        returns (uint256 amountNative, bool processed)
    {
        amountNative = _executionFacts[keccak256(abi.encode(ticketId, executionId))];
        processed = amountNative != 0;
    }

    function conservation()
        external
        view
        override
        returns (
            uint256 contributedNative,
            uint256 available,
            uint256 spentNative,
            uint256 withdrawnNative,
            bool conserved
        )
    {
        contributedNative = totalContributedNative;
        available = availableNative;
        spentNative = totalSpentNative;
        withdrawnNative = totalWithdrawnNative;
        conserved = contributedNative == available + spentNative + withdrawnNative;
    }
}
