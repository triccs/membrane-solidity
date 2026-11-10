// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {FloorGuarantorInvariants as FG} from "../../contracts/invariants/FloorGuarantorInvariants.sol";

/// @notice Two-sided tests for the PRE-CODE floor-loan guarantor predicates
///         (FG-1 … FG-11, `specs/FLOOR_LOAN_GUARANTOR.md`, board Q58). Each
///         predicate is driven to TRUE on a compliant input and to FALSE on
///         the input an attacker or a careless builder would produce (N10).
contract FloorGuarantorInvariantsTest is Test {
    // FG-1. Attacker direction: the module charges floor losses to tranche
    // stake that never opted in (lenders lose capital they did not price).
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

    // FG-5. Direction: a guarantor exits while its bucket is open, raising
    // every other guarantor's multiple without their consent.
    function test_FG5_StakeLock() public pure {
        assertTrue(FG.inv_stake_lock(100, 60, 40));
        assertTrue(FG.inv_stake_lock(100, 100, 0));
        assertFalse(FG.inv_stake_lock(100, 60, 41), "withdrawable eats locked stake");
        assertFalse(FG.inv_stake_lock(100, 101, 0), "lock exceeds stake");
    }

    // FG-6. Direction: the split mints (layers paid more than the borrower
    // paid) or leaks (premium paid but owed to nobody).
    function test_FG6_PremiumSplitConserves() public pure {
        assertTrue(FG.inv_premium_split_conserves(1000, 100, 720, 180));
        assertFalse(FG.inv_premium_split_conserves(1000, 100, 720, 181), "split mints");
        assertFalse(FG.inv_premium_split_conserves(1000, 100, 720, 179), "split leaks");
    }

    function _alloc() internal pure returns (FG.LossAllocation memory a) {
        a.shortfall = 1000;
        a.availEscrow = 100;
        a.paidEscrow = 100;
        a.availReserve = 50;
        a.paidReserve = 50;
        a.availFirstLoss = 400;
        a.paidFirstLoss = 400;
        a.availSecondLoss = 300;
        a.paidSecondLoss = 300;
        a.availJunior = 100;
        a.paidJunior = 100;
        a.paidSenior = 50;
    }

    // FG-7/FG-8. Directions: (1) guarantors skip their layer and push the
    // loss onto tranche lenders or Disco; (2) the loss is under-allocated and
    // becomes unbacked bad debt; (3) layers are over-charged.
    function test_FG7_FG8_LossWaterfall() public pure {
        FG.LossAllocation memory a = _alloc();
        assertTrue(FG.inv_floor_loss_waterfall(a), "compliant full waterfall");

        FG.LossAllocation memory small = _alloc();
        small.shortfall = 80;
        small.paidEscrow = 80;
        small.paidReserve = 0;
        small.paidFirstLoss = 0;
        small.paidSecondLoss = 0;
        small.paidJunior = 0;
        small.paidSenior = 0;
        assertTrue(FG.inv_floor_loss_waterfall(small), "escrow alone covers a small loss");

        a = _alloc();
        a.paidDisco = 1;
        a.paidSenior = 49;
        assertFalse(FG.inv_floor_loss_waterfall(a), "Disco took a floor loss");

        a = _alloc();
        a.paidMbrn = 1;
        a.paidSenior = 49;
        assertFalse(FG.inv_floor_loss_waterfall(a), "MBRN took a floor loss");

        a = _alloc();
        a.paidSenior = 49;
        assertFalse(FG.inv_floor_loss_waterfall(a), "unbacked residual (under-allocated)");

        a = _alloc();
        a.paidSenior = 51;
        assertFalse(FG.inv_floor_loss_waterfall(a), "over-charged layers");

        a = _alloc();
        a.paidFirstLoss = 399;
        a.paidSenior = 51;
        assertFalse(FG.inv_floor_loss_waterfall(a), "second-loss paid before first-loss exhausted");

        a = _alloc();
        a.paidEscrow = 99;
        a.paidSenior = 51;
        assertFalse(FG.inv_floor_loss_waterfall(a), "reserve paid before escrow exhausted");

        a = _alloc();
        a.paidReserve = 49;
        a.paidSenior = 51;
        assertFalse(FG.inv_floor_loss_waterfall(a), "first-loss paid before reserve exhausted");

        a = _alloc();
        a.paidSecondLoss = 299;
        a.paidSenior = 51;
        assertFalse(FG.inv_floor_loss_waterfall(a), "junior paid before second-loss exhausted");

        a = _alloc();
        a.paidJunior = 99;
        a.paidSenior = 51;
        assertFalse(FG.inv_floor_loss_waterfall(a), "senior paid before junior exhausted");

        a = _alloc();
        a.paidFirstLoss = 401;
        a.paidSenior = 49;
        assertFalse(FG.inv_floor_loss_waterfall(a), "first-loss paid more than it had");

        a = _alloc();
        a.paidEscrow = 101;
        a.paidSenior = 49;
        assertFalse(FG.inv_floor_loss_waterfall(a), "escrow paid more than it had");

        a = _alloc();
        a.paidReserve = 51;
        a.paidSenior = 49;
        assertFalse(FG.inv_floor_loss_waterfall(a), "reserve paid more than it had");

        a = _alloc();
        a.paidSecondLoss = 301;
        a.paidSenior = 49;
        assertFalse(FG.inv_floor_loss_waterfall(a), "second-loss paid more than it had");

        a = _alloc();
        a.paidJunior = 101;
        a.paidSenior = 49;
        assertFalse(FG.inv_floor_loss_waterfall(a), "junior paid more than it had");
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
}
