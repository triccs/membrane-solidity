// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ILtvDisco
/// @notice Stub interface mirroring the Quint `ltv_disco` action surface.
interface ILtvDisco {
    function submitDeposit(
        address from,
        string calldata denom,
        uint256 ltv,
        uint256 amount,
        string calldata depositKey
    ) external;
    function requestUnstake(address from, string calldata depositKey, uint256 amount) external;
    function completeUnstake(address from, string calldata depositKey) external;
    function pruneExpiredUnstakes(address from) external;
    function requestLowerLtvMove(
        address from,
        string calldata depositKey,
        string calldata fromBucket,
        string calldata toBucket,
        uint256 amount
    ) external;
    function executeLowerLtvMove(address from, uint256 intentId) external;
    function requestManagerFeeChange(address manager, uint256 newFee) external;
    function executeManagerFeeChange(address from, address manager) external;
    function addBadDebt(address from, string calldata denom, uint256 amount) external;
    function sendMbrnForSale(address from, string calldata denom, uint256 amount, address recipient) external;
    function clearBadDebtFreeze(address from, string calldata denom, uint256 amount) external;

    // Read surface used by `_stateHash`.
    function pendingBadDebt(string calldata denom) external view returns (uint256);
    function totalBacking(string calldata denom) external view returns (uint256);
    function totalUserDeposits(string calldata denom) external view returns (uint256);
    function managerFee() external view returns (uint256);
    function nextLtvIntentId() external view returns (uint256);
}
