// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp} from "../contracts/Cdp.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {IFixedRateDebt} from "../contracts/interfaces/IFixedRateDebt.sol";
import {ILiquidityStressIndex} from "../contracts/LiquidityStressController.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {CdpInvariants} from "../contracts/invariants/CdpInvariants.sol";
import {Q85Fixture} from "./Q85Support.sol";

/// @notice A CONSUMER of the fixed-rate hook, wired as the real
///         `fixedRateModule` of the REAL Cdp. It is not a mock of any
///         in-repo contract: the floor-loan module does not exist yet, and
///         this is the smallest honest client of the surface that module
///         will use. It talks to the Cdp ONLY through `IFixedRateDebt`, so
///         every call here proves the interface against the real contract
///         (validation §7.2).
///
///         It holds no auction, no term and no guarantor book. It does three
///         things a module must be able to do on the frozen core:
///           - open a fixed-rate loan on a position that approved it,
///           - end the fixed term,
///           - read the per-position gap, and (board Q81 answer "a named
///             party pays the shortfall") pay a pool shortfall into the real
///             RevenueDistributor as an allowlisted revenue source.
contract FixedRateConsumer {
    IFixedRateDebt public immutable hook;
    IERC20 public immutable cdt;
    RevenueDistributor public immutable revdist;

    mapping(uint256 => uint256) public shortfallFunded;

    constructor(IFixedRateDebt hook_, IERC20 cdt_, RevenueDistributor revdist_) {
        hook = hook_;
        cdt = cdt_;
        revdist = revdist_;
    }

    function open(uint256 positionId, bytes32 asset, uint256 amount, uint256 fixedRate) external {
        hook.increaseDebtFixed(positionId, asset, amount, fixedRate);
    }

    function endTerm(uint256 positionId) external {
        hook.convertFixedToVariable(positionId);
    }

    /// @notice What the guarantors are entitled to so far, and what the pool
    ///         is short so far (one of them is always zero).
    function gap(uint256 positionId) public view returns (uint256 excessEntitled, uint256 poolShortfall) {
        (, uint256 fixedAccrued, uint256 floatingAccrued,) = hook.fixedRateGapOf(positionId);
        if (fixedAccrued >= floatingAccrued) excessEntitled = fixedAccrued - floatingAccrued;
        else poolShortfall = floatingAccrued - fixedAccrued;
    }

    /// @notice Q81 answer B, wired with what ships: pay the position's
    ///         outstanding pool shortfall from this contract's CDT into the
    ///         real RevenueDistributor, attributed to `asset`.
    function fundShortfall(uint256 positionId, bytes32 asset) external returns (uint256 paid) {
        (, uint256 shortfall) = gap(positionId);
        paid = shortfall - shortfallFunded[positionId];
        if (paid == 0) return 0;
        shortfallFunded[positionId] += paid;
        cdt.transfer(address(revdist), paid);
        revdist.recordRevenue(asset, paid);
    }
}

/// @notice A settable stress index. Inherits the interface the Cdp calls, so
///         a selector drift fails to compile.
contract Q85StressIndex is ILiquidityStressIndex {
    uint256 public cum;

    function setCum(uint256 c) external {
        cum = c;
    }

    function checkpoint() external view override returns (uint256) {
        return cum;
    }

    function cumulativeNow() external view override returns (uint256) {
        return cum;
    }
}

