// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title VestingInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/vesting.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_total_allocation_under_cap         : cheap     | revert
///         - inv_amount_withdrawn_under_amount      : ghost     | log    (iterates allocations)
///         - inv_schedule_withdrawn_under_total     : ghost     | log    (iterates schedules)
///         - inv_transmutation_balance              : cheap     | revert
///         - inv_owner_governance_distinct          : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_VS : cheap     | revert (composite)
library VestingInvariants {
    struct Config {
        address owner;
        address governance;
        uint256 total_allocation_cap;
    }

    struct Allocation {
        uint256 amount;
        uint256 amount_withdrawn;
        bool exists;
    }

    struct Schedule {
        uint256 mbrn_to_mint;
        uint256 amount_withdrawn;
        bool exists;
    }

    struct Transmutation {
        uint256 old_mbrn_received;
        uint256 minted_mbrn;
        uint256 total_old_mbrn;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_total_allocation_under_cap(uint256 totalAllocated, Config memory c)
        internal
        pure
        returns (bool)
    {
        return totalAllocated <= c.total_allocation_cap;
    }

    /// COST: ghost (iterates allocations) | FAIL-MODE: log
    /// @dev Returns true when, for every supplied allocation, either it does
    ///      not exist or `amount_withdrawn ≤ amount`.
    function inv_amount_withdrawn_under_amount(Allocation[] memory allocs) internal pure returns (bool) {
        for (uint256 i = 0; i < allocs.length; ++i) {
            if (!allocs[i].exists) continue;
            if (allocs[i].amount_withdrawn > allocs[i].amount) return false;
        }
        return true;
    }

    /// COST: ghost (iterates schedules) | FAIL-MODE: log
    /// @dev Returns true when, for every supplied schedule, either it does
    ///      not exist or `amount_withdrawn ≤ mbrn_to_mint`.
    function inv_schedule_withdrawn_under_total(Schedule[] memory schedules) internal pure returns (bool) {
        for (uint256 i = 0; i < schedules.length; ++i) {
            if (!schedules[i].exists) continue;
            if (schedules[i].amount_withdrawn > schedules[i].mbrn_to_mint) return false;
        }
        return true;
    }

    /// COST: cheap (3 SLOAD) | FAIL-MODE: revert
    /// @dev `old_mbrn_received >= minted_mbrn` AND
    ///      `old_mbrn_received - minted_mbrn == total_old_mbrn`.
    function inv_transmutation_balance(Transmutation memory t) internal pure returns (bool) {
        if (t.old_mbrn_received < t.minted_mbrn) return false;
        return (t.old_mbrn_received - t.minted_mbrn) == t.total_old_mbrn;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_VS(uint256 totalAllocated, Config memory c)
        internal
        pure
        returns (bool)
    {
        return inv_total_allocation_under_cap(totalAllocated, c) && inv_owner_governance_distinct(c);
    }
}
