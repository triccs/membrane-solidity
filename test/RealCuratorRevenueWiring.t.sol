// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {VaultLens} from "../contracts/lens/VaultLens.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {
    AllowAllCuratorVaultAdmission,
    AllowAllDeploymentVaultProvenance,
    deployCuratorVaultFactory
} from "./mocks/MockDeploymentVaultProvenance.sol";

contract AprAllowanceVenue is ERC20 {
    IERC20 public immutable underlying;
    bool public bricked;

    constructor(IERC20 underlying_) ERC20("APR venue", "aprV") {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function setBricked(bool value) external {
        bricked = value;
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return totalSupply() == 0 ? shares : shares * totalAssets() / totalSupply();
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        return totalSupply() == 0 || totalAssets() == 0 ? assets : assets * totalSupply() / totalAssets();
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

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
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
        curatorFactory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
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
            address(revdist),
            address(new AllowAllCuratorVaultAdmission()),
            address(redemptionEngine),
            address(allocator)
        );
        registry.setTransmuter(address(transmuter));
        revdist.setRevenueSource(address(registry), true); // :790
        // Mirror DeployFullSystem._wireCurator: attribute slash revenue under the
        // served-asset denom (USDC == Transmuter.paired_asset_denom), NOT "CDT".
        registry.setServedAssetDenom(USDC_ASSET);
        transmuter.setCuratorRegistry(address(registry)); // :793
        vm.stopPrank();

        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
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

    function _newAprCdtVault(uint256 cap) internal returns (CuratorVault aprVault, AprAllowanceVenue venue) {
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
        aprVault = CuratorVault(payable(curatorFactory.createCuratorVault(p, bytes32(uint256(0xA11)))));
        venue = new AprAllowanceVenue(IERC20(address(cdt)));
        vm.startPrank(OWNER);
        aprVault.setCurator(CURATOR);
        vm.stopPrank();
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
        registry.list(address(aprVault));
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

    function test_WalletCdtCannotRedeemThroughRealEngine() public {
        _listAndBond(1000e18);
        vm.prank(OWNER);
        usdc.mint(ALICE, 1000e18);
        vm.startPrank(ALICE);
        usdc.approve(address(allocator), 1000e18);
        allocator.allocate(address(vault), 1000e18);
        vm.stopPrank();
        registry.pokeRank(address(vault));

        uint256 transmuterCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 bufferBefore = vault.cdtBufferLedger();
        vm.prank(OWNER);
        cdt.mint(ALICE, 100e18);
        vm.startPrank(ALICE);
        cdt.approve(address(redemptionEngine), 100e18);
        vm.expectRevert(RedemptionEngine.NotTransmuter.selector);
        redemptionEngine.redeem(100e18, 100e18, 8);
        vm.stopPrank();

        assertEq(vault.cdtBufferLedger(), bufferBefore, "wallet CDT cannot reach the vault");
        assertEq(cdt.balanceOf(address(transmuter)), transmuterCdtBefore, "no CDT routed as phi");
    }

    // =================================================================
    // Carry-spine: declareProtocolRate un-bricks the dormant protocol leg
    //   against the REAL CuratorRegistry (docs/CARRY-SPINE-DESIGN.md §3).
    //   The registry's declareRate requires msg.sender == vault, so a plain
    //   CuratorVault had no way to set its rate before this wrapper existed.
    // =================================================================

    function test_DeclareProtocolRate_SetsRegistryRateAnd7dGateBites() public {
        _listAndBond(1000e18);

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
        _listAndBond(1000e18);
        // ALICE is neither curator nor owner.
        vm.prank(ALICE);
        vm.expectRevert(CuratorVault.NotCurator.selector);
        vault.declareProtocolRate(1e17);
    }

    function test_AprAllowance_ZeroGainSettlementPreservesElapsedHorizon() public {
        _listAndBond(1000e18);

        vm.prank(OWNER);
        usdc.mint(ALICE, 1000e18);
        vm.startPrank(ALICE);
        usdc.approve(address(allocator), 1000e18);
        allocator.allocate(address(vault), 1000e18);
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

    struct NonCdtPaymentBefore {
        uint256 vaultPaired;
        uint256 vaultCdt;
        uint256 tmPaired;
        uint256 tmCdt;
        uint256 rdPaired;
        uint256 rdCdt;
        uint256 idle;
        uint256 assets;
        uint256 pot;
        uint256 payments;
        uint256 epochRevenue;
        uint256 attributedRevenue;
    }

    /// @notice A real non-CDT curator settlement uses the public swap, then
    ///         transfers and records only the CDT actually received after its fee.
    function test_AprAllowance_NonCdtPositiveGainPaysNetFlatFeeToRealRevenueDistributor() public {
        _seedTranche(BOB, WETH, true, 100e18);
        _listAndBond(1000e18);
        AprAllowanceVenue venue = new AprAllowanceVenue(IERC20(address(usdc)));
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 900e18);
        skip(1 days);
        vault.acceptCap(address(venue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        vm.prank(CURATOR);
        vault.setSupplyQueue(queue);

        vm.prank(OWNER);
        usdc.mint(ALICE, 1000e18);
        vm.startPrank(ALICE);
        usdc.approve(address(allocator), 1000e18);
        allocator.allocate(address(vault), 1000e18);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.declareProtocolRate(1e16);
        skip(365 days);
        vm.prank(OWNER);
        usdc.mint(address(this), 100e18);
        usdc.approve(address(venue), 100e18);
        venue.accrueYield(100e18);

        // 1,000 tracked AUM * 1% * one year = 10 native payment tokens.
        // The paired fixture has 18 decimals, so canonical net equals native net.
        uint256 payment = 10e18;
        uint256 expectedFee = payment / 2000;
        uint256 expectedCdt = payment - expectedFee;
        assertEq(vault.asset(), address(usdc));
        assertFalse(transmuter.swapAllowlist(address(vault)), "vault pays the public fee");
        assertEq(registry.aprAllowance(address(vault)), payment, "independent APR obligation");
        assertEq(vault.totalAssets() - vault.lastSettledAssets(), 100e18, "real venue gain");
        assertEq(vaultLens.pendingProtocolPayment(address(vault)), payment);
        assertEq(vault.owedProtocol(), 0);
        NonCdtPaymentBefore memory b = NonCdtPaymentBefore({
            vaultPaired: usdc.balanceOf(address(vault)), vaultCdt: cdt.balanceOf(address(vault)),
            tmPaired: usdc.balanceOf(address(transmuter)), tmCdt: cdt.balanceOf(address(transmuter)),
            rdPaired: usdc.balanceOf(address(revdist)), rdCdt: cdt.balanceOf(address(revdist)),
            idle: vault.idleLedger(), assets: vault.totalAssets(), pot: transmuter.pendingPairedRevenue(),
            payments: registry.totalPayments(address(vault)),
            epochRevenue: revdist.epochRevenueAccumulation(USDC_ASSET),
            attributedRevenue: revdist.perAssetRevenueAttribution(USDC_ASSET)
        });
        assertGe(b.idle, payment, "existing idle liquidity covers settlement");
        vm.prank(ALICE);
        uint256 paid = vault.settleProtocolPayment();

        assertEq(paid, expectedCdt, "settlement returns actual net CDT");
        assertEq(b.vaultPaired - usdc.balanceOf(address(vault)), payment, "actual native vault payment");
        assertEq(cdt.balanceOf(address(vault)), b.vaultCdt, "converted CDT was fully forwarded");
        assertEq(usdc.balanceOf(address(transmuter)) - b.tmPaired, payment, "TM received net plus retained fee");
        assertEq(b.tmCdt - cdt.balanceOf(address(transmuter)), expectedCdt, "actual CDT swap output");
        assertEq(cdt.balanceOf(address(revdist)) - b.rdCdt, expectedCdt, "real RevDist received net CDT");
        assertEq(usdc.balanceOf(address(revdist)), b.rdPaired, "send_swap_fee false retains paired fee");
        assertEq(transmuter.pendingPairedRevenue() - b.pot, expectedFee, "native five-basis-point fee");
        assertEq(transmuter.undistributedFees(), 0, "no CDT fee accrued");
        assertEq(registry.totalPayments(address(vault)) - b.payments, expectedCdt, "registry records net CDT");
        assertEq(revdist.epochRevenueAccumulation(USDC_ASSET) - b.epochRevenue, expectedCdt);
        assertEq(revdist.perAssetRevenueAttribution(USDC_ASSET) - b.attributedRevenue, expectedCdt);
        assertEq(registry.aprAllowance(address(vault)), 0, "full native obligation consumed");
        assertEq(registry.accruedAprAllowance(address(vault)), 0, "no unused allowance remains");
        assertEq(vault.owedProtocol(), 0, "conversion fee is not unpaid native principal");
        assertEq(vault.idleLedger(), b.idle - payment, "idle obligation ledger consumed actual native pull");
        assertEq(vault.totalAssets(), b.assets - payment, "only protocol leg leaves shareholder backing");
        assertEq(vault.lastSettledAssets(), vault.totalAssets(), "positive gain baseline rebased");
        assertEq(registry.trackedAum(address(vault)), 1000e18, "protocol payment does not debit deposit principal");
        assertEq(vault.depositPrincipal(ALICE), 1000e18);
        assertEq(usdc.allowance(address(vault), address(transmuter)), 0, "temporary swap approval cleared");
    }

    function test_AprAllowance_UnboundedAprCapsAtGainAndCarriesUnused() public {
        (CuratorVault aprVault, AprAllowanceVenue venue) = _newAprCdtVault(1000e18);
        _allocateCdt(aprVault, 1000e18);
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
        (CuratorVault aprVault, AprAllowanceVenue venue) = _newAprCdtVault(1000e18);
        _allocateCdt(aprVault, 1000e18);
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
        assertEq(aprVault.totalAssets(), 1020e18, "unbilled gain remains for depositors");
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
        (CuratorVault aprVault, AprAllowanceVenue venue) = _newAprCdtVault(1000e18);
        _allocateCdt(aprVault, 1000e18);
        vm.prank(CURATOR);
        aprVault.declareProtocolRate(1e16); // 1% APR => 10 on 1,000 for one year
        skip(365 days);
        _accrueCdt(venue, 100e18);

        assertEq(vaultLens.pendingProtocolPayment(address(aprVault)), 10e18, "lens applies allowance cap");
        assertEq(aprVault.settleProtocolPayment(), 10e18, "execution applies allowance cap");
        assertEq(registry.totalPayments(address(aprVault)), 10e18, "negative control pins min");
        assertEq(aprVault.totalAssets(), 1090e18, "remaining gain backs shares");
    }
}
