// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "../contracts/vaults/CuratorIncentiveFacet.sol";
import {CuratorIncentiveStorage} from "../contracts/vaults/CuratorIncentiveStorage.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract IncentiveCdpSource {
    address public immutable liquidationEngine = address(this);
    address public immutable curatorAllocator;

    constructor(address curatorAllocator_) {
        curatorAllocator = curatorAllocator_;
    }

    function bindCuratorAllocation(uint256, address, address, address) external {}

    function syncCuratorPrincipal(uint256, address, address) external {}
}

contract FacetRegistryStub {
    uint256 internal owedPhiValue;
    address internal points;

    function pointsSystem() external view returns (address) {
        return points;
    }

    function owedPhi(address) external view returns (uint256) {
        return owedPhiValue;
    }

    function setOwedPhi(uint256 amount) external {
        owedPhiValue = amount;
    }

    function setPointsSystem(address points_) external {
        points = points_;
    }
}

contract FacetPointsRecorder {
    uint256 public lastDollarValue;

    function awardCuratorFee(address, uint256 dollarValue, uint256, uint256) external {
        lastDollarValue = dollarValue;
    }

    function sacrificeRatioWad(address, PointsSystem.Class) external pure returns (uint256) {
        return 0;
    }
}

contract FacetDelegateHarness {
    address private immutable implementation;
    uint8 private _reportedDecimals = 18;

    constructor(address implementation_) {
        implementation = implementation_;
    }

    function asset() external view returns (address) {
        return address(this);
    }

    function decimals() external view returns (uint8) {
        return _reportedDecimals;
    }

    function setReportedDecimals(uint8 decimals_) external {
        _reportedDecimals = decimals_;
    }

    function setLatchedDecimals(uint8 decimals_) external {
        CuratorIncentiveStorage.layout().pairedDecimals = decimals_;
    }

    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }

    function convertToAssets(uint256 shares) external pure returns (uint256) {
        return shares;
    }

    fallback() external payable {
        address target = implementation;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), target, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

contract CuratorFeeLotBoundedUnitTest is Test {
    function _feeFacet(uint256 feeWad)
        internal
        returns (CuratorIncentiveFacet facet, FacetRegistryStub registry)
    {
        CuratorIncentiveFacet implementation = new CuratorIncentiveFacet();
        facet = CuratorIncentiveFacet(address(new FacetDelegateHarness(address(implementation))));
        registry = new FacetRegistryStub();
        facet.initialize(address(new AllowAllDeploymentVaultProvenance()));
        address beneficiary = address(0xB000);
        vm.prank(beneficiary);
        facet.setCurator(beneficiary);
        facet.declareCuratorFee(feeWad);
        skip(7 days);
        facet.applyCuratorFee();
    }

    function test_PerformanceFeeCarriesSubNativeRemainderAcrossSettlements() public {
        (CuratorIncentiveFacet facet, FacetRegistryStub registry) = _feeFacet(6e17);

        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 0);
        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 1);
        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 0);
        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 1);
    }

    function test_PointsWeightUsesLatchedDecimalsAfterMetadataMutation() public {
        CuratorIncentiveFacet implementation = new CuratorIncentiveFacet();
        FacetDelegateHarness harness = new FacetDelegateHarness(address(implementation));
        CuratorIncentiveFacet facet = CuratorIncentiveFacet(address(harness));
        FacetRegistryStub registry = new FacetRegistryStub();
        FacetPointsRecorder points = new FacetPointsRecorder();
        registry.setPointsSystem(address(points));
        facet.initialize(address(new AllowAllDeploymentVaultProvenance()));
        harness.setLatchedDecimals(6);

        address beneficiary = address(0xB000);
        vm.prank(beneficiary);
        facet.setCurator(beneficiary);
        facet.declareCuratorFee(1e18);
        skip(7 days);
        facet.applyCuratorFee();

        // Simulate mutable ERC-20 metadata after the vault latched 6 decimals.
        // Settlement must retain the original 1e6 native == 1e18 canonical weight.
        harness.setReportedDecimals(77);
        assertEq(facet.recognizeGainFees(1e6, 0, 1e6, address(registry)), 1e6);
        assertEq(points.lastDollarValue(), 1e18);
    }

    function test_OwedPhiPreservesExistingFractionAndIgnoresSuppressedGain() public {
        (CuratorIncentiveFacet facet, FacetRegistryStub registry) = _feeFacet(6e17);

        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 0, "pre-phi gain leaves 0.6 remainder");
        registry.setOwedPhi(1);
        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 0, "phi suppresses the next gain");

        registry.setOwedPhi(0);
        assertEq(
            facet.recognizeGainFees(1, 0, 1, address(registry)),
            1,
            "pre-phi remainder combines with first prospective gain"
        );
        assertEq(
            facet.recognizeGainFees(1, 0, 1, address(registry)),
            0,
            "suppressed gain contributed no fractional remainder"
        );
        assertEq(
            facet.recognizeGainFees(1, 0, 1, address(registry)),
            1,
            "later prospective gain continues ordinary remainder accounting"
        );
    }

    function test_ProtocolFirstCapDoesNotCarrySuppressedCuratorFee() public {
        (CuratorIncentiveFacet facet, FacetRegistryStub registry) = _feeFacet(6e17);

        assertEq(facet.recognizeGainFees(1, 1, 1, address(registry)), 0);
        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 0);
    }

    function test_ProtocolFirstCapPreservesPreviouslyEarnedFraction() public {
        (CuratorIncentiveFacet facet, FacetRegistryStub registry) = _feeFacet(6e17);

        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 0);
        assertEq(facet.recognizeGainFees(1, 1, 1, address(registry)), 0);
        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 1);
    }

    function test_LossCancelsFractionalFeeBeforeOlderWholeFeeLots() public {
        (CuratorIncentiveFacet facet, FacetRegistryStub registry) = _feeFacet(6e17);

        assertEq(facet.recognizeGainFees(10, 0, 10, address(registry)), 6);
        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 0);
        (uint256 cancelled, bool complete) = facet.cancelUnfundedFees(1);
        assertEq(cancelled, 1, "full native loss cancels an older whole fee atom");
        assertTrue(complete);
        assertEq(facet.fundFees(type(uint256).max), 5, "fraction clears before full native cancellation");
        assertEq(facet.recognizeGainFees(1, 0, 1, address(registry)), 0, "pre-loss fraction survived");
    }

    function test_BoundedCancellationPersistsRemainingIncidentAcrossRetries() public {
        CuratorIncentiveFacet implementation = new CuratorIncentiveFacet();
        CuratorIncentiveFacet facet = CuratorIncentiveFacet(address(new FacetDelegateHarness(address(implementation))));
        FacetRegistryStub registry = new FacetRegistryStub();
        facet.initialize(address(new AllowAllDeploymentVaultProvenance()));

        address firstBeneficiary = address(uint160(0xB000));
        vm.prank(firstBeneficiary);
        facet.setCurator(firstBeneficiary);
        facet.declareCuratorFee(1e18);
        skip(7 days);
        facet.applyCuratorFee();

        for (uint256 i; i < 9; ++i) {
            address beneficiary = address(uint160(0xB000 + i));
            if (i != 0) {
                vm.prank(beneficiary);
                facet.setCurator(beneficiary);
            }
            facet.recognizeGainFees(10e18, 0, 10e18, address(registry));
        }

        (uint256 first, bool firstComplete) = facet.cancelUnfundedFees(50e18);
        assertEq(first, 40e18, "first call is capped at four newest lots");
        assertFalse(firstComplete);

        (uint256 second, bool secondComplete) = facet.cancelUnfundedFees(50e18);
        assertEq(second, 10e18, "retry consumes only the persisted incident remainder");
        assertTrue(secondComplete);
        assertEq(facet.fundFees(type(uint256).max), 40e18, "retry cannot over-cancel the other four lots");
    }
}

