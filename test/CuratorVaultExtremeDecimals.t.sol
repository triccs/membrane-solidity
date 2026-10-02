// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {ArbitraryDecimalToken, DecimalVaultTracker} from "./ArbitraryPairedDecimals.t.sol";
import {MockRegistry, MockToken} from "./CuratorVault.t.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorIncentiveFacet
} from "./mocks/MockDeploymentVaultProvenance.sol";

contract CuratorVaultExtremeDecimalsTest is Test {
    address private constant OWNER = address(0xA11CE);
    address private constant ALICE = address(0xA11);
    address private constant REVENUE = address(0xD157);

    function test_SeventySevenDecimalAssetCanMakeOrdinaryInitialDeposit() public {
        MockToken cdt = new MockToken("CDT", "CDT");
        ArbitraryDecimalToken paired = new ArbitraryDecimalToken("PAIR77", "PAIR77", 77);
        MockRegistry registry = new MockRegistry();
        DecimalVaultTracker tracker = new DecimalVaultTracker();
        registry.setCdt(address(cdt));
        registry.setRevenueDistributor(REVENUE);
        registry.setTransmuter(address(tracker));
        CuratorAllocator allocator = new CuratorAllocator(registry, address(cdt), address(paired));
        registry.setCuratorAllocator(address(allocator));

        CuratorVault vault = new CuratorVault(
            CuratorVault.CoreParams({
                owner: OWNER,
                asset: address(paired),
                name: "77-decimal Curator Vault",
                symbol: "77CV",
                cdt: address(cdt),
                registry: address(registry),
                drawTracker: address(tracker),
                revenueDistributor: REVENUE,
                timelock: 1 days,
                bufferTargetWad: 0
            }),
            address(new AllowAllDeploymentVaultProvenance()),
            deployCuratorIncentiveFacet()
        );

        uint256 oneToken = 1e77;
        paired.mint(ALICE, oneToken);
        vm.startPrank(ALICE);
        paired.approve(address(allocator), oneToken);
        uint256 shares = allocator.allocate(address(vault), oneToken);
        vm.stopPrank();

        assertEq(shares, oneToken);
        assertEq(vault.balanceOf(ALICE), oneToken);
        assertEq(vault.totalAssets(), oneToken);
    }
}
