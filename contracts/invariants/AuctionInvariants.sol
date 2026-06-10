// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title AuctionInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/auction.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_discount_initial_bounded             : cheap     | revert
///         - inv_discount_increase_bounded            : cheap     | revert
///         - inv_timeframe_bounded                    : cheap     | revert
///         - inv_twap_bounded                         : cheap     | revert
///         - inv_no_cdt_in_fee_auctions               : ghost     | log    (per-action witness)
///         - inv_mbrn_sale_allocations_consistent     : ghost     | log    (iterates sales)
///         - inv_mbrn_sale_summed_consistent          : ghost     | log    (sums sales)
///         - inv_owner_governance_distinct            : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_AU   : cheap     | revert (composite)
library AuctionInvariants {
    /// @notice Mirror of `auction.qnt:68-88` Config — the subset relevant
    ///         to the invariants. Carries (a) the bounds-checked knobs
    ///         and (b) the (owner, governance) pair for the
    ///         `inv_owner_governance_distinct` check.
    struct Config {
        address owner;
        address governance;
        uint256 initial_discount;
        uint256 discount_increase;
        uint256 timeframe;
        uint256 twap_period;
    }

    /// @notice Snapshot of an MBRN sale allocation (qnt:52-58).
    struct Allocation {
        uint256 mbrn_allocated;
        uint256 mbrn_used;
        uint256 cdt_bad_debt;
        uint256 cdt_fulfilled;
    }

    /// @notice Snapshot of the singleton MBRN sale (qnt:60-66) plus the
    ///         per-asset allocation list. The library treats the sale as
    ///         absent when `active == false`.
    struct SaleSnapshot {
        bool active;
        uint256 max_cdt;
        uint256 cdt_fulfilled;
        Allocation[] allocations;
    }

    // qnt:26-35 — hard caps mirrored verbatim. The runtime contract enforces
    // each on every config-write so these predicates capture the steady-state
    // monitoring view.
    uint256 internal constant MIN_DISCOUNT_PCT = 1e16; // 1%
    uint256 internal constant MAX_DISCOUNT_PCT = 1e17; // 10%
    uint256 internal constant MIN_DISCOUNT_INCREASE = 1e16; // 1%
    uint256 internal constant MAX_DISCOUNT_INCREASE = 5e16; // 5%
    uint256 internal constant MIN_TIMEFRAME = 10;
    uint256 internal constant MAX_TIMEFRAME = 300;
    uint256 internal constant MIN_TWAP = 60;
    uint256 internal constant MAX_TWAP = 480;

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_discount_initial_bounded(Config memory c) internal pure returns (bool) {
        return c.initial_discount >= MIN_DISCOUNT_PCT && c.initial_discount <= MAX_DISCOUNT_PCT;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_discount_increase_bounded(Config memory c) internal pure returns (bool) {
        return c.discount_increase >= MIN_DISCOUNT_INCREASE && c.discount_increase <= MAX_DISCOUNT_INCREASE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_timeframe_bounded(Config memory c) internal pure returns (bool) {
        return c.timeframe >= MIN_TIMEFRAME && c.timeframe <= MAX_TIMEFRAME;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_twap_bounded(Config memory c) internal pure returns (bool) {
        return c.twap_period >= MIN_TWAP && c.twap_period <= MAX_TWAP;
    }

    /// COST: ghost (per-action witness) | FAIL-MODE: log
    /// @notice qnt:427-428. Caller passes `cdtPresent = feeAuctions[cdt].exists`.
    function inv_no_cdt_in_fee_auctions(bool cdtPresent) internal pure returns (bool) {
        return !cdtPresent;
    }

    /// COST: ghost (iterates sales) | FAIL-MODE: log
    /// @notice qnt:430-438 — per-allocation invariant
    ///         `cdt_fulfilled ≤ cdt_bad_debt && mbrn_used ≤ mbrn_allocated`.
    function inv_mbrn_sale_allocations_consistent(SaleSnapshot memory s) internal pure returns (bool) {
        if (!s.active) return true;
        uint256 len = s.allocations.length;
        for (uint256 i = 0; i < len; ++i) {
            Allocation memory a = s.allocations[i];
            if (a.cdt_fulfilled > a.cdt_bad_debt) return false;
            if (a.mbrn_used > a.mbrn_allocated) return false;
        }
        return true;
    }

    /// COST: ghost (sums sales) | FAIL-MODE: log
    /// @notice qnt:440-444 — `cdt_fulfilled ≤ max_cdt`.
    function inv_mbrn_sale_summed_consistent(SaleSnapshot memory s) internal pure returns (bool) {
        if (!s.active) return true;
        return s.cdt_fulfilled <= s.max_cdt;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    /// @notice qnt:449-454 composite for the no-unilateral-capital-loss
    ///         predicate on Auction. Excludes the TWAP bound per the qnt
    ///         (TWAP is in `safety` but not in this composite).
    function inv_no_unilateral_capital_loss_path_AU(Config memory c) internal pure returns (bool) {
        return inv_discount_initial_bounded(c) && inv_discount_increase_bounded(c) && inv_timeframe_bounded(c)
            && inv_no_cdt_in_fee_auctions(false) && inv_owner_governance_distinct(c);
    }

    /// @notice qnt:456-464 — full safety bundle. Caller passes the live
    ///         CDT-in-fee-auctions witness and the sale snapshot.
    function safety(Config memory c, bool cdtPresent, SaleSnapshot memory s) internal pure returns (bool) {
        return inv_discount_initial_bounded(c) && inv_discount_increase_bounded(c) && inv_timeframe_bounded(c)
            && inv_twap_bounded(c) && inv_no_cdt_in_fee_auctions(cdtPresent)
            && inv_mbrn_sale_allocations_consistent(s) && inv_mbrn_sale_summed_consistent(s)
            && inv_no_unilateral_capital_loss_path_AU(c);
    }
}
