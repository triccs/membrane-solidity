// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  ICreditPriceController
/// @notice Owns the CDT MINTING PRICE BANDS and a RAI-style redemption price
///         (the operative minting/valuation price). Activates once CDT crosses
///         a 30% external ratio and accrues band/redemption movement on an
///         annualized basis.
/// @dev    Asymmetric band: the ceiling only rises; the floor never moves.
///         The redemption price moves OPPOSITE to price pressure (falls when
///         price is above the ceiling, rises when below the floor). The
///         controller never mutates CDP debt principal — its redemption price
///         is consumed only as a valuation price.
interface ICreditPriceController {
    /// @notice Current annualized redemption rate (1e18). 0 when dormant or
    ///         when price is within the band.
    function getRedemptionRate() external view returns (uint256);

    /// @notice Current redemption (minting/valuation) price (1e18). Seeds at
    ///         peg and drifts within [MIN_REDEMPTION, MAX_REDEMPTION].
    function getRedemptionPrice() external view returns (uint256);

    /// @notice Current band edges (1e18).
    function getBandEdges() external view returns (uint256 upper, uint256 lower);

    /// @notice True once the 30% external-ratio gate has latched.
    function isActivated() external view returns (bool);

    /// @notice Full state snapshot for monitoring.
    function getState()
        external
        view
        returns (
            uint256 upper,
            uint256 lower,
            uint256 redemptionPrice,
            uint256 redemptionRate,
            uint64 lastPoke,
            bool activated
        );

    /// @notice Accrue band/redemption movement from elapsed time and the CDT
    ///         oracle signal. Permissionless; no-op while dormant.
    function poke() external;
}
