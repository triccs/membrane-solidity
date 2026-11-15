// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title FloorGuarantorInvariants
/// @notice Floor-loan GUARANTOR rules as executable predicates (FG-1 … FG-11).
///         Owner instruction 2026-11-09 (board Q58): "Set the Guarantor rules
///         in the contracts somewhere so that future agents double check them
///         as if they are invariants."
/// @dev    PRE-CODE. No floor-loan module exists yet. The canonical register,
///         sources and check notes are in `specs/FLOOR_LOAN_GUARANTOR.md`.
///         When the floor module lands it MUST call these predicates at the
///         tail of each state-changing function (or from a Foundry
///         `invariant_*` handler), and append `FG_*` IDs to `InvariantId`
///         in `Invariants.sol` (append-only). A design that cannot satisfy a
///         predicate needs a new dated owner ruling first.
///
///         Per-invariant classification (COST | FAIL-MODE):
///         - FG-1  inv_coverage_requires_opt_in          : cheap | revert
///         - FG-2  inv_premium_is_current_clearing_price : cheap | revert
///         - FG-3  (no formula pricing)                  : STRUCTURAL — review gate, see spec
///         - FG-4  inv_standing_fill_against_live_quote  : cheap | revert
///         - FG-5  inv_stake_lock                        : cheap | revert
///         - FG-6  inv_premium_split_conserves           : cheap | revert
///         - FG-7/8 inv_floor_loss_waterfall             : cheap | revert
///         - FG-9  inv_borrower_rate_fixed               : cheap | revert
///         - FG-9  inv_rate_gap_on_guarantors            : cheap | revert
///         - FG-10 inv_launch_terms                      : cheap | revert
///         - FG-11 (walked collateral sold, not held)    : STRUCTURAL — review gate, see spec
library FloorGuarantorInvariants {
    // -----------------------------------------------------------------
    // FG-10 launch terms (owner, board Q42 / design §3). Changing any of
    // these needs a new owner ruling.
    // -----------------------------------------------------------------
    uint256 internal constant BTC_MAX_LTV = 45e16; // 45 %
    uint256 internal constant ETH_MAX_LTV = 40e16; // 40 %
    uint256 internal constant BTC_MAX_TERM_MONTHS = 6;
    uint256 internal constant ETH_MAX_TERM_MONTHS = 3;

    enum FloorAsset {
        BTC,
        ETH,
        OTHER
    }

    /// @notice One bucket's settlement, by layer, in the order of FG-7.
    ///         `avail*` = what the layer could pay; `paid*` = what it paid.
    struct LossAllocation {
        uint256 shortfall;
        uint256 availEscrow;
        uint256 paidEscrow;
        uint256 availReserve;
        uint256 paidReserve;
        uint256 availFirstLoss;
        uint256 paidFirstLoss;
        uint256 availSecondLoss;
        uint256 paidSecondLoss;
        uint256 availJunior;
        uint256 paidJunior;
        uint256 paidSenior; // last layer: no availability gate
        uint256 paidDisco; // must be 0 (FG-7)
        uint256 paidMbrn; // must be 0 (FG-7)
    }

    /// @notice FG-1: a stake carries floor coverage only if its owner opted in.
    function inv_coverage_requires_opt_in(bool optedIn, uint256 coverage) internal pure returns (bool) {
        return coverage == 0 || optedIn;
    }

    /// @notice FG-2: the bucket premium is this roll's live clearing price.
    function inv_premium_is_current_clearing_price(
        uint256 premium,
        uint256 clearingPrice,
        uint64 premiumRoll,
        uint64 currentRoll
    ) internal pure returns (bool) {
        return premium == clearingPrice && premiumRoll == currentRoll;
    }

    /// @notice FG-4: a standing match fills only against a live, revisable
    ///         guarantor quote, at that quote's price.
    function inv_standing_fill_against_live_quote(
        bool quoteRevisable,
        bool quoteCancelled,
        uint64 quoteExpiry,
        uint64 nowTs,
        uint256 quotePremium,
        uint256 fillPremium
    ) internal pure returns (bool) {
        return quoteRevisable && !quoteCancelled && nowTs <= quoteExpiry && fillPremium == quotePremium;
    }

    /// @notice FG-5: stake backing an unsettled bucket cannot leave.
    function inv_stake_lock(uint256 stake, uint256 lockedForOpenBuckets, uint256 withdrawable)
        internal
        pure
        returns (bool)
    {
        return lockedForOpenBuckets <= stake && withdrawable <= stake - lockedForOpenBuckets;
    }

    /// @notice FG-6: the premium split creates and loses nothing.
    function inv_premium_split_conserves(
        uint256 premium,
        uint256 reserveSlice,
        uint256 firstLossShare,
        uint256 secondLossShare
    ) internal pure returns (bool) {
        return reserveSlice + firstLossShare + secondLossShare == premium;
    }

    /// @notice FG-7 + FG-8: layers pay in order, each only after every
    ///         earlier layer is exhausted, no layer pays more than it has,
    ///         Disco and MBRN pay nothing, and the shortfall is covered
    ///         EXACTLY (no unbacked bad debt, no over-charge).
    function inv_floor_loss_waterfall(LossAllocation memory a) internal pure returns (bool) {
        if (a.paidDisco != 0 || a.paidMbrn != 0) return false;
        if (a.paidEscrow > a.availEscrow || a.paidReserve > a.availReserve) return false;
        if (a.paidFirstLoss > a.availFirstLoss || a.paidSecondLoss > a.availSecondLoss) return false;
        if (a.paidJunior > a.availJunior) return false;
        // Order: a later layer may pay only if the previous one is exhausted.
        if (a.paidReserve > 0 && a.paidEscrow != a.availEscrow) return false;
        if (a.paidFirstLoss > 0 && a.paidReserve != a.availReserve) return false;
        if (a.paidSecondLoss > 0 && a.paidFirstLoss != a.availFirstLoss) return false;
        if (a.paidJunior > 0 && a.paidSecondLoss != a.availSecondLoss) return false;
        if (a.paidSenior > 0 && a.paidJunior != a.availJunior) return false;
        uint256 total = a.paidEscrow + a.paidReserve + a.paidFirstLoss + a.paidSecondLoss + a.paidJunior
            + a.paidSenior;
        return total == a.shortfall;
    }

    /// @notice FG-9: the borrower's rate is the rate fixed at fill.
    function inv_borrower_rate_fixed(uint256 rateAtFill, uint256 rateCharged) internal pure returns (bool) {
        return rateCharged == rateAtFill;
    }

    /// @notice FG-9: the revenue split receives the floating rate A and the
    ///         guarantors carry F − A (negative ⇒ guarantors pay).
    function inv_rate_gap_on_guarantors(
        uint256 fixedRate,
        uint256 floatingRate,
        uint256 splitRate,
        int256 guarantorRate
    ) internal pure returns (bool) {
        return splitRate == floatingRate && guarantorRate == int256(fixedRate) - int256(floatingRate);
    }

    /// @notice FG-10: launch terms. Terms are whole maturity months (monthly
    ///         buckets), at least one.
    function inv_launch_terms(FloorAsset asset, uint256 ltvAtOrigination, uint256 termMonths)
        internal
        pure
        returns (bool)
    {
        if (termMonths == 0) return false;
        if (asset == FloorAsset.BTC) return ltvAtOrigination <= BTC_MAX_LTV && termMonths <= BTC_MAX_TERM_MONTHS;
        if (asset == FloorAsset.ETH) return ltvAtOrigination <= ETH_MAX_LTV && termMonths <= ETH_MAX_TERM_MONTHS;
        return false;
    }
}
