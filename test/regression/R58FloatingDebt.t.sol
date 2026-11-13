// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Q85Fixture} from "../Q85Support.sol";

/// @title  R58FloatingDebt
/// @notice REGRESSION (board R58, owner 2026-11-13: "All debt is supposed to
///         float except fixed rates; the rate smoothing was the added
///         predictability"). Before Q85 `_increaseDebt` stored
///         `_positionEffectiveRate(p)` in the debt segment and
///         `_accrueSegments` charged that stored rate for the life of the
///         loan, so EXISTING debt never followed the smoothed market rate.
///         Rust accrues variable debt from cumulative rate indexes
///         (membrane-core @ c87c2ff `contracts/cdp/src/rates.rs:427-431`,
///         `:806-838`); a variable `RateSegment` has no stored rate
///         (`packages/membrane/src/types.rs:534-537`).
///
/// @dev    Runs on the REAL wiring fixture and uses only entrypoints that
///         exist both before and after the fix, so the SAME file is the
///         instance regression: RED on base `ec2aac0`, GREEN on the fix.
///
///         DIRECTION (change-control N10). Both directions are value
///         transfers, so both are asserted:
///           - rate moved UP and old debt still pays the old LOW rate ⇒
///             borrowers are subsidised out of lender revenue (lenders carry
///             rate risk on all outstanding debt);
///           - rate moved DOWN and old debt still pays the old HIGH rate ⇒
///             the borrower is over-charged versus the market.
contract R58FloatingDebtTest is Q85Fixture {
    /// @dev A third party draws: on the base this is the only thing that
    ///      refreshes the stored adaptive rate, so the regression gives the
    ///      pre-fix code every chance to observe the new rate.
    function _thirdPartyDraw() internal {
        uint256 other = _open(BOB, 10e18);
        _draw(BOB, other, 10e18);
    }

    /// @notice k = 0 (no smoothing) gives exact numbers. Rate 5 % at the draw,
    ///         20 % immediately after. One year later the 100 CDT of EXISTING
    ///         debt must have accrued 20 CDT, not 5.
    function test_R58_ExistingDebtAccruesAtMovedRate_Up() public {
        _wireSource(5e16);
        _setSpeed(0);

        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 100e18);

        src.setRate(20e16);
        _thirdPartyDraw();

        skip(YEAR);
        _accrue(ALICE, pid);

        // Attacker/victim: a stale 5 % here under-pays lenders by 15 CDT.
        assertEq(_pending(pid), 20e18, "existing debt must accrue at the moved rate (20%), not the draw-day rate (5%)");
    }

    /// @notice Mirror image: 20 % at the draw, 5 % immediately after. The
    ///         existing debt must accrue 5 CDT, not 20.
    function test_R58_ExistingDebtAccruesAtMovedRate_Down() public {
        _wireSource(20e16);
        _setSpeed(0);

        uint256 pid = _open(ALICE, 10e18);
        _draw(ALICE, pid, 100e18);

        src.setRate(5e16);
        _thirdPartyDraw();

        skip(YEAR);
        _accrue(ALICE, pid);

        // Attacker/victim: a stale 20 % here over-charges the borrower by 15 CDT.
        assertEq(_pending(pid), 5e18, "existing debt must accrue at the moved rate (5%), not the draw-day rate (20%)");
    }

    /// @notice The property under the default smoothing (k = 1 / yr): the same
    ///         principal over the same window pays the same interest, whatever
    ///         day it was drawn. ALICE draws at 5 %; the destination moves to
    ///         40 %; BOB draws the same amount 30 days later. Over the next 60
    ///         days both must accrue exactly the same interest.
    function test_R58_OldAndNewDebtPayTheSameRate() public {
        _wireSource(5e16);

        uint256 pidA = _open(ALICE, 10e18);
        _draw(ALICE, pidA, 100e18);

        src.setRate(40e16);
        skip(30 days);

        uint256 pidB = _open(BOB, 10e18);
        _draw(BOB, pidB, 100e18);
        // Close ALICE's first window at the same instant BOB's debt starts.
        _accrue(ALICE, pidA);
        uint256 aliceBefore = _pending(pidA);

        skip(60 days);
        _accrue(ALICE, pidA);
        _accrue(BOB, pidB);

        uint256 aliceWindow = _pending(pidA) - aliceBefore;
        uint256 bobWindow = _pending(pidB);
        assertGt(bobWindow, 0, "window accrued");
        // Two-sided: equality fails if old debt is cheaper (lenders lose) or
        // dearer (borrower over-charged) than new debt.
        assertEq(aliceWindow, bobWindow, "same principal + same window must pay the same interest regardless of draw day");
    }

    /// @notice Rate churn must not grow the position: R58's stored-rate
    ///         segments pushed a new segment for every distinct rate (cap 64,
    ///         then `TooManyRateSegments`). Eight draws at eight rates must
    ///         leave ONE floating segment.
    function test_R58_RateChurnDoesNotGrowSegments() public {
        _wireSource(5e16);
        _setSpeed(0);

        uint256 pid = _open(ALICE, 10e18);
        for (uint256 i = 0; i < 8; ++i) {
            src.setRate(5e16 + i * 1e16);
            _draw(ALICE, pid, 5e18);
            skip(1 hours);
        }

        assertEq(_segments(pid), 1, "floating debt is one segment whatever the rate history");
    }

    /// @notice 70 rate regimes: on the base the 65th distinct rate reverts
    ///         `TooManyRateSegments` and the borrower is locked out of
    ///         borrowing by rate churn alone. Floating debt must stay
    ///         borrowable.
    function test_R58_RateChurnCannotLockOutBorrowing() public {
        _wireSource(5e16);
        _setSpeed(0);

        uint256 pid = _open(ALICE, 10e18);
        for (uint256 i = 0; i < 70; ++i) {
            src.setRate(5e16 + i * 1e15);
            _draw(ALICE, pid, 1e18);
            skip(1 hours);
        }
        assertEq(cdp.positionDebt(pid) - _pending(pid), 70e18, "all 70 draws booked as principal");
    }
}
