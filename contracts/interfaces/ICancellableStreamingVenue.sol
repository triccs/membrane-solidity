// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Exact caller-owned ABI for a cancellable pull-streaming exit.
interface ICancellableStreamingVenue {
    enum State {
        NONE,
        ACTIVE,
        SETTLED,
        CANCELLED
    }

    function request(uint256 shares) external returns (uint256 requestId);
    function claim(uint256 requestId, address receiver) external;
    function cancel(uint256 requestId) external;
    function status(address account, uint256 requestId)
        external
        view
        returns (uint256 remainingReceiptUnits, State state);
}
