// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CdpTest} from "../Cdp.t.sol";
import {Cdp} from "../../contracts/Cdp.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";

/// @title  Q41-W1 — the borrow gate checks the BORROW line, not the liquidation line
/// @notice Instance regression + class detector for the 2026-09-19 refuter
///         finding / 2026-10-25 board warning Q41-W1, closed under OWNER
///         RULING 2026-09-20 ("gate `increaseDebt` AND `withdraw` on the
///         position's BORROW LTV (max LTV − 3% `BORROW_LTV_GAP`); liquidation
///         stays at max LTV").
///
///         Rust parity (membrane-core `new-age-cdp` c87c2ff, same on `main`
///         f3f92a1): `increase_debt` (`positions.rs:1700-1708`) and `withdraw`
///         (`positions.rs:498-507`) call `insolvency_check(.., max_borrow =
///         true, ..)`, which compares `current_LTV > avg_borrow_LTV`
///         (`query.rs:986`); liquidation passes `false` (`current_LTV >
///         avg_max_LTV`, `query.rs:992`).
///
///         The bug: `Cdp._increaseDebt` STEP 7 and `Cdp.withdraw` STEP 5 used
///         `CdpInternal.insolvent`, which compared against `avgMaxLTV`
///         (`max_LTV`) — the same line `liquidate` uses. A borrower could mint
///         (or withdraw) to within one wei of the liquidation line.
///
///         Fixture: inherited `CdpTest` — ATOM max_LTV = 70% (`discoStub`), so
///         max_borrow_LTV = 67%; price 1.0; credit price 1.0 (no CDT feed).
///
///         ATTACKER DIRECTION (N10): the borrower wants the post-op LTV HIGH —
///         every wei of extra debt (or withdrawn collateral) between the two
///         lines is leverage the protocol never priced, and on a no-delay
///         listing it is liquidated on the next accrual tick with no window.
///         The safe direction is the gate being too strict; the controls
///         below pin that it is NOT (exactly AT the borrow line succeeds, and
///         liquidation still uses the max line).
contract Q41W1BorrowLtvGateTest is CdpTest {
    uint256 internal constant DEP = 100e18;
    uint256 internal constant MAX_LTV = 7e17; // ATOM, from setUp
    uint256 internal constant BORROW_LTV = MAX_LTV - MembraneConstants.BORROW_LTV_GAP; // 67%

    // ------------------------------------------------------------------
    // Instance regressions — RED on master 70f965e, GREEN after the fix.
    // ------------------------------------------------------------------

    /// @notice Borrowing to 68% (above the 67% borrow line, below the 70%
    ///         liquidation line) must revert. Master: succeeds.
    function test_Q41W1_IncreaseDebt_BetweenBorrowAndMaxLine_Reverts() public {
        uint256 pid = _depositAtom(ALICE, DEP);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.increaseDebt(pid, ATOM, 68e18);
    }

    /// @notice Same, at the smallest debt step the 1e18-scaled ratio can
    ///         resolve on 100e18 collateral (100 wei). The ratio is floored
    ///         (`mulRatio`), as Rust's `Decimal::checked_div` floors at 18
    ///         decimals, so +1..99 wei still reads exactly 67% and passes in
    ///         BOTH implementations — parity, not a gap.
    function test_Q41W1_IncreaseDebt_SmallestStepOverBorrowLine_Reverts() public {
        uint256 pid = _depositAtom(ALICE, DEP);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.increaseDebt(pid, ATOM, 67e18 + 100);
    }

    /// @notice Rust `positions.rs:498` comment: "so users can't max borrow and
    ///         then withdraw to get a higher initial LTV". Borrow 60, withdraw
    ///         to 88 collateral → 68.18% (between the lines) must revert.
    ///         Master: succeeds.
    function test_Q41W1_Withdraw_IntoBorrowBand_Reverts() public {
        uint256 pid = _depositAtom(ALICE, DEP);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 60e18);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.withdraw(pid, _funds(ATOM, 12e18));
    }

    // ------------------------------------------------------------------
    // Controls — the gate is not stricter than Rust.
    // ------------------------------------------------------------------

    /// @notice Exactly AT the borrow line passes (Rust is strict `>`).
    function test_Q41W1_IncreaseDebt_ExactlyAtBorrowLine_Succeeds() public {
        uint256 pid = _depositAtom(ALICE, DEP);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 67e18);
        assertEq(cdp.totalBorrowedAgainst(ATOM), 67e18, "borrow AT the line must book");
    }

    /// @notice Withdraw down to exactly the borrow line passes: debt 67 on 100
    ///         after borrowing 60.3 (withdraw 10 → 60.3/90 = 67%).
    function test_Q41W1_Withdraw_ExactlyToBorrowLine_Succeeds() public {
        uint256 pid = _depositAtom(ALICE, DEP);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 603e17);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(ATOM, 10e18));
    }

    /// @notice Liquidation still gates on max_LTV (Rust `liquidations.rs`
    ///         passes `max_borrow = false`). A position at 67% that drifts to
    ///         68.4% (between the lines) is NOT liquidatable; past 70% it is.
    ///         Guards against "fixing" by retargeting the one shared helper.
    function test_Q41W1_Liquidate_StillGatesOnMaxLine() public {
        uint256 pid = _depositAtom(ALICE, DEP);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 67e18);

        // 67 / (100 * 0.98) = 68.37% — above the borrow line, below max.
        mockOracle.setPrice(ATOM, 98e16);
        vm.prank(LIQ);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.liquidate(pid, ALICE);

        // The pure predicate pair agrees: borrow-insolvent, NOT liquidatable.
        CdpInternal.Position memory mp = _memPos(67e18, DEP, MAX_LTV, BORROW_LTV);
        uint256[] memory px = new uint256[](1);
        px[0] = 98e16;
        assertTrue(CdpInternal.insolvent(mp, px, true), "68.37% > 67% borrow line");
        assertFalse(CdpInternal.insolvent(mp, px), "68.37% <= 70% liquidation line");
        assertFalse(CdpInternal.insolvent(mp, px, false), "explicit false == 2-arg form");
    }

    /// @notice Repay and deposit stay allowed at ANY LTV (owner ruling
    ///         2026-09-20: "Deposits and repayments stay allowed at any LTV").
    ///         A position pushed into the band by a price drop can still cure.
    function test_Q41W1_RepayAndDeposit_AllowedInsideBand() public {
        uint256 pid = _depositAtom(ALICE, DEP);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 67e18);
        mockOracle.setPrice(ATOM, 98e16); // 68.37%: inside the band

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 1e18, ATOM); // 66/98 = 67.3%: still inside the band
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(ATOM, 1e18));
    }

    // ------------------------------------------------------------------
    // Class detector — wired in `forge test` (fuzz). Fails on master.
    // ------------------------------------------------------------------

    /// @notice CLASS: no user-initiated LTV-RAISING action may leave a
    ///         position above its value-weighted BORROW line. For any borrow
    ///         or withdraw size, the action either reverts or the post-state
    ///         LTV (read back from the Cdp's own engine view, NOT recomputed
    ///         here) is ≤ `avgMaxBorrowLtv`. Two-sided (N10): the fuzz also
    ///         asserts that every borrow that WOULD land at-or-below the line
    ///         is admitted, so a gate made over-strict (e.g. retargeted to a
    ///         lower line, or `>=`) fails too.
    function testFuzz_Q41W1_NoLtvRaisingActionEndsAboveBorrowLine(uint256 borrowSeed, uint256 withdrawSeed) public {
        uint256 pid = _depositAtom(ALICE, DEP);
        // Borrow anywhere from 1 wei to the liquidation line + 1%.
        uint256 borrow = bound(borrowSeed, 1, 71e18);
        // Same floored ratio the gate computes (debt * 1e18 / cv).
        bool wouldFit = borrow * 1e18 / DEP <= BORROW_LTV;

        vm.prank(ALICE);
        try cdp.increaseDebt(pid, ATOM, borrow) {
            assertTrue(wouldFit, "admitted a borrow above the borrow line");
            _assertAtOrBelowBorrowLine(pid);
        } catch (bytes memory err) {
            assertFalse(wouldFit, "refused a borrow at-or-below the borrow line");
            assertEq(bytes4(err), Cdp.InsolventAfterAction.selector, "wrong revert");
            return;
        }

        uint256 w = bound(withdrawSeed, 1, DEP - 1);
        vm.prank(ALICE);
        try cdp.withdraw(pid, _funds(ATOM, w)) {
            _assertAtOrBelowBorrowLine(pid);
        } catch {}
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _assertAtOrBelowBorrowLine(uint256 pid) internal view {
        (,,,,, uint256 avgMaxBorrowLtv,, uint256 currentLtv,) = cdp.positionCollateral(pid, ALICE);
        assertEq(avgMaxBorrowLtv, BORROW_LTV, "fixture: borrow line is max - gap");
        assertLe(currentLtv, avgMaxBorrowLtv, "post-op LTV above the borrow line");
    }

    function _memPos(uint256 debt, uint256 amt, uint256 maxLtv, uint256 borrowLtv)
        internal
        pure
        returns (CdpInternal.Position memory mp)
    {
        mp.collateral_assets = new CdpInternal.CAsset[](1);
        mp.collateral_assets[0].asset_denom = bytes32("ATOM");
        mp.collateral_assets[0].asset_amount = amt;
        mp.collateral_assets[0].max_LTV = maxLtv;
        mp.collateral_assets[0].max_borrow_LTV = borrowLtv;
        mp.rate_segments = new CdpInternal.RateSegment[](1);
        mp.rate_segments[0].amount = debt;
    }
}
