// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @title  RealCuratorRevenueWiring
/// @notice SEAM 2 — real `CuratorRegistry` -> real `RevenueDistributor`.
///
///         Today every CuratorRegistry test routes slashes into `MockRevDist`
///         (test/CuratorRegistry.t.sol:32), which records a number and never
///         touches a token balance; and every Cdp/Bug03 test uses
///         `MockReserveAbsorber` (test/Cdp.t.sol:32, test/regression/Bug03.t.sol:26).
///         So the registry's `cdt.safeTransfer(revenueDistributor, slashed)`
///         + `recordRevenue(...)` pair (CuratorRegistry.sol:616-617) has never
///         been driven against a real RevenueDistributor — including its
///         `NotAuthorized` allowlist gate (RevenueDistributor.sol:486), which
///         the mock does not have at all.
///
///         Wiring mirrors `DeployFullSystem.s.sol:787-793`:
///           curatorRegistry.initialize(revdist, curatorFactory, redemptionEngine)
///           revdist.setRevenueSource(curatorRegistry, true)
///           transmuter.setCuratorRegistry(curatorRegistry)
contract RealCuratorRevenueWiringTest is RealWiringFixture {
    CuratorRegistry internal registry;
    CuratorVaultFactory internal curatorFactory;
    RedemptionEngine internal redemptionEngine;
    CuratorVault internal vault;

    address internal constant BONDER = address(0xB0FDE);
    bytes32 internal constant CDT_ASSET = bytes32("CDT");

    function setUp() public override {
        super.setUp();

        // Real factory + a REAL CuratorVault instance (not a bare address) so
        // the registry's factory-recognition + redemption-exposure classifier
        // run against real bytecode.
        curatorFactory = new CuratorVaultFactory();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));

        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "Curator USDC Vault",
            symbol: "cvUSDC",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(transmuter),
            revenueDistributor: address(revdist),
            timelock: 1 days,
            bufferTargetWad: 1e17
        });
        vault = CuratorVault(payable(curatorFactory.createCuratorVault(p, bytes32(uint256(1)))));

        // Real RedemptionEngine (DeployFullSystem.s.sol:785 uses the
        // Transmuter's paired asset as the served asset).
        redemptionEngine = new RedemptionEngine(address(registry), address(cdt), address(usdc));

        vm.startPrank(OWNER);
        registry.initialize(address(revdist), address(curatorFactory), address(redemptionEngine)); // :787
        revdist.setRevenueSource(address(registry), true); // :790
        transmuter.setCuratorRegistry(address(registry)); // :793
        vm.stopPrank();
    }

    // -----------------------------------------------------------------

    function _listAndBond(uint256 bond) internal {
        registry.list(address(vault));
        vm.prank(OWNER);
        cdt.mint(BONDER, bond);
        vm.startPrank(BONDER);
        cdt.approve(address(registry), bond);
        registry.postBond(address(vault), bond);
        vm.stopPrank();
    }

    // =================================================================
    // SEAM 2 — the slash actually moves CDT into the real RevenueDistributor
    //          AND the real allowlist gate accepts the real caller.
    // =================================================================

    function test_Seam2_Slash_MovesCdtIntoRealRevDistAndRecordsIt() public {
        uint256 bond = 1_000e18;
        _listAndBond(bond);

        assertEq(cdt.balanceOf(address(registry)), bond, "bond physically escrowed in the registry");

        uint256 rdBefore = cdt.balanceOf(address(revdist));
        uint256 epochBefore = revdist.epochRevenueAccumulation(CDT_ASSET);

        // Slash cap is bond / SLASH_DIVISOR (10) = 100e18.
        vm.prank(address(redemptionEngine));
        uint256 slashed = registry.slash(address(vault), 500e18);

        assertEq(slashed, bond / 10, "slash clamped to the 10% cap");

        // BALANCE delta — the thing MockRevDist could never prove.
        assertEq(cdt.balanceOf(address(revdist)), rdBefore + slashed, "real CDT landed in the RevDist");
        assertEq(cdt.balanceOf(address(registry)), bond - slashed, "registry escrow debited");
        // INTERNAL ACCOUNTING delta on both sides.
        assertEq(registry.bondOf(address(vault)), bond - slashed, "registry bond ledger debited");
        assertEq(registry.totalBonded(), bond - slashed, "registry aggregate debited");
        assertEq(
            revdist.epochRevenueAccumulation(CDT_ASSET),
            epochBefore + slashed,
            "RevDist epoch accumulator credited"
        );
        assertEq(
            revdist.perAssetRevenueAttribution(CDT_ASSET), slashed, "RevDist attribution ledger credited"
        );
    }

    /// @notice The real `RevenueDistributor.recordRevenue` allowlist gate
    ///         (RevenueDistributor.sol:486) is load-bearing: without
    ///         `setRevenueSource(registry, true)` the ENTIRE slash reverts and
    ///         the bond is NOT debited. `MockRevDist` has no such gate, so this
    ///         whole failure mode is invisible to the existing suite — and it
    ///         is exactly the "documented deploy step that nothing enforces"
    ///         class of defect.
    function test_Seam2_WithoutAllowlist_SlashRevertsAndBondIsIntact() public {
        // Fresh registry that is NOT allowlisted on the real RevDist.
        CuratorRegistry orphan = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "Curator USDC Vault 2",
            symbol: "cvUSDC2",
            cdt: address(cdt),
            registry: address(orphan),
            drawTracker: address(transmuter),
            revenueDistributor: address(revdist),
            timelock: 1 days,
            bufferTargetWad: 1e17
        });
        address v2 = curatorFactory.createCuratorVault(p, bytes32(uint256(2)));

        vm.prank(OWNER);
        orphan.initialize(address(revdist), address(curatorFactory), address(redemptionEngine));
        orphan.list(v2);
        vm.prank(OWNER);
        cdt.mint(BONDER, 1_000e18);
        vm.startPrank(BONDER);
        cdt.approve(address(orphan), 1_000e18);
        orphan.postBond(v2, 1_000e18);
        vm.stopPrank();

        uint256 rdBefore = cdt.balanceOf(address(revdist));

        vm.prank(address(redemptionEngine));
        vm.expectRevert();
        orphan.slash(v2, 500e18);

        assertEq(orphan.bondOf(v2), 1_000e18, "bond untouched -- the whole slash reverted");
        assertEq(cdt.balanceOf(address(orphan)), 1_000e18, "escrow untouched");
        assertEq(cdt.balanceOf(address(revdist)), rdBefore, "no CDT reached the RevDist");
    }

    // =================================================================
    // End-to-end: registry slash -> RevDist -> real downstream sinks.
    // =================================================================

    function test_Seam2_SlashedRevenueFlowsOnThroughRealDistribute() public {
        _listAndBond(1_000e18);
        vm.prank(address(redemptionEngine));
        uint256 slashed = registry.slash(address(vault), 500e18);

        // Also give the tranches somewhere real to land.
        _seedTranche(BOB, WETH, true, 10_000e18);
        _seedTranche(BOB, WETH, false, 10_000e18);

        uint256 discoBefore = cdt.balanceOf(address(disco));
        uint256 founderBefore = cdt.balanceOf(address(founderRevenue));

        skip(DISPERSAL_WINDOW + 1);
        revdist.distribute(CDT_ASSET);

        // No borrow was opened, so the basket auto-pull drains 0 and the whole
        // epoch is exactly the slash — fully deterministic amounts.
        uint256 founderPortion = (slashed * MembraneConstants.FOUNDER_REVENUE_RATIO) / 1e18;
        uint256 net = slashed - founderPortion;
        uint256 discoPortion = (net * DISCO_RATIO) / 1e18;
        uint256 juniorPortion = (net * JUNIOR_RATIO) / 1e18;
        uint256 seniorPortion = net - discoPortion - juniorPortion;

        assertEq(cdt.balanceOf(address(founderRevenue)), founderBefore + founderPortion, "founder skim");
        assertEq(cdt.balanceOf(address(disco)), discoBefore + discoPortion, "real LtvDisco credited");
        assertEq(disco.excessYieldOf(CDT_ASSET), discoPortion, "LtvDisco ledger credited");

        // SC-1 (see RealRevenuePathWiring.t.sol): the 80% tranche slice never
        // reaches the real Transmuter. When RevenueDistributor.sol:1089/:1098
        // is repointed at `Transmuter.addRevenue`, replace the two held-ledger
        // assertions with `_trancheStaked(...) == before + juniorPortion` etc.
        assertEq(revdist.heldTransmuterJuniorFor(CDT_ASSET), juniorPortion, "SC-1: junior held, not credited");
        assertEq(revdist.heldTransmuterSeniorFor(CDT_ASSET), seniorPortion, "SC-1: senior held, not credited");
        assertEq(
            cdt.balanceOf(address(revdist)),
            juniorPortion + seniorPortion,
            "SC-1: the tranche slice is physically stranded in the RevDist"
        );
    }
}
