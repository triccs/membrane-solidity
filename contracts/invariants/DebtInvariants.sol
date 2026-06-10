// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title DebtInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/debt.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_accrued_interest_formula      : expensive | log    (replays formula)
///         - inv_debt_under_cap                : cheap     | revert
///         - inv_interest_rate_capped          : cheap     | revert
///         - inv_borrow_limit_pct_capped       : cheap     | revert
///         - inv_minted_in_window_under_quota  : cheap     | revert
///         - inv_window_wellformed             : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_DBT : cheap | revert (composite)
library DebtInvariants {
    struct Basket {
        uint256 cdt_minted;
        uint256 debt_cap;
        uint256 minted_in_window;
        uint256 window_quota;
        uint256 window_start;
        uint256 window_end;
    }

    struct Config {
        address owner;
        address governance;
        uint256 interest_rate;
        uint256 borrow_limit_pct;
    }

    uint256 internal constant MAX_INTEREST_RATE = 1e18;        // 100%
    uint256 internal constant MAX_BORROW_LIMIT_PCT = 1e18;     // 100%

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: log
    function inv_accrued_interest_formula() internal pure returns (bool) {
        // TODO: port from Quint inv_accrued_interest_formula —
        //       check accrued = principal * rate * Δt within tolerance.
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_debt_under_cap(Basket memory b) internal pure returns (bool) {
        return b.cdt_minted <= b.debt_cap;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_interest_rate_capped(Config memory c) internal pure returns (bool) {
        return c.interest_rate <= MAX_INTEREST_RATE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_borrow_limit_pct_capped(Config memory c) internal pure returns (bool) {
        return c.borrow_limit_pct <= MAX_BORROW_LIMIT_PCT;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_minted_in_window_under_quota(Basket memory b) internal pure returns (bool) {
        return b.minted_in_window <= b.window_quota;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_window_wellformed(Basket memory b) internal pure returns (bool) {
        return b.window_start <= b.window_end;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_DBT(Basket memory b, Config memory c)
        internal
        pure
        returns (bool)
    {
        return inv_debt_under_cap(b) && inv_interest_rate_capped(c) && inv_borrow_limit_pct_capped(c);
    }
}
