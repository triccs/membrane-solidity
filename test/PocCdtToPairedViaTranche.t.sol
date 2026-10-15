// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TransmuterTest} from "./Transmuter.t.sol";
import {Transmuter} from "../contracts/Transmuter.sol";

/// PoC (2026-10-07): can a wallet CDT holder convert CDT -> paired 1:1 in one
/// tx via enterVault(CDT) + exitVault(PAIRED), bypassing the transmute STEP-1
/// CDT->paired restriction, while the launch deposit gates are open?
contract PocCdtToPairedViaTranche is TransmuterTest {
    function test_poc_cdtInPairedOut_sameTx() public {
        // An honest LP supplies paired inventory.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        v[0] = 1000e18;
        vm.startPrank(BOB);
        paired.approve(address(tr), 1000e18);
        tr.enterVault(BOB, 0, 1000e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // CAROL holds only wallet CDT; direct transmute(cdtIn=true) is restricted.
        vm.prank(CAROL);
        vm.expectRevert();
        tr.transmute(true, 100e18, CAROL);

        uint256 cdtBefore = cdt.balanceOf(CAROL);
        uint256 pairedBefore = paired.balanceOf(CAROL);
        v[0] = 100e18;
        vm.startPrank(CAROL);
        cdt.approve(address(tr), 100e18);
        tr.enterVault(CAROL, 100e18, 0, a, j, v, bytes32(0));
        uint256 shares = tr.userTranches(CAROL, ASSET, false);
        v[0] = shares;
        tr.exitVault(CAROL, CAROL, a, j, v, Transmuter.WithdrawAs.PAIRED);
        vm.stopPrank();

        uint256 cdtSpent = cdtBefore - cdt.balanceOf(CAROL);
        uint256 pairedGot = paired.balanceOf(CAROL) - pairedBefore;
        emit log_named_uint("cdt spent", cdtSpent);
        emit log_named_uint("paired received", pairedGot);
        assertGt(pairedGot, 0, "no paired out => gap closed");
    }

    function test_poc_pairedInCdtOut_afterPublicLpFloorSaturated() public {
        // Keep ample CDT inventory even after consuming the public LP budget.
        _enter(ALICE, ASSET, false, 3000e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        v[0] = 990e18;
        vm.startPrank(BOB);
        paired.approve(address(tr), 990e18);
        tr.enterVault(BOB, 0, 990e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // At zero utilization the default 1% fee leaves exactly 990 paired.
        vm.startPrank(CAROL);
        paired.approve(address(tr), 1100e18);
        (uint256 received, uint256 fee) = tr.transmute(false, 1000e18, CAROL);
        assertEq(received, 990e18);
        assertEq(fee, 10e18);
        uint256 swappedBefore = tr.cumulativePairedSwappedIn();
        uint256 depositedBefore = tr.cumulativePairedDeposited();
        assertEq(swappedBefore, depositedBefore, "public floor not saturated");
        vm.expectPartialRevert(Transmuter.ExceedsUsdcLpFloor.selector);
        tr.transmute(false, 100e18, CAROL);
        assertEq(tr.cumulativePairedSwappedIn(), swappedBefore);
        assertEq(tr.cumulativePairedDeposited(), depositedBefore);

        uint256 pairedBefore = paired.balanceOf(CAROL);
        uint256 cdtBefore = cdt.balanceOf(CAROL);
        v[0] = 100e18;
        tr.enterVault(CAROL, 0, 100e18, a, j, v, bytes32(0));
        uint256 shares = tr.userTranches(CAROL, ASSET, false);
        assertEq(shares, 100e18);
        v[0] = shares;
        tr.exitVault(CAROL, CAROL, a, j, v, Transmuter.WithdrawAs.CDT);
        vm.stopPrank();

        assertEq(pairedBefore - paired.balanceOf(CAROL), 100e18);
        assertEq(cdt.balanceOf(CAROL) - cdtBefore, 100e18);
        assertEq(tr.userTranches(CAROL, ASSET, false), 0, "shares not burned");
        assertEq(tr.cumulativePairedSwappedIn(), swappedBefore, "route charged swap accumulator");
        // Entry itself replenishes the monotone LP budget; exit does not undo it.
        assertEq(tr.cumulativePairedDeposited(), depositedBefore + 100e18);
    }
}
