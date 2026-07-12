// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @title MembraneConstantsTest
/// @notice Pins every code-immutable value to its Quint-spec counterpart in
///         `quint/lib/access_control.qnt`. Any drift between Solidity and
///         Quint hard-caps will fail this test.
contract MembraneConstantsTest is Test {
    function test_HardCaps_MatchQuintSpec() public pure {
        // quint/lib/access_control.qnt:51-55, 66-67, 69, 74, 79
        assertEq(MembraneConstants.MAX_LTV_HARD_CAP, 900_000_000_000_000_000, "MAX_LTV_HARD_CAP");
        assertEq(MembraneConstants.MAX_USAGE_FEE, 50_000_000_000_000_000, "MAX_USAGE_FEE");
        assertEq(MembraneConstants.MAX_REVDIST_PERCENTAGE, 500_000_000_000_000_000, "MAX_REVDIST_PERCENTAGE");
        assertEq(MembraneConstants.MAX_MAX_MGT_FEE, 1_000_000_000_000_000_000, "MAX_MAX_MGT_FEE");
        assertEq(MembraneConstants.MAX_LIQ_FEE, 100_000_000_000_000_000, "MAX_LIQ_FEE");
        assertEq(MembraneConstants.MAX_INTEREST_RATE_BPS, 1_000_000_000_000_000_000, "MAX_INTEREST_RATE_BPS");
        assertEq(MembraneConstants.MAX_COMPARATIVE_RATE, 1_000_000_000_000_000_000, "MAX_COMPARATIVE_RATE");
        assertEq(MembraneConstants.MAX_AFFILIATE_FEE, 50_000_000_000_000_000, "MAX_AFFILIATE_FEE");
        assertEq(MembraneConstants.MAX_PRICE_DEVIATION_PCT, 100_000_000_000_000_000, "MAX_PRICE_DEVIATION_PCT");
        assertEq(MembraneConstants.MAX_DAILY_BORROW_PCT, 100_000_000_000_000_000, "MAX_DAILY_BORROW_PCT");
    }

    function test_TimePeriods_MatchQuintSpec() public pure {
        // quint/lib/access_control.qnt:70-73, 80
        assertEq(MembraneConstants.MIN_SWITCHING_PERIOD_S, 604_800, "MIN_SWITCHING_PERIOD_S (7 days)");
        assertEq(MembraneConstants.MIN_UNSTAKING_PERIOD_S, 604_800, "MIN_UNSTAKING_PERIOD_S (7 days)");
        assertEq(MembraneConstants.MIN_UNBONDING_PERIOD_S, 604_800, "MIN_UNBONDING_PERIOD_S (7 days)");
        assertEq(MembraneConstants.MAX_ORACLE_STALENESS_S, 3_600, "MAX_ORACLE_STALENESS_S (1 hour)");
        assertEq(MembraneConstants.DAILY_WINDOW_S, 86_400, "DAILY_WINDOW_S (24 hours)");
    }

    function test_TimelockDefaults_MatchSpec() public pure {
        // quint/organs/transmuter.qnt:104-105 — recommended defaults.
        assertEq(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S, 1_209_600, "DEFAULT_TIMELOCK_REQUEST_S (14 days)");
        assertEq(MembraneConstants.DEFAULT_TIMELOCK_EXECUTE_S, 172_800, "DEFAULT_TIMELOCK_EXECUTE_S (2 days)");
    }

    function test_DecimalScale() public pure {
        assertEq(MembraneConstants.DECIMAL_FRACTIONAL, 1e18);
    }

    function test_FounderConstants_MatchSpec() public pure {
        // PORT-ONLY founder vest + revenue share. specs/verbose/03-auxiliary-economic.md §3.7.
        assertEq(MembraneConstants.FOUNDER_VEST_RATIO, 90_000_000_000_000_000, "FOUNDER_VEST_RATIO (9%)");
        assertEq(MembraneConstants.FOUNDER_REVENUE_RATIO, 10_000_000_000_000_000, "FOUNDER_REVENUE_RATIO (1%)");
        assertEq(MembraneConstants.FOUNDER_VEST_DURATION_S, 126_144_000, "FOUNDER_VEST_DURATION_S (4 x 365 days)");
    }

    function test_FloorBelowDefault() public pure {
        // The recommended timelock-request default must be >= the floor.
        assertGe(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S, MembraneConstants.MIN_SWITCHING_PERIOD_S);
        assertGe(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S, MembraneConstants.MIN_UNSTAKING_PERIOD_S);
        assertGe(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S, MembraneConstants.MIN_UNBONDING_PERIOD_S);
    }
}
