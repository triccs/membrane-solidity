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
}
