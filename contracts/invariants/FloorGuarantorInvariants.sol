// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title FloorGuarantorInvariants
/// @notice Floor-loan and GUARANTOR rules as executable predicates (FG-1 … FG-15).
///         Owner instruction 2026-11-09 (board Q58): "Set the Guarantor rules
///         in the contracts somewhere so that future agents double check them
///         as if they are invariants."
/// @dev    PRE-CODE. No floor-loan module exists yet. The canonical register,
///         sources, evidence classes and open owner decisions are in
///         `specs/FLOOR_LOAN_GUARANTOR.md` (revision 2, 2026-11-12, board Q75).
///         When a floor module lands it MUST call these predicates at the
///         tail of each state-changing function (or from a Foundry
///         `invariant_*` handler), and append `FG_*` IDs to `InvariantId`
///         in `Invariants.sol` (append-only). A design that cannot satisfy a
///         predicate needs a new dated owner ruling first.
///
///         Revision 2 (owner rulings 2026-11-12): stake stays in the Transmuter
///         tranche and takes ordinary bad debt (no ring-fence); every fill locks
///         its maximum shortfall from escrow, the seller's own stake and
///         opted-in backers; depositors with no opt-in record never pay a floor
///         loss; no multiple cap, no reserve slice, no protocol quote limits.
///
///         Per-invariant classification (COST | FAIL-MODE):
///         - FG-1  inv_coverage_requires_opt_in           : cheap | revert
///         - FG-2  inv_premium_is_current_clearing_price  : cheap | revert
///         - FG-3  (no formula pricing)                   : STRUCTURAL — review gate, see spec
///         - FG-4  inv_standing_fill_against_live_quote   : cheap | revert
///         - FG-5  inv_stake_lock                         : cheap | revert
///         - FG-5  inv_locked_stake_takes_ordinary_loss   : cheap | revert
///         - FG-6  inv_premium_split_conserves            : cheap | revert
///         - FG-7/8 inv_floor_loss_waterfall              : cheap | revert
///         - FG-9  inv_borrower_rate_fixed                : cheap | revert
///         - FG-9  inv_rate_gap_on_guarantors             : cheap | revert
///         - FG-10 inv_launch_terms                       : cheap | revert
///         - FG-11 (walked collateral sold, not held)     : STRUCTURAL — review gate, see spec
///         - FG-12 inv_delegate_within_bounds             : cheap | revert
///         - FG-13/14 inv_cover_lock                      : cheap | revert
///         - FG-13/14 inv_fill_counts_net_stake           : cheap | revert
///         - FG-14 inv_backing_opt_in                     : cheap | revert
///         - FG-14 inv_declared_minimum                   : cheap | revert
///         - FG-15 inv_curator_first_loss                 : cheap | revert
///         - FG-15 inv_vault_fee_on_settled_profit        : cheap | revert
///         - FG-15 inv_vintage_isolation                  : cheap | revert
///         - FG-15 / A-5 inv_release_within_setting       : cheap | revert
library FloorGuarantorInvariants {
    // -----------------------------------------------------------------
    // FG-10 launch terms (owner, board Q42 / design §3). Changing any of
    // these needs a new owner ruling.
    // -----------------------------------------------------------------
    uint256 internal constant BTC_MAX_LTV = 45e16; // 45 %
    uint256 internal constant ETH_MAX_LTV = 40e16; // 40 %
    uint256 internal constant BTC_MAX_TERM_MONTHS = 6;
    uint256 internal constant ETH_MAX_TERM_MONTHS = 3;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;

    enum FloorAsset {
        BTC,
        ETH,
        OTHER
    }

    /// @notice FG-12 delegate scope. NONE = no authority.
    enum DelegateScope {
        NONE,
        CANCEL,
        QUOTE
    }

    /// @notice FG-12 delegate action. POST covers post and revise.
    enum DelegateAction {
        CANCEL,
        POST
    }

    /// @notice One seller's share of one book's shortfall, by layer, in the
    ///         order of FG-7 (revision 2). `avail*` = what the layer could
    ///         pay at settlement; `paid*` = what it paid.
    struct LossAllocation {
        uint256 shortfall;
        uint256 availEscrow; // the seller's escrow in that book
        uint256 paidEscrow;
        uint256 availOwn; // the seller's stake in the asset, value at settlement
        uint256 paidOwn;
        uint256 availBacking; // opted-in backers of that seller, capped at commitments
        uint256 paidBacking;
        uint256 deficit; // recorded floor deficit (FG-8); only after 1–3 are exhausted
        uint256 paidNonOpted; // any stake with no opt-in record: must be 0 (FG-1)
        uint256 paidOtherSeller; // another seller's escrow, stake or backers: must be 0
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

    /// @notice FG-5: stake under a cover lock cannot leave. Values, not shares.
    ///         After a tranche slash `lockedValue` may exceed `stakeValue`
    ///         (owner ruling 2026-11-12: no ring-fence). Then nothing is
    ///         withdrawable.
    function inv_stake_lock(uint256 stakeValue, uint256 lockedValue, uint256 withdrawableValue)
        internal
        pure
        returns (bool)
    {
        uint256 free = stakeValue > lockedValue ? stakeValue - lockedValue : 0;
        return withdrawableValue <= free;
    }

    /// @notice FG-5: locked stake takes an ordinary tranche slash pro rata,
    ///         like every other share of its tranche. `stake*` is one
    ///         holder's stake value; `tranche*` is the tranche's
    ///         `total_staked`, before and after the slash. One wei of
    ///         rounding is allowed in either direction.
    function inv_locked_stake_takes_ordinary_loss(
        uint256 stakeBefore,
        uint256 stakeAfter,
        uint256 trancheBefore,
        uint256 trancheAfter
    ) internal pure returns (bool) {
        if (trancheBefore == 0 || trancheAfter > trancheBefore) return false;
        uint256 expected = stakeBefore * trancheAfter / trancheBefore;
        return stakeAfter <= expected + 1 && stakeAfter + 1 >= expected;
    }

    /// @notice FG-6: the premium split creates and loses nothing. The
    ///         protocol takes no slice (no reserve share in revision 2).
    function inv_premium_split_conserves(
        uint256 premium,
        uint256 paidToShortfall,
        uint256 sellerShare,
        uint256 backerShare
    ) internal pure returns (bool) {
        return paidToShortfall + sellerShare + backerShare == premium;
    }

    /// @notice FG-7 + FG-8: one seller's layers pay in order, each only
    ///         after every earlier layer is exhausted, no layer pays more
    ///         than it has, nobody else pays, a deficit is recorded only
    ///         when layers 1–3 are exhausted, and paid + deficit equals the
    ///         shortfall EXACTLY (no hidden bad debt, no over-charge).
    function inv_floor_loss_waterfall(LossAllocation memory a) internal pure returns (bool) {
        if (a.paidNonOpted != 0 || a.paidOtherSeller != 0 || a.paidDisco != 0 || a.paidMbrn != 0) return false;
        if (a.paidEscrow > a.availEscrow || a.paidOwn > a.availOwn || a.paidBacking > a.availBacking) return false;
        // Order: a later layer may pay only if the previous one is exhausted.
        if (a.paidOwn > 0 && a.paidEscrow != a.availEscrow) return false;
        if (a.paidBacking > 0 && a.paidOwn != a.availOwn) return false;
        if (a.deficit > 0) {
            if (a.paidEscrow != a.availEscrow || a.paidOwn != a.availOwn || a.paidBacking != a.availBacking) {
                return false;
            }
        }
        return a.paidEscrow + a.paidOwn + a.paidBacking + a.deficit == a.shortfall;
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

    /// @notice FG-12: a delegate acts only inside its scope and the bounds the
    ///         guarantor stored. `maxLifetime == 0` and `maxFillPer24h == 0`
    ///         mean "no bound". A CANCEL is always inside the bounds of an
    ///         active delegate. A POST needs the QUOTE scope.
    function inv_delegate_within_bounds(
        DelegateScope scope,
        DelegateAction action,
        uint256 premium,
        uint256 minPremium,
        uint256 size,
        uint256 maxSize,
        uint64 lifetime,
        uint64 maxLifetime,
        uint256 filledLast24h,
        uint256 maxFillPer24h
    ) internal pure returns (bool) {
        if (scope == DelegateScope.NONE) return false;
        if (action == DelegateAction.CANCEL) return true;
        if (scope != DelegateScope.QUOTE) return false;
        if (premium < minPremium || size > maxSize) return false;
        if (maxLifetime != 0 && lifetime > maxLifetime) return false;
        if (maxFillPer24h != 0 && filledLast24h + size > maxFillPer24h) return false;
        return true;
    }

    /// @notice The maximum shortfall of a loan: debt × (1 + F × T), rounded UP.
    ///         `fixedRateWad` is the all-in rate per year (1e18 = 100 %).
    function maxShortfall(uint256 debt, uint256 fixedRateWad, uint256 termSeconds) internal pure returns (uint256) {
        uint256 num = debt * fixedRateWad * termSeconds;
        uint256 den = WAD * YEAR;
        return debt + (num == 0 ? 0 : (num - 1) / den + 1);
    }

    /// @notice FG-13 + FG-14: every fill locks its maximum shortfall from
    ///         three sources only: escrow, the seller's own stake, opted-in
    ///         backing. Self-backed cover is the case `lockedBacking == 0`.
    function inv_cover_lock(
        uint256 lockedEscrow,
        uint256 lockedOwn,
        uint256 lockedBacking,
        uint256 debt,
        uint256 fixedRateWad,
        uint256 termSeconds
    ) internal pure returns (bool) {
        return lockedEscrow + lockedOwn + lockedBacking >= maxShortfall(debt, fixedRateWad, termSeconds);
    }

    /// @notice FG-13 + FG-14: at a fill, stake is counted at its value net of
    ///         its share of the tranche's pending bad debt, and net of what
    ///         is already locked.
    function inv_fill_counts_net_stake(
        uint256 stakeValueGross,
        uint256 pendingBadDebtShare,
        uint256 lockedBefore,
        uint256 newLock
    ) internal pure returns (bool) {
        uint256 net = stakeValueGross > pendingBadDebtShare ? stakeValueGross - pendingBadDebtShare : 0;
        return lockedBefore + newLock <= net;
    }

    /// @notice FG-14: backing stake is locked only for the guarantor its
    ///         owner opted in to, and never above what the owner committed.
    function inv_backing_opt_in(bool backerOptedInToSeller, uint256 backingLockedTotal, uint256 committed)
        internal
        pure
        returns (bool)
    {
        return backingLockedTotal == 0 || (backerOptedInToSeller && backingLockedTotal <= committed);
    }

    /// @notice FG-14: escrow plus own stake per unit of debt is at least the
    ///         minimum the seller declared to its backers (1e18 = 1 per unit).
    function inv_declared_minimum(uint256 lockedEscrow, uint256 lockedOwn, uint256 debt, uint256 declaredMinWad)
        internal
        pure
        returns (bool)
    {
        return (lockedEscrow + lockedOwn) * WAD >= declaredMinWad * debt;
    }

    /// @notice FG-15: inside a guarantor vault the curator's stake pays the
    ///         vault's floor loss before any depositor's stake.
    function inv_curator_first_loss(
        uint256 vaultLoss,
        uint256 curatorStakeAvail,
        uint256 paidCurator,
        uint256 paidDepositors
    ) internal pure returns (bool) {
        if (paidCurator > curatorStakeAvail) return false;
        if (paidDepositors > 0 && paidCurator != curatorStakeAvail) return false;
        return paidCurator + paidDepositors == vaultLoss;
    }

    /// @notice FG-15: the curator's fee is a share of a book's settled
    ///         profit. No fee on a book that settled at a loss or at zero,
    ///         and no fee on premium volume.
    function inv_vault_fee_on_settled_profit(uint256 feeTaken, int256 settledProfit, uint256 feeRateWad)
        internal
        pure
        returns (bool)
    {
        if (feeRateWad > WAD) return false;
        if (settledProfit <= 0) return feeTaken == 0;
        return feeTaken * WAD <= uint256(settledProfit) * feeRateWad;
    }

    /// @notice FG-15: a depositor's stake covers only books opened while it
    ///         was in the vault. Rolls are monthly indexes.
    function inv_vintage_isolation(uint64 depositorEntryRoll, uint64 bookOpenRoll, uint256 chargedToDepositor)
        internal
        pure
        returns (bool)
    {
        return chargedToDepositor == 0 || depositorEntryRoll <= bookOpenRoll;
    }

    /// @notice FG-15 / A-5: what a vault or a guarantor offers in one auction
    ///         (or fills in 24 hours) is within the release pace it stored.
    ///         `releaseWad == 0` means "no pace set": everything may be offered.
    function inv_release_within_setting(uint256 offered, uint256 freeStake, uint256 releaseWad)
        internal
        pure
        returns (bool)
    {
        if (offered > freeStake) return false;
        if (releaseWad == 0) return true;
        return offered * WAD <= freeStake * releaseWad;
    }
}
