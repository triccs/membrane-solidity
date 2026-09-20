// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneConstants} from "../lib/Constants.sol";

/// @title CollateralInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/collateral.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_max_ltv_bounded                          : expensive | revert (iterates basket)
///         - inv_max_ltv_hard_cap                         : expensive | revert
///         - inv_owner_governance_distinct                : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_COL      : cheap     | revert (composite)
///         - inv_instantiate_assets_bypass_onboarding     : ghost     | log    (history witness)
///         - inv_autonomous_windows_in_future_when_created: ghost     | log    (history witness)
///         - inv_onboarding_end_immutable                 : cheap     | revert (STRUCTURAL)
library CollateralInvariants {
    struct CollateralType {
        bytes32 denom;
        uint256 max_LTV;
    }

    struct Basket {
        CollateralType[] collateral_types;
    }

    struct Config {
        address owner;
        address governance;
        uint256 max_ltv_cap;
    }

    /// @dev Bound to the production constant so the ghost oracle can never be
    ///      looser than the cap `Collateral.currentMaxLTV` actually enforces.
    ///      Previously a local `99e16` literal, which left an LTV in (90%, 99%]
    ///      violating the real cap without tripping this invariant.
    ///      Owner-ruled 2026-09-19: the per-asset `max_ltv_cap` may exceed the
    ///      90% default up to `NO_DELAY_LTV_HARD_CAP`, so the ABSOLUTE ceiling
    ///      is the bound every asset must satisfy; the tighter per-asset cap is
    ///      enforced by `Collateral.currentMaxLTV` itself.
    uint256 internal constant MAX_LTV_HARD_CAP = MembraneConstants.NO_DELAY_LTV_HARD_CAP; // 96% absolute

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_max_ltv_bounded(Basket memory b, Config memory c) internal pure returns (bool) {
        uint256 n = b.collateral_types.length;
        for (uint256 i = 0; i < n; i++) {
            if (b.collateral_types[i].max_LTV > c.max_ltv_cap) return false;
        }
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    function inv_max_ltv_hard_cap(Basket memory b) internal pure returns (bool) {
        uint256 n = b.collateral_types.length;
        for (uint256 i = 0; i < n; i++) {
            if (b.collateral_types[i].max_LTV > MAX_LTV_HARD_CAP) return false;
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_no_unilateral_capital_loss_path_COL(Basket memory b, Config memory c)
        internal
        pure
        returns (bool)
    {
        return inv_max_ltv_hard_cap(b) && inv_owner_governance_distinct(c);
    }

    /// COST: ghost (iterates history) | FAIL-MODE: log
    /// FV-only — checks history of past asset onboardings; cannot be evaluated from
    /// current storage in production. Lift to handler test only.
    function inv_instantiate_assets_bypass_onboarding() internal pure returns (bool) {
        // TODO: port from Quint inv_instantiate_assets_bypass_onboarding (history witness).
        return true;
    }

    /// COST: ghost (iterates history) | FAIL-MODE: log
    function inv_autonomous_windows_in_future_when_created() internal pure returns (bool) {
        // TODO: port from Quint inv_autonomous_windows_in_future_when_created (history witness).
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_onboarding_end_immutable() internal pure returns (bool) {
        // STRUCTURAL: enforced at action precondition; runtime no-op.
        return true;
    }
}
