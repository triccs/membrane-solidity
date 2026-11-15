// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title FloorGuarantorInvariants
/// @notice Floor-loan and GUARANTOR rules as executable predicates (FG-1 … FG-17, W-3).
///         Owner instruction 2026-11-09 (board Q58): "Set the Guarantor rules
///         in the contracts somewhere so that future agents double check them
///         as if they are invariants."
/// @dev    PRE-CODE. No floor-loan module exists yet. The canonical register,
///         sources, evidence classes and open owner decisions are in
///         `specs/FLOOR_LOAN_GUARANTOR.md` (revision 3, 2026-11-12, board Q77).
///         When a floor module lands it MUST call these predicates at the
///         tail of each state-changing function (or from a Foundry
///         `invariant_*` handler), and append `FG_*` IDs to `InvariantId`
///         in `Invariants.sol` (append-only). A design that cannot satisfy a
///         predicate needs a new dated owner ruling first.
///
///         Revision 2 (owner rulings 2026-11-12 to 16:57): stake stays in the
///         Transmuter tranche and takes ordinary bad debt (nothing is fenced);
///         no multiple cap, no reserve slice, no protocol quote limits.
///
///         Revision 3 (owner rulings 2026-11-12 20:19, board Q77): after the
///         seller's escrow, own stake and opted-in backers, the tail of a
///         floor loss goes to the asset's junior tranche, then its senior
///         tranche, also for the gap left by a slash. The tranches are paid
///         a tail fee (FG-16) and the tail is bounded (FG-17). No deficit is
///         recorded. Lenders earn the floating rate on floor debt from a Cdp
///         index and sellers carry the gap; there is no gap account (FG-9).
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
///         - FG-9  inv_rate_leg                           : cheap | revert
///         - FG-10 inv_launch_terms                       : cheap | revert
///         - FG-10 inv_market_terms                       : cheap | revert
///         - FG-10 inv_launch_records                     : cheap | revert
///         - M-3   inv_tail_eligible                      : cheap | revert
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
///         - FG-16 inv_tail_fee                           : cheap | revert
///         - FG-16 inv_tail_escrow_conserves              : cheap | revert
///         - FG-17 inv_tail_bound                         : cheap | revert
///         - W-3   inv_wrapper_hard_locks                 : cheap | revert
///
///         Revision 5 (owner rulings 2026-11-15 14:34, board Q86): the risk
///         ladder. See the block at the end of this library.
///         - FG-19 inv_ladder_translation, inv_ladder_pin : cheap | revert
///         - FG-20 inv_ladder_cover_whole                 : O(rungs of the loan) | revert
///         - FG-21 inv_position_locked_until_settle       : cheap | revert
///         - FG-22 inv_held_revenue                       : cheap | revert
///         - FG-23 inv_ladder_walk                        : O(rungs of the loan) | revert
///         - FG-24 inv_sink                               : cheap | revert
///         - FG-25 inv_position_transfer                  : cheap | revert
///         - FG-9  inv_rate_leg_pro_rata                  : cheap | revert
///         - FG-26 inv_rate_taker                         : cheap | revert
///         - W-6   inv_exit_right                         : cheap | revert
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
    ///         order of FG-7 (revision 3). `avail*` = what the layer could
    ///         pay at settlement; `paid*` = what it paid.
    struct LossAllocation {
        uint256 shortfall;
        uint256 availEscrow; // 1. the seller's escrow in that book
        uint256 paidEscrow;
        uint256 availOwn; // 2. the seller's stake in the asset, value at settlement
        uint256 paidOwn;
        uint256 availBacking; // 3. opted-in backers of that seller, capped at commitments
        uint256 paidBacking;
        uint256 availTailEscrow; // 4. the book's tail escrow (tail fees, FG-16)
        uint256 paidTailEscrow;
        uint256 availJunior; // 5. the asset's junior tranche capital
        uint256 paidJunior;
        uint256 availSenior; // 6. the asset's senior tranche capital
        uint256 paidSenior;
        uint256 seniorHaircut; // what is left after the whole senior tranche (BAD_DEBT_WATERFALL §5)
        uint256 paidOtherSeller; // another seller's escrow, stake or backers: must be 0
        uint256 paidReserve; // the RevenueDistributor reserve: must be 0 (FG-7)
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

    /// @notice FG-6: the premium split creates and loses nothing. The tail
    ///         fee (FG-16) is the tranches' part; the protocol takes no slice.
    function inv_premium_split_conserves(
        uint256 premium,
        uint256 paidToShortfall,
        uint256 sellerShare,
        uint256 backerShare,
        uint256 tailFee
    ) internal pure returns (bool) {
        return paidToShortfall + sellerShare + backerShare + tailFee == premium;
    }

    /// @notice FG-7 + FG-8 (revision 3): the layers pay in order, each only
    ///         after every earlier layer is exhausted, no layer pays more
    ///         than it has, the reserve, Disco, MBRN and other sellers pay
    ///         nothing, a senior haircut exists only when every layer is
    ///         exhausted, and the paid amounts plus the haircut equal the
    ///         shortfall EXACTLY (no hidden bad debt, no over-charge).
    function inv_floor_loss_waterfall(LossAllocation memory a) internal pure returns (bool) {
        if (a.paidOtherSeller != 0 || a.paidReserve != 0 || a.paidDisco != 0 || a.paidMbrn != 0) return false;
        if (a.paidEscrow > a.availEscrow || a.paidOwn > a.availOwn || a.paidBacking > a.availBacking) return false;
        if (a.paidTailEscrow > a.availTailEscrow || a.paidJunior > a.availJunior || a.paidSenior > a.availSenior) {
            return false;
        }
        // Order: a later layer may pay only if the previous one is exhausted.
        if (a.paidOwn > 0 && a.paidEscrow != a.availEscrow) return false;
        if (a.paidBacking > 0 && a.paidOwn != a.availOwn) return false;
        if (a.paidTailEscrow > 0 && a.paidBacking != a.availBacking) return false;
        if (a.paidJunior > 0 && a.paidTailEscrow != a.availTailEscrow) return false;
        if (a.paidSenior > 0 && a.paidJunior != a.availJunior) return false;
        if (a.seniorHaircut > 0 && a.paidSenior != a.availSenior) return false;
        // A later layer that paid implies EVERY earlier layer is exhausted,
        // also when a layer in between had nothing to give.
        bool later = a.seniorHaircut > 0;
        if (later && a.paidSenior != a.availSenior) return false;
        later = later || a.paidSenior > 0;
        if (later && a.paidJunior != a.availJunior) return false;
        later = later || a.paidJunior > 0;
        if (later && a.paidTailEscrow != a.availTailEscrow) return false;
        later = later || a.paidTailEscrow > 0;
        if (later && a.paidBacking != a.availBacking) return false;
        later = later || a.paidBacking > 0;
        if (later && a.paidOwn != a.availOwn) return false;
        later = later || a.paidOwn > 0;
        if (later && a.paidEscrow != a.availEscrow) return false;
        return a.paidEscrow + a.paidOwn + a.paidBacking + a.paidTailEscrow + a.paidJunior + a.paidSenior
            + a.seniorHaircut == a.shortfall;
    }

    /// @notice FG-9: the borrower's rate is the rate fixed at fill.
    function inv_borrower_rate_fixed(uint256 rateAtFill, uint256 rateCharged) internal pure returns (bool) {
        return rateCharged == rateAtFill;
    }

    /// @notice [deprecated in revision 4: use `inv_rate_leg_owner_rule`. Owner
    ///         ruling 2026-11-13: sellers never pay the rate gap.]
    ///         FG-9 (revision 3): floor debt accrues the floating interest
    ///         `floatingAccrued`. The borrower pays the fixed base interest
    ///         `borrowerFixed`. Lenders (the revenue split) receive
    ///         `lenderReceived`. The seller layers receive the difference
    ///         when it is positive and pay it when it is negative
    ///         (`sellerNet`). `writtenOff` is floating interest that nobody
    ///         paid: allowed only when the seller layers are exhausted, and
    ///         never charged to the borrower or to the tranches as a loss.
    function inv_rate_leg(
        uint256 floatingAccrued,
        uint256 borrowerFixed,
        uint256 lenderReceived,
        int256 sellerNet,
        uint256 writtenOff,
        bool sellerLayersExhausted
    ) internal pure returns (bool) {
        if (lenderReceived + writtenOff != floatingAccrued) return false;
        if (writtenOff > 0 && !sellerLayersExhausted) return false;
        return int256(borrowerFixed) - int256(lenderReceived) == sellerNet;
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

    /// @notice FG-10 (revision 3, AWAITING OWNER APPROVAL): a floor-loan
    ///         market is a record. Only the fields the predicates read are
    ///         here; the collateral asset and the backing tranche are keys.
    struct MarketRecord {
        FloorAsset asset;
        uint256 maxLtvWad; // maximum LTV at origination
        uint256 maxTermMonths;
    }

    /// @notice FG-10: the two launch market records (owner, design §3).
    function inv_launch_records(MarketRecord memory btc, MarketRecord memory eth) internal pure returns (bool) {
        return btc.asset == FloorAsset.BTC && btc.maxLtvWad == BTC_MAX_LTV && btc.maxTermMonths == BTC_MAX_TERM_MONTHS
            && eth.asset == FloorAsset.ETH && eth.maxLtvWad == ETH_MAX_LTV && eth.maxTermMonths == ETH_MAX_TERM_MONTHS;
    }

    /// @notice FG-10 + M-2: a loan obeys its market record, and the record
    ///         never allows more LTV than an ordinary loan on that asset
    ///         (`assetMaxLtvWad` = `Collateral.currentMaxLTV(asset)`).
    function inv_market_terms(
        MarketRecord memory m,
        uint256 ltvAtOrigination,
        uint256 termMonths,
        uint256 assetMaxLtvWad
    ) internal pure returns (bool) {
        if (termMonths == 0 || m.maxTermMonths == 0 || m.maxLtvWad == 0) return false;
        if (m.maxLtvWad > assetMaxLtvWad) return false;
        return ltvAtOrigination <= m.maxLtvWad && termMonths <= m.maxTermMonths;
    }

    /// @notice [revision 4: M-3 stays the builder default until the owner
    ///         rules on M-6 (`inv_attachment`). Owner 2026-11-13: launch
    ///         records must not cap wider terms for ever.]
    ///         M-3: tail cover is allowed only in a market whose terms are no
    ///         wider than a launch record of the same asset. A fill with no
    ///         tail cover is allowed in any market (M-2).
    function inv_tail_eligible(MarketRecord memory m, MarketRecord memory launch, uint256 tailCover)
        internal
        pure
        returns (bool)
    {
        if (tailCover == 0) return true;
        return m.asset == launch.asset && m.asset != FloorAsset.OTHER && m.maxLtvWad <= launch.maxLtvWad
            && m.maxTermMonths <= launch.maxTermMonths;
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

    /// @notice FG-8 + FG-13 + FG-14 (revision 3): every fill has a whole cover
    ///         lock: escrow, the seller's own stake, opted-in backing and
    ///         tail cover from the asset's tranches sum to the maximum
    ///         shortfall. Self-backed cover is `lockedBacking == 0 &&
    ///         tailCover == 0`. Tail cover also needs `inv_tail_fee` and
    ///         `inv_tail_bound`.
    function inv_cover_lock(
        uint256 lockedEscrow,
        uint256 lockedOwn,
        uint256 lockedBacking,
        uint256 tailCover,
        uint256 debt,
        uint256 fixedRateWad,
        uint256 termSeconds
    ) internal pure returns (bool) {
        return lockedEscrow + lockedOwn + lockedBacking + tailCover >= maxShortfall(debt, fixedRateWad, termSeconds);
    }

    /// @notice FG-16: the tail fee of a fill is at least the bucket's
    ///         clearing premium for the term times the share of the maximum
    ///         shortfall that the tranches cover, rounded UP.
    ///         `clearingPremiumWad` is the bucket's current auction premium
    ///         per year (1e18 = 100 % of debt), NOT the fill's own premium.
    function inv_tail_fee(
        uint256 tailFee,
        uint256 tailCover,
        uint256 debt,
        uint256 fixedRateWad,
        uint256 termSeconds,
        uint256 clearingPremiumWad
    ) internal pure returns (bool) {
        if (tailCover == 0) return true;
        uint256 shortfallMax = maxShortfall(debt, fixedRateWad, termSeconds);
        uint256 num = debt * clearingPremiumWad * termSeconds;
        uint256 premiumForTerm = num == 0 ? 0 : (num - 1) / (WAD * YEAR) + 1;
        uint256 owedNum = premiumForTerm * tailCover;
        uint256 owed = owedNum == 0 ? 0 : (owedNum - 1) / shortfallMax + 1;
        return tailFee >= owed;
    }

    /// @notice FG-16: the tail escrow of a book creates and loses nothing:
    ///         fees in = paid to that book's tail + released to junior +
    ///         released to senior. Disco receives none.
    function inv_tail_escrow_conserves(
        uint256 tailFeesIn,
        uint256 paidToTail,
        uint256 releasedJunior,
        uint256 releasedSenior,
        uint256 releasedOther
    ) internal pure returns (bool) {
        return releasedOther == 0 && paidToTail + releasedJunior + releasedSenior == tailFeesIn;
    }

    /// @notice FG-17: after a fill that adds tail cover, the tail cover open
    ///         in the asset is at most x × the asset's junior tranche
    ///         capital, and x is at most 1 (1e18).
    function inv_tail_bound(uint256 openTailCoverAfter, uint256 addedTailCover, uint256 juniorCapital, uint256 xWad)
        internal
        pure
        returns (bool)
    {
        if (xWad > WAD) return false;
        if (addedTailCover == 0) return true; // a fall in junior capital stops new fills; it closes nothing
        return openTailCoverAfter * WAD <= xWad * juniorCapital;
    }

    /// @notice W-3: the HARD locks of one holder of a stake wrapper never
    ///         exceed the value of its shares, net of pending bad debt, at
    ///         the time of a new lock. The same value is never locked twice.
    function inv_wrapper_hard_locks(uint256 shareValueNet, uint256 hardLockedBefore, uint256 newHardLock)
        internal
        pure
        returns (bool)
    {
        return newHardLock == 0 || hardLockedBefore + newHardLock <= shareValueNet;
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

    // =================================================================
    // Revision 4 (2026-11-13, board Q81). Owner rulings of 2026-11-13 15:35.
    // =================================================================

    /// @notice FG-9 (revision 4, owner ruling 2026-11-13): the fixed and
    ///         floating rule, settled once per loan. `borrowerFixed` is the
    ///         fixed base interest that the borrower paid. `floatingAccrued`
    ///         is the floating interest that the same debt accrued.
    ///         Sellers receive `max(borrowerFixed - floatingAccrued, 0)` and
    ///         never pay. Lenders (the revenue split) receive
    ///         `min(borrowerFixed, floatingAccrued)`. The rest of the floating
    ///         interest is written off the interest ledger. It is never
    ///         charged to the borrower, to a seller or to a tranche as a loss.
    ///         Replaces `inv_rate_leg`, which let `sellerNet` go negative.
    function inv_rate_leg_owner_rule(
        uint256 floatingAccrued,
        uint256 borrowerFixed,
        uint256 lenderReceived,
        uint256 sellerReceived,
        uint256 writtenOff
    ) internal pure returns (bool) {
        uint256 lenderDue = borrowerFixed < floatingAccrued ? borrowerFixed : floatingAccrued;
        if (lenderReceived != lenderDue) return false;
        if (sellerReceived != borrowerFixed - lenderDue) return false;
        return writtenOff == floatingAccrued - lenderDue;
    }

    /// @notice M-6 (revision 4, AWAITING OWNER APPROVAL): the attachment rule.
    ///         A fill may use tail cover only if the seller layers pay every
    ///         loss until the sale proceeds of the collateral are below
    ///         `(1 - attachFallWad)` of the collateral value at origination.
    ///         Collateral value at origination is `debt / ltvWad`. So
    ///         `tailCover <= (1 - attachFall) * debt / ltv`. The rule reads no
    ///         price history, no volatility and no other market's record.
    ///         A fill with no tail cover passes in any market (M-2).
    function inv_attachment(uint256 tailCover, uint256 debt, uint256 ltvAtOriginationWad, uint256 attachFallWad)
        internal
        pure
        returns (bool)
    {
        if (tailCover == 0) return true;
        if (ltvAtOriginationWad == 0 || attachFallWad > WAD) return false;
        // tailCover * ltv <= (1 - D) * debt, with both sides in WAD^1 units of value
        return tailCover * ltvAtOriginationWad <= (WAD - attachFallWad) * debt;
    }

    /// @notice FG-18 (revision 4, AWAITING OWNER APPROVAL): tail cover sold
    ///         from a tail book is whole. The cover open in a tier is at most
    ///         the value pledged and locked to that tier, and a fill's
    ///         attachment fall is at least the tier's.
    function inv_tail_book_backed(
        uint256 openTailCoverAfter,
        uint256 lockedPledgeValue,
        uint256 fillAttachFallWad,
        uint256 tierAttachFallWad
    ) internal pure returns (bool) {
        if (fillAttachFallWad < tierAttachFallWad) return false;
        return openTailCoverAfter <= lockedPledgeValue;
    }

    /// @notice FG-18: a tail book is paid what it asked. `feePaid` for the
    ///         term is at least `askWad` per unit of tail cover.
    function inv_tail_fee_at_ask(uint256 feePaid, uint256 tailCover, uint256 askWad) internal pure returns (bool) {
        uint256 num = tailCover * askWad;
        uint256 due = num == 0 ? 0 : (num - 1) / WAD + 1;
        return feePaid >= due;
    }

    /// @notice A-4 (revision 4): a called auction. The caller commits a
    ///         binding order of at least the market minimum debt, and a
    ///         bucket is not called again inside `minInterval`.
    function inv_called_auction(
        uint64 nowTs,
        uint64 lastCalledTs,
        uint64 minInterval,
        uint256 callerOrder,
        uint256 minOrder,
        bool callerOrderBinding
    ) internal pure returns (bool) {
        if (!callerOrderBinding || callerOrder < minOrder || callerOrder == 0) return false;
        return lastCalledTs == 0 || nowTs >= lastCalledTs + minInterval;
    }
    // =================================================================
    // Revision 5 (2026-11-15, board Q86). Owner rulings of 2026-11-15 14:34:
    // lock the capital that backs a loan; hold its revenue to the end of the
    // period; a Disco-like risk ladder in the place of first-loss, backers
    // and the tail book; an uncovered tail never reaches the Disco MBRN
    // flow; fixed-over-floating interest is split pro rata on each payment.
    // FG-19, FG-20, FG-23 (walk-down), FG-25 and FG-26 AWAIT OWNER APPROVAL
    // in their details. See `specs/FLOOR_LOAN_GUARANTOR.md` revision 5.
    // =================================================================

    /// @notice One rung = one band of 1 % of the collateral value at
    ///         origination (the Disco slot step).
    uint256 internal constant RUNG_STEP = 1e16;

    /// @notice FG-19: the rung of a stake that states a share of the asset's
    ///         maximum LTV. `rung = floor(share * maxLtv / RUNG_STEP)`.
    function rungOfShare(uint256 shareWad, uint256 maxLtvWad) internal pure returns (uint256) {
        return (shareWad * maxLtvWad / WAD) / RUNG_STEP;
    }

    /// @notice FG-19: the share to store for a stake that names rung `rung`
    ///         while the maximum LTV is `maxLtvWad`. Rounded up, so that
    ///         `rungOfShare(shareOfRung(k, m), m) == k`.
    function shareOfRung(uint256 rung, uint256 maxLtvWad) internal pure returns (uint256) {
        uint256 num = rung * RUNG_STEP * WAD;
        return num == 0 ? 0 : (num - 1) / maxLtvWad + 1;
    }

    /// @notice FG-19 (AWAITING OWNER APPROVAL): the two ways to state a rung
    ///         map to the same rung at the statement. A stake stated as the
    ///         floor LTV `rung * RUNG_STEP` and a stake stated as
    ///         `shareWad` of `maxLtvWad` are on the same rung, and the rung
    ///         is not above the maximum LTV.
    function inv_ladder_translation(uint256 rung, uint256 shareWad, uint256 maxLtvWad) internal pure returns (bool) {
        if (rung == 0 || maxLtvWad == 0 || shareWad > WAD) return false;
        if (rung * RUNG_STEP > maxLtvWad) return false;
        return rungOfShare(shareWad, maxLtvWad) == rung;
    }

    /// @notice FG-19: free stake pinned to a share follows the maximum LTV;
    ///         locked stake never moves. `lockedRungBefore/After` is the
    ///         rung of a lock, `freeRungAfter` the rung read for free stake.
    function inv_ladder_pin(
        uint256 shareWad,
        uint256 maxLtvAfterWad,
        uint256 freeRungAfter,
        uint256 lockedRungBefore,
        uint256 lockedRungAfter
    ) internal pure returns (bool) {
        if (lockedRungAfter != lockedRungBefore) return false;
        return freeRungAfter == rungOfShare(shareWad, maxLtvAfterWad);
    }

    /// @notice FG-20: the cover that rung `rung` owes to a loan with start
    ///         value `startValue` (collateral value at origination) and
    ///         `owed = debt * (1 + F * T)`. The band is
    ///         `((rung - 1) %, rung %]` of the start value, cut at `owed`.
    function bandCover(uint256 rung, uint256 startValue, uint256 owed) internal pure returns (uint256) {
        if (rung == 0) return 0;
        uint256 top = rung * RUNG_STEP * startValue / WAD;
        uint256 bot = (rung - 1) * RUNG_STEP * startValue / WAD;
        if (top > owed) top = owed;
        if (bot > owed) bot = owed;
        return top - bot;
    }

    /// @notice FG-20 (AWAITING OWNER APPROVAL): the attachment rule of the
    ///         ladder. A fill is whole only if every rung from 1 up to the
    ///         loan's top band holds exactly its band, in held premium plus
    ///         locked stake. `coverByRung[i]` is rung `i + 1`. The sum is the
    ///         maximum shortfall. No rung above the top band is charged.
    function inv_ladder_cover_whole(uint256[] memory coverByRung, uint256 startValue, uint256 owed)
        internal
        pure
        returns (bool)
    {
        uint256 sum;
        for (uint256 i = 0; i < coverByRung.length; ++i) {
            if (coverByRung[i] != bandCover(i + 1, startValue, owed)) return false;
            sum += coverByRung[i];
        }
        return sum == owed;
    }

    /// @notice FG-21 (owner 2026-11-15): stake that backs a loan is locked
    ///         until that loan settles. `leftBeforeSettle` is any value of
    ///         the position that left the tranche, moved seat, was drawn as
    ///         a LiqQueue bid or was locked a second time before settlement.
    function inv_position_locked_until_settle(bool settled, uint256 leftBeforeSettle) internal pure returns (bool) {
        return settled || leftBeforeSettle == 0;
    }

    /// @notice FG-22 (owner 2026-11-15): the revenue of a position (its ask
    ///         and its share of the rate excess) is held until the loan
    ///         settles. It pays that position's own loss first. Nothing is
    ///         paid out before settlement, and the pay-out plus the loss it
    ///         paid equals what was held.
    function inv_held_revenue(bool settled, uint256 held, uint256 lossPaidFromHeld, uint256 paidOut)
        internal
        pure
        returns (bool)
    {
        if (!settled) return paidOut == 0 && lossPaidFromHeld == 0;
        return lossPaidFromHeld <= held && paidOut == held - lossPaidFromHeld;
    }

    /// @notice FG-23: the loss walk of one loan. Index 0 is the HIGHEST rung
    ///         of the loan (the first loss). `avail[i]` is what the rung
    ///         holds for this loan at settlement: held revenue plus locked
    ///         stake at its value now. `band[i]` is the rung's band cover at
    ///         the fill.
    ///         `walkDown == true` (AWAITING OWNER APPROVAL, board Q86 D5): a
    ///         rung pays `min(remaining, avail)`, so a deeper rung pays for a
    ///         higher rung that a slash cut, as a Disco slash walks the slots.
    ///         `walkDown == false`: a rung pays at most its own band.
    ///         What no rung paid goes to the sink (FG-24). The amounts sum to
    ///         the shortfall, and no rung pays while a higher rung still
    ///         holds value it must pay.
    function inv_ladder_walk(
        uint256 shortfall,
        uint256[] memory avail,
        uint256[] memory band,
        uint256[] memory paid,
        uint256 sinkPaid,
        bool walkDown
    ) internal pure returns (bool) {
        if (avail.length != band.length || avail.length != paid.length) return false;
        uint256 remaining = shortfall;
        uint256 carried; // loss a band could not pay (band walk only)
        for (uint256 i = 0; i < avail.length; ++i) {
            uint256 due;
            if (walkDown) {
                due = remaining < avail[i] ? remaining : avail[i];
                remaining -= due;
            } else {
                uint256 inBand = remaining < band[i] ? remaining : band[i];
                due = inBand < avail[i] ? inBand : avail[i];
                carried += inBand - due;
                remaining -= inBand;
            }
            if (paid[i] != due) return false;
        }
        return sinkPaid == remaining + carried;
    }

    /// @notice FG-24 (owner 2026-11-12 20:19 and 2026-11-15): what the rungs
    ///         of a loan cannot pay goes to the asset's junior tranche, then
    ///         its senior tranche, through the Cdp floor entry. It never
    ///         reaches the reserve, Disco revenue or the Disco MBRN auction.
    function inv_sink(
        uint256 gap,
        uint256 juniorCapital,
        uint256 juniorPaid,
        uint256 seniorCapital,
        uint256 seniorPaid,
        uint256 seniorHaircut,
        uint256 reservePaid,
        uint256 discoRevenuePaid,
        uint256 discoMbrnSold
    ) internal pure returns (bool) {
        if (reservePaid != 0 || discoRevenuePaid != 0 || discoMbrnSold != 0) return false;
        uint256 j = gap < juniorCapital ? gap : juniorCapital;
        if (juniorPaid != j) return false;
        uint256 rest = gap - j;
        uint256 s = rest < seniorCapital ? rest : seniorCapital;
        if (seniorPaid != s) return false;
        return seniorHaircut == rest - s;
    }

    /// @notice FG-25 (AWAITING OWNER APPROVAL): a locked position changes
    ///         owner whole. The lock, the held revenue and the stake move
    ///         together. The stake is worth at least the lock at the
    ///         transfer (a seller whose stake was slashed tops it up first).
    ///         The seller keeps no claim, and nothing leaves the tranche.
    function inv_position_transfer(
        uint256 lockBefore,
        uint256 lockAfter,
        uint256 heldBefore,
        uint256 heldAfter,
        uint256 stakeValueMoved,
        uint256 sellerClaimAfter,
        uint256 leftTranche
    ) internal pure returns (bool) {
        if (lockAfter != lockBefore || heldAfter != heldBefore) return false;
        if (sellerClaimAfter != 0 || leftTranche != 0) return false;
        return stakeValueMoved >= lockBefore;
    }

    /// @notice FG-9 (revision 5, owner 2026-11-15): "fixed 5, floating 4:
    ///         four fifths to the pool, one fifth to guarantors", on EACH
    ///         interest payment. With fixed at or under floating the whole
    ///         payment goes to the pool. Rounding favours the pool. The
    ///         positions of the loan never pay.
    function inv_rate_leg_pro_rata(
        uint256 payment,
        uint256 fixedAccrued,
        uint256 floatingAccrued,
        uint256 lenderReceived,
        uint256 guarantorReceived
    ) internal pure returns (bool) {
        if (lenderReceived + guarantorReceived != payment) return false;
        if (fixedAccrued == 0 || floatingAccrued >= fixedAccrued) return guarantorReceived == 0;
        return guarantorReceived == payment * (fixedAccrued - floatingAccrued) / fixedAccrued;
    }

    /// @notice FG-26 (AWAITING OWNER APPROVAL): a rate taker with a locked
    ///         margin. On a day with a shortfall (floating above fixed) the
    ///         taker tops lenders up by `min(shortfall, marginLeft)`, where
    ///         `marginLeft` counts the margin and what the taker has earned
    ///         on this loan so far. Lenders carry only what is beyond it.
    function inv_rate_taker(uint256 shortfall, uint256 marginLeft, uint256 topUp, uint256 lenderCarried)
        internal
        pure
        returns (bool)
    {
        uint256 due = shortfall < marginLeft ? shortfall : marginLeft;
        return topUp == due && lenderCarried == shortfall - due;
    }

    /// @notice W-6 (revision 5) and the Transmuter exit-intent fix (owner
    ///         2026-11-15: "all our unstaking is supposed to have a 2-day
    ///         expiry"). An exit right is consumed only inside its window,
    ///         only up to the amount that was requested, and only one right
    ///         is live for a holder, asset and seat.
    function inv_exit_right(
        uint64 nowTs,
        uint64 unlockTs,
        uint64 expireTs,
        uint256 requested,
        uint256 consumedAfter,
        uint256 liveRightsForKey
    ) internal pure returns (bool) {
        if (liveRightsForKey > 1) return false;
        if (consumedAfter == 0) return true;
        if (nowTs < unlockTs || nowTs > expireTs) return false;
        return consumedAfter <= requested;
    }
}
