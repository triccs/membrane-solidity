// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneConstants} from "../lib/Constants.sol";

/// @title OracleInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/shared/oracle.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_staleness_capped                       : cheap | revert
///         - inv_max_deviation_capped                   : cheap | revert
///         - inv_trip_threshold_at_least_max_deviation  : cheap | revert
///         - inv_owner_governance_distinct              : cheap | revert
///         - inv_no_unilateral_capital_loss_path_OR     : composite (cheap, revert)
library OracleInvariants {
    struct Config {
        address owner;
        address governance;
        uint256 fallbackStalenessS;
        uint256 maxDeviationPct;
        uint256 cbTripThresholdPct;
    }

    /// COST: cheap | FAIL-MODE: revert
    /// @notice `0 < fallback_staleness_s <= MAX_ORACLE_STALENESS_S`.
    /// @dev `oracle.qnt:312-314 inv_staleness_capped`.
    function inv_staleness_capped(Config memory c) internal pure returns (bool) {
        return c.fallbackStalenessS > 0 && c.fallbackStalenessS <= MembraneConstants.MAX_ORACLE_STALENESS_S;
    }

    /// COST: cheap | FAIL-MODE: revert
    /// @notice `max_per_update_deviation_pct <= MAX_PRICE_DEVIATION_PCT`.
    /// @dev `oracle.qnt:316-317 inv_max_deviation_capped`.
    function inv_max_deviation_capped(Config memory c) internal pure returns (bool) {
        return c.maxDeviationPct <= MembraneConstants.MAX_PRICE_DEVIATION_PCT;
    }

    /// COST: cheap | FAIL-MODE: revert
    /// @notice `cb_trip_threshold_pct >= max_per_update_deviation_pct`.
    /// @dev `oracle.qnt:319-320 inv_trip_threshold_at_least_max_deviation`.
    function inv_trip_threshold_at_least_max_deviation(Config memory c) internal pure returns (bool) {
        return c.cbTripThresholdPct >= c.maxDeviationPct;
    }

    /// COST: cheap | FAIL-MODE: revert
    /// @notice `owner != governance`.
    /// @dev `oracle.qnt:322-323 inv_owner_governance_distinct`.
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap | FAIL-MODE: revert (composite)
    /// @dev `oracle.qnt:330-334 inv_no_unilateral_capital_loss_path_OR`.
    function inv_no_unilateral_capital_loss_path_OR(Config memory c) internal pure returns (bool) {
        return inv_staleness_capped(c) && inv_max_deviation_capped(c)
            && inv_trip_threshold_at_least_max_deviation(c) && inv_owner_governance_distinct(c);
    }
}
