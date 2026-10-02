// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IKeeperExecutionReserveLedger
/// @notice No-custody accounting facts for one CuratorVault's optional keeper
///         execution reserve.
interface IKeeperExecutionReserveLedger {
    function implementationSelf() external view returns (address);
    function factory() external view returns (address);
    function vault() external view returns (address);
    function carryLedger() external view returns (address);
    function initialized() external view returns (bool);

    function availableNative() external view returns (uint256);
    function totalContributedNative() external view returns (uint256);
    function totalSpentNative() external view returns (uint256);
    function totalWithdrawnNative() external view returns (uint256);
    function contributedBy(address contributor) external view returns (uint256);
    function contributedInTenure(uint256 curatorTenureId) external view returns (uint256);
    function shareEpoch() external view returns (uint256);
    function totalShares() external view returns (uint256);
    function totalLockedNative() external view returns (uint256);
    function reserveFloorNative() external view returns (uint256);
    function automationEnabled() external view returns (bool);
    function tenureShares(uint256 curatorTenureId) external view returns (uint256);
    function tenureValue(uint256 curatorTenureId) external view returns (uint256);

    function initialize(address vault_, address carryLedger_) external;

    function recordContribution(
        bytes32 contributionId,
        address contributor,
        uint256 curatorTenureId,
        uint256 amountNative
    ) external returns (bool applied);

    function recordWithdrawal(bytes32 withdrawalId, uint256 amountNative) external returns (bool applied);
    function configureReserve(bool enabled, uint256 floorNative) external;
    function lockBudget(bytes32 ticketId, bytes32 executionId, uint256 amountNative) external returns (bool applied);
    function releaseBudget(bytes32 ticketId, bytes32 executionId) external returns (bool applied);
    function lockedBudget(bytes32 ticketId, bytes32 executionId) external view returns (uint256);
    function requestWithdrawal(uint256 curatorTenureId, uint256 shares) external;
    function executeWithdrawal(bytes32 withdrawalId, uint256 curatorTenureId, uint256 amountNative)
        external
        returns (bool applied);
    function withdrawalRequest(uint256 curatorTenureId) external view returns (uint256 shares, uint64 requestedAt);
    function executionOwnerLoss(bytes32 ticketId, bytes32 executionId, uint256 curatorTenureId)
        external
        view
        returns (uint256);

    function debitExecution(bytes32 ticketId, bytes32 executionId, uint256 amountNative) external returns (bool applied);

    function contributionFacts(bytes32 contributionId) external view returns (bytes32);
    function withdrawalFacts(bytes32 withdrawalId) external view returns (uint256 amountNative, bool processed);
    function executionFacts(bytes32 ticketId, bytes32 executionId)
        external
        view
        returns (uint256 amountNative, bool processed);

    function conservation()
        external
        view
        returns (
            uint256 contributedNative,
            uint256 available,
            uint256 spentNative,
            uint256 withdrawnNative,
            bool conserved
        );
}
