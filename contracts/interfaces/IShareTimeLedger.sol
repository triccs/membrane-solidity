// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Neutral append-only ownership history used by delayed-yield logic.
///         The ledger records facts only; it assigns no claims or economics.
interface IShareTimeLedger {
    function initialize(address vault) external;
    function vault() external view returns (address);
    function onShareSet(address user, uint256 userShares, uint256 totalShares) external;
    function totalShareSeconds(uint256 start, uint256 end) external view returns (uint256);
    function userShareSeconds(address user, uint256 start, uint256 end) external view returns (uint256);
}
