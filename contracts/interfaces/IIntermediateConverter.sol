// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Exact converter ABI for an intermediate-to-terminal settlement hop.
/// @dev This dormant V1 is restricted to a canonical direct, immutable, fixed-policy implementation.
///      Runtime codehash and asset getters do not establish that restriction for a proxy or mutable policy.
interface IIntermediateConverter {
    function inputAsset() external view returns (address);
    function outputAsset() external view returns (address);
    function convert(uint256 inputUnits, address receiver) external returns (uint256 outputUnits);
}
