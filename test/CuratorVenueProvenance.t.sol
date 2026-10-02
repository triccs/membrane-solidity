// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CarryRedemptionGasHarnessBase} from "./CarryRedemptionGasHarness.t.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../contracts/vaults/DeploymentVaultFactory.sol";
import {MockExternalVenue} from "./DeploymentVault/MockExternalVenue.sol";

/// @dev Deliberately self-attests. The CuratorVault must ignore this surface
///      because provenance belongs to its pinned DeploymentVaultFactory.
contract SelfAttestedVenue {
    function isFactoryVault(address) external pure returns (bool) {
        return true;
    }
}

contract CuratorVenueProvenanceTest is CarryRedemptionGasHarnessBase {
    function _newCuratorVault(bytes32 salt) internal returns (CuratorVault vault) {
        CuratorVault.CoreParams memory params = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(paired),
            name: "provenance-cv",
            symbol: "provenance-cv",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(draw),
            revenueDistributor: address(revenue),
            timelock: TIMELOCK,
            bufferTargetWad: 0
        });
        vault = CuratorVault(payable(cvFactory.createCuratorVault(params, salt)));
        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vault.setIsAllocator(address(this), true);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
    }

    function test_ArbitrarySelfAttestedVenueCannotActivateCap() public {
        CuratorVault vault = _newCuratorVault(bytes32("arbitrary-spoof"));
        address spoof = address(new SelfAttestedVenue());

        vm.prank(CURATOR);
        vault.submitCap(spoof, PER_CHILD);
        vm.warp(block.timestamp + TIMELOCK);
        vm.expectRevert();
        vault.acceptCap(spoof);

        assertEq(vault.venueCap(spoof), 0, "untrusted cap activated");
        assertEq(vault.withdrawQueueLength(), 0, "untrusted venue entered queue");
        (uint192 pending,) = vault.pendingCap(spoof);
        assertEq(pending, PER_CHILD, "failed activation mutated pending cap");
    }

    function test_PinnedFactoryVaultActivatesAndServesSupplyRecall() public {
        (CuratorVault vault, DeploymentVault4626[] memory dvs, MockExternalVenue[] memory venues) =
            _build(1, false, false);
        assertEq(vault.venueCap(address(dvs[0])), PER_CHILD, "cap not activated");
        assertGt(dvs[0].balanceOf(address(vault)), 0, "supply did not reach child");

        (uint256 served, uint256 unused,) = _engineRedeem(vault, dvs, venues, PER_CHILD, true);
        assertEq(served, PER_CHILD, "recall did not serve");
        assertEq(unused, 0, "recall refunded CDT");
        assertEq(dvs[0].balanceOf(address(vault)), 0, "child shares remained");
    }

    function test_SameTemplateFromUnpinnedFactoryCannotActivate() public {
        DeploymentVaultFactory other = DeploymentVaultFactory(
            vm.deployCode(
                "DeploymentVaultFactory.sol:DeploymentVaultFactory",
                abi.encode(
                    OWNER,
                    GOV,
                    address(cdt),
                    address(paired),
                    address(draw),
                    address(engine),
                    address(cdp),
                    address(0x50AA)
                )
            )
        );
        vm.prank(OWNER);
        other.registerImplementation(IMPL_ID, address(dvImplementation));
        vm.startPrank(CREATOR);
        paired.approve(address(other), DV_SEED);
        MockExternalVenue externalVenue = new MockExternalVenue(IERC20(address(paired)));
        address child = other.createVault(
            IMPL_ID, address(paired), "unpinned-child", "unpinned-child", abi.encode(address(externalVenue)), DV_SEED
        );
        vm.stopPrank();
        assertTrue(other.isFactoryVault(child), "other factory did not attest child");

        CuratorVault vault = _newCuratorVault(bytes32("unpinned-factory"));
        vm.prank(CURATOR);
        vault.submitCap(child, PER_CHILD);
        vm.warp(block.timestamp + TIMELOCK);
        vm.expectRevert();
        vault.acceptCap(child);
        assertEq(vault.venueCap(child), 0, "unpinned cap activated");
        assertEq(vault.withdrawQueueLength(), 0, "unpinned child entered queue");
    }

    function test_ZeroLowerReactivateAndPruneLifecycle() public {
        (DeploymentVault4626[] memory dvs,) = _children(1);
        address child = address(dvs[0]);
        CuratorVault vault = _newCuratorVault(bytes32("cap-lifecycle"));

        vm.prank(CURATOR);
        vault.submitCap(child, PER_CHILD);
        vm.warp(block.timestamp + TIMELOCK);
        uint256 beforeGas = gasleft();
        vault.acceptCap(child);
        uint256 activationGas = beforeGas - gasleft();
        emit log_named_uint("provenance activation gas", activationGas);
        assertLt(activationGas, 150_000, "activation gas regression");

        vm.prank(CURATOR);
        vault.submitCap(child, PER_CHILD / 2);
        assertEq(vault.venueCap(child), PER_CHILD / 2, "lower failed");
        vm.prank(CURATOR);
        vault.submitCap(child, 0);
        uint256[] memory empty = new uint256[](0);
        vault.updateWithdrawQueue(empty);
        assertEq(vault.withdrawQueueLength(), 0, "retired venue not pruned");

        vm.prank(CURATOR);
        vault.submitCap(child, PER_CHILD);
        skip(TIMELOCK);
        vault.acceptCap(child);
        assertEq(vault.venueCap(child), PER_CHILD, "reactivation failed");
        assertEq(vault.withdrawQueueLength(), 1, "reactivation did not restore queue");
    }
}