/// @dev The only test double in this harness: an ERC-4626-shaped venue whose
///      yield, realized loss, and immediately withdrawable amount are directly
///      controllable. Every protocol organ on either side of it is real.
contract IncentiveTestVenue is ERC20 {
    IERC20 public immutable underlying;
    uint256 public withdrawLimit = type(uint256).max;
    bool public viewsRevert;
    bool public balanceViewReverts;
    bool public skipMint;
    bool public redeemReverts;

    constructor(IERC20 underlying_) ERC20("Incentive venue", "ivCDT") {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function balanceOf(address account) public view override returns (uint256) {
        if (balanceViewReverts) revert("venue balance unavailable");
        return super.balanceOf(account);
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        if (viewsRevert) revert("venue view unavailable");
        uint256 supply = totalSupply();
        return supply == 0 ? shares : shares * totalAssets() / supply;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        if (viewsRevert) revert("venue view unavailable");
        uint256 supply = totalSupply();
        uint256 assetsBefore = totalAssets();
        return supply == 0 || assetsBefore == 0 ? assets : assets * supply / assetsBefore;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        uint256 claim = convertToAssets(balanceOf(owner));
        uint256 held = totalAssets();
        uint256 liquid = claim < held ? claim : held;
        return liquid < withdrawLimit ? liquid : withdrawLimit;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        if (!skipMint) _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        uint256 supply = totalSupply();
        uint256 assetsBefore = totalAssets();
        shares = supply == 0 ? assets : (assets * supply + assetsBefore - 1) / assetsBefore;
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        if (redeemReverts) revert("venue redeem unavailable");
        assets = convertToAssets(shares);
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    function accrueYield(uint256 amount) external {
        underlying.transferFrom(msg.sender, address(this), amount);
    }

    function markLoss(uint256 amount) external {
        underlying.transfer(msg.sender, amount);
    }

    function setWithdrawLimit(uint256 amount) external {
        withdrawLimit = amount;
    }

    function setViewsRevert(bool value) external {
        viewsRevert = value;
    }

    function setBalanceViewReverts(bool value) external {
        balanceViewReverts = value;
    }

    function setSkipMint(bool value) external {
        skipMint = value;
    }

    function setRedeemReverts(bool value) external {
        redeemReverts = value;
    }
}

/// @notice End-to-end harness for the seven retained curator incentives.
///         The factory, vault, allocator, registry, revenue accounting,
///         PointsSystem, CDT, and MBRN are production contracts. Deposits use
///         CuratorAllocator, preserving the real principal/AUM path.
abstract contract CuratorVaultIncentivesFixture is Test {
    MembraneToken internal cdt;
    MembraneToken internal mbrn;
    CuratorVaultFactory internal factory;
    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    RevenueDistributor internal revenue;
    PointsSystem internal points;
    CuratorVault internal vault;
    IncentiveTestVenue internal venue;

    address internal constant GOVERNANCE = address(0xBEEF);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant AFFILIATE = address(0xAFF1);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BONDER = address(0xB0D);
    bytes32 internal constant CDT_DENOM = bytes32("CDT");

    function setUp() public {
        vm.warp(180 days);
        cdt = new MembraneToken("Credit", "CDT", address(this));
        mbrn = new MembraneToken("Membrane", "MBRN", address(this));
        cdt.grantRole(cdt.MINTER_ROLE(), address(this));

        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        registry = new CuratorRegistry(address(this), GOVERNANCE, IERC20(address(cdt)));
        allocator = new CuratorAllocator(registry, address(cdt), address(cdt));
        revenue = new RevenueDistributor(
            address(this),
            GOVERNANCE,
            IERC20(address(cdt)),
            RevenueDistributor.RevenueSplit(0, 0, 0, 1e18),
            address(0),
            0
        );

        registry.initialize(address(revenue), address(factory), address(0xE11), address(allocator));
        registry.setTransmuter(address(0xD12A));
        registry.setServedAssetDenom(CDT_DENOM);
        revenue.setRevenueSource(address(registry), true);

        IncentiveCdpSource cdpSource = new IncentiveCdpSource(address(allocator));
        allocator.setCdp(address(cdpSource));

        CuratorVault.CoreParams memory params = CuratorVault.CoreParams({
            owner: address(this),
            asset: address(cdt),
            name: "Curator incentive vault",
            symbol: "ciCDT",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(0xD12A),
            revenueDistributor: address(revenue),
            timelock: 1 days,
            bufferTargetWad: 0
        });
        vault = CuratorVault(payable(factory.createCuratorVault(params, bytes32("incentives"))));
        vault.setCdpContract(address(cdpSource));
        vault.setCurator(CURATOR);
        vm.prank(CURATOR);
        vault.acceptCurator();
        vault.renounceOwnership();

        points = new PointsSystem(IERC20(address(mbrn)));
        points.initialize(address(0xC0D), address(0xD15C0), address(0x7A0), address(0x701), address(registry));
        mbrn.grantRole(mbrn.MINTER_ROLE(), address(points));
        registry.setPointsSystem(address(points));

        registry.list(address(vault));
        assertTrue(registry.incentivesEnabled(address(vault)), "canonical listing activates incentives permissionlessly");
        venue = new IncentiveTestVenue(IERC20(address(cdt)));
        vm.prank(CURATOR);
        vault.submitCap(address(venue), type(uint192).max);
        skip(1 days);
        vault.acceptCap(address(venue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        vm.prank(CURATOR);
        vault.setSupplyQueue(queue);
    }

    function _allocate(address user, uint256 amount) internal returns (uint256 shares) {
        cdt.mint(user, amount);
        vm.startPrank(user);
        cdt.approve(address(allocator), amount);
        shares = allocator.allocate(1, address(vault), amount);
        vm.stopPrank();
    }

    function _yield(uint256 amount) internal {
        cdt.mint(address(this), amount);
        cdt.approve(address(venue), amount);
        venue.accrueYield(amount);
    }

    function _setCuratorFee(uint256 feeWad) internal {
        vm.prank(CURATOR);
        vault.declareCuratorFee(feeWad);
        skip(7 days);
        vault.applyCuratorFee();
    }

    function _postUnownedBond(uint256 amount) internal {
        cdt.mint(BONDER, amount);
        vm.startPrank(BONDER);
        cdt.approve(address(registry), amount);
        registry.postBond(address(vault), amount);
        vm.stopPrank();
    }

    function _addVenue(uint256 cap) internal returns (IncentiveTestVenue added) {
        added = new IncentiveTestVenue(IERC20(address(cdt)));
        vm.prank(CURATOR);
        vault.submitCap(address(added), cap);
        skip(1 days);
        vault.acceptCap(address(added));
    }

    function _configureTwoVenueSplit() internal returns (IncentiveTestVenue second) {
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 500e18);

        second = _addVenue(500e18);

        address[] memory queue = new address[](2);
        queue[0] = address(venue);
        queue[1] = address(second);
        vm.prank(CURATOR);
        vault.setSupplyQueue(queue);
    }
}

contract CuratorVaultIncentivesIntegrationTest is CuratorVaultIncentivesFixture {
    function test_MaturedProtocolRateNoticeActivatesOnZeroGainSettlementBeforeAllowanceConsumption() public {
        uint256 principal = 1000e18;
        uint256 nextRate = 5e16;
        _allocate(ALICE, principal);

        vm.prank(CURATOR);
        vault.declareProtocolRate(nextRate);
        (uint256 pending, uint64 validAt) = registry.pendingRate(address(vault));
        assertEq(pending, nextRate);
        assertEq(registry.declaredRate(address(vault)), 0, "notice retains the old active rate");

        vm.warp(uint256(validAt) + 1 days);
        uint256 expectedAllowance = nextRate * principal * 1 days / (1e18 * 365 days);
        assertEq(vault.totalAssets(), vault.lastSettledAssets(), "fixture has no newly realized gain");
        assertEq(vault.settleProtocolPayment(), 0, "zero gain consumes no allowance");

        assertEq(registry.declaredRate(address(vault)), nextRate, "settlement materializes the matured notice");
        (pending, validAt) = registry.pendingRate(address(vault));
        assertEq(pending, 0);
        assertEq(validAt, 0);
        assertEq(
            registry.accruedAprAllowance(address(vault)),
            expectedAllowance,
            "only post-notice-boundary time accrues at the new rate"
        );
        assertEq(
            registry.aprAllowanceRemainder(address(vault)),
            (nextRate * principal * 1 days) % (1e18 * 365 days),
            "zero-gain settlement preserves the exact unconsumed remainder"
        );
    }

    /// @notice Keeper liveness/exact-once coverage only: CuratorVault settlement
    ///         is permissionless but production intentionally pays no keeper bounty.
    function test_PermissionlessKeeperSettlementFundsProtocolAndCuratorExactlyOnce_NoRewardCoverage()
        public
    {
        address keeperA = address(0x4444);
        address keeperB = address(0x5555);
        uint256 aliceShares = _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.declareProtocolRate(5e16);
        skip(365 days);
        _yield(100e18);

        uint256 revenueBefore = cdt.balanceOf(address(revenue));
        uint256 protocolAccountingBefore = registry.totalPayments(address(vault));
        uint256 curatorBalanceBefore = cdt.balanceOf(CURATOR);
        uint256 keeperABefore = cdt.balanceOf(keeperA);
        vm.prank(keeperA);
        uint256 paid = vault.settleProtocolPayment();

        assertGt(paid, 0, "arbitrary keeper did not deliver the protocol payment");
        assertEq(cdt.balanceOf(address(revenue)) - revenueBefore, paid, "protocol transfer mismatch");
        assertEq(
            registry.totalPayments(address(vault)) - protocolAccountingBefore,
            paid,
            "protocol payment was not recorded once"
        );
        assertGt(vault.feeBufferLedger(), 0, "productive settlement did not fund curator claim");
        assertEq(cdt.balanceOf(keeperA), keeperABefore, "CuratorVault has no keeper bounty");

        uint256 fundedCurator = vault.feeBufferLedger();
        uint256 aliceClaimAfterFirst = vault.previewRedeem(aliceShares);
        uint256 baselineAfterFirst = vault.lastSettledAssets();
        uint256 keeperBBefore = cdt.balanceOf(keeperB);
        vm.prank(keeperB);
        assertEq(vault.settleProtocolPayment(), 0, "no-yield replay must be a no-op");

        assertEq(cdt.balanceOf(address(revenue)) - revenueBefore, paid, "replay duplicated protocol transfer");
        assertEq(
            registry.totalPayments(address(vault)) - protocolAccountingBefore,
            paid,
            "replay duplicated protocol accounting"
        );
        assertEq(vault.feeBufferLedger(), fundedCurator, "replay duplicated curator funding");
        assertEq(vault.previewRedeem(aliceShares), aliceClaimAfterFirst, "replay extracted user principal");
        assertEq(vault.lastSettledAssets(), baselineAfterFirst, "replay moved the settlement checkpoint");
        assertEq(cdt.balanceOf(keeperB), keeperBBefore, "unrelated replay keeper received value");

        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), fundedCurator, "curator claim was not funded");
        assertEq(cdt.balanceOf(CURATOR) - curatorBalanceBefore, fundedCurator, "curator transfer mismatch");
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 0, "curator claim paid twice");
    }

    function test_AffiliateAndSacrifice_ConserveBackingAndBufferBothLegs() public {
        _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 3e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        vm.prank(CURATOR);
        points.setSacrifice(PointsSystem.Class.RiskManager, 5e17);
        vm.prank(AFFILIATE);
        points.setSacrifice(PointsSystem.Class.RiskManager, 1e18);
        _yield(100e18);

        uint256 heldBefore = cdt.balanceOf(address(vault)) + cdt.balanceOf(address(venue));
        vault.settleProtocolPayment();

        // Gross fee 10: curator leg 7 sacrifices half => 3.5 buffered;
        // affiliate leg 3 sacrifices all => 0 buffered. The sacrificed 6.5
        // remains shareholder backing. Funded claims are pull-based.
        assertEq(vault.feeBufferLedger(), 3.5e18, "only unsacrificed fee is buffered");
        assertEq(vault.totalAssets(), 1096.5e18, "sacrificed fees remain backing");
        assertEq(cdt.balanceOf(CURATOR), 0, "settlement never pushes curator compensation");
        assertEq(cdt.balanceOf(AFFILIATE), 0, "settlement never pushes affiliate compensation");
        assertEq(cdt.balanceOf(address(vault)) + cdt.balanceOf(address(venue)), heldBefore, "no value escaped");
        assertEq(
            points.userWeight(points.currentEpoch(), PointsSystem.Class.RiskManager, AFFILIATE),
            0,
            "affiliate cannot bypass zero curator skin"
        );
    }

    function test_CuratorMustAcceptBeforeLossAttributionCanTargetThem() public {
        vm.prank(CURATOR);
        vault.setCurator(ALICE);
        assertEq(vault.curator(), CURATOR, "proposal cannot assign liability");
        vm.prank(BONDER);
        vm.expectRevert();
        vault.acceptCurator();
        vm.prank(ALICE);
        vault.acceptCurator();
        assertEq(vault.curator(), ALICE, "proposed curator accepts explicitly");
    }

    function test_ActiveCuratorCanCancelPendingCuratorProposal() public {
        vm.prank(CURATOR);
        vault.setCurator(ALICE);
        vm.prank(CURATOR);
        vault.setCurator(address(0));
        vm.prank(ALICE);
        vm.expectRevert();
        vault.acceptCurator();
        assertEq(vault.curator(), address(0), "cancelled nominee cannot later seize curator role");
    }

    function test_FullVenueLossBurnsWorthlessSharesWithoutHaircuttingFundedFee() public {
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 900e18);
        uint256 aliceShares = _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        _yield(100e18);
        vault.settleProtocolPayment();
        assertEq(vault.feeBufferLedger(), 10e18);

        venue.markLoss(venue.totalAssets());
        assertEq(vault.previewRedeem(aliceShares), 90e18, "idle backing remains before realization");
        assertEq(aliceShares, vault.totalSupply(), "fixture exits the full real share supply");
        vm.prank(ALICE);
        uint256 paid = allocator.unwind(address(vault), aliceShares);
        assertEq(venue.balanceOf(address(vault)), 0, "worthless venue shares are retired");
        assertEq(vault.pendingCuratorLoss(), 0);
        assertEq(vault.feeBufferLedger(), 10e18, "funded fee survives venue principal loss");
        assertEq(paid, 90e18, "user exit cannot consume the funded curator claim");
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 10e18, "curator pulls funded fee immediately");
    }

    function test_TerminalFixedAssetWithdrawRetiresWorthlessVenueBeforeBurnQuote() public {
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 900e18);
        _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        _yield(100e18);
        vault.settleProtocolPayment();
        venue.markLoss(venue.totalAssets());

        uint256 requested = vault.maxWithdraw(ALICE);
        uint256 before = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vault.withdraw(requested, ALICE, ALICE);

        assertEq(cdt.balanceOf(ALICE) - before, requested, "fixed-asset amount is preserved");
        assertEq(venue.balanceOf(address(vault)), 0, "terminal quote retires worthless venue shares");
        assertEq(vault.feeBufferLedger(), 10e18, "venue loss cannot consume a funded fee");
        assertEq(vault.pendingCuratorLoss(), 0, "terminal loss is processed once");
        assertGt(vault.balanceOf(ALICE), 0, "unwithdrawn user backing remains represented by shares");
    }

    function test_LossPenaltyIsIndependentOfExitFragmentation() public {
        uint256 aliceShares = _allocate(ALICE, 1000e18);
        _postUnownedBond(100e18);
        venue.markLoss(500e18);
        uint256 snap = vm.snapshotState();

        vm.prank(ALICE);
        allocator.unwind(address(vault), aliceShares);
        uint256 singleBond = registry.bondOf(address(vault));
        uint256 singleScore = points.lossScoreWad(CURATOR);

        vm.revertToState(snap);
        uint256 remaining = aliceShares;
        for (uint256 i; i < 100; ++i) {
            uint256 part = i == 99 ? remaining : aliceShares / 100;
            vm.prank(ALICE);
            allocator.unwind(address(vault), part);
            remaining -= part;
        }
        assertEq(registry.bondOf(address(vault)), singleBond, "bond slash is independent of exit slicing");
        assertEq(points.lossScoreWad(CURATOR), singleScore, "points penalty cannot multiply by slicing an exit");
    }
}

