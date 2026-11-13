// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {FloorGuarantorInvariants as FG} from "../../contracts/invariants/FloorGuarantorInvariants.sol";

/// @notice Two-sided tests for the PRE-CODE floor-loan guarantor predicates
///         (FG-1 … FG-18, W-3, M-6, A-4, `specs/FLOOR_LOAN_GUARANTOR.md` revision 4, board Q58, Q75, Q77 and Q81). Each
///         predicate is driven to TRUE on a compliant input and to FALSE on
///         the input an attacker or a careless builder would produce (N10).
contract FloorGuarantorInvariantsTest is Test {
    // FG-1. Attacker direction: the module counts a stake as a seller layer
    // although its owner never opted in. Revision 3: depositors who did not
    // opt in pay only as tranche holders, in the tail steps of FG-7.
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
    // protocol slice, or a tail fee that is charged and then dropped).
    function test_FG6_PremiumSplitConserves() public pure {
        assertTrue(FG.inv_premium_split_conserves(1000, 100, 720, 180, 0));
        assertTrue(FG.inv_premium_split_conserves(1000, 0, 1000, 0, 0), "self-backed: whole premium to the seller");
        assertTrue(FG.inv_premium_split_conserves(1000, 1000, 0, 0, 0), "whole escrow paid a shortfall");
        assertTrue(FG.inv_premium_split_conserves(1000, 0, 400, 100, 500), "leveraged: tail fee is part of the premium");
        assertFalse(FG.inv_premium_split_conserves(1000, 100, 720, 181, 0), "split mints");
        assertFalse(FG.inv_premium_split_conserves(1000, 100, 720, 179, 0), "split leaks");
        assertFalse(FG.inv_premium_split_conserves(1000, 0, 500, 100, 500), "tail fee charged on top and minted");
        assertFalse(FG.inv_premium_split_conserves(1000, 0, 400, 100, 499), "tail fee short-paid");
    }

    function _alloc() internal pure returns (FG.LossAllocation memory a) {
        a.shortfall = 1000;
        a.availEscrow = 100;
        a.paidEscrow = 100;
        a.availOwn = 500;
        a.paidOwn = 500;
        a.availBacking = 600;
        a.paidBacking = 400;
        a.availTailEscrow = 50;
        a.availJunior = 5000;
        a.availSenior = 5000;
    }

    /// A leveraged loan at multiple 10 with no backers: the tail reaches the tranches.
    function _tail() internal pure returns (FG.LossAllocation memory a) {
        a.shortfall = 1000;
        a.availEscrow = 20;
        a.paidEscrow = 20;
        a.availOwn = 100;
        a.paidOwn = 100;
        a.availTailEscrow = 30;
        a.paidTailEscrow = 30;
        a.availJunior = 5000;
        a.paidJunior = 850;
        a.availSenior = 5000;
    }

    // FG-7/FG-8 (revision 3). Directions: (1) a seller skips its layers and
    // pushes the loss onto its backers, another seller or the tranches while
    // it still holds stake (it keeps capital that others pay for); (2) the
    // tranches are hit while the tail escrow, which is their own fee, still
    // holds funds; (3) senior is hit before junior is exhausted; (4) the
    // reserve, Disco or MBRN is charged; (5) the loss is under-allocated and
    // becomes hidden bad debt; (6) layers are over-charged.
    function test_FG7_FG8_LossWaterfall() public pure {
        FG.LossAllocation memory a = _alloc();
        assertTrue(FG.inv_floor_loss_waterfall(a), "escrow, own stake, part of backing");

        FG.LossAllocation memory small = _alloc();
        small.shortfall = 80;
        small.paidEscrow = 80;
        small.paidOwn = 0;
        small.paidBacking = 0;
        assertTrue(FG.inv_floor_loss_waterfall(small), "escrow alone covers a small loss");

        assertTrue(FG.inv_floor_loss_waterfall(_tail()), "tail: escrow, own stake, tail escrow, junior");

        // A slash took most of the seller's stake: the slash gap is paid as
        // tail (owner ruling 2026-11-12 20:19), not recorded as a deficit.
        FG.LossAllocation memory slashed = _alloc();
        slashed.availOwn = 200;
        slashed.paidOwn = 200;
        slashed.availBacking = 300;
        slashed.paidBacking = 300;
        slashed.paidTailEscrow = 50;
        slashed.paidJunior = 350;
        assertTrue(FG.inv_floor_loss_waterfall(slashed), "slash gap paid by the tail escrow, then junior");

        // Junior is exhausted, senior pays, the rest is the senior haircut.
        FG.LossAllocation memory deep = _tail();
        deep.shortfall = 12000;
        deep.availJunior = 5000;
        deep.paidJunior = 5000;
        deep.paidSenior = 5000;
        deep.seniorHaircut = 12000 - 20 - 100 - 30 - 5000 - 5000;
        assertTrue(FG.inv_floor_loss_waterfall(deep), "junior, then senior, then the haircut hole");

        a = _alloc();
        a.paidOtherSeller = 1;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "another seller paid this seller's share");

        a = _alloc();
        a.paidReserve = 1;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "the reserve took a floor loss");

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
        a.paidEscrow = 50;
        a.paidBacking = 450;
        assertFalse(FG.inv_floor_loss_waterfall(a), "own stake paid before escrow exhausted");

        a = _alloc();
        a.paidOwn = 400;
        a.paidBacking = 500;
        assertFalse(FG.inv_floor_loss_waterfall(a), "backers paid before the seller's own stake exhausted");

        a = _alloc();
        a.paidBacking = 300;
        a.paidJunior = 100;
        assertFalse(FG.inv_floor_loss_waterfall(a), "junior paid while backing and the tail escrow remain");

        a = _tail();
        a.paidOwn = 50;
        a.paidJunior = 900;
        assertFalse(FG.inv_floor_loss_waterfall(a), "the seller kept stake and pushed the loss to junior");

        a = _tail();
        a.paidTailEscrow = 0;
        a.paidJunior = 880;
        assertFalse(FG.inv_floor_loss_waterfall(a), "junior paid before its own tail escrow");

        a = _tail();
        a.paidJunior = 800;
        a.paidSenior = 50;
        assertFalse(FG.inv_floor_loss_waterfall(a), "senior paid before junior is exhausted");

        a = _tail();
        a.paidJunior = 800;
        a.seniorHaircut = 50;
        assertFalse(FG.inv_floor_loss_waterfall(a), "haircut recorded while the tranches hold capital");

        a = _alloc();
        a.paidEscrow = 101;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "escrow paid more than it had");

        a = _alloc();
        a.paidOwn = 501;
        a.paidBacking = 399;
        assertFalse(FG.inv_floor_loss_waterfall(a), "own stake paid more than it had");

        a = _alloc();
        a.shortfall = 1300;
        a.paidBacking = 700;
        assertFalse(FG.inv_floor_loss_waterfall(a), "backers paid more than they committed");

        a = _tail();
        a.shortfall = 6000;
        a.paidJunior = 5850;
        assertFalse(FG.inv_floor_loss_waterfall(a), "junior paid more than its capital");
    }

    // FG-9 (revision 3). Directions: (1) the borrower is re-priced mid-term;
    // (2) lenders are paid less than the floating interest while the seller
    // still holds escrow or stake (the seller keeps the rate gap it sold);
    // (3) the gap is charged to the borrower or minted; (4) sellers are
    // over-paid when the floating rate is below the fixed base.
    function test_FG9_RateFixedAndRateLeg() public pure {
        assertTrue(FG.inv_borrower_rate_fixed(9e16, 9e16));
        assertFalse(FG.inv_borrower_rate_fixed(9e16, 10e16), "borrower re-priced up");
        assertFalse(FG.inv_borrower_rate_fixed(9e16, 8e16), "borrower re-priced down");

        // floating 30, fixed base 50: lenders get 30, sellers get +20.
        assertTrue(FG.inv_rate_leg(30, 50, 30, 20, 0, false), "A below B: sellers earn the difference");
        // floating 70, fixed base 50: lenders get 70, sellers pay 20.
        assertTrue(FG.inv_rate_leg(70, 50, 70, -20, 0, false), "A above B: sellers pay the gap");
        // sellers exhausted after paying 5: lenders get 55, 15 is written off.
        assertTrue(FG.inv_rate_leg(70, 50, 55, -5, 15, true), "seller layers exhausted: the rest is written off");
        assertFalse(FG.inv_rate_leg(70, 50, 50, 0, 20, false), "lender leg capped while the seller still has layers");
        assertFalse(FG.inv_rate_leg(70, 50, 70, 0, 0, false), "gap paid by nobody (minted)");
        assertFalse(FG.inv_rate_leg(30, 50, 30, 21, 0, false), "sellers over-paid");
        assertFalse(FG.inv_rate_leg(30, 50, 25, 25, 0, false), "lenders short-paid with nothing written off");
        assertFalse(FG.inv_rate_leg(70, 50, 55, -5, 14, true), "written-off amount does not close the ledger");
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
    // FG-10 / M-2 / M-3 (AWAITING OWNER APPROVAL). Directions: (1) a curator
    // creates a market with wide terms and its loans take tail cover, so
    // depositors who did not opt in carry terms nobody ruled (Q77 terms grid:
    // 4-24 % of debt a year at 60-75 % LTV against 0.2-1.0 % at launch terms);
    // (2) a loan exceeds its own record; (3) a record allows more LTV than an
    // ordinary loan on that asset; (4) the launch records are altered.
    function test_FG10_MarketRecords() public pure {
        FG.MarketRecord memory btc = FG.MarketRecord(FG.FloorAsset.BTC, 45e16, 6);
        FG.MarketRecord memory eth = FG.MarketRecord(FG.FloorAsset.ETH, 40e16, 3);
        assertTrue(FG.inv_launch_records(btc, eth));
        assertFalse(FG.inv_launch_records(FG.MarketRecord(FG.FloorAsset.BTC, 50e16, 6), eth), "launch BTC LTV altered");
        assertFalse(FG.inv_launch_records(btc, FG.MarketRecord(FG.FloorAsset.ETH, 40e16, 6)), "launch ETH term altered");

        assertTrue(FG.inv_market_terms(btc, 45e16, 6, 90e16));
        assertTrue(FG.inv_market_terms(btc, 20e16, 1, 90e16));
        assertFalse(FG.inv_market_terms(btc, 45e16 + 1, 6, 90e16), "loan above its record's LTV");
        assertFalse(FG.inv_market_terms(btc, 45e16, 7, 90e16), "loan above its record's term");
        assertFalse(FG.inv_market_terms(btc, 45e16, 0, 90e16), "zero-month term");
        FG.MarketRecord memory wide = FG.MarketRecord(FG.FloorAsset.BTC, 75e16, 12);
        assertTrue(FG.inv_market_terms(wide, 75e16, 12, 90e16), "wide terms are a valid record (M-2)");
        assertFalse(FG.inv_market_terms(wide, 75e16, 12, 70e16), "record above the asset's ordinary max LTV");

        assertTrue(FG.inv_tail_eligible(btc, btc, 1), "a launch record is tail-eligible");
        assertTrue(FG.inv_tail_eligible(FG.MarketRecord(FG.FloorAsset.BTC, 30e16, 3), btc, 1), "narrower terms are eligible");
        assertTrue(FG.inv_tail_eligible(wide, btc, 0), "wide terms with opted-in capital only");
        assertFalse(FG.inv_tail_eligible(wide, btc, 1), "wide terms on the tranche tail");
        assertFalse(FG.inv_tail_eligible(FG.MarketRecord(FG.FloorAsset.BTC, 45e16, 7), btc, 1), "one month longer than the record");
        assertFalse(FG.inv_tail_eligible(FG.MarketRecord(FG.FloorAsset.BTC, 45e16 + 1, 6), btc, 1), "one wei more LTV");
        assertFalse(FG.inv_tail_eligible(FG.MarketRecord(FG.FloorAsset.ETH, 40e16, 3), btc, 1), "eligibility borrowed from another asset");
        assertFalse(FG.inv_tail_eligible(FG.MarketRecord(FG.FloorAsset.OTHER, 1e16, 1), FG.MarketRecord(FG.FloorAsset.OTHER, 1e16, 1), 1), "no launch record for the asset");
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
        assertTrue(FG.inv_cover_lock(20e18, 1020e18, 0, 0, 1000e18, 8e16, 365 days / 2), "self-backed");
        assertTrue(FG.inv_cover_lock(20e18, 320e18, 700e18, 0, 1000e18, 8e16, 365 days / 2), "leveraged, fully backed");
        assertTrue(FG.inv_cover_lock(20e18, 500e18, 0, 520e18, 1000e18, 8e16, 365 days / 2), "multiple 2 with tail cover");
        assertTrue(FG.inv_cover_lock(20e18, 2000e18, 0, 0, 1000e18, 8e16, 365 days / 2), "over-lock is the chooser's cost");
        assertFalse(FG.inv_cover_lock(20e18, 1020e18 - 1, 0, 0, 1000e18, 8e16, 365 days / 2), "one wei short");
        assertFalse(FG.inv_cover_lock(20e18, 100e18, 0, 0, 1000e18, 8e16, 365 days / 2), "multiple 10 with no tail cover");
        assertFalse(FG.inv_cover_lock(20e18, 500e18, 0, 520e18 - 1, 1000e18, 8e16, 365 days / 2), "tail cover under-counted");
        assertFalse(FG.inv_cover_lock(0, 0, 0, 0, 1, 0, 0), "nothing locked");
    }

    // FG-16. Direction: a seller (who may also be the borrower) takes tail
    // cover and pays the tranches less than the capacity share of the
    // bucket's clearing premium, e.g. by quoting itself a premium of zero.
    // The fee is computed from the CLEARING premium, so the fill's own
    // premium does not appear in the predicate at all.
    function test_FG16_TailFee() public pure {
        // debt 1000, F = 8 %, half a year: S = 1040. Clearing premium 2 % a year: 10 for the term.
        // Tail cover 520: fee >= 10 * 520 / 1040 = 5.
        assertTrue(FG.inv_tail_fee(5e18, 520e18, 1000e18, 8e16, 365 days / 2, 2e16), "exact capacity share");
        assertTrue(FG.inv_tail_fee(9e18, 520e18, 1000e18, 8e16, 365 days / 2, 2e16), "a higher fee is allowed");
        assertTrue(FG.inv_tail_fee(0, 0, 1000e18, 8e16, 365 days / 2, 2e16), "self-backed: no tail cover, no fee");
        assertFalse(FG.inv_tail_fee(5e18 - 1, 520e18, 1000e18, 8e16, 365 days / 2, 2e16), "one wei under the fee");
        assertFalse(FG.inv_tail_fee(0, 520e18, 1000e18, 8e16, 365 days / 2, 2e16), "free tail");
        assertFalse(FG.inv_tail_fee(0, 1, 1000e18, 8e16, 365 days / 2, 2e16), "dust tail cover still pays (rounds up)");
        assertTrue(FG.inv_tail_fee(0, 520e18, 1000e18, 8e16, 365 days / 2, 0), "a bucket that cleared at zero owes zero");
    }

    // FG-16. Direction: tail fees are released to somebody who does not carry
    // the tail (Disco, the seller), or are released while the book's tail is unpaid.
    function test_FG16_TailEscrowConserves() public pure {
        assertTrue(FG.inv_tail_escrow_conserves(100, 0, 80, 20, 0), "no tail: all released to the tranches");
        assertTrue(FG.inv_tail_escrow_conserves(100, 100, 0, 0, 0), "whole tail escrow paid the tail");
        assertTrue(FG.inv_tail_escrow_conserves(100, 40, 48, 12, 0));
        assertFalse(FG.inv_tail_escrow_conserves(100, 0, 64, 16, 20), "a share went to Disco");
        assertFalse(FG.inv_tail_escrow_conserves(100, 40, 80, 20, 0), "released more than is left");
        assertFalse(FG.inv_tail_escrow_conserves(100, 40, 40, 10, 0), "fees stranded");
    }

    // FG-17. Direction: sellers open more tail cover than the stated share of
    // junior capital, so depositors who did not opt in carry more than the
    // bound they were told. The other direction (junior capital falls after
    // the fills) must not brick repayments: it only stops new fills.
    function test_FG17_TailBound() public pure {
        assertTrue(FG.inv_tail_bound(250e18, 10e18, 1000e18, 25e16), "exactly at x = 25 % of junior");
        assertTrue(FG.inv_tail_bound(1000e18, 10e18, 1000e18, 1e18), "x = 1: senior is not reached at price zero");
        assertFalse(FG.inv_tail_bound(250e18 + 1, 10e18, 1000e18, 25e16), "one wei over the bound");
        assertFalse(FG.inv_tail_bound(100e18, 10e18, 1000e18, 1e18 + 1), "x above 1 is never valid");
        assertTrue(FG.inv_tail_bound(400e18, 0, 1000e18, 25e16), "no new tail cover: a shrunk junior tranche closes nothing");
        assertFalse(FG.inv_tail_bound(400e18, 1, 1000e18, 25e16), "but it stops every new leveraged fill");
    }

    // W-3. Direction: a holder pledges the same stake as a HARD lock to two
    // consumers (two claims count on value that exists once).
    function test_W3_WrapperHardLocks() public pure {
        assertTrue(FG.inv_wrapper_hard_locks(1000, 600, 400), "locks up to the share value");
        assertTrue(FG.inv_wrapper_hard_locks(500, 600, 0), "after a slash: no new lock, nothing to check");
        assertFalse(FG.inv_wrapper_hard_locks(1000, 600, 401), "double pledge of one unit");
        assertFalse(FG.inv_wrapper_hard_locks(500, 600, 1), "new lock while under water after a slash");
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

    // FG-9 revision 4 (owner 2026-11-13). Directions, both named (N10):
    // a seller wants `sellerReceived` up (take lenders' interest) and wants
    // never to be charged; a builder who keeps revision 3 charges the seller
    // when floating is above fixed; a lender-side bug hides the shortfall by
    // booking it as paid. Each is driven below.
    function test_FG9_OwnerRule_FixedAboveFloating() public pure {
        // fixed 80, floating 50: lenders 50, sellers 30, nothing written off
        assertTrue(FG.inv_rate_leg_owner_rule(50, 80, 50, 30, 0));
        assertFalse(FG.inv_rate_leg_owner_rule(50, 80, 50, 31, 0), "sellers paid more than the excess");
        assertFalse(FG.inv_rate_leg_owner_rule(50, 80, 50, 29, 0), "excess not paid to sellers");
        assertFalse(FG.inv_rate_leg_owner_rule(50, 80, 80, 0, 0), "excess sent to the revenue split");
        assertFalse(FG.inv_rate_leg_owner_rule(50, 80, 49, 31, 1), "write-off while the borrower paid enough");
    }

    function test_FG9_OwnerRule_FloatingAboveFixed() public pure {
        // fixed 50, floating 80: lenders 50, sellers 0, 30 written off
        assertTrue(FG.inv_rate_leg_owner_rule(80, 50, 50, 0, 30));
        assertFalse(FG.inv_rate_leg_owner_rule(80, 50, 80, 0, 0), "lenders booked as paid in full: someone was charged the gap");
        assertFalse(FG.inv_rate_leg_owner_rule(80, 50, 50, 1, 30), "sellers paid although fixed is below floating");
        assertFalse(FG.inv_rate_leg_owner_rule(80, 50, 50, 0, 29), "shortfall under-reported");
        assertFalse(FG.inv_rate_leg_owner_rule(80, 50, 49, 0, 31), "lenders received less than the borrower paid");
        assertTrue(FG.inv_rate_leg_owner_rule(50, 50, 50, 0, 0), "equal legs");
    }

    function testFuzz_FG9_OwnerRule_Conserves(uint128 floating, uint128 fixedPaid) public pure {
        uint256 lender = fixedPaid < floating ? fixedPaid : floating;
        uint256 seller = uint256(fixedPaid) - lender;
        uint256 off = uint256(floating) - lender;
        assertTrue(FG.inv_rate_leg_owner_rule(floating, fixedPaid, lender, seller, off));
        // the borrower's payment is split exactly; a seller never receives and writes off at once
        assertEq(lender + seller, fixedPaid);
        assertTrue(seller == 0 || off == 0);
        if (seller < type(uint128).max) {
            assertFalse(FG.inv_rate_leg_owner_rule(floating, fixedPaid, lender, seller + 1, off), "one wei more to sellers");
        }
    }

    // M-6 (awaiting approval). Direction: a reckless seller, who may also be
    // the borrower, takes more tail cover than the attachment allows, so the
    // tail-takers hold a loss that starts before the fall they accepted.
    // Board Q81: with a free multiple at 75 % LTV the tail is worth 54-283 %
    // of the seller's stake a year.
    function test_M6_Attachment() public pure {
        // debt 100 at 45 % LTV, attachment fall 80 %: tail cover <= 0.2 * 100 / 0.45 = 44.44
        assertTrue(FG.inv_attachment(44e18, 100e18, 45e16, 80e16));
        assertFalse(FG.inv_attachment(45e18, 100e18, 45e16, 80e16), "tail starts before an 80 % fall");
        // the same fall at 75 % LTV allows less tail cover per unit of debt: 26.67
        assertTrue(FG.inv_attachment(26e18, 100e18, 75e16, 80e16));
        assertFalse(FG.inv_attachment(27e18, 100e18, 75e16, 80e16), "wide LTV, same attachment, too much cover");
        assertTrue(FG.inv_attachment(0, 100e18, 90e16, 0), "no tail cover: any market (M-2)");
        assertFalse(FG.inv_attachment(1, 100e18, 0, 80e16), "zero LTV");
        assertFalse(FG.inv_attachment(1, 100e18, 45e16, 1e18 + 1), "attachment fall above 100 %");
        assertFalse(FG.inv_attachment(1, 100e18, 45e16, 1e18), "a 100 % fall leaves no tail cover");
    }

    // FG-18 (awaiting approval). Direction: a tier sells more tail cover than
    // the stake locked to it (the remainder would fall on depositors who did
    // not choose it), or serves a fill that attaches earlier than the tier.
    function test_FG18_TailBookBacked() public pure {
        assertTrue(FG.inv_tail_book_backed(100, 100, 80e16, 80e16));
        assertTrue(FG.inv_tail_book_backed(100, 150, 85e16, 80e16), "deeper fill than the tier");
        assertFalse(FG.inv_tail_book_backed(101, 100, 80e16, 80e16), "cover above the locked pledges");
        assertFalse(FG.inv_tail_book_backed(100, 100, 79e16, 80e16), "fill attaches before the tier's fall");
    }

    // FG-18. Direction: a seller who is also the borrower pays the tail book
    // less than the price its pledgers asked.
    function test_FG18_TailFeeAtAsk() public pure {
        assertTrue(FG.inv_tail_fee_at_ask(5, 1000, 5e15), "0.5 % of 1000");
        assertFalse(FG.inv_tail_fee_at_ask(4, 1000, 5e15), "under the ask");
        assertTrue(FG.inv_tail_fee_at_ask(0, 0, 5e15), "no tail cover");
        assertFalse(FG.inv_tail_fee_at_ask(0, 1, 1), "rounds up to one wei");
    }

    // A-4. Direction: a caller probes a bucket with an order it need not
    // honour, or calls it again and again (board Q81: 36-89 % of calls end
    // with no trade; with no reserve a bot-called auction sells passive cover
    // 14-17 points under fair value, 75-80 with one bot).
    function test_A4_CalledAuction() public pure {
        assertTrue(FG.inv_called_auction(1000, 0, 86400, 2000e18, 2000e18, true), "first call");
        assertTrue(FG.inv_called_auction(86400 + 5, 5, 86400, 2000e18, 2000e18, true), "after the interval");
        assertFalse(FG.inv_called_auction(86400 + 4, 5, 86400, 2000e18, 2000e18, true), "inside the interval");
        assertFalse(FG.inv_called_auction(1000, 0, 86400, 1999e18, 2000e18, true), "order under the minimum");
        assertFalse(FG.inv_called_auction(1000, 0, 86400, 2000e18, 2000e18, false), "order not binding");
        assertFalse(FG.inv_called_auction(1000, 0, 86400, 0, 0, true), "empty order");
    }
}
