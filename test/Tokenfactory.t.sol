// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Tokenfactory, MembraneToken, IMintableBurnableERC20} from "../contracts/lib/Tokenfactory.sol";

/// @dev External wrapper exposing the internal library functions for testing.
contract TokenfactoryHarness {
    function mint(IERC20 token, address to, uint256 amount) external {
        Tokenfactory.mint(token, to, amount);
    }

    function burn(IERC20 token, address from, uint256 amount) external {
        Tokenfactory.burn(token, from, amount);
    }

    function send(IERC20 token, address to, uint256 amount) external {
        Tokenfactory.send(token, to, amount);
    }

    function pull(IERC20 token, address from, address to, uint256 amount) external {
        Tokenfactory.pull(token, from, to, amount);
    }
}

contract TokenfactoryTest is Test {
    MembraneToken internal cdt;
    TokenfactoryHarness internal harness;

    address internal constant ADMIN = address(0xA11CE);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);

    function setUp() public {
        cdt = new MembraneToken("Membrane CDT", "CDT", ADMIN);
        harness = new TokenfactoryHarness();
        // Admin grants the harness mint+burn roles (simulating protocol-contract grant at deploy).
        vm.startPrank(ADMIN);
        cdt.grantRole(cdt.MINTER_ROLE(), address(harness));
        cdt.grantRole(cdt.BURNER_ROLE(), address(harness));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // Mint / burn
    // ---------------------------------------------------------------

    function test_Mint_RoleGated() public {
        harness.mint(IERC20(address(cdt)), ALICE, 1000);
        assertEq(cdt.balanceOf(ALICE), 1000);
        assertEq(cdt.totalSupply(), 1000);
    }

    function test_Mint_RejectsUnauthorized() public {
        // Direct call without role.
        vm.expectRevert();
        cdt.mint(ALICE, 1000);
    }

    function test_Mint_RejectsZero() public {
        vm.expectRevert(Tokenfactory.MintAmountZero.selector);
        harness.mint(IERC20(address(cdt)), ALICE, 0);
    }

    function test_Burn_Roundtrip() public {
        harness.mint(IERC20(address(cdt)), ALICE, 1000);
        harness.burn(IERC20(address(cdt)), ALICE, 400);
        assertEq(cdt.balanceOf(ALICE), 600);
        assertEq(cdt.totalSupply(), 600);
    }

    function test_Burn_RejectsUnauthorized() public {
        harness.mint(IERC20(address(cdt)), ALICE, 1000);
        vm.expectRevert();
        cdt.burn(ALICE, 400);
    }

    function test_Burn_RejectsZero() public {
        vm.expectRevert(Tokenfactory.BurnAmountZero.selector);
        harness.burn(IERC20(address(cdt)), ALICE, 0);
    }

    // ---------------------------------------------------------------
    // Send / pull
    // ---------------------------------------------------------------

    function test_Send_NoOpOnZero() public {
        harness.send(IERC20(address(cdt)), ALICE, 0);
        assertEq(cdt.balanceOf(ALICE), 0);
    }

    function test_Send_TransfersFromCaller() public {
        harness.mint(IERC20(address(cdt)), address(harness), 1000);
        harness.send(IERC20(address(cdt)), ALICE, 400);
        assertEq(cdt.balanceOf(ALICE), 400);
        assertEq(cdt.balanceOf(address(harness)), 600);
    }

    function test_Pull_NoOpOnZero() public {
        harness.pull(IERC20(address(cdt)), ALICE, BOB, 0);
        assertEq(cdt.balanceOf(BOB), 0);
    }

    function test_Pull_RequiresAllowance() public {
        harness.mint(IERC20(address(cdt)), ALICE, 1000);
        vm.expectRevert();
        harness.pull(IERC20(address(cdt)), ALICE, BOB, 400);
    }

    function test_Pull_HappyPath() public {
        harness.mint(IERC20(address(cdt)), ALICE, 1000);
        vm.prank(ALICE);
        cdt.approve(address(harness), 400);
        harness.pull(IERC20(address(cdt)), ALICE, BOB, 400);
        assertEq(cdt.balanceOf(BOB), 400);
        assertEq(cdt.balanceOf(ALICE), 600);
    }

    // ---------------------------------------------------------------
    // Role administration
    // ---------------------------------------------------------------

    function test_RoleGrant_AdminOnly() public {
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.expectRevert();
        vm.prank(BOB);
        cdt.grantRole(minterRole, BOB);
    }

    function test_RoleRevoke_StopsMint() public {
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(ADMIN);
        cdt.revokeRole(minterRole, address(harness));
        vm.expectRevert();
        harness.mint(IERC20(address(cdt)), ALICE, 1000);
    }
}
