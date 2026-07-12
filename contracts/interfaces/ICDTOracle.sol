// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  ICDTOracle
/// @notice Manipulation-resistant CDT price signal for the credit price
///         controller. Medianizes the top-5 vote-weighted CDT pools (8h TWAP),
///         clamping each source to within ±4% of the source median so no
///         minority of venues can pull the result off the honest cluster.
interface ICDTOracle {
    /// @notice Median CDT price (1e18). `ready=false` ⇒ no usable source
    ///         (zero voted pools / no survivors with sufficient TWAP history).
    function getPrice() external view returns (uint256 price, bool ready);

    /// @notice Monitoring: raw per-source readings (pre inter-source clamp).
    function getRawReadings() external view returns (uint256[] memory);

    /// @notice Monitoring: per-source readings after the ±4% inter-source clamp.
    function getClampedReadings() external view returns (uint256[] memory);
}
