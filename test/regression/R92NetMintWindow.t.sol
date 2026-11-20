// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Q68E2EFixture} from "../gas/Q68Fixture.sol";
import {Cdp} from "../../contracts/Cdp.sol";
import {Debt} from "../../contracts/Debt.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";

/// @dev One transaction: deposit collateral, borrow the whole daily quota,
///      repay it, take the collateral back. The collateral stands for a
///      flash loan. The contract ends with what it started with.
contract R92FlashGriefer {
    function run(Cdp cdp, IERC20 atom, IERC20 cdt, bytes32 denom, uint256 collateral, uint256 borrow) external {
        atom.approve(address(cdp), collateral);
        cdt.approve(address(cdp), borrow);
        CdpInternal.Fund[] memory f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: denom, amount: collateral});
        uint256 pid = cdp.deposit(0, address(this), f);
        cdp.increaseDebt(pid, denom, borrow);
        cdp.repay(pid, address(this), borrow, denom);
        cdp.withdraw(pid, f);
    }
}

/// @title  R92_NetMintWindow
/// @notice R92 (board RESULT Q87, 2026-11-15): the daily mint window counted
///         GROSS mints. One transaction that borrowed the daily quota and
///         repaid it left the window full, so nobody could borrow until the
///         window rolled. The cost was gas and a flash loan of collateral.
///
///         Fix (register row R92, "a net window"; knowledge page
///         q87-base-layer-hooks section 6): the window compares outstanding
///         debt with its value at the window start:
///         `outstanding <= outstanding at window start + quota`.
///
///         Real Cdp and real Debt. CDT balance deltas are asserted.
contract R92NetMintWindowTest is Q68E2EFixture {
    address internal constant BOB = address(0x2222);

    function _slot(uint256 bp) internal pure override returns (uint256) {
        return bp < 100 ? bp / 10 : 9 + bp / 100;
    }

    function _maxSlot() internal pure override returns (uint256) {
        return 39;
    }

    function _fund(address who, uint256 atom) internal {
        vm.prank(OWNER);
        atomToken.mint(who, atom);
        vm.prank(who);
        atomToken.approve(address(cdp), type(uint256).max);
        vm.prank(who);
        cdt.approve(address(cdp), type(uint256).max);
    }

    function _outstanding() internal view returns (uint256 minted) {
        (minted,,,,,,) = debt.basket();
    }

    /// The instance. Attacker direction: a griefer wants the window FULL at
    /// no cost, so that no borrower can mint for a day.
    /// Red before the fix: BOB's borrow reverts `DailyQuotaExceeded`.
    function test_R92_flashBorrowAndRepay_doesNotCloseMintingForOthers() public {
        _deployAll();
        uint256 quota = debt.windowQuota();
        assertEq(quota, 1_000_000e18, "fixture: 10 % of the 10M seed");

        R92FlashGriefer g = new R92FlashGriefer();
        vm.prank(OWNER);
        atomToken.mint(address(g), 10_000_000e18);
        uint256 startOutstanding = _outstanding();
        g.run(cdp, IERC20(address(atomToken)), IERC20(address(cdt)), ATOM, 10_000_000e18, quota);
        assertEq(_outstanding(), startOutstanding, "the griefer left no debt behind");
        assertEq(atomToken.balanceOf(address(g)), 10_000_000e18, "and got its collateral back");
        assertEq(cdt.balanceOf(address(g)), 0, "and holds no CDT");

        // An honest borrower, same block.
        _fund(BOB, 1_000e18);
        vm.startPrank(BOB);
        uint256 pid = cdp.deposit(0, BOB, _funds(ATOM, 1_000e18));
        uint256 before = cdt.balanceOf(BOB);
        cdp.increaseDebt(pid, ATOM, 100e18);
        vm.stopPrank();
        assertEq(cdt.balanceOf(BOB) - before, 100e18, "BOB received the CDT he borrowed");
    }

    /// The other side of the bound (N10). Attacker direction: an attacker with
    /// a way to mint wants outstanding debt ABOVE start + quota inside one
    /// window. Repaying and borrowing again must not open more room than the
    /// quota. This is the bound the net window must keep. (Before the fix the
    /// loop itself reverts on its second borrow, because repaid debt still
    /// counted.)
    function test_R92_outstandingNeverExceedsStartPlusQuota_withinAWindow() public {
        _deployAll();
        uint256 quota = debt.windowQuota();
        uint256 start = _outstanding();
        vm.startPrank(ALICE);
        cdt.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 20_000_000e18));
        for (uint256 i = 0; i < 3; ++i) {
            cdp.increaseDebt(pid, ATOM, 600_000e18);
            assertLe(_outstanding(), start + quota, "bound after a borrow");
            cdp.repay(pid, ALICE, 500_000e18, ATOM);
        }
        // Outstanding is now start + 300,000. Room left: 700,000.
        assertEq(_outstanding(), start + 300_000e18, "three net borrows of 100,000");
        cdp.increaseDebt(pid, ATOM, 700_000e18);
        assertEq(_outstanding(), start + quota, "the quota is fully used");
        vm.expectRevert(abi.encodeWithSelector(Debt.DailyQuotaExceeded.selector, quota + 1, quota));
        cdp.increaseDebt(pid, ATOM, 1);
        vm.stopPrank();
    }

    /// The window still rolls after 24 hours and takes a new baseline.
    function test_R92_windowRollsAfterADay() public {
        _deployAll();
        uint256 quota = debt.windowQuota();
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 20_000_000e18));
        cdp.increaseDebt(pid, ATOM, quota);
        vm.expectRevert();
        cdp.increaseDebt(pid, ATOM, 1e18);
        vm.warp(block.timestamp + 1 days);
        uint256 before = cdt.balanceOf(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        vm.stopPrank();
        assertEq(cdt.balanceOf(ALICE) - before, 1e18, "minting is open again after the roll");
        assertEq(debt.windowQuota(), (10_000_000e18 + quota) / 10, "new baseline = outstanding at the roll");
    }
}
