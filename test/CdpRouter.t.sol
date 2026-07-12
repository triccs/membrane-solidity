// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CdpTest} from "./Cdp.t.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {CdpRouter} from "../contracts/periphery/CdpRouter.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";

/// @notice Tests for the periphery `CdpRouter` and the PORT-ONLY position
///         operator primitive it depends on. Inherits `CdpTest` to reuse its
///         fully-wired deploy fixture (cdp/cdt/atomToken/oracle/organs and the
///         `_funds`/`_depositAtom`/`_mintAndApprove` helpers). `CdpTest.setUp`
///         runs automatically before each test; the router is deployed per-test
///         via `_newRouter` since `setUp` is not virtual in the WIP fixture.
contract CdpRouterTest is CdpTest {
    CdpRouter internal router;

    uint256 internal constant DEPOSIT = 100e18;
    uint256 internal constant BORROW = 50e18;

    function _newRouter() internal {
        router = new CdpRouter(address(cdp), address(cdt));
    }

    /// @dev Approve the router to pull the actor's ATOM + CDT and grant it the
    ///      Cdp position-operator role for that actor.
    function _prep(address who) internal {
        vm.startPrank(who);
        atomToken.approve(address(router), type(uint256).max);
        cdt.approve(address(router), type(uint256).max);
        cdp.setPositionOperator(address(router), true);
        vm.stopPrank();
    }

    function _noPermits() internal pure returns (CdpRouter.PermitData[] memory) {
        return new CdpRouter.PermitData[](0);
    }

    function _noPermit() internal pure returns (CdpRouter.PermitData memory p) {
        // deadline == 0 => router skips permit, uses allowance.
        return p;
    }

    // -----------------------------------------------------------------
    // setPositionOperator primitive
    // -----------------------------------------------------------------

    function test_SetPositionOperator_SetAndRevoke() public {
        _newRouter();
        assertFalse(cdp.positionOperator(ALICE, address(router)));
        vm.prank(ALICE);
        cdp.setPositionOperator(address(router), true);
        assertTrue(cdp.positionOperator(ALICE, address(router)));
        vm.prank(ALICE);
        cdp.setPositionOperator(address(router), false);
        assertFalse(cdp.positionOperator(ALICE, address(router)));
    }

    function test_SetPositionOperator_RejectsZeroAddress() public {
        vm.prank(ALICE);
        vm.expectRevert(); // ZeroAddress (inherited from MembraneAccessControl)
        cdp.setPositionOperator(address(0), true);
    }

    function test_SetPositionOperator_IsPerOwner() public {
        _newRouter();
        vm.prank(ALICE);
        cdp.setPositionOperator(address(router), true);
        // BOB's grant map is independent of ALICE's.
        assertTrue(cdp.positionOperator(ALICE, address(router)));
        assertFalse(cdp.positionOperator(BOB, address(router)));
    }

    // -----------------------------------------------------------------
    // depositAndBorrow — happy path
    // -----------------------------------------------------------------

    function test_DepositAndBorrow_HappyPath() public {
        _newRouter();
        _prep(ALICE);

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        uint256 atomBefore = atomToken.balanceOf(ALICE);

        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        // Position created and OWNED by ALICE (not the router).
        (, address owner_,,,,) = cdp.position(pid);
        assertEq(owner_, ALICE, "position owner");

        // Borrowed CDT landed on ALICE, NOT the router.
        assertEq(cdt.balanceOf(ALICE), cdtBefore + BORROW, "CDT to owner");
        assertEq(cdt.balanceOf(address(router)), 0, "router CDT residual");

        // Collateral pulled from ALICE and forwarded into Cdp (none stuck).
        assertEq(atomToken.balanceOf(ALICE), atomBefore - DEPOSIT, "ATOM pulled");
        assertEq(atomToken.balanceOf(address(router)), 0, "router ATOM residual");

        assertEq(cdp.positionDebt(pid), BORROW, "debt booked");
    }

    function test_DepositAndBorrow_DepositOnly_NoOperatorNeeded() public {
        _newRouter();
        // Only approve collateral; no operator grant. borrowAmount == 0.
        vm.prank(ALICE);
        atomToken.approve(address(router), type(uint256).max);

        uint256 atomBefore = atomToken.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, 0, _noPermits());

        (, address owner_,,,,) = cdp.position(pid);
        assertEq(owner_, ALICE);
        assertEq(atomToken.balanceOf(ALICE), atomBefore - DEPOSIT);
        assertEq(cdp.positionDebt(pid), 0);
        assertEq(atomToken.balanceOf(address(router)), 0);
    }

    // -----------------------------------------------------------------
    // repayAndWithdraw — happy path
    // -----------------------------------------------------------------

    function test_RepayAndWithdraw_HappyPath() public {
        _newRouter();
        _prep(ALICE);

        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        uint256 atomBefore = atomToken.balanceOf(ALICE);
        uint256 cdtBefore = cdt.balanceOf(ALICE);

        vm.prank(ALICE);
        router.repayAndWithdraw(pid, BORROW, ATOM, _funds(ATOM, DEPOSIT), _noPermit());

        // Debt cleared; collateral returned to ALICE (not the router).
        assertEq(cdp.positionDebt(pid), 0, "debt cleared");
        assertEq(atomToken.balanceOf(ALICE), atomBefore + DEPOSIT, "collateral to owner");
        assertEq(atomToken.balanceOf(address(router)), 0, "router ATOM residual");

        // Exactly BORROW CDT was spent.
        assertEq(cdt.balanceOf(ALICE), cdtBefore - BORROW, "CDT spent");
        assertEq(cdt.balanceOf(address(router)), 0, "router CDT residual");
    }

    /// @notice Over-payment refund from Cdp is swept back to the user, leaving
    ///         the router with zero residual.
    function test_RepayAndWithdraw_OverpaymentSweptToUser() public {
        _newRouter();
        _prep(ALICE);

        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        uint256 cdtBefore = cdt.balanceOf(ALICE);

        // Repay 60 against a 50 debt: 10 excess is refunded to the router by
        // Cdp, then swept back to ALICE.
        vm.prank(ALICE);
        router.repayAndWithdraw(pid, 60e18, ATOM, _funds(ATOM, DEPOSIT), _noPermit());

        assertEq(cdp.positionDebt(pid), 0, "debt cleared");
        assertEq(cdt.balanceOf(ALICE), cdtBefore - BORROW, "net CDT spent == debt only");
        assertEq(cdt.balanceOf(address(router)), 0, "router CDT residual");
    }

    // -----------------------------------------------------------------
    // Operator-not-set reverts
    // -----------------------------------------------------------------

    function test_DepositAndBorrow_RevertsWhenOperatorNotSet() public {
        _newRouter();
        vm.startPrank(ALICE);
        atomToken.approve(address(router), type(uint256).max);
        // Deliberately DO NOT call setPositionOperator.
        vm.expectRevert(
            abi.encodeWithSelector(CdpRouter.RouterNotApprovedOperator.selector, ALICE, address(router))
        );
        router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());
        vm.stopPrank();
    }

    function test_RepayAndWithdraw_RevertsWhenOperatorNotSet() public {
        // Build a position directly (owner path needs no operator).
        uint256 pid = _depositAtom(ALICE, DEPOSIT);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, BORROW);

        _newRouter();
        vm.startPrank(ALICE);
        cdt.approve(address(router), type(uint256).max);
        // No operator grant.
        vm.expectRevert(
            abi.encodeWithSelector(CdpRouter.RouterNotApprovedOperator.selector, ALICE, address(router))
        );
        router.repayAndWithdraw(pid, BORROW, ATOM, _funds(ATOM, DEPOSIT), _noPermit());
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // A non-owner cannot exploit someone else's position via the router
    // -----------------------------------------------------------------

    function test_NonOwner_CannotRepayWithdraw_OthersPosition() public {
        _newRouter();

        // ALICE opens a position through the router.
        _prep(ALICE);
        vm.prank(ALICE);
        uint256 alicePid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        // BOB grants the router operator rights for HIMSELF (worst case) and
        // ALICE has ALSO approved the router — yet BOB still cannot touch
        // ALICE's vault: the router binds to the caller's own position.
        _prep(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(CdpRouter.NotPositionOwner.selector, BOB, alicePid, ALICE)
        );
        vm.prank(BOB);
        router.repayAndWithdraw(alicePid, 0, ATOM, _funds(ATOM, DEPOSIT), _noPermit());

        // ALICE's position is untouched.
        assertEq(cdp.positionDebt(alicePid), BORROW);
    }

    function test_NonOwner_CannotDepositBorrow_OthersPosition() public {
        _newRouter();

        _prep(ALICE);
        vm.prank(ALICE);
        uint256 alicePid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, _noPermits());

        // BOB (operator-approved for himself) tries to deposit+borrow into
        // ALICE's existing position id. Cdp.deposit rejects: existing.owner
        // (ALICE) != positionOwner param (BOB).
        _prep(BOB);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, alicePid));
        vm.prank(BOB);
        router.depositAndBorrow(alicePid, _funds(ATOM, 10e18), ATOM, 10e18, _noPermits());

        assertEq(cdp.positionDebt(alicePid), BORROW);
    }

    // -----------------------------------------------------------------
    // Permit path: front-run / non-permit token falls back to allowance
    // -----------------------------------------------------------------

    function test_DepositAndBorrow_PermitFallsBackToAllowance() public {
        _newRouter();
        _prep(ALICE); // allowance already in place

        // Supply a bogus permit (MembraneToken has no ERC-2612 permit on
        // master). The router's try/catch swallows the failed permit and uses
        // the pre-existing allowance, so the flow still succeeds.
        CdpRouter.PermitData[] memory permits = new CdpRouter.PermitData[](1);
        permits[0] = CdpRouter.PermitData({
            value: DEPOSIT,
            deadline: block.timestamp + 1 days,
            v: 27,
            r: bytes32(0),
            s: bytes32(0)
        });

        vm.prank(ALICE);
        uint256 pid = router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, permits);

        assertEq(cdp.positionDebt(pid), BORROW, "flow succeeded via allowance fallback");
        assertEq(atomToken.balanceOf(address(router)), 0);
        assertEq(cdt.balanceOf(address(router)), 0);
    }

    function test_DepositAndBorrow_RevertsOnPermitLengthMismatch() public {
        _newRouter();
        _prep(ALICE);
        CdpRouter.PermitData[] memory permits = new CdpRouter.PermitData[](2); // funds.length == 1
        vm.expectRevert(abi.encodeWithSelector(CdpRouter.PermitLengthMismatch.selector, 2, 1));
        vm.prank(ALICE);
        router.depositAndBorrow(0, _funds(ATOM, DEPOSIT), ATOM, BORROW, permits);
    }

    // -----------------------------------------------------------------
    // Regression: direct (non-router) owner flows are UNCHANGED
    // -----------------------------------------------------------------

    function test_Regression_DirectOwnerFlowUnchanged() public {
        // No router, no operator: owner acts directly. Payouts (retargeted to
        // p.owner) must be behavior-identical because msg.sender == p.owner.
        uint256 pid = _depositAtom(ALICE, DEPOSIT);

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, BORROW);
        // CDT minted to owner == caller.
        assertEq(cdt.balanceOf(ALICE), cdtBefore + BORROW);

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, BORROW, ATOM);
        assertEq(cdp.positionDebt(pid), 0);

        uint256 atomBefore = atomToken.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(ATOM, DEPOSIT));
        // Collateral pushed to owner == caller.
        assertEq(atomToken.balanceOf(ALICE), atomBefore + DEPOSIT);
    }
}
