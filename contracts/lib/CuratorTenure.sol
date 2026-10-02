// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  CuratorTenure
/// @notice PORT-ONLY. Tenure weight `w` for the curator vested layer
///         (docs/CURATOR-POINTS-ACQUISITION-PLAN.md §3 C3; source design
///         "Curator Points & Lender Acquisition Model", 2026-09-30):
///
///           | Tenure  | w    |
///           |---------|------|
///           | Year 1  | 1.20 |
///           | Year 2  | 1.47 |
///           | Year 3  | 1.73 |
///           | Year 4+ | 2.00 |
///
///         i.e. `w = 1.2 + 0.8 · min(y, 3) / 3` with `y` = whole years of
///         tenure, stepping at each anniversary and stopping at year 4.
///         The step shape follows the design table; "linear vs
///         front-loaded" (design open decision 3) only changes this
///         function. Gap-reset policy (open decision 2) lives with the
///         caller that stores `firstCurationTs`, not here.
library CuratorTenure {
    uint256 internal constant YEAR_S = 365 days;
    uint256 internal constant W_START_WAD = 1.2e18;
    uint256 internal constant W_MAX_WAD = 2e18;
    uint256 internal constant RAMP_YEARS = 3;

    /// @notice Tenure weight (WAD) for a curator first active at
    ///         `firstCurationTs`, evaluated at `nowTs`. A future
    ///         `firstCurationTs` reads as zero tenure.
    function weightWad(uint256 firstCurationTs, uint256 nowTs) internal pure returns (uint256) {
        if (nowTs <= firstCurationTs) return W_START_WAD;
        uint256 y = (nowTs - firstCurationTs) / YEAR_S;
        if (y >= RAMP_YEARS) return W_MAX_WAD;
        return W_START_WAD + ((W_MAX_WAD - W_START_WAD) * y) / RAMP_YEARS;
    }
}
