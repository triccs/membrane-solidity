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
    function test_createVault_permissionless_admissionIsOwnerlessAndFrozen() public {
        assertEq(factory.allVaultsLength(), 2); // fixture created 2
        for (uint256 i = 0; i < factory.allVaultsLength(); ++i) {
            DeploymentVaultBase admitted = DeploymentVaultBase(factory.allVaults(i));
            assertTrue(factory.isFactoryVault(address(admitted)), "vault lacks provenance");
            assertEq(admitted.owner(), address(0), "admitted vault retains owner");
            assertTrue(admitted.upgradesRenounced(), "admitted vault remains upgradeable");
            assertEq(admitted.pendingImplementation(), address(0), "pending upgrade retained");
            assertEq(admitted.upgradeExecutableAt(), 0, "upgrade timer retained");
        }

        vm.prank(CREATOR);
        vm.expectRevert();
        vaultUsdc.announceUpgrade(address(impl4626));

        vm.prank(CREATOR);
        vm.expectRevert();
        vaultUsdc.transferOwnership(CREATOR);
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
        bytes memory venueData = abi.encode(address(broken));
        bytes32 venueKey = keccak256(venueData);
        uint256 vaultCountBefore = factory.allVaultsLength();
        uint256 creatorBefore = usdc.balanceOf(CREATOR);
        uint256 factoryBefore = usdc.balanceOf(address(factory));
        uint256 venueBefore = usdc.balanceOf(address(broken));
        uint256 venueSharesBefore = broken.totalShares();
        uint256 venueAssetsBefore = broken.bookAssets();

        vm.startPrank(CREATOR);
        usdc.approve(address(factory), type(uint256).max);
        vm.expectRevert();
        factory.createVault(
            bytes32("erc4626"), address(usdc), "b", "b", venueData, 10_000e18
        );
        vm.stopPrank();

        assertEq(factory.allVaultsLength(), vaultCountBefore, "failed probe enumerated vault");
        assertEq(factory.vaultFor(address(impl4626), venueKey), address(0), "failed probe bound venue");
        assertEq(usdc.balanceOf(CREATOR), creatorBefore, "failed probe charged creator");
        assertEq(usdc.balanceOf(address(factory)), factoryBefore, "failed probe stranded factory funds");
        assertEq(usdc.balanceOf(address(broken)), venueBefore, "failed probe stranded venue funds");
        assertEq(broken.totalShares(), venueSharesBefore, "failed probe left venue shares");
        assertEq(broken.bookAssets(), venueAssetsBefore, "failed probe left venue accounting");

        broken.setDeliverBps(10_000);
        vm.prank(CREATOR);
        address retried = factory.createVault(
            bytes32("erc4626"), address(usdc), "b", "b", venueData, 10_000e18
        );

        assertEq(factory.allVaultsLength(), vaultCountBefore + 1, "retry not enumerated");
        assertEq(factory.vaultFor(address(impl4626), venueKey), retried, "retry not bound");
        assertTrue(factory.isFactoryVault(retried), "retry lacks provenance");
        assertEq(DeploymentVaultBase(retried).owner(), address(0), "retry retains owner");
        assertTrue(DeploymentVaultBase(retried).upgradesRenounced(), "retry remains upgradeable");
        assertEq(usdc.balanceOf(CREATOR), creatorBefore - 5_000e18, "retry creator delta");
        assertEq(usdc.balanceOf(address(factory)), factoryBefore, "retry stranded factory funds");
        uint256 retryIdle = DeploymentVaultBase(retried).idleLedger();
        assertEq(usdc.balanceOf(retried), retryIdle, "retry idle custody");
        assertEq(
            usdc.balanceOf(address(broken)),
            venueBefore + 5_000e18 - retryIdle,
            "retry venue custody"
        );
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
