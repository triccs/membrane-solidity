// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Cdp} from "../contracts/Cdp.sol";
import {Q85Fixture} from "./Q85Support.sol";

/// @title  FloatingDebtTest
/// @notice Board Q85 (defect R58) — the floating debt index on the REAL
///         wiring fixture. `test/regression/R58FloatingDebt.t.sol` is the
///         instance regression (red on the base). This suite pins the rules
///         of the index itself. Design: docs/Q85-FLOATING-DEBT-DESIGN.md.
contract FloatingDebtTest is Q85Fixture {
    event AdaptiveRateHeld(uint256 heldRate);

    uint256 internal constant D = 1e18 * YEAR;

    function _simple(uint256 principal, uint256 rate, uint256 elapsed) internal pure returns (uint256) {
        return principal * rate * elapsed / D;
    }

    // -----------------------------------------------------------------
    // The index integrates the OLD rate; a refresh never re-prices the past
    // -----------------------------------------------------------------

    /// @notice The destination moves to 20 % and nobody touches the Cdp for
    ///         100 days. Those 100 days are charged at the PUBLISHED 5 %, not
    ///         at the 20 % the late refresh discovers. The next 100 days are
    ///         charged at 20 %.
    /// @dev    DIRECTION (N10): if a refresh applied the new rate to the
    ///         elapsed window (the Rust rule, rates.rs:386, :427-430), whoever
    ///         times the first touch after a destination move would re-price
    ///         100 days of every borrower's debt. Up hurts borrowers, down
    ///         hurts lenders; the equality bounds both.
    function test_Q85_LateTouchChargesThePublishedRate() public {
        _wireSource(5e16);
        _setSpeed(0);
        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 100e18);
        assertEq(cdp.currentAdaptiveRate(), 5e16, "published rate at the draw");

        src.setRate(20e16);
        skip(100 days);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), _simple(100e18, 5e16, 100 days), "the idle window pays the published 5%");
        assertEq(cdp.currentAdaptiveRate(), 20e16, "the refresh moved the rate for the future");

        skip(100 days);
        _accrue(ALICE, pid);
        assertEq(
            _pending(pid),
            _simple(100e18, 5e16, 100 days) + _simple(100e18, 20e16, 100 days),
            "the next window pays 20%"
        );
    }

    /// @notice Anyone can advance the rate clock with `accrue(x, [])`. After
    ///         the poke the published rate is the new one, and existing debt
    ///         pays it from the poke on.
    function test_Q85_PermissionlessPokeRefreshesTheRate() public {
        _wireSource(5e16);
        _setSpeed(0);
        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 100e18);

        skip(10 days);
        src.setRate(20e16);
        uint256 indexBefore = cdp.rateIndex();
        vm.prank(address(0xBEEF));
        cdp.accrue(address(0xBEEF), new uint256[](0));
        assertEq(cdp.currentAdaptiveRate(), 20e16, "poke moved the published rate");
        assertEq(cdp.rateIndex() - indexBefore, 5e16 * uint256(10 days), "poke integrated the old rate over 10 days");
        assertEq(cdp.rateLastAccruedAt(), block.timestamp, "clock advanced");
        assertEq(_pending(pid), 0, "a poke books nothing on a position it did not name");

        skip(90 days);
        _accrue(ALICE, pid);
        assertEq(
            _pending(pid),
            (100e18 * (5e16 * uint256(10 days) + 20e16 * uint256(90 days))) / D,
            "10 days at 5% then 90 days at 20%, floored once"
        );
    }

    /// @notice The index never moves backwards and moves by exactly
    ///         `published rate × seconds`.
    function test_Q85_IndexIsTheIntegralOfThePublishedRate() public {
        _wireSource(7e16);
        _setSpeed(0);
        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 10e18);

        uint256 expected = cdp.rateIndex();
        uint256[4] memory rates = [uint256(3e16), 0, 60e16, 11e16];
        for (uint256 i = 0; i < rates.length; ++i) {
            uint256 published = cdp.currentAdaptiveRate();
            src.setRate(rates[i]);
            skip(3 days + i * 1 hours);
            _accrue(ALICE, pid);
            expected += published * (3 days + i * 1 hours);
            assertEq(cdp.rateIndex(), expected, "index == integral of the published rate");
            assertEq(cdp.currentAdaptiveRate(), rates[i], "k = 0 lands on the destination");
        }
    }

    // -----------------------------------------------------------------
    // Rounding: constant-rate equivalence and poke-independence
    // -----------------------------------------------------------------

    /// @notice For a window in which the rate does not move, the index
    ///         accrual is wei-identical to the simple-interest formula the
    ///         base used: floor(P × r × t / (1e18 × YEAR)).
    function testFuzz_Q85_ConstantRateWindowEqualsSimpleInterest(uint256 principal, uint256 rate, uint256 elapsed)
        public
    {
        principal = bound(principal, 1e18, 4_000e18);
        rate = bound(rate, 1, 1e18);
        elapsed = bound(elapsed, 1, YEAR);
        _wireSource(rate);
        _setSpeed(0);
        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, principal);

        skip(elapsed);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), _simple(principal, rate, elapsed), "index accrual == simple interest");
    }

    /// @notice POKE-INDEPENDENCE, two-sided. A third party accrues ALICE's
    ///         position in the middle of a window; BOB's identical position is
    ///         accrued once at the end.
    /// @dev    DIRECTION (N10): if splitting a window charged MORE, anyone
    ///         could grief a borrower by poking; if it charged much LESS, a
    ///         borrower would poke their own position to shed interest. The
    ///         floor is sub-additive, so the split never charges more and
    ///         loses at most one wei per extra accrual.
    function testFuzz_Q85_SplittingAWindowMovesAtMostOneWei(
        uint256 principal,
        uint256 rate,
        uint256 t1,
        uint256 t2
    ) public {
        principal = bound(principal, 1e18, 2_000e18);
        rate = bound(rate, 1, 1e18);
        t1 = bound(t1, 1, 180 days);
        t2 = bound(t2, 1, 180 days);
        _wireSource(rate);
        _setSpeed(0);
        uint256 pidA = _open(ALICE, 10e18);
        uint256 pidB = _open(BOB, 10e18);
        _draw(ALICE, pidA, principal);
        _draw(BOB, pidB, principal);

        skip(t1);
        _accrue(ALICE, pidA); // the extra accrual
        skip(t2);
        _accrue(ALICE, pidA);
        _accrue(BOB, pidB);

        uint256 split = _pending(pidA);
        uint256 whole = _pending(pidB);
        assertLe(split, whole, "splitting a window never charges more");
        assertLe(whole - split, 1, "and loses at most one wei per extra accrual");
    }

    // -----------------------------------------------------------------
    // A broken rate source: draws stop, exits and liquidations do not
    // -----------------------------------------------------------------

    /// @notice A wired source that reverts HOLDS the rate on every non-borrow
    ///         accrual: the borrower can still accrue, repay and be
    ///         liquidated, and is charged the last published rate.
    /// @dev    DIRECTION (N10 / N13): a hard revert here would let a broken
    ///         (or hostile) rate source freeze every repayment and every
    ///         liquidation in the system (register L9: a liquidation must
    ///         never stall).
    function test_Q85_SourceDown_HoldsRate_ExitsStillWork() public {
        _wireSource(5e16);
        _setSpeed(0);
        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 100e18);

        skip(10 days);
        src.setDown(true);

        vm.expectEmit(false, false, false, true, address(cdp));
        emit AdaptiveRateHeld(5e16);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), _simple(100e18, 5e16, 10 days), "held rate still accrues");
        assertEq(cdp.currentAdaptiveRate(), 5e16, "rate held");

        // repay: the CDT really leaves ALICE and the debt really falls
        skip(10 days);
        uint256 debtBefore = cdp.positionDebt(pid);
        uint256 balBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 40e18, WETH);
        assertEq(balBefore - cdt.balanceOf(ALICE), 40e18, "repay pulled the CDT");
        assertEq(
            cdp.positionDebt(pid),
            debtBefore + _simple(100e18, 5e16, 10 days) - 40e18,
            "debt fell by the repayment after 10 more days at the held rate"
        );

        // the engine's step-1 accrual (the liquidation path) does not stall
        skip(1 days);
        vm.prank(address(engine));
        (uint256 engineDebt,,,) = cdp.accrueAndReadDebt(pid, ALICE);
        assertEq(engineDebt, cdp.positionDebt(pid), "engine read the accrued debt");
        assertGt(engineDebt, 60e18, "interest kept accruing at the held rate");

        // recovery: the next accrual follows the source again
        src.setDown(false);
        src.setRate(9e16);
        skip(1 days);
        _accrue(ALICE, pid);
        assertEq(cdp.currentAdaptiveRate(), 9e16, "rate follows the source again");
    }

    /// @notice A borrow stays STRICT: a source that cannot be read reverts
    ///         the draw, as before Q85, so the fault is visible.
    function test_Q85_SourceDown_DrawReverts() public {
        _wireSource(5e16);
        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 100e18);

        src.setDown(true);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.AvoidanceRateSourceUnavailable.selector);
        cdp.increaseDebt(pid, WETH, 1e18);
    }

    /// @notice A code-less source address (an EOA wired by mistake) behaves
    ///         the same: the low-level read cannot revert the accrual frame.
    function test_Q85_CodelessSource_HoldsOnAccrue_RevertsOnDraw() public {
        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 100e18);
        uint256 published = cdp.currentAdaptiveRate();
        assertEq(published, 1e17, "unwired: the config fallback");

        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(0xC0DE1E55));

        skip(30 days);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), _simple(100e18, published, 30 days), "held rate accrues against a code-less source");

        vm.prank(ALICE);
        vm.expectRevert(Cdp.AvoidanceRateSourceUnavailable.selector);
        cdp.increaseDebt(pid, WETH, 1e18);
    }

    // -----------------------------------------------------------------
    // Smoothing still bounds a one-block destination spike (PR #35 math)
    // -----------------------------------------------------------------

    /// @notice A destination spike to the 100 % region, observed 12 seconds
    ///         after the last refresh at the default k = 1 / yr, moves the
    ///         published rate by less than 0.01 % of itself, and so moves a
    ///         year of interest on existing debt by less than 1 bp of it.
    /// @dev    DIRECTION (N10): the attacker (a lender, or a curator who sets
    ///         the cheapest rate) wants the spike to reach ALL outstanding
    ///         debt now that debt floats. Memo §7:
    ///         extra ≈ (spike − rate) × time since the last refresh.
    function test_Q85_OneBlockSpikeIsBoundedBySmoothing() public {
        _wireSource(5e16);
        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 100e18);

        skip(12);
        src.setRate(1e18); // one-block spike
        cdp.accrue(address(this), new uint256[](0)); // attacker pokes
        src.setRate(5e16); // spike ends

        uint256 spiked = cdp.currentAdaptiveRate();
        assertGe(spiked, 5e16, "a spike up never lowers the rate");
        assertLe(spiked - 5e16, 5e16 / 10_000, "moved by under 0.01% of the rate");

        skip(YEAR);
        _accrue(ALICE, pid);
        uint256 fair = _simple(100e18, 5e16, 12) + _simple(100e18, 5e16, YEAR);
        assertGe(_pending(pid), fair - 1, "never under the unspiked interest (one wei of floor)");
        assertLe(_pending(pid) - fair, fair / 10_000, "extra interest under 1 bp of the year's interest");
    }

    // -----------------------------------------------------------------
    // Peg debt shares the index
    // -----------------------------------------------------------------

    /// @notice Peg-pool principal accrues from the same index as regular
    ///         principal, and follows the same rate move.
    function test_Q85_PegDebtFollowsTheSameIndex() public {
        _seedPairedInventory(BOB, WETH, 10_000e18);
        _wireSource(5e16);
        _setSpeed(0);

        uint256 pid = _open(ALICE, 10e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, WETH, 100e18, true); // peg pool
        _draw(ALICE, pid, 100e18); // regular pool
        assertEq(cdp.pegRateSegmentsLength(pid), 1, "peg pool holds one floating segment");
        assertEq(_segments(pid), 1, "regular pool holds one floating segment");

        src.setRate(20e16);
        cdp.accrue(address(this), new uint256[](0));
        skip(YEAR);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), 40e18, "200 CDT across both pools at the moved 20%");
    }

    // -----------------------------------------------------------------
    // New debt is never charged for time before it existed
    // -----------------------------------------------------------------

    function test_Q85_NewDebtIsNotChargedForThePast() public {
        _wireSource(10e16);
        _setSpeed(0);
        uint256 pid = _open(ALICE, 10e18); // opened, no debt
        skip(200 days); // the index runs on without this position
        _draw(ALICE, pid, 100e18);
        assertEq(_pending(pid), 0, "no interest at the draw");
        skip(1 days);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), _simple(100e18, 10e16, 1 days), "one day of interest, not 201");

        // full repay, idle, re-draw: the idle time is not charged either
        uint256 debt = cdp.positionDebt(pid);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, debt, WETH);
        assertEq(cdp.positionDebt(pid), 0, "repaid");
        skip(100 days);
        _draw(ALICE, pid, 50e18);
        skip(1 days);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), _simple(50e18, 10e16, 1 days), "idle time before the re-draw is free");
    }
}
