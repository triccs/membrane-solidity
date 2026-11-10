// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IAvoidanceRateSource
/// @notice The seam through which the borrower-rate DESTINATION is fed once
///         the redemption engine (W3) ships. `avoidanceRate()` returns the
///         *avoidance rate* — the market-disciplined base rate on undeployed
///         CDT — annualized and scaled to 1e18 (DECIMAL_FRACTIONAL/yr, the
///         same units as `ratesConfig.baseInterestRate`).
///
/// @dev    PORT-ONLY. This interface has NO CosmWasm/Rust analogue: it is a
///         forward-declared seam introduced by the deployment-vault honey-pot
///         redesign, not a ported handler. See
///         `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` HP-35 / HP-35b.
///
///         DESTINATION SWAP (2026-07-21, W1 Stage 3): the adaptive-rate
///         destination used to be the average of LtvDisco comparative-supply
///         and TVL-standardized insurance ratios. That logic is deleted; the
///         destination is now `avoidanceRate()` when a source is wired, else
///         the config fallback `ratesConfig.baseInterestRate`. The retained
///         exponential smoothing (`CdpInternal.adaptiveSmoothRate`), the
///         min/max clamps and the fixed-rate segment machinery are unchanged.
///
///         FUTURE IMPLEMENTATION (HP-35b): the avoidance rate is the pro-rata
///         (AUM-weighted) payment rate of the LOWEST 0.5% bucket of the
///         redemption queue. Bucket membership derives from the redemption
///         queue, so non-redemption-exposed (CDT-denominated) vaults are
///         excluded automatically and dust vaults are numerically irrelevant.
///         When no source is wired, the config fallback holds.
interface IAvoidanceRateSource {
    /// @notice The avoidance rate: annualized, 1e18-scaled
    ///         (DECIMAL_FRACTIONAL per year).
    function avoidanceRate() external view returns (uint256);

    /// @notice True once `avoidanceRate()` reports a DISCOVERED market rate,
    ///         false while it still reports the genesis seed.
    /// @dev    Q58-B (owner 2026-11-09, "Launch risk is obviously a no go"):
    ///         Cdp anchors each asset's adaptive rate to the first discovered
    ///         value instead of smoothing up from the seed (board Q53: 149 days
    ///         more than 100 bp low at k = 1/yr). Must be a stored read that
    ///         never reverts, like `avoidanceRate()`.
    function avoidanceRateDiscovered() external view returns (bool);
}
