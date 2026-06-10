// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  ICapController
/// @notice Interface for the CDT cap controller. Observes external CDT ratio
///         (supply outside the transmuter) and ratchets the cap upward per
///         a PD control law. The cap constrains CDT LP deposits: the Transmuter
///         enforces `cdtDeposited <= cap * usdcDeposited` (not a TVL fraction).
interface ICapController {
    /// @notice Called by the Transmuter after every swap. Passes the current
    ///         CDT balance held in the Transmuter and the total CDT supply.
    ///         Triggers the hourly-bucket observation write + control-law
    ///         evaluation if the bucket has advanced.
    /// @param  cdtInTransmuter  cdt.balanceOf(transmuter) at call time.
    /// @param  totalCdtSupply   cdt.totalSupply() at call time.
    function updateOnSwap(uint256 cdtInTransmuter, uint256 totalCdtSupply) external;

    /// @notice Returns the current cap in DECIMAL_FRACTIONAL units (1e18 == 100%).
    ///         Semantics in Transmuter: cdtDeposited <= cap * usdcDeposited.
    function getCurrentCap() external view returns (uint256);

    /// @notice Returns the CDT-side allocation fraction the cap implies.
    ///         This is a convenience wrapper; consumers can also derive it
    ///         from getCurrentCap() directly.
    function getCdtSideAllocation() external view returns (uint256);

    /// @notice Full state snapshot for dashboards and tests.
    function getStateView() external view returns (
        uint256 currentCap,
        uint256 externalRatioFastTWAP,
        uint256 externalRatioBaselineTWAP,
        uint256 lastUpdateTimestamp,
        bool    isActivated
    );
}