contract CuratorVaultIncentivesEdgeRegressionTest is CuratorVaultIncentivesFixture {
    /// @dev First return value only: the dollars served.
    function _served(uint256 want, uint256 cdtIn, address to) internal returns (uint256 served) {
        (served,) = vault.serveRedemption(want, cdtIn, to);
    }

    function test_TwoVenueLossIsIndependentOfRetirementGrouping() public {
        IncentiveTestVenue second = _configureTwoVenueSplit();
        _allocate(ALICE, 1000e18);
        IncentiveTestVenue sink = _addVenue(500e18);
        _postUnownedBond(100e18);
        venue.markLoss(250e18);
        second.markLoss(250e18);
        uint256 snap = vm.snapshotState();

        CuratorVault.Reallocation[] memory together = new CuratorVault.Reallocation[](3);
        together[0] = CuratorVault.Reallocation(address(venue), 0);
        together[1] = CuratorVault.Reallocation(address(second), 0);
        together[2] = CuratorVault.Reallocation(address(sink), 500e18);
        vm.prank(CURATOR);
        vault.reallocate(together);
        assertEq(vault.pendingCuratorLoss(), 500e18, "both venue losses accumulate before processing");
        vault.retryCuratorLoss();
        uint256 groupedBond = registry.bondOf(address(vault));
        uint256 groupedScore = points.lossScoreWad(CURATOR);

        vm.revertToState(snap);
        CuratorVault.Reallocation[] memory first = new CuratorVault.Reallocation[](2);
        first[0] = CuratorVault.Reallocation(address(venue), 0);
        first[1] = CuratorVault.Reallocation(address(sink), 250e18);
        vm.prank(CURATOR);
        vault.reallocate(first);
        vault.retryCuratorLoss();

        CuratorVault.Reallocation[] memory secondMove = new CuratorVault.Reallocation[](2);
        secondMove[0] = CuratorVault.Reallocation(address(second), 0);
        secondMove[1] = CuratorVault.Reallocation(address(sink), 500e18);
        vm.prank(CURATOR);
        vault.reallocate(secondMove);
        vault.retryCuratorLoss();

        assertEq(registry.bondOf(address(vault)), groupedBond, "two venues slash the same bond across calls");
        assertEq(points.lossScoreWad(CURATOR), groupedScore, "two venues report the same cumulative loss ratio");
        assertEq(groupedBond, 50e18, "half of the incident basis slashes half of the original bond");
        assertEq(groupedScore, 5e17, "two quarter-basis losses report one half in total");
    }

    function test_BondTopUpBetweenLossFragmentsJoinsIncidentLiability() public {
        IncentiveTestVenue second = _configureTwoVenueSplit();
        _allocate(ALICE, 1000e18);
        IncentiveTestVenue sink = _addVenue(500e18);
        _postUnownedBond(100e18);
        venue.markLoss(250e18);
        second.markLoss(250e18);

        CuratorVault.Reallocation[] memory first = new CuratorVault.Reallocation[](2);
        first[0] = CuratorVault.Reallocation(address(venue), 0);
        first[1] = CuratorVault.Reallocation(address(sink), 250e18);
        vm.prank(CURATOR);
        vault.reallocate(first);
        vault.retryCuratorLoss();
        assertEq(registry.bondOf(address(vault)), 75e18, "first quarter-basis loss slashes one quarter");
        assertEq(vault.maxDeposit(ALICE), type(uint256).max, "processed loss does not freeze lender deposits");
        assertEq(vault.maxMint(ALICE), type(uint256).max, "processed loss does not freeze lender minting");

        _postUnownedBond(100e18);
        CuratorVault.Reallocation[] memory secondMove = new CuratorVault.Reallocation[](2);
        secondMove[0] = CuratorVault.Reallocation(address(second), 0);
        secondMove[1] = CuratorVault.Reallocation(address(sink), 500e18);
        vm.prank(CURATOR);
        vault.reallocate(secondMove);
        vault.retryCuratorLoss();

        assertEq(registry.bondOf(address(vault)), 100e18, "half-loss incident applies to original bond plus top-up");
        assertEq(points.lossScoreWad(CURATOR), 5e17, "top-up does not alter the measured loss ratio");
    }

    function test_FinalLosslessRetirementClosesProcessedLossIncident() public {
        IncentiveTestVenue second = _configureTwoVenueSplit();
        _allocate(ALICE, 1000e18);
        _postUnownedBond(100e18);
        venue.markLoss(250e18);

        address engine = address(0xE11);
        vm.mockCall(engine, abi.encodeWithSignature("servedAsset()"), abi.encode(address(cdt)));
        cdt.mint(engine, 750e18);
        vm.startPrank(engine);
        cdt.approve(address(vault), type(uint256).max);
        assertEq(_served(250e18, 250e18, BONDER), 250e18);
        vm.stopPrank();
        vault.retryCuratorLoss();

        assertEq(registry.bondOf(address(vault)), 75e18, "processed first loss leaves the incident open");
        assertEq(vault.maxDeposit(ALICE), type(uint256).max, "processed loss keeps deposits available");

        vm.prank(engine);
        assertEq(_served(500e18, 500e18, BONDER), 500e18);

        assertEq(second.balanceOf(address(vault)), 0, "last venue principal retires losslessly");
        assertEq(registry.bondOf(address(vault)), 75e18, "lossless retirement adds no slash");
        assertEq(points.lossScoreWad(CURATOR), 25e16, "lossless retirement adds no loss score");
        assertEq(vault.maxDeposit(ALICE), type(uint256).max, "incident closure reopens deposits");
        assertEq(vault.maxMint(ALICE), type(uint256).max, "incident closure reopens minting");
    }

    function test_CapZeroQueuePruningRejectsUnreadableBalanceView() public {
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 0);
        venue.setBalanceViewReverts(true);

        vm.prank(CURATOR);
        vm.expectRevert(abi.encodeWithSelector(CuratorVault.MissingVenue.selector, address(venue)));
        vault.updateWithdrawQueue(new uint256[](0));
        assertEq(vault.withdrawQueueLength(), 1, "unreadable venue remains reachable");
    }

    function test_CapZeroQueuePruningRejectsLiveSharesAndPrincipal() public {
        _allocate(ALICE, 100e18);
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 0);

        vm.prank(CURATOR);
        vm.expectRevert(abi.encodeWithSelector(CuratorVault.MissingVenue.selector, address(venue)));
        vault.updateWithdrawQueue(new uint256[](0));
        assertEq(venue.balanceOf(address(vault)), 100e18, "failed prune leaves venue shares intact");
        assertEq(vault.withdrawQueueLength(), 1, "live principal cannot be made unreachable");
    }

    function test_TerminalRedemptionRevertsWhenWorthlessVenueCannotRetire() public {
        uint256 aliceShares = _allocate(ALICE, 1000e18);
        venue.markLoss(venue.totalAssets());
        venue.setRedeemReverts(true);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(CuratorIncentiveFacet.UnretiredVenuePosition.selector, address(venue)));
        allocator.unwind(address(vault), aliceShares);

        assertEq(vault.balanceOf(ALICE), aliceShares, "failed terminal exit cannot burn lender shares");
        assertEq(venue.balanceOf(address(vault)), 1000e18, "failed venue redeem cannot orphan its shares");
        assertEq(registry.trackedAum(address(vault)), 1000e18, "allocator principal remains tracked atomically");
        vm.prank(CURATOR);
        vault.renounceCurator();
        assertEq(vault.curator(), address(0), "curator authority can be relinquished while venue remains stuck");
    }

    function test_AcceptedRolesCanRotateOrRenounceWithActiveVenuePrincipal() public {
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 5e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        _allocate(ALICE, 100e18);

        vm.prank(CURATOR);
        vault.setCuratorAffiliate(BONDER, 5e17);
        vm.prank(BONDER);
        vault.acceptCuratorAffiliate();
        assertEq(vault.curatorAffiliate(), BONDER, "affiliate successor activates with live principal");

        vm.prank(CURATOR);
        vault.setCurator(ALICE);
        vm.prank(ALICE);
        vault.acceptCurator();
        assertEq(vault.curator(), ALICE, "curator successor activates with live principal");
        assertEq(vault.curatorAffiliate(), address(0), "curator succession clears future affiliate routing");

        vm.prank(ALICE);
        vault.renounceCurator();
        assertEq(vault.curator(), address(0), "successor can relinquish authority with live principal");
    }
}

