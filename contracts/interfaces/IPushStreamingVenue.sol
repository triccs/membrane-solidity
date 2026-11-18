// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Exact caller-owned native ABI for a push-only streaming exit.
/// @dev Activation requires a direct immutable venue implementation whose `cumulativePaid` counter increases only
///      for terminal-asset payments attributable to the exact `(account, requestId)`. ERC20 balances do not expose
///      sender provenance, so an adapter that derives this counter from ambient custody balances is incompatible.
interface IPushStreamingVenue {
    function request(uint256 shares) external returns (uint256 requestId);
    /// @dev `cumulativePaid` is the sole receipt authority and MUST ignore donations and unrelated transfers.
    function status(address account, uint256 requestId)
        external
        view
        returns (uint256 remainingUnits, uint256 cumulativePaid, bool terminal);
}
