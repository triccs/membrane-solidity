// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IPPYLpOracle
/// @notice Minimal read slice of Pendle's `PendlePYLpOracle` (the canonical
///         `PendlePYLpOracle` deployment). ONLY the two views the
///         `ExpirySeriesAdapter` consumes are declared — everything else on the
///         real contract is out of scope and deliberately omitted so this file
///         cannot be mistaken for a full re-implementation.
/// @dev    Signatures verified verbatim against `pendle-core-v2-public` main
///         (2026-08-25). The oracle returns a 1e18-fixed PT→asset conversion
///         rate computed from a `duration`-second TWAP over the market's stored
///         observations; a short `duration` or an under-provisioned observation
///         buffer is what `getOracleState` surfaces before the rate is trusted.
interface IPPYLpOracle {
    /// @notice PT→underlying-asset conversion rate, 1e18-fixed, TWAP'd over
    ///         `duration` seconds of the market's observation buffer. Pre-expiry
    ///         this is the discount-curve implied price; post-expiry it collapses
    ///         to redemption accounting (stored pyIndex, syIndex-adjusted for a
    ///         degraded SY).
    /// @param  market   the Pendle market whose PT is being priced.
    /// @param  duration TWAP window, seconds.
    /// @return the 1e18 PT-per-asset rate.
    function getPtToAssetRate(address market, uint32 duration) external view returns (uint256);

    /// @notice Observation-buffer readiness for a `duration`-second TWAP on
    ///         `market`. The adapter's realizability probe requires
    ///         `!increaseCardinalityRequired && oldestObservationSatisfied`
    ///         before serving a pre-expiry price.
    /// @return increaseCardinalityRequired  true ⇒ the buffer is too small for
    ///         `duration`; the rate cannot yet be trusted.
    /// @return cardinalityRequired the buffer size `duration` needs.
    /// @return oldestObservationSatisfied true ⇒ the buffer already spans
    ///         `duration` seconds of history.
    function getOracleState(address market, uint32 duration)
        external
        view
        returns (bool increaseCardinalityRequired, uint16 cardinalityRequired, bool oldestObservationSatisfied);
}