contract CuratorVaultIncentivesContinuationTest is CuratorVaultIncentivesFixture {
    function test_HistoricalFeeLotsPayOriginalBeneficiariesAcrossSuccession() public {
        _allocate(ALICE, 1000e18);
        _setCuratorFee(2e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 5e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();

        venue.setWithdrawLimit(0);
        _yield(100e18);
        vault.settleProtocolPayment();
        assertEq(vault.owedCurator(), 20e18, "old fee is recognized while illiquid");

        vm.prank(AFFILIATE);
        vault.renounceCuratorAffiliate();
        vm.prank(CURATOR);
        vault.setCurator(BONDER);
        vm.prank(BONDER);
        vault.acceptCurator();
        assertEq(vault.curator(), BONDER, "succession works with principal and arrears");

        venue.setWithdrawLimit(type(uint256).max);
        vault.settleProtocolPayment();
        assertEq(vault.owedCurator(), 0);
        assertEq(vault.feeBufferLedger(), 20e18, "old lot becomes funded under snapshotted payees");

        venue.setWithdrawLimit(0);
        _yield(100e18);
        vault.settleProtocolPayment();
        venue.setWithdrawLimit(type(uint256).max);
        vault.settleProtocolPayment();
        assertEq(vault.feeBufferLedger(), 40e18, "successor fee is separately funded");

        uint256 settleGasStart = gasleft();
        vault.settleProtocolPayment();
        uint256 maturedSettlementGas = settleGasStart - gasleft();
        assertLt(maturedSettlementGas, 500_000, "matured lots cannot make settlement unbounded");
        assertEq(cdt.balanceOf(CURATOR), 0, "settlement never pushes curator funds");
        assertEq(cdt.balanceOf(AFFILIATE), 0, "settlement never pushes affiliate funds");
        assertEq(cdt.balanceOf(BONDER), 0, "settlement never pushes successor funds");

        uint256 claimGasStart = gasleft();
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 10e18);
        uint256 curatorClaimGas = claimGasStart - gasleft();
        assertLt(curatorClaimGas, 300_000, "beneficiary claim work is bounded");
        vm.prank(AFFILIATE);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 10e18);
        vm.prank(BONDER);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 20e18);
        assertEq(cdt.balanceOf(CURATOR), 10e18, "former curator keeps its earned fee");
        assertEq(cdt.balanceOf(AFFILIATE), 10e18, "former affiliate keeps its earned fee");
        assertEq(cdt.balanceOf(BONDER), 20e18, "successor receives only future fee");
        assertEq(vault.feeBufferLedger(), 0, "all historical claims clear exactly once");
    }

    function test_AffiliateCannotRouteAroundCuratorSkin() public {
        _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 1e18);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        _yield(100e18);
        uint256 epoch = points.currentEpoch();
        vault.settleProtocolPayment();
        assertEq(points.userWeight(epoch, PointsSystem.Class.RiskManager, AFFILIATE), 0);
        assertEq(points.userWeight(epoch, PointsSystem.Class.RiskManager, CURATOR), 0);
    }

    function test_AffiliateMustAcceptBeforeLossCanTargetThem() public {
        uint256 aliceShares = _allocate(ALICE, 1000e18);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(BONDER, 1e18);
        assertEq(vault.curatorAffiliate(), address(0), "proposal does not create liability");
        venue.markLoss(100e18);
        vm.prank(ALICE);
        allocator.unwind(address(vault), aliceShares / 2);
        assertEq(points.lossScoreWad(BONDER), 0, "unaccepted affiliate is not a loss subject");
    }

    function test_CuratorRotationInvalidatesStaleAffiliateProposal() public {
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 1e18);
        vm.prank(CURATOR);
        vault.setCurator(address(this));
        vault.acceptCurator();
        vm.prank(AFFILIATE);
        vm.expectRevert();
        vault.acceptCuratorAffiliate();
        assertEq(vault.curatorAffiliate(), address(0));
    }

    function test_AffiliateCanRevokeFutureFeesWithoutForfeitingBufferedPay() public {
        _allocate(CURATOR, 100e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 5e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        skip(90 days);
        _yield(100e18);
        vault.settleProtocolPayment();

        uint256 remainingVenueAssets = venue.totalAssets();
        address engine = address(0xE11);
        vm.mockCall(engine, abi.encodeWithSignature("servedAsset()"), abi.encode(address(cdt)));
        cdt.mint(engine, remainingVenueAssets);
        vm.startPrank(engine);
        cdt.approve(address(vault), remainingVenueAssets);
        vault.serveRedemption(remainingVenueAssets, remainingVenueAssets, BONDER);
        vm.stopPrank();
        assertEq(venue.balanceOf(address(vault)), 0, "affiliate can exit only after deployed principal retires");

        vm.prank(AFFILIATE);
        vault.renounceCuratorAffiliate();
        assertEq(vault.curatorAffiliate(), address(0), "revocation removes future liability immediately");
        skip(90 days);
        vm.prank(AFFILIATE);
        vault.withdrawBufferedFees(type(uint256).max);
        assertEq(cdt.balanceOf(AFFILIATE), 5e18, "historical buffered pay keeps its accepted beneficiary");
    }

    function test_VenueReturnValueCannotFakeSupplyShares() public {
        _allocate(ALICE, 990e18);
        _postUnownedBond(100e18);
        venue.setSkipMint(true);
        _allocate(BONDER, 10e18);
        assertEq(venue.balanceOf(address(vault)), 990e18, "failed supply minted no additional shares");
        assertEq(vault.pendingCuratorLoss(), 10e18, "measured zero-share supply queues the loss");
        vault.retryCuratorLoss();
        assertEq(registry.bondOf(address(vault)), 99e18, "ten lost from one thousand slashes one percent");
    }

    function test_Skin_IgnoresUnownedPermissionlessBondAndRejectsWashDeposit() public {
        _postUnownedBond(100e18);
        _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        _yield(100e18);
        vault.settleProtocolPayment();
        uint256 epoch = points.currentEpoch();
        assertEq(
            points.userWeight(epoch, PointsSystem.Class.RiskManager, CURATOR),
            0,
            "a third-party bond is not curator-owned skin"
        );

        _allocate(CURATOR, 100e18);
        _yield(100e18);
        vault.settleProtocolPayment();
        assertEq(
            points.userWeight(epoch, PointsSystem.Class.RiskManager, CURATOR), 0, "same-block shares are wash skin"
        );

        skip(90 days);
        _yield(100e18);
        uint256 agedEpoch = points.currentEpoch();
        vault.settleProtocolPayment();
        assertGt(points.userWeight(agedEpoch, PointsSystem.Class.RiskManager, CURATOR), 0, "aged owned shares earn");
    }

    function test_SkinDropsImmediatelyWhenCuratorCapitalExits() public {
        _allocate(ALICE, 900e18);
        uint256 shares = _allocate(CURATOR, 100e18);
        _setCuratorFee(1e17);
        skip(90 days);
        _yield(100e18);
        vault.settleProtocolPayment();
        vm.prank(CURATOR);
        allocator.unwind(address(vault), shares);
        skip(30 days);
        _yield(100e18);
        uint256 epoch = points.currentEpoch();
        vault.settleProtocolPayment();
        assertEq(points.userWeight(epoch, PointsSystem.Class.RiskManager, CURATOR), 0, "exited shares are not skin");
    }

    function test_PointsVestAndClaimExactlyOnce() public {
        _allocate(ALICE, 1000e18);
        _allocate(CURATOR, 200e18);
        _setCuratorFee(1e17);
        skip(90 days);
        _yield(100e18);
        uint256 earnedEpoch = points.currentEpoch();
        vault.settleProtocolPayment();
        assertGt(points.userWeight(earnedEpoch, PointsSystem.Class.RiskManager, CURATOR), 0);

        skip(90 days);
        uint256 beforeClaim = mbrn.balanceOf(CURATOR);
        vm.prank(CURATOR);
        uint256 claimed = points.claim(earnedEpoch, PointsSystem.Class.RiskManager);
        assertEq(mbrn.balanceOf(CURATOR) - beforeClaim, claimed, "real MBRN minted once");
        vm.prank(CURATOR);
        vm.expectRevert(PointsSystem.NothingToClaim.selector);
        points.claim(earnedEpoch, PointsSystem.Class.RiskManager);
    }

    function test_FundedFeeIsImmediatelyPullableAndWithdrawsExactlyOnce() public {
        _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 3e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        _yield(100e18);
        vault.settleProtocolPayment();
        assertEq(vault.feeBufferLedger(), 10e18);
        assertEq(cdt.balanceOf(AFFILIATE), 0, "affiliate fee is buffered with curator fee");

        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 7e18, "curator pulls its funded fee immediately");
        vm.prank(AFFILIATE);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 3e18, "affiliate pulls its funded fee immediately");
        assertEq(cdt.balanceOf(CURATOR), 7e18, "curator receives its net leg");
        assertEq(cdt.balanceOf(AFFILIATE), 3e18, "affiliate receives its leg");
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 0, "fee cannot be withdrawn twice");
        assertEq(vault.feeBufferLedger(), 0);
    }

    function test_OwedPhiSuppressesNewFeesPointsAndRemainderUntilCleared() public {
        _allocate(ALICE, 1000e18);
        _allocate(CURATOR, 200e18);
        _setCuratorFee(6e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 5e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        skip(90 days);

        bytes memory owedPhiCall = abi.encodeWithSignature("owedPhi(address)", address(vault));
        vm.mockCall(address(registry), owedPhiCall, abi.encode(uint256(1)));
        assertEq(registry.owedPhi(address(vault)), 1, "fixture has outstanding phi");
        uint256 suppressedEpoch = points.currentEpoch();

        _yield(10e18);
        vault.settleProtocolPayment();
        _yield(1);
        vault.settleProtocolPayment();

        assertEq(vault.owedCurator(), 0, "phi creates no unfunded fee lot");
        assertEq(vault.feeBufferLedger(), 0, "phi creates no funded fee lot");
        assertEq(
            points.userWeight(suppressedEpoch, PointsSystem.Class.RiskManager, CURATOR),
            0,
            "phi creates no curator points"
        );
        assertEq(
            points.userWeight(suppressedEpoch, PointsSystem.Class.RiskManager, AFFILIATE),
            0,
            "phi creates no affiliate points"
        );

        vm.clearMockedCalls();
        assertEq(registry.owedPhi(address(vault)), 0, "fixture clears outstanding phi");
        _yield(1);
        vault.settleProtocolPayment();
        assertEq(vault.owedCurator(), 0, "suppressed fee and remainder do not resurrect");
        assertEq(vault.feeBufferLedger(), 0, "one post-clear atom remains fractional");

        _yield(1);
        vault.settleProtocolPayment();
        assertEq(vault.owedCurator(), 0, "prospective fee is funded from prospective gain");
        assertEq(vault.feeBufferLedger(), 1, "post-clear gains resume fee recognition");
        assertGt(
            points.userWeight(points.currentEpoch(), PointsSystem.Class.RiskManager, CURATOR),
            0,
            "post-clear prospective fee resumes points"
        );
    }

    function test_OwedPhiDoesNotBlockHistoricalCuratorOrAffiliatePullClaims() public {
        _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 3e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        _yield(100e18);
        vault.settleProtocolPayment();
        assertEq(vault.feeBufferLedger(), 10e18, "historical claim starts funded");

        vm.mockCall(
            address(registry), abi.encodeWithSignature("owedPhi(address)", address(vault)), abi.encode(uint256(1))
        );
        assertEq(registry.owedPhi(address(vault)), 1, "fixture has outstanding phi");
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 7e18, "curator keeps funded historical claim");
        vm.prank(AFFILIATE);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 3e18, "affiliate keeps funded historical claim");
        assertEq(cdt.balanceOf(CURATOR), 7e18, "curator receives historical fee during phi");
        assertEq(cdt.balanceOf(AFFILIATE), 3e18, "affiliate receives historical fee during phi");
        assertEq(vault.feeBufferLedger(), 0, "historical claims remain exact-once");
    }

    function test_OwedPhiReadFailureRollsBackSettlement() public {
        uint256 shares = _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);
        _yield(100e18);

        uint256 venueBefore = cdt.balanceOf(address(venue));
        uint256 vaultBefore = cdt.balanceOf(address(vault));
        uint256 assetsBefore = vault.totalAssets();
        uint256 previewBefore = vault.previewRedeem(shares);
        uint256 settledBefore = vault.lastSettledAssets();
        vm.mockCallRevert(
            address(registry),
            abi.encodeWithSignature("owedPhi(address)", address(vault)),
            abi.encodeWithSignature("Error(string)", "owed phi read failed")
        );

        vm.expectRevert(bytes("owed phi read failed"));
        vault.settleProtocolPayment();

        assertEq(cdt.balanceOf(address(venue)), venueBefore, "venue effects roll back");
        assertEq(cdt.balanceOf(address(vault)), vaultBefore, "vault custody rolls back");
        assertEq(vault.totalAssets(), assetsBefore, "accounting rolls back");
        assertEq(vault.previewRedeem(shares), previewBefore, "shareholder claim rolls back");
        assertEq(vault.lastSettledAssets(), settledBefore, "high-water mark rolls back");
        assertEq(vault.owedCurator(), 0, "read failure grants no unfunded fee");
        assertEq(vault.feeBufferLedger(), 0, "read failure grants no funded fee");
    }

    function test_SameEpochFundingAfterOneBeneficiaryClaimsStaysReachable() public {
        _allocate(ALICE, 1000e18);
        _setCuratorFee(2e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 5e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();

        _yield(100e18);
        vault.settleProtocolPayment();
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 10e18, "curator claims the first same-epoch leg");
        assertEq(vault.feeBufferLedger(), 10e18, "affiliate keeps the first lot open");

        _yield(100e18);
        vault.settleProtocolPayment();
        vm.prank(CURATOR);
        assertEq(
            vault.withdrawBufferedFees(type(uint256).max),
            10e18,
            "new funding cannot merge behind the curator's advanced cursor"
        );
        vm.prank(AFFILIATE);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 20e18, "affiliate claims both same-epoch legs");
        assertEq(vault.feeBufferLedger(), 0, "all four fee legs clear exactly once");
    }

    function test_RealizedLossDoesNotHaircutFundedFeeClaims() public {
        uint256 aliceShares = _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);

        _yield(100e18);
        vault.settleProtocolPayment(); // epoch 0: buffer 10
        skip(30 days);
        _yield(100e18);
        vault.settleProtocolPayment(); // epoch 1: buffer 10
        assertEq(vault.feeBufferLedger(), 20e18);

        // Prior fee pulls have retired a small amount of venue principal. Push
        // the remaining venue below that measured basis and realize the loss.
        venue.markLoss(205e18);
        vm.prank(ALICE);
        allocator.unwind(address(vault), aliceShares);
        assertEq(vault.feeBufferLedger(), 20e18, "bond path cannot haircut either funded fee window");
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 20e18, "both funded windows remain immediately claimable");
        assertEq(vault.feeBufferLedger(), 0);
    }

    function test_MarkDeclineOrUnavailableViewDoesNotSlashUntilLossIsRealized() public {
        _allocate(ALICE, 1000e18);
        _postUnownedBond(100e18);
        uint256 bondBefore = registry.bondOf(address(vault));
        venue.markLoss(100e18);

        vault.settleProtocolPayment();
        assertEq(registry.bondOf(address(vault)), bondBefore, "mark decline is not realized loss");
        assertEq(points.currentLossScore(CURATOR), 0, "mark decline does not forfeit");
        assertEq(vault.pendingCuratorLoss(), 0, "mark decline creates no pending realized loss");

        venue.setViewsRevert(true);
        vault.settleProtocolPayment();
        assertEq(registry.bondOf(address(vault)), bondBefore, "view failure cannot slash");
        assertEq(points.currentLossScore(CURATOR), 0, "view failure cannot forfeit");
    }

    function test_RealizedLoss_BondAndPenaltiesExactlyOnceWithoutFundedFeeHaircut() public {
        _allocate(ALICE, 1000e18);
        _allocate(CURATOR, 100e18);
        _postUnownedBond(100e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 3e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        skip(90 days);
        _yield(100e18);
        uint256 earnedEpoch = points.currentEpoch();
        vault.settleProtocolPayment();
        assertEq(vault.feeBufferLedger(), 10e18);
        uint256 aliceShares = allocator.shareOf(ALICE, address(vault));

        venue.markLoss(120e18);
        uint256 impairedQuote = vault.previewRedeem(aliceShares / 2);
        uint256 baselineBeforeExit = vault.lastSettledAssets();
        vm.prank(ALICE);
        uint256 paidOnExit = allocator.unwind(address(vault), aliceShares / 2);
        assertGe(paidOnExit, impairedQuote, "bond recovery cannot reduce the loss-realizing redeemer quote");
        assertEq(vault.pendingCuratorLoss(), 0, "successful exit processes the realized loss atomically");
        assertEq(
            vault.lastSettledAssets(),
            baselineBeforeExit - paidOnExit,
            "bond recovery closes the existing deficit without lifting the baseline"
        );
        uint256 bondAfter = registry.bondOf(address(vault));
        uint256 scoreAfter = points.lossScoreWad(CURATOR);
        uint256 affiliateScoreAfter = points.lossScoreWad(AFFILIATE);
        assertLt(bondAfter, 100e18, "real registry bond slashed");
        assertGt(scoreAfter, 0, "real points penalty recorded");
        assertGt(affiliateScoreAfter, 0, "affiliate loss penalty recorded");
        assertEq(vault.feeBufferLedger(), 10e18, "realized venue loss cannot haircut funded fee claims");

        assertTrue(vault.retryCuratorLoss(), "empty retry is a no-op");
        assertEq(registry.bondOf(address(vault)), bondAfter, "same realized loss is not re-slashed");
        assertEq(points.lossScoreWad(CURATOR), scoreAfter, "same realized loss is not re-reported");
        assertEq(points.lossScoreWad(AFFILIATE), affiliateScoreAfter, "affiliate loss is not re-reported");
        skip(90 days);
        vm.prank(CURATOR);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.RewardForfeited.selector, earnedEpoch, earnedEpoch));
        points.claim(earnedEpoch, PointsSystem.Class.RiskManager);
        vm.prank(AFFILIATE);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.RewardForfeited.selector, earnedEpoch, earnedEpoch));
        points.claim(earnedEpoch, PointsSystem.Class.RiskManager);
    }

    function test_FailedRealSlashDoesNotMarkHandledAndLaterRetrySucceeds() public {
        _allocate(ALICE, 1000e18);
        _postUnownedBond(100e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 3e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        _yield(100e18);
        vault.settleProtocolPayment();
        venue.setSkipMint(true);
        _allocate(BONDER, 200e18);
        uint256 pending = vault.pendingCuratorLoss();
        assertGt(pending, 0, "realized loss is queued before the slash attempt");

        revenue.setRevenueSource(address(registry), false);
        assertFalse(vault.retryCuratorLoss(), "failed real slash reports incomplete without reverting");
        assertEq(registry.bondOf(address(vault)), 100e18, "failed slash is atomic");
        assertEq(points.currentLossScore(CURATOR), 0, "failed slash cannot forfeit");
        assertEq(vault.pendingCuratorLoss(), pending, "failed slash remains retryable at same depth");
        assertEq(vault.feeBufferLedger(), 10e18, "failed slash cannot consume buffer");

        vm.prank(CURATOR);
        vault.setCurator(BONDER);
        vm.prank(BONDER);
        vault.acceptCurator();
        assertEq(vault.curator(), BONDER, "failing historical loss cannot freeze succession");
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 7e18, "pending loss cannot freeze old curator pay");
        vm.prank(AFFILIATE);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 3e18, "pending loss cannot freeze old affiliate pay");
        assertEq(vault.feeBufferLedger(), 0);
        assertEq(vault.maxDeposit(BONDER), 0, "new capital cannot buy before old loss recovery");
        assertEq(vault.maxMint(BONDER), 0, "mint path is closed with the deposit path");
        address newcomer = address(0xD00D);
        cdt.mint(newcomer, 1e18);
        vm.startPrank(newcomer);
        cdt.approve(address(allocator), 1e18);
        vm.expectRevert();
        allocator.allocate(address(vault), 1e18);
        vm.stopPrank();

        revenue.setRevenueSource(address(registry), true);
        vault.retryCuratorLoss();
        assertLt(registry.bondOf(address(vault)), 100e18, "same loss depth retried successfully");
        assertGt(points.currentLossScore(CURATOR), 0, "historical curator remains responsible after succession");
        assertGt(points.currentLossScore(AFFILIATE), 0, "historical affiliate remains responsible after succession");
        assertEq(points.currentLossScore(BONDER), 0, "successor does not inherit the queued incident");
        assertEq(vault.pendingCuratorLoss(), 0, "successful retry clears durable pending loss");
        assertEq(vault.feeBufferLedger(), 0, "prior funded claim remains exact-once after retry");
    }

    function test_ProtocolFirstPartialLiquidity_ArrearsAndRevenueAreExactOnce() public {
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 75e18);
        _allocate(ALICE, 100e18); // 75 venue, 25 idle
        vm.prank(CURATOR);
        vault.declareProtocolRate(1e18);
        (, uint64 rateValidAt) = registry.pendingRate(address(vault));
        vm.warp(rateValidAt);
        assertTrue(registry.applyPendingRate(address(vault)), "fixture activates the noticed rate before measuring a year");
        skip(365 days);
        _yield(100e18);
        venue.setWithdrawLimit(0);

        uint256 revenueBefore = cdt.balanceOf(address(revenue));
        assertEq(vault.settleProtocolPayment(), 25e18, "all instant liquidity serves protocol first");
        assertEq(vault.owedProtocol(), 75e18, "unserved protocol leg becomes arrears");
        assertEq(vault.feeBufferLedger(), 0, "curator cannot outrank protocol");
        assertEq(cdt.balanceOf(address(revenue)) - revenueBefore, 25e18);
        assertEq(registry.totalPayments(address(vault)), 25e18);

        venue.setWithdrawLimit(type(uint256).max);
        assertEq(vault.settleProtocolPayment(), 75e18, "arrears paid when liquidity returns");
        assertEq(vault.owedProtocol(), 0);
        assertEq(cdt.balanceOf(address(revenue)) - revenueBefore, 100e18, "exact payment moved once");
        assertEq(registry.totalPayments(address(vault)), 100e18, "exact payment attributed once");
        assertEq(vault.settleProtocolPayment(), 0, "third crank is a no-op");
    }
}
