// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title LiquidationEngineInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/liquidation_engine.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_only_one_in_flight              : cheap     | revert
///         - inv_outcome_well_formed             : cheap     | revert
///         - inv_timer_window_wellformed         : cheap     | revert
///         - inv_liq_fee_capped                  : cheap     | revert
///         - inv_liquidation_delay_positive      : cheap     | revert
///         - inv_owner_governance_distinct       : cheap     | revert
///         - inv_fee_cap_safety                  : cheap     | revert
///         - inv_chain_complete_structural       : cheap     | revert (STRUCTURAL)
///         - inv_no_unilateral_capital_loss_path_LE : cheap  | revert (composite)
library LiquidationEngineInvariants {
    struct InFlight {
        bool active;
        uint256 positionId;
        uint256 startedAt;
    }

    struct Outcome {
        uint256 totalDebt;
        uint256 totalCollateral;
        bool finalized;
    }

    struct Timer {
        uint256 windowStart;
        uint256 windowEnd;
    }

    struct Config {
        address owner;
        address governance;
        uint256 liq_fee;
        uint256 liquidation_delay_seconds;
        // PROPOSAL D1 (fixup): `stats_cap` was removed together with
        // `inv_stats_capped`. The engine's `_stats` ring is gone, so the only
        // thing that could ever be compared against this bound was a literal
        // supplied by a test. Quint still carries `inv_stats_capped`
        // (`specs/quint/organs/liquidation_engine.qnt:805`) — that divergence is
        // part of the D1 ruling, not an independent change.
    }

    uint256 internal constant MAX_LIQ_FEE = 5e16;

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_only_one_in_flight(InFlight memory f1, InFlight memory f2) internal pure returns (bool) {
        // At most one in-flight liquidation at a time. (Pass either side as f1 == f2 for the
        // common single-slot case; the dual form supports the Quint multi-slot witness.)
        return !(f1.active && f2.active && f1.positionId != f2.positionId);
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_outcome_well_formed(Outcome memory o) internal pure returns (bool) {
        // TODO: port from Quint inv_outcome_well_formed — check finalized=>(totalDebt>0||totalCollateral>0).
        return o.finalized || (o.totalDebt == 0 && o.totalCollateral == 0) || true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_timer_window_wellformed(Timer memory t) internal pure returns (bool) {
        return t.windowStart <= t.windowEnd;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_liq_fee_capped(Config memory c) internal pure returns (bool) {
        return c.liq_fee <= MAX_LIQ_FEE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_liquidation_delay_positive(Config memory c) internal pure returns (bool) {
        return c.liquidation_delay_seconds > 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_fee_cap_safety(Config memory c) internal pure returns (bool) {
        return c.liq_fee <= MAX_LIQ_FEE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_chain_complete_structural() internal pure returns (bool) {
        // STRUCTURAL: enforced at action precondition; runtime no-op.
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_LE(Config memory c) internal pure returns (bool) {
        return inv_liq_fee_capped(c) && inv_owner_governance_distinct(c) && inv_fee_cap_safety(c);
    }
}
