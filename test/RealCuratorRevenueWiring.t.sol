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

    /// @notice INVERTED (was `test_Seam2_SlashedRevenueFlowsOnThroughRealDistribute`,
    ///         which PINNED the SC-1 held behaviour and asserted the disco leg
    ///         credited).
    ///
    /// SC-1 is FIXED — the RevenueDistributor now calls the real
    /// `Transmuter.addRevenue`. But this test surfaces a SEPARATE reality of the
    /// COLLECT-on-repay model: `CuratorRegistry.slash` HARD-KEYS its slash
    /// revenue under `bytes32("CDT")` (CuratorRegistry.sol:630), and
    /// `bytes32("CDT")` is NOT a registered collateral denom. So when that
    /// revenue is `distribute()`d:
    ///   - both tranche credits hit the real `_requireValidCollateralAsset`
    ///     gate (`InvalidCollateralAsset`) and PARK in `heldTransmuter*For`;
    ///   - the disco leg hits `NoClaimantsForAsset` (assetTotalVT[CDT]==0) and
    ///     PARKS in `heldDiscoFor`;
    ///   - ONLY the founder skim (a bare CDT push, ungated) delivers.
    /// i.e. ~99% of every curator slash strands in the RevDist under the CDT
    /// key. This is NOT the phantom-selector defect (that is gone); it is the
    /// undeliverability of the canonical-CDT key to the collateral-gated sinks,
    /// the SAME class the interest-revenue RDP fixed by keying on real
    /// collateral. FLAGGED in the rebase report as a possible contract concern.
    function test_Seam2_SlashedRevenue_FounderSkimDelivers_RestParksUnderCdtKey() public {
        _listAndBond(1_000e18);
        vm.prank(address(redemptionEngine));
        uint256 slashed = registry.slash(address(vault), 500e18);

        uint256 founderBefore = cdt.balanceOf(address(founderRevenue));

        skip(DISPERSAL_WINDOW + 1);
        revdist.distribute(CDT_ASSET);

        // No borrow was opened, so the whole epoch is exactly the slash —
        // fully deterministic amounts.
        uint256 founderPortion = (slashed * MembraneConstants.FOUNDER_REVENUE_RATIO) / 1e18;
        uint256 net = slashed - founderPortion;
        uint256 discoPortion = (net * DISCO_RATIO) / 1e18;
        uint256 juniorPortion = (net * JUNIOR_RATIO) / 1e18;
        uint256 seniorPortion = net - discoPortion - juniorPortion;

        // The founder skim is the ONLY leg that delivers under the CDT key.
        assertEq(cdt.balanceOf(address(founderRevenue)), founderBefore + founderPortion, "founder skim delivered");

        // Everything else parks: CDT is not a collateral denom / has no claimants.
        assertEq(revdist.heldTransmuterJuniorFor(CDT_ASSET), juniorPortion, "junior parked: CDT is not a collateral denom");
        assertEq(revdist.heldTransmuterSeniorFor(CDT_ASSET), seniorPortion, "senior parked: CDT is not a collateral denom");
        assertEq(revdist.heldDiscoFor(CDT_ASSET), discoPortion, "disco parked: no claimants for the CDT key");
        assertEq(disco.excessYieldOf(CDT_ASSET), 0, "disco NOT credited under the CDT key");
        assertEq(
            cdt.balanceOf(address(revdist)),
            juniorPortion + seniorPortion + discoPortion,
            "the entire non-founder slice is stranded under the CDT key"
        );
    }
}
