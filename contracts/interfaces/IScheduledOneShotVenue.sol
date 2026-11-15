// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Exact external ABI profile for an account-scoped, scheduled one-shot ERC-4626 exit.
/// @dev Candidate venues still require deployment-specific fork conformance before activation.
interface IScheduledOneShotVenue {
    /// @dev The request slot MUST be owned by `msg.sender`; no caller may
    ///      create, join, reset, or overwrite another account's slot.
    function request(uint256 shares) external returns (uint256 pendingAssets);
    function claim(address receiver) external;
    function status(address account) external view returns (uint256 unlockAt, uint256 pendingAssets);
}
