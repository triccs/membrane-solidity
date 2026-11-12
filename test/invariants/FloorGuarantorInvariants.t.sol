// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {FloorGuarantorInvariants as FG} from "../../contracts/invariants/FloorGuarantorInvariants.sol";

/// @notice Two-sided tests for the PRE-CODE floor-loan guarantor predicates
///         (FG-1 … FG-15, `specs/FLOOR_LOAN_GUARANTOR.md` revision 2, board Q58 and Q75). Each
///         predicate is driven to TRUE on a compliant input and to FALSE on
///         the input an attacker or a careless builder would produce (N10).
contract FloorGuarantorInvariantsTest is Test {
    // FG-1. Attacker direction: the module charges floor losses to tranche
    // stake that never opted in (lenders lose capital they did not price).
    // Revision 2: no depositor without an opt-in record pays in any state
    // (see `paidNonOpted` in the FG-7 test).
    function test_FG1_OptIn() public pure {
        assertTrue(FG.inv_coverage_requires_opt_in(true, 100));
        assertTrue(FG.inv_coverage_requires_opt_in(false, 0));
        assertFalse(FG.inv_coverage_requires_opt_in(false, 1), "coverage without opt-in");
    }

    // FG-2. Direction: a stale or hand-set premium underprices the put
    // (guarantors subsidise borrowers) or overprices it (borrowers overpay).
    function test_FG2_PremiumIsCurrentClearingPrice() public pure {
        assertTrue(FG.inv_premium_is_current_clearing_price(150, 150, 7, 7));
        assertFalse(FG.inv_premium_is_current_clearing_price(149, 150, 7, 7), "premium below clearing");
        assertFalse(FG.inv_premium_is_current_clearing_price(151, 150, 7, 7), "premium above clearing");
        assertFalse(FG.inv_premium_is_current_clearing_price(150, 150, 6, 7), "premium carried from a prior roll");
    }

    // FG-4. Direction: a borrower fills at a stale price the guarantor can no
    // longer revise (Q55: right within ±25 % on only 37–44 % of days).
    function test_FG4_StandingFillAgainstLiveQuote() public pure {
        assertTrue(FG.inv_standing_fill_against_live_quote(true, false, 100, 100, 50, 50));
        assertFalse(FG.inv_standing_fill_against_live_quote(false, false, 100, 50, 50, 50), "not revisable");
        assertFalse(FG.inv_standing_fill_against_live_quote(true, true, 100, 50, 50, 50), "cancelled quote");
        assertFalse(FG.inv_standing_fill_against_live_quote(true, false, 100, 101, 50, 50), "expired quote");
        assertFalse(FG.inv_standing_fill_against_live_quote(true, false, 100, 50, 50, 49), "fill below quote");
        assertFalse(FG.inv_standing_fill_against_live_quote(true, false, 100, 50, 50, 51), "fill above quote");
    }

    // FG-5. Direction: a guarantor exits while a book it covers is open, so
    // the loan it sold has less cover than it locked. After a tranche slash
    // the lock can exceed the stake (no ring-fence): then nothing may leave.
    function test_FG5_StakeLock() public pure {
        assertTrue(FG.inv_stake_lock(100, 60, 40));
        assertTrue(FG.inv_stake_lock(100, 100, 0));
        assertTrue(FG.inv_stake_lock(80, 100, 0), "slashed below the lock: nothing withdrawable");
        assertFalse(FG.inv_stake_lock(100, 60, 41), "withdrawable eats locked stake");
        assertFalse(FG.inv_stake_lock(80, 100, 1), "withdrawal from stake slashed below its lock");
    }

    // FG-5 (owner ruling 2026-11-12: nothing to fence). Direction: a
    // guarantor wants its locked stake exempt from ordinary bad debt, so the
    // other depositors of the tranche pay its share (Q75 rule K1: +11 % to
    // more than 10x on them). The opposite error over-slashes the guarantor.
    function test_FG5_LockedStakeTakesOrdinaryLoss() public pure {
        assertTrue(FG.inv_locked_stake_takes_ordinary_loss(1000, 900, 50_000, 45_000), "pro-rata 10 % slash");
        assertTrue(FG.inv_locked_stake_takes_ordinary_loss(1000, 1000, 50_000, 50_000), "no slash");
        assertTrue(FG.inv_locked_stake_takes_ordinary_loss(1000, 0, 50_000, 0), "tranche wiped out");
        assertTrue(FG.inv_locked_stake_takes_ordinary_loss(1001, 334, 3, 1), "one wei of rounding");
        assertFalse(FG.inv_locked_stake_takes_ordinary_loss(1000, 1000, 50_000, 45_000), "locked stake exempt (a fence)");
        assertFalse(FG.inv_locked_stake_takes_ordinary_loss(1000, 902, 50_000, 45_000), "locked stake under-slashed");
        assertFalse(FG.inv_locked_stake_takes_ordinary_loss(1000, 898, 50_000, 45_000), "locked stake over-slashed");
        assertFalse(FG.inv_locked_stake_takes_ordinary_loss(1000, 1100, 50_000, 55_000), "a slash cannot raise the tranche");
        assertFalse(FG.inv_locked_stake_takes_ordinary_loss(1000, 0, 0, 0), "empty tranche");
    }

    // FG-6. Direction: the split mints (sellers and backers paid more than
    // the borrower paid) or leaks (premium paid but owed to nobody, e.g. a
    // protocol slice that revision 2 removed).
    function test_FG6_PremiumSplitConserves() public pure {
        assertTrue(FG.inv_premium_split_conserves(1000, 100, 720, 180));
        assertTrue(FG.inv_premium_split_conserves(1000, 0, 1000, 0), "self-backed: whole premium to the seller");
        assertTrue(FG.inv_premium_split_conserves(1000, 1000, 0, 0), "whole escrow paid a shortfall");
        assertFalse(FG.inv_premium_split_conserves(1000, 100, 720, 181), "split mints");
        assertFalse(FG.inv_premium_split_conserves(1000, 100, 720, 179), "split leaks");
    }

    function _alloc() internal pure returns (FG.LossAllocation memory a) {
        a.shortfall = 1000;
        a.availEscrow = 100;
        a.paidEscrow = 100;
        a.availOwn = 500;
        a.paidOwn = 500;
        a.availBacking = 600;
        a.paidBacking = 400;
    }

    // FG-7/FG-8 (revision 2). Directions: (1) the seller skips its layers and
    // pushes the loss onto its backers, onto another seller, onto depositors
    // who did not opt in, or onto Disco / MBRN; (2) the loss is
    // under-allocated and becomes hidden bad debt; (3) a deficit is recorded
    // while the seller or its backers still hold stake; (4) layers are
    // over-charged.
    function test_FG7_FG8_LossWaterfall() public pure {
        FG.LossAllocation memory a = _alloc();
        assertTrue(FG.inv_floor_loss_waterfall(a), "escrow, own stake, part of backing");

        FG.LossAllocation memory small = _alloc();
        small.shortfall = 80;
        small.paidEscrow = 80;
        small.paidOwn = 0;
        small.paidBacking = 0;
        assertTrue(FG.inv_floor_loss_waterfall(small), "escrow alone covers a small loss");

        // A slash took most of the stake: every layer is exhausted and the
        // rest is a recorded deficit (FG-8).
        FG.LossAllocation memory slashed = _alloc();
        slashed.availOwn = 200;
        slashed.paidOwn = 200;
        slashed.availBacking = 300;
        slashed.paidBacking = 300;
        slashed.deficit = 400;
        assertTrue(FG.inv_floor_loss_waterfall(slashed), "deficit after all three layers are exhausted");

        a = _alloc();
        a.paidNonOpted = 1;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "a depositor with no opt-in record paid");

        a = _alloc();
        a.paidOtherSeller = 1;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "another seller paid this seller's share");

        a = _alloc();
        a.paidDisco = 1;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "Disco took a floor loss");

        a = _alloc();
        a.paidMbrn = 1;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "MBRN took a floor loss");

        a = _alloc();
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "hidden residual (under-allocated)");

        a = _alloc();
        a.paidBacking = 401;
        assertFalse(FG.inv_floor_loss_waterfall(a), "over-charged layers");

        a = _alloc();
        a.paidEscrow = 99;
        a.paidBacking = 401;
        assertFalse(FG.inv_floor_loss_waterfall(a), "own stake paid before escrow exhausted");

        a = _alloc();
        a.paidOwn = 499;
        a.paidBacking = 401;
        assertFalse(FG.inv_floor_loss_waterfall(a), "backers paid before the seller's own stake exhausted");

        a = _alloc();
        a.paidBacking = 300;
        a.deficit = 100;
        assertFalse(FG.inv_floor_loss_waterfall(a), "deficit recorded while backing remains");

        a = _alloc();
        a.availOwn = 600;
        a.paidBacking = 600;
        a.shortfall = 1300;
        a.deficit = 100;
        assertFalse(FG.inv_floor_loss_waterfall(a), "deficit recorded while own stake remains");

        a = _alloc();
        a.paidEscrow = 101;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "escrow paid more than it had");

        a = _alloc();
        a.paidOwn = 501;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "own stake paid more than it had");

        a = _alloc();
        a.shortfall = 1201;
        a.paidBacking = 601;
        assertFalse(FG.inv_floor_loss_waterfall(a), "backers paid more than they committed");
    }

    // FG-9. Directions: the borrower is re-priced mid-term (rate up), or the
    // split / guarantor legs do not net to F (someone is short-changed).
    function test_FG9_RateFixedAndGapOnGuarantors() public pure {
        assertTrue(FG.inv_borrower_rate_fixed(9e16, 9e16));
        assertFalse(FG.inv_borrower_rate_fixed(9e16, 10e16), "borrower re-priced up");
        assertFalse(FG.inv_borrower_rate_fixed(9e16, 8e16), "borrower re-priced down");

        assertTrue(FG.inv_rate_gap_on_guarantors(9e16, 3e16, 3e16, 6e16));
        assertTrue(FG.inv_rate_gap_on_guarantors(9e16, 10e16, 10e16, -1e16), "guarantors pay when A > F");
        assertFalse(FG.inv_rate_gap_on_guarantors(9e16, 10e16, 9e16, 0), "split capped at F, gap dropped");
        assertFalse(FG.inv_rate_gap_on_guarantors(9e16, 3e16, 3e16, 7e16), "guarantors over-paid");
    }

    // FG-10. Direction: originate riskier than the owner-ruled launch terms.
    function test_FG10_LaunchTerms() public pure {
        assertTrue(FG.inv_launch_terms(FG.FloorAsset.BTC, 45e16, 6));
        assertTrue(FG.inv_launch_terms(FG.FloorAsset.ETH, 40e16, 3));
        assertTrue(FG.inv_launch_terms(FG.FloorAsset.BTC, 30e16, 1));
        assertFalse(FG.inv_launch_terms(FG.FloorAsset.BTC, 45e16 + 1, 6), "BTC LTV above 45 %");
        assertFalse(FG.inv_launch_terms(FG.FloorAsset.BTC, 45e16, 7), "BTC term above 6 months");
        assertFalse(FG.inv_launch_terms(FG.FloorAsset.ETH, 40e16 + 1, 3), "ETH LTV above 40 %");
        assertFalse(FG.inv_launch_terms(FG.FloorAsset.ETH, 40e16, 4), "ETH term above 3 months");
        assertFalse(FG.inv_launch_terms(FG.FloorAsset.BTC, 45e16, 0), "zero-month term");
        assertFalse(FG.inv_launch_terms(FG.FloorAsset.OTHER, 1e16, 1), "asset other than BTC/ETH");
    }
    // FG-12. Direction: a delegate (a bot, a keeper, a vault) under-prices,
    // over-sizes or over-extends the guarantor's quotes beyond what the
    // guarantor allowed (Q69: a quoting delegate at its minimum premium
    // under-pays the guarantor by 33-68 % of fair value).
    function test_FG12_DelegateWithinBounds() public pure {
        FG.DelegateScope Q = FG.DelegateScope.QUOTE;
        FG.DelegateScope C = FG.DelegateScope.CANCEL;
        FG.DelegateAction POST = FG.DelegateAction.POST;
        FG.DelegateAction CANCEL = FG.DelegateAction.CANCEL;
        assertTrue(FG.inv_delegate_within_bounds(Q, POST, 150, 100, 10, 10, 3600, 3600, 90, 100));
        assertTrue(FG.inv_delegate_within_bounds(Q, POST, 150, 100, 10, 10, 30 days, 0, 1e30, 0), "zero = no bound set");
        assertTrue(FG.inv_delegate_within_bounds(C, CANCEL, 0, 100, 0, 10, 0, 3600, 0, 100), "cancel-only keeper cancels");
        assertTrue(FG.inv_delegate_within_bounds(Q, CANCEL, 0, 100, 0, 10, 0, 3600, 0, 100), "quoter cancels");
        assertFalse(FG.inv_delegate_within_bounds(FG.DelegateScope.NONE, CANCEL, 0, 0, 0, 0, 0, 0, 0, 0), "revoked delegate");
        assertFalse(FG.inv_delegate_within_bounds(C, POST, 150, 100, 10, 10, 3600, 3600, 0, 100), "cancel-only keeper posts");
        assertFalse(FG.inv_delegate_within_bounds(Q, POST, 99, 100, 10, 10, 3600, 3600, 0, 100), "below minimum premium");
        assertFalse(FG.inv_delegate_within_bounds(Q, POST, 150, 100, 11, 10, 3600, 3600, 0, 100), "above maximum size");
        assertFalse(FG.inv_delegate_within_bounds(Q, POST, 150, 100, 10, 10, 3601, 3600, 0, 100), "lifetime above the bound");
        assertFalse(FG.inv_delegate_within_bounds(Q, POST, 150, 100, 10, 10, 3600, 3600, 91, 100), "24 h fill cap exceeded");
    }

    // FG-13/FG-14. Direction: a seller (who may also be the borrower) sells
    // cover with less locked than the loan can lose; the tail then has no
    // payer who opted in (Q73: a free put worth 26-35 % of stake a year at
    // multiple 10). The opposite direction (over-lock) is allowed: it costs
    // only the chooser.
    function test_FG13_FG14_CoverLock() public pure {
        // debt 1000, F = 8 %, T = half a year: maximum shortfall 1040.
        assertEq(FG.maxShortfall(1000e18, 8e16, 365 days / 2), 1040e18);
        assertEq(FG.maxShortfall(3, 1e17, 365 days), 4, "interest rounds up");
        assertEq(FG.maxShortfall(1000, 0, 365 days), 1000);
        assertTrue(FG.inv_cover_lock(20e18, 1020e18, 0, 1000e18, 8e16, 365 days / 2), "self-backed");
        assertTrue(FG.inv_cover_lock(20e18, 320e18, 700e18, 1000e18, 8e16, 365 days / 2), "leveraged, fully backed");
        assertTrue(FG.inv_cover_lock(20e18, 2000e18, 0, 1000e18, 8e16, 365 days / 2), "over-lock is the chooser's cost");
        assertFalse(FG.inv_cover_lock(20e18, 1020e18 - 1, 0, 1000e18, 8e16, 365 days / 2), "one wei short");
        assertFalse(FG.inv_cover_lock(20e18, 100e18, 0, 1000e18, 8e16, 365 days / 2), "multiple 10 with no backing");
        assertFalse(FG.inv_cover_lock(0, 0, 0, 1, 0, 0), "nothing locked");
    }

    // FG-13/FG-14. Direction: a guarantor sells cover against stake that
    // pending bad debt is about to take, or against stake already locked.
    function test_FG13_FG14_FillCountsNetStake() public pure {
        assertTrue(FG.inv_fill_counts_net_stake(1000, 0, 400, 600));
        assertTrue(FG.inv_fill_counts_net_stake(1000, 100, 400, 500));
        assertFalse(FG.inv_fill_counts_net_stake(1000, 100, 400, 501), "counts stake that pending bad debt will take");
        assertFalse(FG.inv_fill_counts_net_stake(1000, 0, 400, 601), "double-locks stake");
        assertFalse(FG.inv_fill_counts_net_stake(1000, 1200, 0, 1), "stake fully under pending bad debt");
    }

    // FG-14. Direction: the module locks a depositor's stake as backing for a
    // guarantor it never chose, or above what it committed (this is how a
    // loss would reach people who did not opt in).
    function test_FG14_BackingOptIn() public pure {
        assertTrue(FG.inv_backing_opt_in(true, 500, 500));
        assertTrue(FG.inv_backing_opt_in(false, 0, 0), "no backing locked");
        assertFalse(FG.inv_backing_opt_in(false, 1, 500), "backing with no opt-in record");
        assertFalse(FG.inv_backing_opt_in(true, 501, 500), "backing above the commitment");
    }

    // FG-14. Direction: a seller puts in less escrow plus own stake per unit
    // of debt than it declared to its backers, so the backers' layer starts
    // lower than they priced (Q73: a zero-premium fill has no escrow).
    function test_FG14_DeclaredMinimum() public pure {
        assertTrue(FG.inv_declared_minimum(20, 180, 1000, 2e17), "exactly 0.20 per unit");
        assertTrue(FG.inv_declared_minimum(20, 500, 1000, 2e17), "more than declared");
        assertFalse(FG.inv_declared_minimum(0, 199, 1000, 2e17), "zero-premium fill below the declared minimum");
    }

    // FG-15. Direction: the curator's stake is spared and depositors pay
    // first, or the vault's loss is not fully allocated.
    function test_FG15_CuratorFirstLoss() public pure {
        assertTrue(FG.inv_curator_first_loss(80, 100, 80, 0), "curator stake alone");
        assertTrue(FG.inv_curator_first_loss(300, 100, 100, 200), "curator exhausted, then depositors");
        assertFalse(FG.inv_curator_first_loss(300, 100, 99, 201), "depositors paid while curator stake remains");
        assertFalse(FG.inv_curator_first_loss(300, 100, 101, 199), "curator paid more than its stake");
        assertFalse(FG.inv_curator_first_loss(300, 100, 100, 199), "vault loss under-allocated");
        assertFalse(FG.inv_curator_first_loss(300, 100, 100, 201), "vault loss over-allocated");
    }

    // FG-15. Direction: a curator is paid on premium volume, so selling
    // cheap cover (to bots or to itself, Q73: 59-232 bp per unit of debt)
    // still pays it.
    function test_FG15_VaultFeeOnSettledProfit() public pure {
        assertTrue(FG.inv_vault_fee_on_settled_profit(100, 1000, 1e17), "10 % of settled profit");
        assertTrue(FG.inv_vault_fee_on_settled_profit(0, 1000, 1e17), "fee waived");
        assertTrue(FG.inv_vault_fee_on_settled_profit(0, -500, 1e17), "no fee on a loss");
        assertFalse(FG.inv_vault_fee_on_settled_profit(101, 1000, 1e17), "fee above the declared rate");
        assertFalse(FG.inv_vault_fee_on_settled_profit(1, -500, 1e17), "fee on a book that lost");
        assertFalse(FG.inv_vault_fee_on_settled_profit(1, 0, 1e17), "fee on a book with no profit");
        assertFalse(FG.inv_vault_fee_on_settled_profit(0, 1000, 1e18 + 1), "fee rate above 100 %");
    }

    // FG-15. Direction: a new deposit is charged for a book opened before it
    // entered (old depositors dilute a visible loss onto new money).
    function test_FG15_VintageIsolation() public pure {
        assertTrue(FG.inv_vintage_isolation(5, 5, 100), "book opened in the entry roll");
        assertTrue(FG.inv_vintage_isolation(5, 7, 100), "book opened after entry");
        assertTrue(FG.inv_vintage_isolation(8, 7, 0), "older book, nothing charged");
        assertFalse(FG.inv_vintage_isolation(8, 7, 1), "charged for a book opened before entry");
    }

    // FG-15 / A-5. Direction: a curator or a delegate offers more stake in
    // one auction than the pace the vault or guarantor stored (Q71: a stake
    // sold in one auction sells at the bidders' price, 60-98 points under
    // fair value when it is larger than the informed depth).
    function test_FG15_ReleaseWithinSetting() public pure {
        assertTrue(FG.inv_release_within_setting(36, 1000, 36e15), "3.6 % of free stake");
        assertTrue(FG.inv_release_within_setting(1000, 1000, 0), "no pace set");
        assertFalse(FG.inv_release_within_setting(37, 1000, 36e15), "above the stored pace");
        assertFalse(FG.inv_release_within_setting(1001, 1000, 0), "offers more than the free stake");
    }
}
