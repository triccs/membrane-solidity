// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title AcquisitionInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/acquisition.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_history_capped                       : cheap     | revert
///         - inv_window_id_monotone                   : cheap     | revert
///         - inv_total_deposits_nonneg                : cheap     | revert
///         - inv_pool_under_max                       : cheap     | revert
///         - inv_bump_rate_capped                     : cheap     | revert
///         - inv_intent_ratios_well_formed            : ghost     | log    (iterates user_intents map)
///         - inv_clawback_window_consistency          : ghost     | log    (iterates deposits map)
///         - inv_first_deposit_starts_timers          : cheap     | revert
///         - inv_owner_governance_distinct            : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_AQ   : cheap     | revert (composite)
///         - inv_rate_assurance                       : cheap     | revert (production runtime)
///
///         The last predicate (`inv_rate_assurance`) corresponds to the
///         `AcquisitionRateAssurance` action in
///         `specs/quint/organs/acquisition.qnt:535-550`. It is the only
///         entry in this library invoked from the production contract — the
///         rest of the predicates run only from the Foundry handler.
library AcquisitionInvariants {
    struct AcquisitionWindow {
        uint256 window_id;
        uint256 total_deposit_amount;
    }

    struct AcquisitionState {
        uint256 accrued_pool;
        uint256 bump_rate;
        bool window_timers_started;
        bool first_deposit_time_set;
    }

    struct AcquisitionConfig {
        uint256 max_mbrn_emission;
        uint256 max_bump_rate;
    }

    struct Config {
        address owner;
        address governance;
        uint256 cliff_period_seconds;
    }

    /// @notice Mirrors `pure val ACQUISITION_HISTORY_CAP` in the Quint module.
    /// @dev    Quint sets this to 365; the Solidity port pins it the same so
    ///         the lifted predicate matches.
    uint256 internal constant ACQUISITION_HISTORY_CAP = 365;

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert
    function inv_history_capped(uint256 historyLen) internal pure returns (bool) {
        return historyLen <= ACQUISITION_HISTORY_CAP;
    }

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert
    function inv_window_id_monotone(AcquisitionWindow memory current, uint256 currentWindowId)
        internal
        pure
        returns (bool)
    {
        return current.window_id <= currentWindowId;
    }

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert
    function inv_total_deposits_nonneg(AcquisitionWindow memory current) internal pure returns (bool) {
        // total_deposit_amount is uint256 in Solidity; non-negativity is type-inherent.
        // Kept for parity with Quint, which uses int.
        return current.total_deposit_amount == current.total_deposit_amount; // tautology
    }

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert
    function inv_pool_under_max(AcquisitionState memory s, AcquisitionConfig memory ac)
        internal
        pure
        returns (bool)
    {
        return s.accrued_pool <= ac.max_mbrn_emission;
    }

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert
    function inv_bump_rate_capped(AcquisitionState memory s, AcquisitionConfig memory ac)
        internal
        pure
        returns (bool)
    {
        return s.bump_rate <= ac.max_bump_rate;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    /// @dev Quint:`val inv_intent_ratios_well_formed` (lines 571-572).
    ///      The Foundry handler iterates `user_intents` directly when this
    ///      predicate is asserted; the library entry takes the per-user
    ///      ratio sum so callers can pass a single expanded entry.
    /// @param ratioSum sum of all `MbrnIntentOption.ratio` values for one user
    ///                 in DECIMAL_FRACTIONAL units.
    function inv_intent_ratios_well_formed(uint256 ratioSum) internal pure returns (bool) {
        // Quint's tolerance: total in [999e15, 1001e15] === [0.999, 1.001].
        return ratioSum >= 999e15 && ratioSum <= 1001e15;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    /// @dev Quint:`val inv_clawback_window_consistency` (lines 574-578).
    ///      The Foundry handler iterates the deposits map and calls this
    ///      with each (depositTime, vestedAt, cliff) triple.
    function inv_clawback_window_consistency(uint256 depositTime, uint256 vestedAt, uint256 cliffSeconds)
        internal
        pure
        returns (bool)
    {
        return vestedAt == depositTime + cliffSeconds;
    }

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert
    function inv_first_deposit_starts_timers(AcquisitionState memory s) internal pure returns (bool) {
        return !s.window_timers_started || s.first_deposit_time_set;
    }

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_AQ(
        AcquisitionState memory s,
        AcquisitionConfig memory ac,
        Config memory c
    ) internal pure returns (bool) {
        return inv_pool_under_max(s, ac) && inv_bump_rate_capped(s, ac) && inv_owner_governance_distinct(c);
    }

    /// COST: cheap (<=2 SLOAD) | FAIL-MODE: revert (production runtime)
    /// @notice Mirrors the `AcquisitionRateAssurance` action body from
    ///         `specs/quint/organs/acquisition.qnt:535-550`. The Rust impl
    ///         queries the Transmuter for its `acquisition_deposit_total` and
    ///         asserts |t - window.total_deposit_amount| <= 1.
    /// @param  transmuterTotal Transmuter-reported acquisition deposit total.
    /// @param  windowTotal     `current_acquisition_window.total_deposit_amount`.
    /// @return ok true iff the two totals agree within +/- 1.
    function inv_rate_assurance(uint256 transmuterTotal, uint256 windowTotal) internal pure returns (bool ok) {
        // sat_sub(windowTotal, 1)
        uint256 lo = windowTotal == 0 ? 0 : windowTotal - 1;
        uint256 hi = windowTotal + 1;
        return transmuterTotal >= lo && transmuterTotal <= hi;
    }
}
