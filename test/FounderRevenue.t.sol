// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FounderRevenue} from "../contracts/FounderRevenue.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @dev Reverts on receive — used to exercise NativeTransferFailed.
contract RejectingReceiver {
    receive() external payable {
        revert("no");
    }
}

contract FounderRevenueTest is Test {
    FounderRevenue internal vault;
    MembraneToken internal cdt;

    address internal constant FOUNDER = address(0xF04D);
    address internal constant CAROL = address(0x3333);
    address internal constant BOB = address(0x2222);

    function setUp() public {
        vault = new FounderRevenue(FOUNDER);
        cdt = new MembraneToken("CDT", "CDT", address(this));
        cdt.grantRole(cdt.MINTER_ROLE(), address(this));
        vm.deal(address(this), 100 ether);
    }

    function test_Constructor_StoresOwner() public view {
        assertEq(vault.owner(), FOUNDER);
        assertEq(vault.pendingOwner(), address(0));
    }

    function test_Constructor_RejectsZeroOwner() public {
        vm.expectRevert(FounderRevenue.ZeroAddress.selector);
        new FounderRevenue(address(0));
    }

    function test_WithdrawToken_HappyPath() public {
        cdt.mint(address(vault), 1_000e18);
        vm.prank(FOUNDER);
        vault.withdrawToken(IERC20(address(cdt)), CAROL, 400e18);
        assertEq(cdt.balanceOf(CAROL), 400e18);
        assertEq(cdt.balanceOf(address(vault)), 600e18);
    }

    function test_WithdrawToken_AnyTokenSweepable() public {
        // The v1 programmability escape hatch: ANY ERC20 that lands here is
        // sweepable, not just CDT.
        MembraneToken other = new MembraneToken("X", "X", address(this));
        other.grantRole(other.MINTER_ROLE(), address(this));
        other.mint(address(vault), 5e18);
        vm.prank(FOUNDER);
        vault.withdrawToken(IERC20(address(other)), FOUNDER, 5e18);
        assertEq(other.balanceOf(FOUNDER), 5e18);
    }

    function test_WithdrawToken_OnlyOwner() public {
        cdt.mint(address(vault), 1e18);
        vm.prank(BOB);
        vm.expectRevert(FounderRevenue.NotOwner.selector);
        vault.withdrawToken(IERC20(address(cdt)), BOB, 1e18);
    }

    function test_WithdrawToken_RejectsZeroTo() public {
        vm.prank(FOUNDER);
        vm.expectRevert(FounderRevenue.ZeroAddress.selector);
        vault.withdrawToken(IERC20(address(cdt)), address(0), 1);
    }

    function test_ReceiveAndWithdrawNative() public {
        (bool ok,) = address(vault).call{value: 3 ether}("");
        assertTrue(ok);
        assertEq(address(vault).balance, 3 ether);

        vm.prank(FOUNDER);
        vault.withdrawNative(payable(CAROL), 2 ether);
        assertEq(CAROL.balance, 2 ether);
        assertEq(address(vault).balance, 1 ether);
    }

    function test_WithdrawNative_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(FounderRevenue.NotOwner.selector);
        vault.withdrawNative(payable(BOB), 1);
    }

    function test_WithdrawNative_RevertsOnFailedSend() public {
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertTrue(ok);
        RejectingReceiver r = new RejectingReceiver();
        vm.prank(FOUNDER);
        vm.expectRevert(FounderRevenue.NativeTransferFailed.selector);
        vault.withdrawNative(payable(address(r)), 1 ether);
    }

    function test_OwnerTransfer_TwoStep() public {
        vm.prank(FOUNDER);
        vault.proposeOwnerTransfer(CAROL);
        assertEq(vault.pendingOwner(), CAROL);
        assertEq(vault.owner(), FOUNDER);

        vm.prank(CAROL);
        vault.acceptOwnerTransfer();
        assertEq(vault.owner(), CAROL);
        assertEq(vault.pendingOwner(), address(0));
    }

    function test_OwnerTransfer_Gates() public {
        vm.prank(BOB);
        vm.expectRevert(FounderRevenue.NotOwner.selector);
        vault.proposeOwnerTransfer(BOB);

        vm.prank(FOUNDER);
        vm.expectRevert(FounderRevenue.ZeroAddress.selector);
        vault.proposeOwnerTransfer(address(0));

        vm.prank(FOUNDER);
        vault.proposeOwnerTransfer(CAROL);
        vm.prank(BOB);
        vm.expectRevert(FounderRevenue.NotPendingOwner.selector);
        vault.acceptOwnerTransfer();
    }

    function test_OwnerTransfer_Cancel() public {
        vm.prank(FOUNDER);
        vault.proposeOwnerTransfer(CAROL);
        vm.prank(FOUNDER);
        vault.cancelOwnerTransfer();
        assertEq(vault.pendingOwner(), address(0));
        vm.prank(CAROL);
        vm.expectRevert(FounderRevenue.NotPendingOwner.selector);
        vault.acceptOwnerTransfer();
    }
}
