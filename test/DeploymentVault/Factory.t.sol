// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DVFixture} from "./DVFixture.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {MockExternalVenue} from "./MockExternalVenue.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @notice Factory battery: permissionless creation, probe legs, dead
///         shares, registry uniqueness, deposit-token gate, implementation
///         registry auth.
contract DeploymentVaultFactoryTest is DVFixture {
    function test_createVault_permissionless_ownerIsCreator() public {
        assertEq(vaultUsdc.owner(), CREATOR);
        assertTrue(factory.isFactoryVault(address(vaultUsdc)));
        assertEq(factory.allVaultsLength(), 2); // fixture created 2
    }

    function test_createVault_deadSharesStayWithFactory() public {
        // Half the 10k seed remains as factory-held shares forever.
        uint256 factoryShares = vaultUsdc.balanceOf(address(factory));
        assertGt(factoryShares, 0, "no dead shares");
        assertApproxEqRel(
            vaultUsdc.convertToAssets(factoryShares), 5_000e18, 1e15
        );
    }

    function test_createVault_rejectsUnknownImplementation() public {
        vm.startPrank(CREATOR);
        usdc.approve(address(factory), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeploymentVaultFactory.UnknownImplementation.selector, bytes32("nope")
            )
        );
        factory.createVault(
            bytes32("nope"), address(usdc), "x", "x", abi.encode(address(venueUsdc)), 10_000e18
        );
        vm.stopPrank();
    }

    function test_createVault_rejectsArbitraryDepositToken() public {
        MembraneToken weird = new MembraneToken("W", "W", OWNER);
        vm.startPrank(CREATOR);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeploymentVaultFactory.InvalidDepositToken.selector, address(weird)
            )
        );
        factory.createVault(
            bytes32("erc4626"), address(weird), "x", "x", abi.encode(address(venueUsdc)), 10_000e18
        );
        vm.stopPrank();
    }

    function test_createVault_oneVaultPerVenue() public {
        vm.startPrank(CREATOR);
        usdc.approve(address(factory), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeploymentVaultFactory.VaultAlreadyExists.selector, address(vaultUsdc)
            )
        );
        factory.createVault(
            bytes32("erc4626"), address(usdc), "y", "y", abi.encode(address(venueUsdc)), 10_000e18
        );
        vm.stopPrank();
    }

    function test_createVault_seedFloor() public {
        MockExternalVenue fresh = new MockExternalVenue(IERC20(address(usdc)));
        vm.startPrank(CREATOR);
        usdc.approve(address(factory), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(DeploymentVaultFactory.SeedTooSmall.selector, 999)
        );
        factory.createVault(
            bytes32("erc4626"), address(usdc), "z", "z", abi.encode(address(fresh)), 999
        );
        vm.stopPrank();
    }

    function test_createVault_probeCatchesVenueAssetMismatch() public {
        // A USDC vault over a CDT-underlying venue must fail at initialize.
        vm.startPrank(CREATOR);
        usdc.approve(address(factory), type(uint256).max);
        vm.expectRevert(); // VenueAssetMismatch bubbles from the proxy init
        factory.createVault(
            bytes32("erc4626"), address(usdc), "m", "m", abi.encode(address(venueCdt)), 10_000e18
        );
        vm.stopPrank();
    }

    function test_createVault_probeCatchesBrokenWithdraw() public {
        // Venue that swallows withdrawals: probe's withdraw leg must fail
        // the creation atomically.
        MockExternalVenue broken = new MockExternalVenue(IERC20(address(usdc)));
        broken.setDeliverBps(0);
        vm.startPrank(CREATOR);
        usdc.approve(address(factory), type(uint256).max);
        vm.expectRevert();
        factory.createVault(
            bytes32("erc4626"), address(usdc), "b", "b", abi.encode(address(broken)), 10_000e18
        );
        vm.stopPrank();
    }

    function test_registerImplementation_ownerOnly() public {
        vm.prank(ALICE);
        vm.expectRevert();
        factory.registerImplementation(bytes32("x"), address(impl4626));
    }

    function test_implementation_cannotBeInitializedDirectly() public {
        // The bare implementation is bricked (disabled initializers).
        DeploymentVaultBase.CoreParams memory p;
        vm.expectRevert();
        impl4626.initialize(p, abi.encode(address(venueUsdc)));
    }
}
