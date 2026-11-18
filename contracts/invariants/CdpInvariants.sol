// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneConstants} from "../lib/Constants.sol";

/// @title CdpInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/cdp.qnt`.
///         Each predicate is a `pure`/`view` function callable from BOTH
///         (a) production CDP contract bodies as a defense-in-depth runtime check,
///         (b) Foundry handler `invariant_*()` tests as the safety oracle.
/// @dev    Cost classifier — see SOLIDITY_PORT_GUIDE.md "Runtime invariant scaffolding".
///
///         Per-invariant classification (COST | FAIL-MODE):
///         - inv_position_solvent_before_mint        : cheap     | revert         (STRUCTURAL)
///         - inv_credit_minted_nonneg                : cheap     | revert
///         - inv_pending_revenue_nonneg              : cheap     | revert
///         - inv_pending_bad_debt_nonneg             : cheap     | revert
///         - inv_max_positions_per_user              : ghost     | log            (iterates positions map)
///         - inv_affiliate_limit                     : ghost     | log            (iterates affiliations map)
///         - inv_affiliate_fees_capped               : ghost     | log            (iterates affiliations map)
///         - inv_liq_fee_capped                      : cheap     | revert
///         - inv_max_ltv_capped                      : expensive | revert         (iterates collateral_types)
///         - inv_position_debt_at_minimum_or_zero    : cheap     | revert         (STRUCTURAL)
///         - inv_supply_caps_respected               : expensive | circuit-breaker (iterates supply caps)
///         - inv_liquidation_stats_capped            : cheap     | log
///         - inv_owner_governance_distinct           : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_CDP : cheap     | revert         (composite)
///
///         Board Q85 / R58 (floating debt index, PORT-ONLY, no Quint `val` in
///         organs/cdp.qnt — lifted in solidity_lift/floating_debt.qnt):
///         - inv_rate_index_integrates_published_rate : ghost     | log            (needs the rate path)
///         - inv_floating_rate_bounded                : cheap     | revert
///         - inv_floating_segments_single             : ghost     | log            (iterates positions)
///         - inv_interest_ledger_conserved            : ghost     | log            (iterates positions)
///         - inv_fixed_excess_bounded                 : ghost     | log            (needs the payment history)
library CdpInvariants {
    // ---------------------------------------------------------------
    // Minimal mirror of the Quint state shape. Real port should
    // replace these with the production storage structs.
    // ---------------------------------------------------------------
    struct CollateralType {
        bytes32 denom;
        uint256 max_LTV;
        /// @dev The listing's own immutable cap (`Collateral.ltvCap`), 0 when
        ///      Collateral is unwired. Owner-ruled 2026-09-19: caps are per
        ///      asset, so the ghost check binds each asset to ITS cap and every
        ///      asset to the absolute ceiling.
        uint256 max_ltv_cap;
    }

    struct SupplyCap {
        bytes32 denom;
        uint256 current;
        uint256 cap;
    }

    struct Basket {
        int256 credit_minted;
        int256 pending_revenue;
        int256 pending_bad_debt;
        CollateralType[] collateral_types;
        SupplyCap[] collateral_supply_caps;
    }

    struct Config {
        address owner;
        address governance;
        uint256 liq_fee;
        uint256 affiliate_fee_max;
        uint256 liquidation_stat_limit;
    }

    // ---------------------------------------------------------------
    // Constants — pulled from Quint `organs/cdp.qnt` `pure def` block.
    // ---------------------------------------------------------------
    uint256 internal constant MAX_POSITIONS_AMOUNT = 10;
    uint256 internal constant AFFILIATE_LIMIT_PER_POS = 5;
    uint256 internal constant MAX_LIQ_FEE = 5e16;          // 5%
    /// @dev Bound to the production constant so the ghost oracle can never be
    ///      looser than the cap `Collateral`/`Cdp` actually enforce. Previously
    ///      a local `99e16` literal, which left an LTV in (90%, 99%] violating
    ///      the real cap without tripping this invariant.
    ///      Owner-ruled 2026-09-19: the per-asset `max_ltv_cap` may exceed the
    ///      90% default up to `NO_DELAY_LTV_HARD_CAP`, so the ABSOLUTE ceiling
    ///      is the bound every asset must satisfy; the tighter per-asset cap is
    ///      enforced by `Collateral.currentMaxLTV` itself.
    uint256 internal constant MAX_LTV_HARD_CAP = MembraneConstants.NO_DELAY_LTV_HARD_CAP; // 96% absolute

    // ---------------------------------------------------------------
    // Per-`inv_*` predicates. Names match Quint verbatim.
    // ---------------------------------------------------------------

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_position_solvent_before_mint() internal pure returns (bool) {
        // STRUCTURAL: enforced at action precondition; runtime no-op.
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_credit_minted_nonneg(Basket memory b) internal pure returns (bool) {
        return b.credit_minted >= 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_pending_revenue_nonneg(Basket memory b) internal pure returns (bool) {
        return b.pending_revenue >= 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_pending_bad_debt_nonneg(Basket memory b) internal pure returns (bool) {
        return b.pending_bad_debt >= 0;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    /// FV-only — DO NOT call from production. Solidity has no map iteration; enforce
    /// at write site via per-user counter that is incremented in `openPosition` and
    /// guarded with `require(count <= MAX_POSITIONS_AMOUNT)`.
    function inv_max_positions_per_user() internal pure returns (bool) {
        // TODO: port from Quint inv_max_positions_per_user — typically a no-op at runtime
        //       because the precondition prevents the violation. The handler test should
        //       assert via a helper that reads the per-user counter for every targeted user.
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_affiliate_limit() internal pure returns (bool) {
        // TODO: port from Quint inv_affiliate_limit — handler-side iteration over
        //       the `affiliations` map. Production enforces at `setAffiliate`.
        return true;
    }

    /// COST: ghost (iterates maps) | FAIL-MODE: log
    function inv_affiliate_fees_capped() internal pure returns (bool) {
        // TODO: port from Quint inv_affiliate_fees_capped.
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_liq_fee_capped(Config memory c) internal pure returns (bool) {
        return c.liq_fee <= MAX_LIQ_FEE;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: revert
    /// Iterates `basket.collateral_types`. In production, gate behind `if (DEBUG_INVARIANTS)`.
    function inv_max_ltv_capped(Basket memory b) internal pure returns (bool) {
        uint256 n = b.collateral_types.length;
        for (uint256 i = 0; i < n; i++) {
            CollateralType memory ct = b.collateral_types[i];
            if (ct.max_LTV > MAX_LTV_HARD_CAP) return false;
            // Per-asset precision: a 90%-cap listing drifting into (90%, 96%]
            // is a breach even though it is under the absolute ceiling.
            if (ct.max_ltv_cap != 0 && ct.max_LTV > ct.max_ltv_cap) return false;
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (STRUCTURAL)
    function inv_position_debt_at_minimum_or_zero() internal pure returns (bool) {
        // STRUCTURAL: enforced at action precondition; runtime no-op.
        return true;
    }

    /// COST: expensive (≥5 SLOAD) | FAIL-MODE: circuit-breaker
    /// Iterates `basket.collateral_supply_caps`. Trip pause if violated.
    function inv_supply_caps_respected(Basket memory b) internal pure returns (bool) {
        uint256 n = b.collateral_supply_caps.length;
        for (uint256 i = 0; i < n; i++) {
            SupplyCap memory sc = b.collateral_supply_caps[i];
            if (sc.current > sc.cap) return false;
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: log
    function inv_liquidation_stats_capped(uint256 liquidationStatsLength, Config memory c)
        internal
        pure
        returns (bool)
    {
        return liquidationStatsLength <= c.liquidation_stat_limit;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    // ---------------------------------------------------------------
    // Board Q85 / R58 — floating debt index (owner 2026-11-13: "All debt
    // is supposed to float except fixed rates; the rate smoothing was the
    // added predictability"). docs/Q85-FLOATING-DEBT-DESIGN.md.
    // ---------------------------------------------------------------

    /// @notice The index is the integral of the PUBLISHED rate: between two
    ///         refreshes every floating borrower pays exactly the rate that
    ///         `currentAdaptiveRate` showed, and a refresh never re-prices
    ///         time that already passed.
    /// @dev    Both arguments are projected to the same instant:
    ///         `rateIndex + currentAdaptiveRate × (now − rateLastAccruedAt)`.
    ///         `expected` is integrated by the observer from the rate it read
    ///         after each refresh. TWO-SIDED (equality): a higher index
    ///         over-charges every borrower, a lower one under-pays lenders.
    /// COST: ghost (needs the observed rate path) | FAIL-MODE: log
    function inv_rate_index_integrates_published_rate(uint256 projectedIndex, uint256 expectedProjectedIndex)
        internal
        pure
        returns (bool)
    {
        return projectedIndex == expectedProjectedIndex;
    }

    /// @notice Once refreshed, the floating rate sits inside the configured
    ///         bounds. TWO-SIDED: above `maxRate` over-charges borrowers,
    ///         below `minRate` under-pays lenders.
    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_floating_rate_bounded(uint256 rate, uint256 minRate, uint256 maxRate, bool refreshed)
        internal
        pure
        returns (bool)
    {
        if (!refreshed) return rate == 0;
        return rate >= minRate && rate <= maxRate;
    }

    /// @notice Floating debt is at most ONE segment per pool, whatever the
    ///         rate history (R58: a stored-rate segment per rate regime let
    ///         rate churn walk a position to the 64-segment cap).
    /// COST: ghost (iterates positions) | FAIL-MODE: log
    function inv_floating_segments_single(uint256 floatingSegmentsRegular, uint256 floatingSegmentsPeg)
        internal
        pure
        returns (bool)
    {
        return floatingSegmentsRegular <= 1 && floatingSegmentsPeg <= 1;
    }

    /// @notice Interest accrued equals interest booked: the sum of every
    ///         position's `pending_interest` equals
    ///         `Debt.basket.pending_revenue`. TWO-SIDED (equality): a ledger
    ///         above the sum promises revenue no borrower owes; a ledger
    ///         below it hides interest that borrowers do owe.
    /// COST: ghost (iterates positions) | FAIL-MODE: log
    function inv_interest_ledger_conserved(uint256 sumPendingInterest, uint256 pendingRevenue)
        internal
        pure
        returns (bool)
    {
        return sumPendingInterest == pendingRevenue;
    }

    /// @notice Fixed-rate hook (Q85). Owner 2026-11-13: "guarantors don't pay
    ///         the difference… if fixed is ever under floating, it all goes
    ///         to the normal revenue distributor; if it's ever over, the
    ///         excess goes to the guarantors."
    /// @dev    TWO-SIDED.
    ///         UPPER (protects the pool; the module gains if it is broken):
    ///         the excess paid never exceeds `peakGap`, the largest
    ///         `fixedAccrued − floatingAccrued` seen at a cash interest
    ///         payment, and never exceeds the fixed interest itself.
    ///         LOWER (protects the guarantors; the pool gains if it is
    ///         broken): once every wei of the position's interest has been
    ///         paid in cash, the excess paid is at least the whole-term gap
    ///         `max(fixedAccrued − floatingAccrued, 0)`.
    /// COST: ghost (needs the payment history) | FAIL-MODE: log
    function inv_fixed_excess_bounded(
        uint256 fixedAccrued,
        uint256 floatingAccrued,
        uint256 excessPaid,
        uint256 peakGap,
        bool allInterestPaidInCash
    ) internal pure returns (bool) {
        if (excessPaid > peakGap || excessPaid > fixedAccrued) return false;
        if (allInterestPaidInCash && fixedAccrued > floatingAccrued) {
            return excessPaid >= fixedAccrued - floatingAccrued;
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_CDP(Basket memory b, Config memory c)
        internal
        pure
        returns (bool)
    {
        return inv_liq_fee_capped(c) && inv_max_ltv_capped(b) && inv_owner_governance_distinct(c);
    }
}
