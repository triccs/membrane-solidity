// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {VaultLens} from "../contracts/lens/VaultLens.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

contract AprAllowanceVenue is ERC20 {
    IERC20 public immutable underlying;
    bool public bricked;

    constructor(IERC20 underlying_) ERC20("APR venue", "aprV") {
        underlying = underlying_;
    }

    function asset() external view returns (address) { return address(underlying); }
    function setBricked(bool value) external { bricked = value; }
    function totalAssets() public view returns (uint256) { return underlying.balanceOf(address(this)); }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return totalSupply() == 0 ? shares : shares * totalAssets() / totalSupply();
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        return totalSupply() == 0 || totalAssets() == 0
            ? assets
            : assets * totalSupply() / totalAssets();
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        if (bricked) revert("bricked");
        uint256 claim = convertToAssets(balanceOf(owner));
        uint256 held = totalAssets();
        return claim < held ? claim : held;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        if (bricked) revert("bricked");
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner)
        external
        returns (uint256 shares)
    {
        if (bricked) revert("bricked");
        uint256 ta = totalAssets();
        shares = totalSupply() == 0 ? assets : (assets * totalSupply() + ta - 1) / ta;
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    function accrueYield(uint256 amount) external {
        underlying.transferFrom(msg.sender, address(this), amount);
    }
}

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
    using stdStorage for StdStorage;

    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    CuratorVaultFactory internal curatorFactory;
    RedemptionEngine internal redemptionEngine;
    CuratorVault internal vault;
    VaultLens internal vaultLens;

    address internal constant BONDER = address(0xB0FDE);
    address internal constant CURATOR = address(0xC0FFEE);
    bytes32 internal constant CDT_ASSET = bytes32("CDT");
    /// @dev The served-asset denom the registry attributes slash revenue under
    ///      post-fix (== the Transmuter's `paired_asset_denom`). Deliberately
    ///      NOT yet a registered collateral in the fixture genesis (WETH-only),
    ///      so a fresh slash PARKS under this key until USDC is onboarded — the
    ///      strictly-better, self-healing behaviour proven below.
    bytes32 internal constant USDC_ASSET = bytes32("USDC");

    function setUp() public override {
        super.setUp();

        // Real factory + a REAL CuratorVault instance (not a bare address) so
        // the registry's factory-recognition + redemption-exposure classifier
        // run against real bytecode.
        curatorFactory = new CuratorVaultFactory();
        vaultLens = new VaultLens();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));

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
        redemptionEngine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(transmuter));

        vm.startPrank(OWNER);
        registry.initialize(
            address(revdist), address(curatorFactory), address(redemptionEngine), address(allocator)
        );
        revdist.setRevenueSource(address(registry), true); // :790
        // Mirror DeployFullSystem._wireCurator: attribute slash revenue under the
        // served-asset denom (USDC == Transmuter.paired_asset_denom), NOT "CDT".
        registry.setServedAssetDenom(USDC_ASSET);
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

    function _newAprCdtVault(uint256 cap)
        internal
        returns (CuratorVault aprVault, AprAllowanceVenue venue)
    {
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(cdt),
            name: "APR CDT Vault",
            symbol: "aprCDT",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(transmuter),
            revenueDistributor: address(revdist),
            timelock: 1 days,
            bufferTargetWad: 0
        });
        aprVault = CuratorVault(
            payable(curatorFactory.createCuratorVault(p, bytes32(uint256(0xA11))))
        );
        venue = new AprAllowanceVenue(IERC20(address(cdt)));
        registry.list(address(aprVault));
        vm.prank(OWNER);
        aprVault.setCurator(CURATOR);
        vm.prank(CURATOR);
        aprVault.acceptCurator();
        vm.prank(CURATOR);
        aprVault.submitCap(address(venue), cap);
        skip(1 days);
        aprVault.acceptCap(address(venue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        vm.prank(CURATOR);
        aprVault.setSupplyQueue(queue);
    }

    function _allocateCdt(CuratorVault aprVault, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(ALICE, amount);
        vm.startPrank(ALICE);
        cdt.approve(address(allocator), amount);
        allocator.allocate(address(aprVault), amount);
        vm.stopPrank();
    }

    function _accrueCdt(AprAllowanceVenue venue, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(address(this), amount);
        cdt.approve(address(venue), amount);
        venue.accrueYield(amount);
    }

    function test_Phi_RealVaultAndTransmuter_ReplenishesReserveWithoutFeeCredit() public {
        _listAndBond(1_000e18);
        vm.prank(OWNER);
        usdc.mint(ALICE, 1_000e18);
        vm.startPrank(ALICE);
        usdc.approve(address(allocator), 1_000e18);
        allocator.allocate(address(vault), 1_000e18);
        vm.stopPrank();
        registry.pokeRank(address(vault));
        // Isolate the φ recipient seam with an already-discovered 100% rate;
        // a sole zero-rate cohort otherwise refreshes the live avoidance rate
        // to zero, where no vault is mathematically below `a`.
        stdstore.target(address(registry)).sig(registry.avoidanceRate.selector).checked_write(1e18);

        uint256 transmuterCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 undistBefore = transmuter.undistributedFees();
        uint256 bufferBefore = vault.cdtBufferLedger();
        uint256 liveQuote = transmuter.currentUtilizationFeeWad();
        uint256 expectedBase = liveQuote < 5e15 ? 5e15 : liveQuote;
        if (expectedBase > MembraneConstants.MAX_USAGE_FEE) expectedBase = MembraneConstants.MAX_USAGE_FEE;
        uint256 expectedPhi = (100e18 * expectedBase) / 1e18;
        vm.cool(address(transmuter));
        vm.prank(OWNER);
        cdt.mint(ALICE, 100e18);
        vm.startPrank(ALICE);
        cdt.approve(address(redemptionEngine), 100e18);
        (uint256 served,) = redemptionEngine.redeem(100e18, 100e18, 8);
        vm.stopPrank();

        assertEq(served, 100e18, "lender remains at par");
        assertEq(vault.cdtBufferLedger() - bufferBefore, 100e18 - expectedPhi, "vault receives served amount net of phi");
        assertEq(cdt.balanceOf(address(transmuter)) - transmuterCdtBefore, expectedPhi, "live quote funds reserve");
        assertEq(transmuter.undistributedFees(), undistBefore, "plain transfer creates no fee-ledger claim");
    }

    // =================================================================
    // Carry-spine: declareProtocolRate un-bricks the dormant protocol leg
    //   against the REAL CuratorRegistry (docs/CARRY-SPINE-DESIGN.md §3).
    //   The registry's declareRate requires msg.sender == vault, so a plain
    //   CuratorVault had no way to set its rate before this wrapper existed.
    // =================================================================

    function test_DeclareProtocolRate_SetsRegistryRateAnd7dGateBites() public {
        _listAndBond(1_000e18);
        vm.prank(OWNER);
        vault.setCurator(CURATOR);
        vm.prank(CURATOR);
        vault.acceptCurator();

        vm.prank(CURATOR);
        vault.declareProtocolRate(1e17); // 10%
        assertEq(registry.declaredRate(address(vault)), 1e17, "registry declaredRate set via wrapper");

        // The registry's own 7-day re-declare gate now bites.
        vm.prank(CURATOR);
        vm.expectRevert();
        vault.declareProtocolRate(2e17);
        assertEq(registry.declaredRate(address(vault)), 1e17, "rate unchanged while gated");

        // After the gate elapses, a re-declare succeeds.
        skip(7 days);
        vm.prank(CURATOR);
        vault.declareProtocolRate(2e17);
        assertEq(registry.declaredRate(address(vault)), 2e17, "re-declare accepted after gate");
    }

    function test_DeclareProtocolRate_OnlyCurator() public {
        _listAndBond(1_000e18);
        vm.prank(OWNER);
        vault.setCurator(CURATOR);
        vm.prank(CURATOR);
        vault.acceptCurator();
        // ALICE is neither curator nor owner.
        vm.prank(ALICE);
        vm.expectRevert(CuratorVault.NotCurator.selector);
        vault.declareProtocolRate(1e17);
    }

    function test_AprAllowance_ZeroGainSettlementPreservesElapsedHorizon() public {
        _listAndBond(1_000e18);
        vm.prank(OWNER);
        vault.setCurator(CURATOR);
        vm.prank(CURATOR);
        vault.acceptCurator();

        vm.prank(OWNER);
        usdc.mint(ALICE, 1_000e18);
        vm.startPrank(ALICE);
        usdc.approve(address(allocator), 1_000e18);
        allocator.allocate(address(vault), 1_000e18);
        vm.stopPrank();

        vm.prank(CURATOR);
        vault.declareProtocolRate(1e17); // 10% APR on 1,000 tracked AUM
        skip(182 days + 12 hours); // exactly half of 365 days

        assertEq(registry.aprAllowance(address(vault)), 50e18, "live half-year allowance");
        assertEq(registry.accruedAprAllowance(address(vault)), 0, "not checkpointed yet");
        assertEq(vault.totalAssets(), vault.lastSettledAssets(), "no gain window");

        vm.prank(ALICE);
        assertEq(vault.settleProtocolPayment(), 0, "zero gain cannot charge principal");
        assertEq(registry.accruedAprAllowance(address(vault)), 50e18, "elapsed horizon preserved");
        assertEq(registry.aprAllowance(address(vault)), 50e18, "checkpoint did not erase allowance");
        assertEq(registry.totalPayments(address(vault)), 0, "no payment recorded without gain");
    }

    function test_AprAllowance_UnboundedAprCapsAtGainAndCarriesUnused() public {
        (CuratorVault aprVault, AprAllowanceVenue venue) = _newAprCdtVault(1_000e18);
        _allocateCdt(aprVault, 1_000e18);
        vm.prank(CURATOR);
        aprVault.declareProtocolRate(type(uint256).max);
        skip(1);
        _accrueCdt(venue, 100e18);

        uint256 allowanceBefore = registry.aprAllowance(address(aprVault));
        assertGt(allowanceBefore, 100e18, "unbounded APR allowance exceeds gain");
        assertEq(vaultLens.pendingProtocolPayment(address(aprVault)), 100e18, "lens caps at gain");
        vm.prank(ALICE);
        assertEq(aprVault.settleProtocolPayment(), 100e18, "unbounded APR cannot overcharge");
        assertEq(
            registry.accruedAprAllowance(address(aprVault)),
            allowanceBefore - 100e18,
            "unused unbounded-rate allowance carries"
        );
        assertEq(aprVault.owedProtocol(), 0, "no arrears with full liquidity");
    }

    function test_AprAllowance_CarriesAcrossPositiveGainSettlements() public {
        (CuratorVault aprVault, AprAllowanceVenue venue) = _newAprCdtVault(1_000e18);
        _allocateCdt(aprVault, 1_000e18);
        vm.prank(CURATOR);
        aprVault.declareProtocolRate(1e17);
        skip(365 days);

        _accrueCdt(venue, 40e18);
        aprVault.settleProtocolPayment();
        assertEq(registry.accruedAprAllowance(address(aprVault)), 60e18, "first unused slice carries");

        _accrueCdt(venue, 30e18);
        aprVault.settleProtocolPayment();
        assertEq(registry.accruedAprAllowance(address(aprVault)), 30e18, "second unused slice carries");

        _accrueCdt(venue, 50e18);
        assertEq(vaultLens.pendingProtocolPayment(address(aprVault)), 30e18, "lens sees remaining cap");
        aprVault.settleProtocolPayment();
        assertEq(registry.accruedAprAllowance(address(aprVault)), 0, "allowance consumed exactly");
        assertEq(registry.totalPayments(address(aprVault)), 100e18, "only accrued allowance paid");
        assertEq(aprVault.totalAssets(), 1_020e18, "unbilled gain remains for depositors");
    }

    function test_AprAllowance_PartialLiquidityConsumesOnceAndCarriesArrears() public {
        (CuratorVault aprVault, AprAllowanceVenue venue) = _newAprCdtVault(50e18);
        _allocateCdt(aprVault, 100e18); // 50 venue + 50 idle
        vm.prank(CURATOR);
        aprVault.declareProtocolRate(1e18);
        skip(365 days);
        _accrueCdt(venue, 100e18);
        venue.setBricked(true);

        assertEq(aprVault.settleProtocolPayment(), 50e18, "only idle slice paid");
        assertEq(registry.accruedAprAllowance(address(aprVault)), 0, "full recognized leg consumed");
        assertEq(aprVault.owedProtocol(), 50e18, "unpaid half becomes arrears");
        assertEq(vaultLens.pendingProtocolPayment(address(aprVault)), 50e18, "lens reports arrears only");

        venue.setBricked(false);
        assertEq(aprVault.settleProtocolPayment(), 50e18, "arrears paid when liquidity returns");
        assertEq(aprVault.owedProtocol(), 0, "arrears cleared");
        assertEq(registry.accruedAprAllowance(address(aprVault)), 0, "arrears not double-consumed");
        assertEq(registry.totalPayments(address(aprVault)), 100e18, "recognized leg paid exactly once");
    }

    function test_AprAllowance_CapLimitsPaymentBelowGain() public {
        (CuratorVault aprVault, AprAllowanceVenue venue) = _newAprCdtVault(1_000e18);
        _allocateCdt(aprVault, 1_000e18);
        vm.prank(CURATOR);
        aprVault.declareProtocolRate(1e16); // 1% APR => 10 on 1,000 for one year
        skip(365 days);
        _accrueCdt(venue, 100e18);

        assertEq(vaultLens.pendingProtocolPayment(address(aprVault)), 10e18, "lens applies allowance cap");
        assertEq(aprVault.settleProtocolPayment(), 10e18, "execution applies allowance cap");
        assertEq(registry.totalPayments(address(aprVault)), 10e18, "negative control pins min");
        assertEq(aprVault.totalAssets(), 1_090e18, "remaining gain backs shares");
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
        uint256 epochBefore = revdist.epochRevenueAccumulation(USDC_ASSET);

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
        // POST-FIX: revenue is keyed under the served-asset denom (USDC), NOT
        // the old undeliverable canonical CDT key.
        assertEq(
            revdist.epochRevenueAccumulation(USDC_ASSET),
            epochBefore + slashed,
            "RevDist epoch accumulator credited under USDC"
        );
        assertEq(
            revdist.perAssetRevenueAttribution(USDC_ASSET), slashed, "RevDist attribution ledger credited under USDC"
        );
        // The canonical CDT key stays empty — the stranding key is dead.
        assertEq(revdist.epochRevenueAccumulation(CDT_ASSET), 0, "nothing keyed under the dead CDT key");
        assertEq(revdist.perAssetRevenueAttribution(CDT_ASSET), 0, "no CDT-key attribution");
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
        CuratorAllocator orphanAllocator =
            new CuratorAllocator(orphan, address(cdt), address(usdc));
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

        vm.startPrank(OWNER);
        orphan.initialize(
            address(revdist),
            address(curatorFactory),
            address(redemptionEngine),
            address(orphanAllocator)
        );
        // Denom set so the slash REACHES recordRevenue — otherwise (unset denom)
        // the slash would skip attribution and succeed, and this test's whole
        // point (the allowlist gate reverting the slash) would be moot.
        orphan.setServedAssetDenom(USDC_ASSET);
        vm.stopPrank();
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

    /// @notice FULL LIFECYCLE (replaces the old
    ///         `test_Seam2_SlashedRevenue_FounderSkimDelivers_RestParksUnderCdtKey`,
    ///         which PINNED the bug: slash revenue hard-keyed under
    ///         `bytes32("CDT")` — an UNDELIVERABLE key (CDT can never be its own
    ///         collateral) — so ~all of every slash parked PERMANENTLY in the
    ///         distributor's held* ledgers, recoverable by nothing).
    ///
    /// The fix keys slash revenue under the configured served-asset denom
    /// (`USDC` == the Transmuter's `paired_asset_denom`). This test proves the
    /// whole self-healing story end to end:
    ///   (a) slash records under USDC, NOT CDT;
    ///   (b) distribute(USDC) delivers the founder skim and PARKS the tranche +
    ///       disco legs — honest current state, since USDC is not YET onboarded
    ///       as collateral in the WETH-only genesis (the known caveat);
    ///   (c) once USDC is onboarded (+ tranche/disco claimants exist), the
    ///       permissionless flushHeld(USDC) DELIVERS the parked CDT — unlike the
    ///       old CDT key, which no flush could ever drain.
    function test_Seam2_SlashedRevenue_KeyedUnderServedDenom_SelfHealsViaFlush() public {
        _listAndBond(1_000e18);
        vm.prank(address(redemptionEngine));
        uint256 slashed = registry.slash(address(vault), 500e18);

        // ---- (a) recorded under USDC, NOT the dead CDT key ----
        assertEq(revdist.epochRevenueAccumulation(USDC_ASSET), slashed, "slash keyed under the served denom (USDC)");
        assertEq(revdist.epochRevenueAccumulation(CDT_ASSET), 0, "nothing keyed under the dead CDT key");

        // No borrow was opened, so the whole epoch is exactly the slash —
        // fully deterministic amounts.
        uint256 founderPortion = (slashed * MembraneConstants.FOUNDER_REVENUE_RATIO) / 1e18;
        uint256 net = slashed - founderPortion;
        uint256 discoPortion = (net * DISCO_RATIO) / 1e18;
        uint256 juniorPortion = (net * JUNIOR_RATIO) / 1e18;
        uint256 seniorPortion = net - discoPortion - juniorPortion;

        // ---- (b) distribute(USDC): founder delivers, the rest PARKS ----
        uint256 founderBefore = cdt.balanceOf(address(founderRevenue));
        skip(DISPERSAL_WINDOW + 1);
        revdist.distribute(USDC_ASSET);

        assertEq(cdt.balanceOf(address(founderRevenue)), founderBefore + founderPortion, "founder skim delivered");
        // USDC is not yet a collateral denom / has no claimants -> everything
        // past the founder skim parks under the USDC key (honest current state).
        assertEq(revdist.heldTransmuterJuniorFor(USDC_ASSET), juniorPortion, "junior parked: USDC not yet onboarded");
        assertEq(revdist.heldTransmuterSeniorFor(USDC_ASSET), seniorPortion, "senior parked: USDC not yet onboarded");
        assertEq(revdist.heldDiscoFor(USDC_ASSET), discoPortion, "disco parked: no USDC claimants yet");
        assertEq(
            cdt.balanceOf(address(revdist)),
            juniorPortion + seniorPortion + discoPortion,
            "the non-founder slice is held (recoverable), not stranded"
        );

        // ---- (c) onboard USDC + claimants, then flushHeld DELIVERS ----
        // Onboard USDC as real collateral (mirrors RealRevenuePathWiring's GHOST
        // onboarding). This opens the real `_requireValidCollateralAsset` gate.
        oracle.setPrice(USDC_ASSET, 1e18);
        Collateral.AssetParams memory ap;
        ap.denom = USDC_ASSET;
        ap.temp_ltv = 5e17;
        ap.max_threshold_to_delay = 5e16;
        ap.oracle_source = address(oracle);
        ap.enabled = true;
        ap.onboarding_window_end = 0; // instantly valid
        vm.prank(OWNER);
        collateral.addAssetAtInstantiate(ap);
        assertTrue(collateral.isValidCollateral(USDC_ASSET), "USDC is now real collateral");

        // Live USDC tranches + a USDC disco claimant so all three sinks accept.
        _seedTranche(BOB, USDC_ASSET, /*junior=*/ true, 10_000e18);
        _seedTranche(BOB, USDC_ASSET, /*junior=*/ false, 10_000e18);
        _seedDisco(BOB, USDC_ASSET, 25_000e18);

        uint256 jStakedBefore = _trancheStaked(USDC_ASSET, true);
        uint256 sStakedBefore = _trancheStaked(USDC_ASSET, false);
        uint256 discoPoolBefore = disco.revenuePoolOf(USDC_ASSET);
        uint256 tmCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 discoCdtBefore = cdt.balanceOf(address(disco));

        // The permissionless crank now DELIVERS the whole parked epoch.
        vm.prank(BOB);
        uint256 flushed = revdist.flushHeld(USDC_ASSET);

        assertEq(flushed, juniorPortion + seniorPortion + discoPortion, "flushHeld delivered the entire parked slice");
        // held* back to zero — nothing strands.
        assertEq(revdist.heldTransmuterJuniorFor(USDC_ASSET), 0, "junior held drained");
        assertEq(revdist.heldTransmuterSeniorFor(USDC_ASSET), 0, "senior held drained");
        assertEq(revdist.heldDiscoFor(USDC_ASSET), 0, "disco held drained");
        // STATE deltas on the real sinks: the parked CDT actually landed.
        assertEq(_trancheStaked(USDC_ASSET, true), jStakedBefore + juniorPortion, "junior tranche total_staked credited");
        assertEq(_trancheStaked(USDC_ASSET, false), sStakedBefore + seniorPortion, "senior tranche total_staked credited");
        assertEq(disco.revenuePoolOf(USDC_ASSET), discoPoolBefore + discoPortion, "disco revenuePool credited");
        // BALANCE deltas mirror the state deltas.
        assertEq(cdt.balanceOf(address(transmuter)), tmCdtBefore + juniorPortion + seniorPortion, "CDT crossed into the Transmuter");
        assertEq(cdt.balanceOf(address(disco)), discoCdtBefore + discoPortion, "CDT crossed into the LtvDisco");
        assertEq(cdt.balanceOf(address(revdist)), 0, "nothing left stranded in the RevenueDistributor");
    }
}
