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
///         - inv_founder_minted_under_ratio         : cheap     | revert (CLAIM-SITE ONLY, pre-finalize)
///         - inv_founder_start_set                  : cheap     | revert
///         - inv_founder_minted_under_final         : cheap     | revert (post-finalize)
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

    /// COST: cheap (2 SLOAD + 1 STATICCALL at the callsite) | FAIL-MODE: revert (CLAIM-SITE ONLY)
    /// @dev PORT-ONLY (`quint/organs/vesting.qnt` inv_founder_minted_under_max_basis
    ///      is the burn-robust ghost form). `founderMinted ≤ 9% · basis` where
    ///      `basis = totalSupply − founderMinted`. Checked ONLY at the end of
    ///      `withdrawFounderUnlocked` — an external BURNER_ROLE burn can shrink
    ///      the basis and transiently break this bound with no founder action,
    ///      so it must NOT join the global `_checkInvariants()` tail.
    ///      9e16/1e18 mirrors MembraneConstants.FOUNDER_VEST_RATIO over
    ///      DECIMAL_FRACTIONAL; `basis * 9e16` cannot overflow for any
    ///      reachable MBRN supply (would need ~1.3e42 whole tokens).
    function inv_founder_minted_under_ratio(uint256 founderMinted, uint256 basis)
        internal
        pure
        returns (bool)
    {
        return founderMinted <= (basis * 9e16) / 1e18;
    }

    /// COST: cheap (2 SLOAD) | FAIL-MODE: revert
    /// @dev PORT-ONLY. Founder configured ⇒ vest-start timestamp recorded.
    function inv_founder_start_set(address founder, uint64 founderVestStart)
        internal
        pure
        returns (bool)
    {
        return founder == address(0) || founderVestStart != 0;
    }

    /// COST: cheap (2 SLOAD) | FAIL-MODE: revert
    /// @dev PORT-ONLY. Once `finalizeFounderVest` freezes the entitlement
    ///      at the 4-year end, cumulative founder mints never exceed it.
    ///      Burn-robust (the ceiling is a fixed IOU, not supply-relative),
    ///      so this joins the global `_checkInvariants()` tail — guarded by
    ///      the finalized flag at the callsite.
    function inv_founder_minted_under_final(uint256 founderMinted, uint256 finalEntitlement)
        internal
        pure
        returns (bool)
    {
        return founderMinted <= finalEntitlement;
    }
}
