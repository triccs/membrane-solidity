// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Exact pull-streaming ABI for exits that pay an intermediate asset.
interface IIntermediateSettlementVenue {
    function request(uint256 shares) external returns (uint256 requestId);
    function claim(uint256 requestId, address receiver) external;
    function status(address account, uint256 requestId) external view returns (uint256 remainingClaim, bool terminal);
}
