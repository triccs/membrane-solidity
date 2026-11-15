// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Exact caller-owned native ABI for a push-only auction exit.
interface IAuctionStreamingVenue {
    function start(bytes32 workRoot, uint256 shares) external returns (bytes32 attemptId);
    function rekick(bytes32 workRoot, bytes32 expectedAttemptId) external returns (bytes32 newAttemptId);
    function status(address account, bytes32 workRoot)
        external
        view
        returns (bytes32 currentAttempt, uint256 remainingUnits, uint256 cumulativePaid, uint64 deadline, bool terminal);
    function attemptState(address account, bytes32 workRoot, bytes32 attemptId) external view returns (uint8 state);
}