/// @title  FixedRateHookTest
/// @notice Board Q85, commit (b): the fixed-rate hook and the readable gap
///         ledger, on the REAL wiring fixture (real Cdp, Debt, CDT,
///         RevenueDistributor, Transmuter). Every value assertion is a
///         BALANCE or LEDGER DELTA (validation §7.3).
///
///         Owner 2026-11-13: "guarantors don't pay the difference… if fixed
///         is ever under floating, it all goes to the normal revenue
///         distributor; if it's ever over, the excess goes to the
///         guarantors."
contract FixedRateHookTest is Q85Fixture {
    FixedRateConsumer internal module;

    uint256 internal constant D = 1e18 * YEAR;
    uint256 internal constant F = 9e16; // the borrower's fixed rate in most tests

    event FixedRateModuleSet(address indexed module);
    event FixedRateConverted(uint256 indexed positionId, uint256 amount);
    event FixedRateExcessPaid(uint256 indexed positionId, uint256 amount);

    function setUp() public override {
        super.setUp();
        module = new FixedRateConsumer(IFixedRateDebt(address(cdp)), IERC20(address(cdt)), revdist);
    }

    // ---- helpers ----

    function _wireModule() internal {
        vm.prank(OWNER);
        cdp.setFixedRateModule(address(module));
    }

    /// @dev Floating rate `floating` with smoothing off, module wired, ALICE
    ///      opted in, and a fixed loan of `amount` at `fixedRate`.
    function _fixedLoan(uint256 floating, uint256 amount, uint256 fixedRate) internal returns (uint256 pid) {
        _wireSource(floating);
        _setSpeed(0);
        _wireModule();
        pid = _open(ALICE, 20e18);
        vm.prank(ALICE);
        cdp.setPositionOperator(address(module), true);
        module.open(pid, WETH, amount, fixedRate);
    }

    function _moveFloating(uint256 rate) internal {
        src.setRate(rate);
        cdp.accrue(address(this), new uint256[](0)); // poke
    }

    function _repay(uint256 pid, uint256 amount) internal {
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, amount, WETH);
    }

    struct Bal {
        uint256 module;
        uint256 revdist;
        uint256 alice;
        uint256 epoch;
    }

    function _bal() internal view returns (Bal memory b) {
        b.module = cdt.balanceOf(address(module));
        b.revdist = cdt.balanceOf(address(revdist));
        b.alice = cdt.balanceOf(ALICE);
        b.epoch = revdist.epochRevenueAccumulation(WETH);
    }

    // =================================================================
    // Gates (N12): module only, fails closed, owner opt-in
    // =================================================================

    function test_Hook_UnwiredFailsClosed() public {
        uint256 pid = _open(ALICE, 20e18);
        assertEq(cdp.fixedRateModule(), address(0), "unwired by default");

        vm.prank(ALICE); // even the position owner
        vm.expectRevert(Cdp.NotFixedRateModule.selector);
        cdp.increaseDebtFixed(pid, WETH, 10e18, F);

        vm.expectRevert(Cdp.NotFixedRateModule.selector);
        module.open(pid, WETH, 10e18, F);

        vm.expectRevert(Cdp.NotFixedRateModule.selector);
        module.endTerm(pid);
    }

    function test_Hook_SetModule_OwnerOnly_SetOnce() public {
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.setFixedRateModule(address(module));

        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        cdp.setFixedRateModule(address(0));

        vm.expectEmit(true, false, false, true, address(cdp));
        emit FixedRateModuleSet(address(module));
        vm.prank(OWNER);
        cdp.setFixedRateModule(address(module));
        assertEq(cdp.fixedRateModule(), address(module));

        vm.prank(OWNER);
        vm.expectRevert(Cdp.FixedRateModuleAlreadyWired.selector);
        cdp.setFixedRateModule(address(0xBAD));
    }

    /// @dev DIRECTION (N10 / N12): the attacker is a wired-but-hostile module
    ///      or an arbitrary caller that wants to put debt on someone else's
    ///      position. Without the owner's operator approval nothing moves.
    function test_Hook_NeedsOwnerApproval_AndArbitraryCallerReverts() public {
        _wireModule();
        uint256 pid = _open(ALICE, 20e18);

        // wired module, no approval from ALICE
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, pid));
        module.open(pid, WETH, 10e18, F);

        // arbitrary caller, and the owner calling the hook directly
        vm.prank(BOB);
        vm.expectRevert(Cdp.NotFixedRateModule.selector);
        cdp.increaseDebtFixed(pid, WETH, 10e18, F);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.NotFixedRateModule.selector);
        cdp.increaseDebtFixed(pid, WETH, 10e18, F);
        vm.prank(BOB);
        vm.expectRevert(Cdp.NotFixedRateModule.selector);
        cdp.convertFixedToVariable(pid);

        assertEq(cdp.positionDebt(pid), 0, "no debt was created");
    }

    function test_Hook_RateBounds_AndMintGoesToOwner() public {
        _wireModule();
        uint256 pid = _open(ALICE, 20e18);
        vm.prank(ALICE);
        cdp.setPositionOperator(address(module), true);

        vm.expectRevert(abi.encodeWithSelector(Cdp.FixedRateOutOfBounds.selector, 0));
        module.open(pid, WETH, 10e18, 0);
        vm.expectRevert(abi.encodeWithSelector(Cdp.FixedRateOutOfBounds.selector, 1e18 + 1));
        module.open(pid, WETH, 10e18, 1e18 + 1);

        Bal memory b0 = _bal();
        module.open(pid, WETH, 10e18, 1e18); // the 100 % cap itself is allowed
        Bal memory b1 = _bal();
        assertEq(b1.alice - b0.alice, 10e18, "the CDT is minted to the position OWNER");
        assertEq(b1.module, b0.module, "the module never custodies the draw");
        (uint256 fixedPrincipal,,,) = cdp.fixedRateGapOf(pid);
        assertEq(fixedPrincipal, 10e18, "principal sits in a fixed segment");
        (uint256 amount, uint256 rate) = cdp.rateSegmentAt(pid, 0);
        assertEq(amount, 10e18);
        assertEq(rate, 1e18, "the segment stores the fixed rate");
    }

    // =================================================================
    // The borrower pays one fixed rate
    // =================================================================

    /// @notice FG-9, first sentence: a change in the floating rate never
    ///         changes the borrower's bill. Floating goes 5 % → 30 % → 1 %;
    ///         the bill is exactly 9 % of 100.
    /// @dev    DIRECTION (N10): two-sided equality. Above 9 CDT the borrower
    ///         was re-priced; below it lenders or guarantors were.
    function test_Hook_BorrowerBillDoesNotMoveWithFloating() public {
        uint256 pid = _fixedLoan(5e16, 100e18, F);

        skip(100 days);
        _moveFloating(30e16);
        skip(100 days);
        _moveFloating(1e16);
        skip(165 days);
        _accrue(ALICE, pid);

        assertEq(_pending(pid), 9e18, "one year at the fixed 9% on 100 CDT, whatever floating did");
        (, uint256 fixedAccrued, uint256 floatingAccrued,) = cdp.fixedRateGapOf(pid);
        assertEq(fixedAccrued, 9e18, "gap ledger: borrower leg");
        assertEq(
            floatingAccrued,
            100e18 * (5e16 * uint256(100 days) + 30e16 * uint256(100 days) + 1e16 * uint256(165 days)) / D,
            "gap ledger: the same principal against the floating index"
        );
    }

    // =================================================================
    // Fixed over floating: the excess goes to the module (the guarantors)
    // =================================================================

    function test_Hook_FixedOverFloating_ExcessToModule_PoolGetsFloating() public {
        uint256 pid = _fixedLoan(5e16, 100e18, F); // F = 9 %, floating = 5 %
        skip(YEAR);
        _accrue(ALICE, pid);
        (uint256 entitled, uint256 shortfall) = module.gap(pid);
        assertEq(entitled, 4e18, "9 - 5 on 100 CDT");
        assertEq(shortfall, 0);

        Bal memory b0 = _bal();
        vm.expectEmit(true, false, false, true, address(cdp));
        emit FixedRateExcessPaid(pid, 4e18);
        _repay(pid, 109e18);
        Bal memory b1 = _bal();

        assertEq(b0.alice - b1.alice, 109e18, "borrower paid principal + the fixed interest");
        assertEq(b1.module - b0.module, 4e18, "the excess reached the module as CDT");
        assertEq(b1.revdist - b0.revdist, 5e18, "the pool received the floating interest as CDT");
        assertEq(b1.epoch - b0.epoch, 5e18, "and it is attributed as revenue");
        // conservation: interest paid == interest routed
        assertEq((b1.module - b0.module) + (b1.revdist - b0.revdist), 9e18, "excess + revenue == interest paid");
        (,,, uint256 excessPaid) = cdp.fixedRateGapOf(pid);
        assertEq(excessPaid, 4e18, "ledger records the excess per position");
        assertEq(cdp.positionDebt(pid), 0, "loan repaid");
        (, uint256 pendingRevenue,,,,,) = debt.basket();
        assertEq(pendingRevenue, _pending(whalePid), "the basket ledger settled the whole payment");
    }

    // =================================================================
    // Fixed under floating: everything to the revenue distributor;
    // guarantors pay nothing; the pool shortfall is readable (Q81)
    // =================================================================

    function test_Hook_FixedUnderFloating_AllToRevenue_ShortfallReadable_AndFundable() public {
        uint256 pid = _fixedLoan(12e16, 100e18, F); // F = 9 %, floating = 12 %
        skip(YEAR);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), 9e18, "the borrower still owes only the fixed rate");
        (uint256 entitled, uint256 shortfall) = module.gap(pid);
        assertEq(entitled, 0, "no excess when fixed is under floating");
        assertEq(shortfall, 3e18, "the pool is short 12 - 9 on 100 CDT: readable on-chain");

        Bal memory b0 = _bal();
        _repay(pid, 109e18);
        Bal memory b1 = _bal();
        assertEq(b1.module, b0.module, "guarantors receive nothing");
        assertEq(b1.revdist - b0.revdist, 9e18, "ALL the borrower's interest goes to the revenue distributor");
        assertEq(b1.epoch - b0.epoch, 9e18);

        // Q81 answer "the pool carries it": nothing else happens — done above.
        // Q81 answer "a named party pays it": wired with what ships. The
        // owner allowlists the module as a revenue source; the module pays.
        vm.prank(OWNER);
        revdist.setRevenueSource(address(module), true);
        vm.prank(ALICE);
        cdt.transfer(address(module), 3e18); // stands for the module's own reserve
        Bal memory c0 = _bal();
        uint256 paid = module.fundShortfall(pid, WETH);
        Bal memory c1 = _bal();
        assertEq(paid, 3e18);
        assertEq(c0.module - c1.module, 3e18, "the module paid the shortfall");
        assertEq(c1.revdist - c0.revdist, 3e18, "the pool received it as CDT");
        assertEq(c1.epoch - c0.epoch, 3e18, "attributed as revenue: the pool now has the floating 12");
        assertEq(module.fundShortfall(pid, WETH), 0, "bounded: a second call pays nothing");
    }

    // =================================================================
    // Pool first on a partial payment (decision D3)
    // =================================================================

    /// @dev DIRECTION (N10): the attacker is whoever benefits from the
    ///      excess (a guarantor, or a borrower colluding with one) paying a
    ///      SMALL amount of interest to pull the excess out ahead of the
    ///      pool. The excess is the last slice: it is reached only after the
    ///      pool's 5 CDT is paid.
    function test_Hook_PartialPayments_PoolIsPaidFirst() public {
        uint256 pid = _fixedLoan(5e16, 100e18, F); // 9 owed: 5 pool, 4 excess
        skip(YEAR);
        _accrue(ALICE, pid);

        Bal memory b0 = _bal();
        _repay(pid, 3e18); // inside the pool's 5
        Bal memory b1 = _bal();
        assertEq(b1.module - b0.module, 0, "payment 1: no excess before the pool is whole");
        assertEq(b1.revdist - b0.revdist, 3e18);

        _repay(pid, 4e18); // 2 finish the pool, 2 reach the excess
        Bal memory b2 = _bal();
        assertEq(b2.revdist - b1.revdist, 2e18, "payment 2: the pool's last 2");
        assertEq(b2.module - b1.module, 2e18, "payment 2: then 2 of excess");

        _repay(pid, 2e18); // all excess
        Bal memory b3 = _bal();
        assertEq(b3.module - b2.module, 2e18, "payment 3: the rest of the excess");
        assertEq(b3.revdist - b2.revdist, 0);

        assertEq(b3.revdist - b0.revdist, 5e18, "pool total == floating");
        assertEq(b3.module - b0.module, 4e18, "excess total == fixed - floating");
        assertEq(_pending(pid), 0);
    }

    /// @notice `closePosition` collects interest through the same
    ///         `_collectInterestRevenue` as `repay`: the same split applies,
    ///         the collateral comes back, and the gap ledger stays readable
    ///         after the position is closed (the module settles from it).
    function test_Hook_ClosePosition_RoutesExcessLikeRepay() public {
        uint256 pid = _fixedLoan(5e16, 100e18, F);
        skip(YEAR);

        Bal memory b0 = _bal();
        uint256 wethBefore = wethToken.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.closePosition(pid, 1e18, WETH); // 100 %
        Bal memory b1 = _bal();

        assertEq(b0.alice - b1.alice, 109e18, "closing paid principal + the fixed interest");
        assertEq(b1.module - b0.module, 4e18, "excess to the module");
        assertEq(b1.revdist - b0.revdist, 5e18, "floating interest to the pool");
        assertEq(wethToken.balanceOf(ALICE) - wethBefore, 20e18, "collateral returned");
        (uint256 fixedPrincipal, uint256 fixedAccrued, uint256 floatingAccrued, uint256 excessPaid) =
            cdp.fixedRateGapOf(pid);
        assertEq(fixedPrincipal, 0, "no principal left");
        assertEq(fixedAccrued, 9e18, "ledger readable after the close");
        assertEq(floatingAccrued, 5e18);
        assertEq(excessPaid, 4e18);
    }

    // =================================================================
    // Guarantors never pay: no claw-back
    // =================================================================

    function test_Hook_NoClawBack_WhenFloatingLaterOvertakesFixed() public {
        uint256 pid = _fixedLoan(5e16, 100e18, F);
        skip(YEAR);
        _accrue(ALICE, pid);
        _repay(pid, 9e18); // year 1 interest: 5 pool, 4 excess
        uint256 moduleAfterYear1 = cdt.balanceOf(address(module));
        assertEq(moduleAfterYear1, 4e18);

        _moveFloating(20e16);
        skip(YEAR);
        _accrue(ALICE, pid);
        // cumulative: fixed 18, floating 25
        (uint256 entitled, uint256 shortfall) = module.gap(pid);
        assertEq(entitled, 0, "cumulative excess is gone");
        assertEq(shortfall, 7e18, "pool shortfall so far: 25 - 18");

        Bal memory b0 = _bal();
        _repay(pid, 9e18); // year 2 interest
        Bal memory b1 = _bal();
        assertEq(b1.revdist - b0.revdist, 9e18, "year 2: all to the revenue distributor");
        assertEq(b1.module, moduleAfterYear1, "the module keeps year 1's excess: nothing is clawed back");
        (,,, uint256 excessPaid) = cdp.fixedRateGapOf(pid);
        assertEq(excessPaid, 4e18, "and nothing more is paid");
    }

    // =================================================================
    // End of term: fixed converts to floating
    // =================================================================

    function test_Hook_ConvertFixedToVariable() public {
        uint256 pid = _fixedLoan(5e16, 100e18, F);
        _draw(ALICE, pid, 50e18); // the same position also holds floating debt
        assertEq(_segments(pid), 2, "one fixed + one floating segment");

        skip(YEAR);
        // the borrower revokes the operator approval: conversion must still work
        vm.prank(ALICE);
        cdp.setPositionOperator(address(module), false);

        uint256 debtBefore = cdp.positionDebt(pid);
        vm.expectEmit(true, false, false, true, address(cdp));
        emit FixedRateConverted(pid, 100e18);
        module.endTerm(pid);

        // 100 at 9% + 50 at 5% for the year, accrued by the conversion
        assertEq(_pending(pid), 9e18 + 2.5e18, "conversion accrued the fixed term first");
        assertEq(cdp.positionDebt(pid), debtBefore + 11.5e18, "conversion moves no principal");
        assertEq(_segments(pid), 1, "one floating segment");
        (uint256 amount, uint256 rate) = cdp.rateSegmentAt(pid, 0);
        assertEq(amount, 150e18, "all principal floats");
        assertEq(rate, 0, "no fixed rate left");
        (uint256 fixedPrincipal, uint256 fixedAccrued, uint256 floatingAccrued,) = cdp.fixedRateGapOf(pid);
        assertEq(fixedPrincipal, 0);

        // from here the whole 150 pays the floating 5%, and the gap ledger stops
        skip(YEAR);
        _accrue(ALICE, pid);
        assertEq(_pending(pid), 11.5e18 + 7.5e18, "150 CDT at the floating 5%");
        (, uint256 fixedAccrued2, uint256 floatingAccrued2,) = cdp.fixedRateGapOf(pid);
        assertEq(fixedAccrued2, fixedAccrued, "gap ledger frozen after conversion");
        assertEq(floatingAccrued2, floatingAccrued);
        assertEq(fixedAccrued, 9e18);
        assertEq(floatingAccrued, 5e18);

        // a second conversion is a no-op, not a revert
        vm.expectEmit(true, false, false, true, address(cdp));
        emit FixedRateConverted(pid, 0);
        module.endTerm(pid);
    }

    // =================================================================
    // Segments: one per fixed rate, bounded
    // =================================================================

    function test_Hook_SameRateMerges_DistinctRatesBoundedAt64() public {
        uint256 pid = _fixedLoan(5e16, 10e18, F);
        module.open(pid, WETH, 10e18, F);
        assertEq(_segments(pid), 1, "same fixed rate merges");
        _draw(ALICE, pid, 10e18);
        assertEq(_segments(pid), 2, "floating debt is its own single segment");
        _draw(ALICE, pid, 10e18);
        assertEq(_segments(pid), 2, "and stays single");

        // 62 more distinct fixed rates: 64 segments in total
        for (uint256 i = 1; i <= 62; ++i) {
            module.open(pid, WETH, 1e18, F + i * 1e14);
        }
        assertEq(_segments(pid), 64);
        vm.expectRevert(abi.encodeWithSelector(Cdp.TooManyRateSegments.selector, 65, 64));
        module.open(pid, WETH, 1e18, F + 63 * 1e14);

        // an existing rate and floating debt still work at the cap
        module.open(pid, WETH, 1e18, F);
        _draw(ALICE, pid, 1e18);
        assertEq(_segments(pid), 64);
    }

    // =================================================================
    // Stress surcharge: floating principal only (decision D4)
    // =================================================================

    function test_Hook_FixedPrincipalPaysNoStressSurcharge() public {
        Q85StressIndex idx = new Q85StressIndex();
        vm.prank(OWNER);
        cdp.setStressController(address(idx));

        uint256 pid = _fixedLoan(5e16, 100e18, F); // 100 fixed
        _draw(ALICE, pid, 100e18); // + 100 floating, same position
        uint256 pidFixedOnly = _open(ALICE, 20e18);
        module.open(pidFixedOnly, WETH, 100e18, F);

        // a 50 %/yr surcharge held for 30 days
        idx.setCum(0.5e18 * uint256(30 days));
        skip(30 days);
        _accrue(ALICE, pid);
        _accrue(ALICE, pidFixedOnly);

        uint256 fixedInterest = 100e18 * F * uint256(30 days) / D;
        uint256 floatingInterest = 100e18 * 5e16 * uint256(30 days) / D;
        uint256 surchargeOnFloating = 100e18 * 0.5e18 * uint256(30 days) / D;
        assertEq(_pending(pidFixedOnly), fixedInterest, "a fixed-only position pays its fixed rate and no surcharge");
        assertEq(
            _pending(pid),
            fixedInterest + floatingInterest + surchargeOnFloating,
            "the mixed position pays the surcharge on its floating 100 only"
        );
    }

    // =================================================================
    // Conservation and the excess bounds, fuzzed (two-sided)
    // =================================================================

    /// @notice Two periods with different floating rates, a partial interest
    ///         payment after the first and a full payment after the second.
    /// @dev    DIRECTION (N10).
    ///         - The module (guarantors) gains if the excess is too HIGH: it
    ///           is bounded ABOVE by the largest fixed-over-floating gap seen
    ///           at a payment (`peakGap`).
    ///         - The pool gains if the excess is too LOW: once all interest
    ///           is paid in cash it is bounded BELOW by the whole-term gap.
    ///         - Nothing may be created or lost: excess + revenue == interest
    ///           paid, to the wei.
    function testFuzz_Hook_ExcessBounds_AndConservation(
        uint256 principal,
        uint256 fixedRate,
        uint256 floating1,
        uint256 floating2,
        uint256 t1,
        uint256 t2,
        uint256 payFraction
    ) public {
        principal = bound(principal, 1e18, 3_000e18);
        fixedRate = bound(fixedRate, 1e15, 50e16);
        floating1 = bound(floating1, 0, 60e16);
        floating2 = bound(floating2, 0, 60e16);
        t1 = bound(t1, 1 days, 180 days);
        t2 = bound(t2, 1 days, 180 days);
        payFraction = bound(payFraction, 0, 1e18);

        uint256 pid = _fixedLoan(floating1, principal, fixedRate);
        Bal memory b0 = _bal();
        uint256 interestPaid;
        uint256 peakGap;

        skip(t1);
        _accrue(ALICE, pid);
        {
            (uint256 e1,) = module.gap(pid);
            peakGap = e1;
            uint256 pay = _pending(pid) * payFraction / 1e18;
            if (pay > 0) {
                _repay(pid, pay);
                interestPaid += pay;
            }
        }

        _moveFloating(floating2);
        skip(t2);
        _accrue(ALICE, pid);
        {
            (uint256 e2,) = module.gap(pid);
            if (e2 > peakGap) peakGap = e2;
            uint256 pay = _pending(pid);
            if (pay > 0) {
                _repay(pid, pay);
                interestPaid += pay;
            }
        }
        Bal memory b1 = _bal();

        (, uint256 fixedAccrued, uint256 floatingAccrued, uint256 excessPaid) = cdp.fixedRateGapOf(pid);
        assertEq(_pending(pid), 0, "all interest paid");
        assertEq(interestPaid, fixedAccrued, "the borrower paid exactly the fixed interest");
        assertEq(b1.module - b0.module, excessPaid, "ledger == CDT the module received");
        assertEq(
            (b1.module - b0.module) + (b1.revdist - b0.revdist), interestPaid, "excess + revenue == interest paid"
        );
        assertTrue(
            CdpInvariants.inv_fixed_excess_bounded(fixedAccrued, floatingAccrued, excessPaid, peakGap, true),
            "CDP_fixed_excess_bounded"
        );
    }
}
