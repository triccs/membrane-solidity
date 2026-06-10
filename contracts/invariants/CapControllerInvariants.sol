// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  CapControllerInvariants
/// @notice Lifted invariants for CapController ring buffer and PD control law.
library CapControllerInvariants {
    // ---------------------------------------------------------------
    // inv_cap_monotone_ratchet
    // The cap can only increase or stay the same; never decreases.
    // COST: cheap | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_cap_monotone_ratchet(uint256 prevCap, uint256 newCap)
        internal
        pure
        returns (bool)
    {
        return newCap >= prevCap;
    }

    // ---------------------------------------------------------------
    // inv_cap_bounded_by_one
    // The cap never exceeds 1e18 (100%).
    // COST: cheap | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_cap_bounded_by_one(uint256 cap) internal pure returns (bool) {
        return cap <= 1e18;
    }

    // ---------------------------------------------------------------
    // inv_cumulative_monotone
    // Cumulative externalRatio values in the ring are non-decreasing
    // as we walk forward in time.
    // COST: cheap | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_cumulative_monotone(uint96 prevCum, uint96 newCum)
        internal
        pure
        returns (bool)
    {
        return newCum >= prevCum;
    }

    // ---------------------------------------------------------------
    // inv_observation_timestamps_monotone
    // Each written observation has a timestamp strictly after the
    // previous one (no duplicate or retrograde writes).
    // COST: cheap | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_observation_timestamps_monotone(uint64 prevTs, uint64 newTs)
        internal
        pure
        returns (bool)
    {
        return newTs > prevTs;
    }

    // ---------------------------------------------------------------
    // inv_count_bounded_by_ring_size
    // The observation count never exceeds RING_SIZE.
    // COST: cheap | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_count_bounded_by_ring_size(uint256 count, uint256 ringSize)
        internal
        pure
        returns (bool)
    {
        return count <= ringSize;
    }

    // ---------------------------------------------------------------
    // inv_weekly_cap_respected
    // The cap delta over any period is at most WEEKLY_CAP fraction
    // of that period (5pp per week).
    // COST: cheap | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_weekly_cap_respected(
        uint256 capBefore,
        uint256 capAfter,
        uint256 elapsedSeconds,
        uint256 weeklyCapFraction,   // WEEKLY_CAP = 5e16
        uint256 secondsPerWeek       // 604_800
    ) internal pure returns (bool) {
        if (elapsedSeconds == 0) return true;
        uint256 maxAllowed = capBefore + (weeklyCapFraction * elapsedSeconds) / secondsPerWeek;
        if (maxAllowed > 1e18) maxAllowed = 1e18;
        return capAfter <= maxAllowed;
    }

    // ---------------------------------------------------------------
    // inv_cap_zero_before_activation
    // Before MIN_PROTOCOL_AGE elapses (isActivated == false), the cap
    // should never have been moved above 0 by the control law.
    // COST: cheap | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_cap_zero_before_activation(bool isActivated, uint256 cap)
        internal
        pure
        returns (bool)
    {
        if (!isActivated) return cap == 0;
        return true;
    }

    // ---------------------------------------------------------------
    // inv_anti_depeg_floor
    // cumulativePairedSwappedIn <= cumulativePairedDeposited at all times.
    // COST: cheap | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_anti_depeg_floor(
        uint256 cumulativePairedSwappedIn,
        uint256 cumulativePairedDeposited
    ) internal pure returns (bool) {
        return cumulativePairedSwappedIn <= cumulativePairedDeposited;
    }

    // ---------------------------------------------------------------
    // inv_transmuter_only_caller
    // Only the wired Transmuter address can advance the ring.
    // Structural: enforced by require(msg.sender == transmuter).
    // COST: structural | FAIL-MODE: revert
    // ---------------------------------------------------------------
    function inv_transmuter_only_caller() internal pure returns (bool) {
        return true;  // structural; enforced by auth guard in CapController
    }
}
