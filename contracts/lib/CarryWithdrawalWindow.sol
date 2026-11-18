// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title CarryWithdrawalWindow
/// @notice Reusable 14-day cooldown followed by an exact 2-day withdrawal window.
/// @dev The caller owns authorization, custody, and economic-floor calculations. This
///      library snapshots only the amount eligible when a request opens, then caps each
///      execution by both that remaining snapshot and caller-supplied live eligible excess.
///      The caller MUST invoke `capTo` whenever a slash or other balance reduction occurs;
///      otherwise later funding could make previously lost eligibility appear live again.
library CarryWithdrawalWindow {
    uint64 internal constant COOLDOWN = 14 days;
    uint64 internal constant EXECUTION_WINDOW = 2 days;

    /// @dev `remaining == 0` is the canonical no-request state.
    struct State {
        uint256 remaining;
        uint64 unlockTime;
    }

    error ZeroRequestAmount();
    error ZeroExecutionAmount();
    error RequestAlreadyActive(uint64 unlockTime, uint64 expiryTime, uint256 remaining);
    error NoWithdrawalRequest();
    error CooldownNotElapsed(uint256 nowTime, uint64 unlockTime);
    error ExecutionWindowExpired(uint256 nowTime, uint64 expiryTime);
    error AmountExceedsExecutable(uint256 amount, uint256 executableAmount);
    error TimestampOverflow(uint256 nowTime);

    /// @notice Snapshot `eligibleAmount` and start a fresh cooldown.
    /// @dev An expired request may be overwritten without cleanup. The execution interval
    ///      is half-open: [unlockTime, expiryTime), exactly two days long.
    function request(State storage self, uint256 eligibleAmount)
        internal
        returns (uint64 unlockTime, uint64 expiryTime)
    {
        if (eligibleAmount == 0) revert ZeroRequestAmount();

        uint256 nowTime = block.timestamp;
        if (self.remaining != 0) {
            uint64 currentExpiry = expiryTimeOf(self);
            if (nowTime < currentExpiry) {
                revert RequestAlreadyActive(self.unlockTime, currentExpiry, self.remaining);
            }
        }

        uint256 maxStart = uint256(type(uint64).max) - COOLDOWN - EXECUTION_WINDOW;
        if (nowTime > maxStart) revert TimestampOverflow(nowTime);

        unlockTime = uint64(nowTime + COOLDOWN);
        expiryTime = unlockTime + EXECUTION_WINDOW;
        self.remaining = eligibleAmount;
        self.unlockTime = unlockTime;
    }

    /// @notice Consume `amount` during the window, subject to live eligible excess.
    /// @param currentEligibleExcess The caller's current excess after its own floor math.
    /// @return remainingSnapshot Amount from the original snapshot still eligible in this window.
    function consume(State storage self, uint256 amount, uint256 currentEligibleExcess)
        internal
        returns (uint256 remainingSnapshot)
    {
        if (self.remaining == 0) revert NoWithdrawalRequest();
        if (amount == 0) revert ZeroExecutionAmount();

        uint256 nowTime = block.timestamp;
        uint64 unlockTime = self.unlockTime;
        if (nowTime < unlockTime) revert CooldownNotElapsed(nowTime, unlockTime);

        uint64 expiryTime = unlockTime + EXECUTION_WINDOW;
        if (nowTime >= expiryTime) revert ExecutionWindowExpired(nowTime, expiryTime);

        uint256 executableAmount = self.remaining;
        if (currentEligibleExcess < executableAmount) executableAmount = currentEligibleExcess;
        if (amount > executableAmount) revert AmountExceedsExecutable(amount, executableAmount);

        // `currentEligibleExcess` may be temporarily lower because a live
        // reserve floor moved. Only an explicit `capTo` persists a capital
        // reduction; consuming against a temporary floor reduces the original
        // snapshot by the amount actually transferred.
        remainingSnapshot = self.remaining - amount;
        if (remainingSnapshot == 0) {
            delete self.remaining;
            delete self.unlockTime;
        } else {
            self.remaining = remainingSnapshot;
        }
    }

    /// @notice Persist a downward eligibility cap after a slash or other
    ///         balance reduction. Later capital can never increase the request.
    /// @dev Custody integrations must call this in the same transaction as
    ///      every reduction that can affect the snapshotted capital.
    function capTo(State storage self, uint256 currentEligibleAmount) internal returns (uint256 remainingSnapshot) {
        remainingSnapshot = self.remaining;
        if (remainingSnapshot == 0 || currentEligibleAmount >= remainingSnapshot) {
            return remainingSnapshot;
        }

        remainingSnapshot = currentEligibleAmount;
        if (remainingSnapshot == 0) {
            delete self.remaining;
            delete self.unlockTime;
        } else {
            self.remaining = remainingSnapshot;
        }
    }

    /// @notice Return the amount executable now after applying the caller's live cap.
    /// @dev Returns zero during cooldown, at/after expiry, or when no request exists.
    function executable(State storage self, uint256 currentEligibleExcess) internal view returns (uint256 amount) {
        amount = self.remaining;
        if (amount == 0) return 0;

        uint256 nowTime = block.timestamp;
        uint64 unlockTime = self.unlockTime;
        if (nowTime < unlockTime || nowTime >= uint256(unlockTime) + EXECUTION_WINDOW) return 0;
        if (currentEligibleExcess < amount) amount = currentEligibleExcess;
    }

    /// @notice Delete expired request storage. Safe to expose permissionlessly.
    /// @return cleaned True only when an expired nonzero request was deleted.
    function cleanupExpired(State storage self) internal returns (bool cleaned) {
        if (self.remaining == 0 || block.timestamp < expiryTimeOf(self)) return false;
        delete self.remaining;
        delete self.unlockTime;
        return true;
    }

    function expiryTimeOf(State storage self) internal view returns (uint64) {
        if (self.remaining == 0) return 0;
        return self.unlockTime + EXECUTION_WINDOW;
    }
}
