// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// L7 kill tests for the money-paths-2 Cdp campaign
// (scripts/targeted-mut-cdp.sh, docs/MUT2-MONEY-PATHS-REPORT.md).
// Inherits CdpTest's fixture (genesis ATOM, max LTV 70%, MockOracle at 1e18,
// MockLiquidationEngine with `armResult`). Each test names the surviving
// mutant(s) it kills and asserts a BALANCE or STATE delta.

import {CdpTest} from "./Cdp.t.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";

/// @dev Exposes the Invariant-B internals so their branches can be pinned
///      directly (the end-to-end callers reach some only in states the mock
///      fixture cannot build).
contract InvBHarness is Cdp {
    constructor(Cdp.ConstructorParams memory p) Cdp(p) {}

    function ratioWorsened(uint256 a, uint256 b, uint256 c, uint256 d) external pure returns (bool) {
        return _ratioWorsened(a, b, c, d);
    }
}

contract CdpMoneyPathKillTest is CdpTest {
    function _borrow(address who, uint256 coll, uint256 debtAmt) internal returns (uint256 pid) {
        pid = _depositAtom(who, coll);
        vm.prank(who);
        cdp.increaseDebt(pid, ATOM, debtAmt);
    }

    function _capDebtTotal(bytes32 denom) internal view returns (uint256 dt) {
        (,,, dt) = cdp.supplyCaps(cdp.supplyCapIndex(denom) - 1);
    }

    function _capCurrent(bytes32 denom) internal view returns (uint256 cur) {
        (,, cur,) = cdp.supplyCaps(cdp.supplyCapIndex(denom) - 1);
    }

    function _pendingInterest(uint256 pid) internal view returns (uint256 pi) {
        (,, pi,,,) = cdp.position(pid);
    }

    function _setDebtMinimum(uint256 v) internal {
        _executeAfterTimelock(bytes32("cdp.debt_minimum"), abi.encode(v));
    }

    // ------------------------------------------------------------------
    // increaseDebt
    // ------------------------------------------------------------------

    /// @notice Kills CD02 (`totalDebt < debtMinimum / 2`). A borrow strictly
    ///         below the minimum must revert; with the mutant a borrow of 60%
    ///         of the minimum lands a dust position no liquidator will touch.
    function test_Kill_Borrow_BelowDebtMinimum_Reverts() public {
        _setDebtMinimum(10e18);
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.DebtBelowMinimum.selector, 6e18));
        cdp.increaseDebt(pid, ATOM, 6e18);
        assertEq(cdp.positionDebt(pid), 0, "no dust debt booked");
    }

    /// @notice Kills CD04 (supply-cap `debt_total` not incremented). The
    ///         per-denom debt tally must move with every borrow and fall with
    ///         every repay, or the cap's debt side under-reports exposure.
    function test_Kill_Borrow_BooksSupplyCapDebtTotal() public {
        uint256 before = _capDebtTotal(ATOM);
        _borrow(ALICE, 100e18, 40e18);
        assertEq(_capDebtTotal(ATOM) - before, 40e18, "supply-cap debt_total += borrow");
    }

    /// @notice Kills CD06 (non-peg mint routed to msg.sender). An approved
    ///         OPERATOR may borrow, but the CDT must land with the OWNER - an
    ///         operator must never custody the borrowed funds.
    function test_Kill_OperatorBorrow_MintsToOwner() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.setPositionOperator(BOB, true);
        uint256 aliceBefore = cdt.balanceOf(ALICE);
        uint256 bobBefore = cdt.balanceOf(BOB);
        vm.prank(BOB);
        cdp.increaseDebt(pid, ATOM, 30e18);
        assertEq(cdt.balanceOf(ALICE) - aliceBefore, 30e18, "owner receives the borrowed CDT");
        assertEq(cdt.balanceOf(BOB), bobBefore, "operator receives nothing");
    }

    /// @notice Kills CD07 (single-borrow-asset pin dropped). A position that
    ///         borrowed against ATOM must refuse a borrow booked to another
    ///         asset's ledger; otherwise repay/close decrement the wrong
    ///         per-asset ledger (M-7).
    function test_Kill_Borrow_SecondAssetLedger_Reverts() public {
        uint256 pid = _borrow(ALICE, 100e18, 10e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.WrongBorrowAsset.selector, ATOM, NEWASSET));
        cdp.increaseDebt(pid, NEWASSET, 1e18);
        assertEq(cdp.totalBorrowedAgainst(NEWASSET), 0, "no debt booked to the other ledger");
    }

    // ------------------------------------------------------------------
    // repay
    // ------------------------------------------------------------------

    /// @notice Kills CD12 (`pending_interest` not debited) and CD14
    ///         (`_retireDebt(effectiveAmount)` - interest retired as if it
    ///         were principal). After a repay that exactly covers the accrued
    ///         interest, pending interest is zero and the principal ledger is
    ///         untouched.
    function test_Kill_Repay_InterestOnly_DebitsInterestNotPrincipal() public {
        uint256 pid = _borrow(ALICE, 1_000e18, 100e18);
        skip(365 days);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 interest = _pendingInterest(pid);
        assertGt(interest, 0, "precondition: interest accrued");
        uint256 mintedBefore = cdp.creditMinted();

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, interest, ATOM);

        assertEq(_pendingInterest(pid), 0, "interest slice debited");
        assertEq(cdp.positionDebt(pid), 100e18, "principal untouched");
        assertEq(cdp.creditMinted(), mintedBefore, "principal ledger NOT retired by an interest payment");
    }

    /// @notice Kills CD16 (post-repay debtMinimum dropped). A partial repay
    ///         that leaves a non-zero residue below the minimum must revert.
    function test_Kill_Repay_LeavingDust_Reverts() public {
        uint256 pid = _borrow(ALICE, 100e18, 20e18);
        _setDebtMinimum(10e18); // the timelock skip accrues a little interest
        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(ALICE);
        vm.expectPartialRevert(Cdp.DebtBelowMinimum.selector);
        cdp.repay(pid, ALICE, 15e18, ATOM); // leaves ~5 (< 10) of debt
        assertEq(cdp.positionDebt(pid), debtBefore, "rolled back");
    }

    // ------------------------------------------------------------------
    // liquidate: partial settlement (_applyPartialLiquidation)
    // ------------------------------------------------------------------

    function _armPartial(uint256 pid, uint256 repaid, uint256 remainingAtom) internal {
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = ATOM;
        uint256[] memory amts = new uint256[](1);
        amts[0] = remainingAtom;
        mEngine.armResult(pid, ALICE, repaid, false, denoms, amts);
    }

    /// @notice Kills CD22 (`principalRepaid = debtRepaid`, interest counted as
    ///         principal) and CD23 (`_retireDebt(debtRepaid)`). With accrued
    ///         interest on the book, a partial liquidation retires from the
    ///         principal ledger ONLY the part of `debtRepaid` left after the
    ///         interest drain.
    function test_Kill_PartialLiq_RetiresPrincipalNetOfInterest() public {
        uint256 pid = _borrow(ALICE, 100e18, 50e18);
        skip(365 days);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 interest = _pendingInterest(pid);
        assertGt(interest, 0, "precondition: interest accrued");
        mockOracle.setPrice(ATOM, 6e17); // insolvent: (50+i)/60 > 0.7

        uint256 repaid = interest + 10e18; // drains interest, then 10 principal
        _armPartial(pid, repaid, 80e18);
        uint256 mintedBefore = cdp.creditMinted();
        uint256 borrowedBefore = cdp.totalBorrowedAgainst(ATOM);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        assertEq(mintedBefore - cdp.creditMinted(), 10e18, "principal ledger retires principal only");
        assertEq(borrowedBefore - cdp.totalBorrowedAgainst(ATOM), 10e18, "per-asset ledger: principal only");
        assertEq(cdp.positionDebt(pid), 40e18, "debt = principal 50 - 10, interest cleared");
    }

    /// @notice Kills CD24 (the `rem > orig` never-increase clamp dropped). An
    ///         engine result that reports MORE remaining collateral than the
    ///         position holds must never mint collateral into the position.
    function test_Kill_PartialLiq_RemainingNeverExceedsHeld() public {
        uint256 pid = _borrow(ALICE, 100e18, 50e18);
        mockOracle.setPrice(ATOM, 6e17);
        _armPartial(pid, 20e18, 150e18); // bogus: 150 remaining of 100 held
        uint256 capBefore = _capCurrent(ATOM);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionCollateralValue(pid), 60e18, "collateral stays 100 ATOM @ 0.6, never 150");
        assertEq(_capCurrent(ATOM), capBefore, "supply-cap current unchanged");
    }

    /// @notice Kills CD25 (seized collateral not debited from the per-denom
    ///         supply-cap `current` / rate-assurance ledgers). Seizing 20 ATOM
    ///         must reduce both by exactly 20.
    function test_Kill_PartialLiq_SeizureDebitsCollateralLedgers() public {
        uint256 pid = _borrow(ALICE, 100e18, 50e18);
        mockOracle.setPrice(ATOM, 6e17);
        _armPartial(pid, 20e18, 80e18);
        uint256 capBefore = _capCurrent(ATOM);
        uint256 assuranceBefore = cdp.collateralRateAssurance(ATOM);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
        assertEq(capBefore - _capCurrent(ATOM), 20e18, "supply-cap current -= seized");
        assertEq(assuranceBefore - cdp.collateralRateAssurance(ATOM), 20e18, "rate assurance -= seized");
    }

    // ------------------------------------------------------------------
    // liquidate: full close (_closePositionFully)
    // ------------------------------------------------------------------

    /// @notice Kills CD26 (`principalPortion = prevDebt`, interest retired as
    ///         principal) and CD27 (`_retireDebt(0)`, principal never
    ///         retired). Full close of a position with accrued interest
    ///         retires EXACTLY its principal from both ledgers.
    function test_Kill_FullClose_RetiresPrincipalOnly() public {
        uint256 pid = _borrow(ALICE, 100e18, 50e18);
        uint256 otherPid = _borrow(BOB, 1_000e18, 100e18); // keeps the ledgers non-zero
        otherPid;
        skip(365 days);
        cdp.accrue(ALICE, _idArr(pid));
        assertGt(_pendingInterest(pid), 0, "precondition: interest accrued");
        mockOracle.setPrice(ATOM, 6e17);

        uint256 mintedBefore = cdp.creditMinted();
        uint256 borrowedBefore = cdp.totalBorrowedAgainst(ATOM);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE); // unarmed mock => legacy full close

        assertEq(mintedBefore - cdp.creditMinted(), 50e18, "principal ledger retires exactly 50");
        assertEq(borrowedBefore - cdp.totalBorrowedAgainst(ATOM), 50e18, "per-asset ledger retires exactly 50");
    }

    // ------------------------------------------------------------------
    // Invariant B (_assertPositionSolventPostOp / _ratioWorsened)
    // ------------------------------------------------------------------

    /// @notice Kills CD29 (solvent early-return widened to `<= backed * 2`)
    ///         and CD34 (`_solvencyPair` values backing at 100% instead of
    ///         maxLTV). The borrow pre-flight (`CdpInternal.insolvent`) prices
    ///         debt in CDT units; Invariant B prices it at the CREDIT PRICE.
    ///         With CDT at 2.00, a 40-CDT borrow on 100 ATOM passes the
    ///         pre-flight (40/100 = 0.40, below any borrow line) but its USD
    ///         debt 80 exceeds the LTV-weighted backing 70, so only Invariant B
    ///         can refuse it. Kept well under the borrow line so it stays valid
    ///         once PR #22 gates borrows on `max_borrow_LTV`.
    function test_Kill_InvB_RefusesBorrowPastLineAtCreditPrice() public {
        vm.prank(OWNER);
        cdp.setCdtDenom(bytes32("CDT"));
        mockOracle.setPrice(bytes32("CDT"), 2e18);
        uint256 pid = _depositAtom(ALICE, 100e18);
        uint256 balBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionUnsolventPostOp.selector, pid, 80e18, 70e18));
        cdp.increaseDebt(pid, ATOM, 40e18);
        assertEq(cdp.positionDebt(pid), 0, "no debt booked");
        assertEq(cdt.balanceOf(ALICE), balBefore, "no CDT minted");
    }

    /// @notice Kills CD32 (`postColl == 0` branch loses `preColl != 0`) and
    ///         CD33 (`preColl == 0` branch returns `false`). Pinned on the
    ///         shipped function through a harness: withdrawing ALL backing
    ///         from a debt-carrying position is a worsening, and creating debt
    ///         against nothing is a worsening.
    function test_Kill_InvB_ZeroCollateralBranches() public {
        InvBHarness h = new InvBHarness(cp);
        assertTrue(h.ratioWorsened(50e18, 70e18, 50e18, 0), "backed -> unbacked at equal debt is worse");
        assertTrue(h.ratioWorsened(0, 0, 10e18, 0), "debt created against nothing is worse");
        assertTrue(h.ratioWorsened(0, 0, 10e18, 1), "pre had no debt and no backing: any debt is worse");
        assertFalse(h.ratioWorsened(50e18, 0, 40e18, 10e18), "infinite -> finite is an improvement");
    }

    // ------------------------------------------------------------------
    // CdpInternal.insolvent boundary (CI01)
    // ------------------------------------------------------------------

    /// @notice Kills CI01 (`ratio > avgMaxLTV` -> `>=`). A position EXACTLY at
    ///         the max-LTV (liquidation) line is solvent and must not be
    ///         liquidatable; one wei of price below it is. The borrow is kept
    ///         small (35%) and the PRICE moves the position onto the line, so
    ///         the test does not depend on the borrow line (PR #22).
    function test_Kill_Insolvent_ExactlyAtLine_IsSolvent() public {
        uint256 pid = _borrow(ALICE, 100e18, 35e18);
        mockOracle.setPrice(ATOM, 5e17); // 35 / (100 * 0.5) = 0.70 == maxLTV
        vm.prank(LIQ);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionDebt(pid), 35e18, "untouched at the line");
    }
}
