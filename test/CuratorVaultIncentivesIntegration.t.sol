// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "../contracts/vaults/CuratorIncentiveFacet.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";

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

        factory = new CuratorVaultFactory();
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

        registry.initialize(address(revenue), address(factory), address(0xE11), address(allocator));
        registry.setServedAssetDenom(CDT_DENOM);
        revenue.setRevenueSource(address(registry), true);

        points = new PointsSystem(IERC20(address(mbrn)));
        points.initialize(address(0xC0D), address(0xD15C0), address(0x7A0), address(0x701), address(registry));
        mbrn.grantRole(mbrn.MINTER_ROLE(), address(points));
        registry.setPointsSystem(address(points));

        registry.list(address(vault));
        assertFalse(registry.incentivesEnabled(address(vault)), "listing alone cannot opt a vault into incentives");
        registry.setIncentivesEnabled(address(vault), true);
        vault.setCurator(CURATOR);
        vm.prank(CURATOR);
        vault.acceptCurator();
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
        shares = allocator.allocate(address(vault), amount);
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
        // remains shareholder backing and neither beneficiary is paid early.
        assertEq(vault.feeBufferLedger(), 3.5e18, "only unsacrificed fee is buffered");
        assertEq(vault.totalAssets(), 1096.5e18, "sacrificed fees remain backing");
        assertEq(cdt.balanceOf(CURATOR), 0, "curator compensation is vested");
        assertEq(cdt.balanceOf(AFFILIATE), 0, "affiliate compensation is vested");
        assertEq(cdt.balanceOf(address(vault)) + cdt.balanceOf(address(venue)), heldBefore, "no value escaped");
        assertEq(
            points.userWeight(points.currentEpoch(), PointsSystem.Class.RiskManager, AFFILIATE),
            0,
            "affiliate cannot bypass zero curator skin"
        );
    }

    function test_CuratorMustAcceptBeforeLossAttributionCanTargetThem() public {
        vault.setCurator(ALICE);
        assertEq(vault.curator(), CURATOR, "proposal cannot assign liability");
        vm.prank(BONDER);
        vm.expectRevert();
        vault.acceptCurator();
        vm.prank(ALICE);
        vault.acceptCurator();
        assertEq(vault.curator(), ALICE, "proposed curator accepts explicitly");
    }

    function test_OwnerCanCancelPendingCuratorProposal() public {
        vault.setCurator(ALICE);
        vault.setCurator(address(0));
        vm.prank(ALICE);
        vm.expectRevert();
        vault.acceptCurator();
        assertEq(vault.curator(), address(0), "cancelled nominee cannot later seize curator role");
    }

    function test_ListedButNotIncentiveEnabledVaultCannotCreateWeight() public {
        registry.setIncentivesEnabled(address(vault), false);
        _allocate(CURATOR, 100e18);
        _setCuratorFee(1e17);
        skip(90 days);
        _yield(100e18);
        uint256 epoch = points.currentEpoch();
        vault.settleProtocolPayment();
        assertEq(points.userWeight(epoch, PointsSystem.Class.RiskManager, CURATOR), 0);
        assertEq(vault.feeBufferLedger(), 10e18, "failed award cannot trigger sacrifice");
    }

    function test_DisabledIncentivesCannotBlockLossProcessingOrExit() public {
        uint256 aliceShares = _allocate(ALICE, 1000e18);
        _postUnownedBond(100e18);
        registry.setIncentivesEnabled(address(vault), false);
        venue.markLoss(100e18);

        vm.prank(ALICE);
        assertEq(allocator.unwind(address(vault), aliceShares), 900e18);
        assertEq(vault.pendingCuratorLoss(), 0, "loss is handled without an emissions hook");
        assertLt(registry.bondOf(address(vault)), 100e18, "registry bond still absorbs its share");
        assertEq(points.currentLossScore(CURATOR), 0, "disabled vault cannot write points state");
    }

    function test_FullVenueLossBurnsWorthlessSharesAndPaysFeeFirstLoss() public {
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
        assertEq(vault.feeBufferLedger(), 0);
        assertEq(paid, 100e18, "idle plus first-loss fee capital exits");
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
        assertEq(vault.feeBufferLedger(), 0, "same loss consumes the fee buffer");
        assertEq(vault.pendingCuratorLoss(), 0, "terminal loss is processed once");
        assertGt(vault.balanceOf(ALICE), 0, "recovered fee capital remains represented by shares");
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
        assertEq(vault.serveRedemption(250e18, 250e18, BONDER), 250e18);
        vm.stopPrank();
        vault.retryCuratorLoss();

        assertEq(registry.bondOf(address(vault)), 75e18, "processed first loss leaves the incident open");
        assertEq(vault.maxDeposit(ALICE), type(uint256).max, "processed loss keeps deposits available");

        vm.prank(engine);
        assertEq(vault.serveRedemption(500e18, 500e18, BONDER), 500e18);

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
        vm.expectRevert(CuratorIncentiveFacet.ActiveVenuePrincipal.selector);
        vault.renounceCurator();
    }

    function test_AcceptedRolesCannotRotateOrRenounceWithActiveVenuePrincipal() public {
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 5e17);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        _allocate(ALICE, 100e18);

        vault.setCurator(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(CuratorIncentiveFacet.ActiveVenuePrincipal.selector);
        vault.acceptCurator();
        vm.prank(CURATOR);
        vm.expectRevert(CuratorIncentiveFacet.ActiveVenuePrincipal.selector);
        vault.renounceCurator();

        vm.prank(CURATOR);
        vault.setCuratorAffiliate(BONDER, 5e17);
        vm.prank(BONDER);
        vm.expectRevert(CuratorIncentiveFacet.ActiveVenuePrincipal.selector);
        vault.acceptCuratorAffiliate();
        vm.prank(AFFILIATE);
        vm.expectRevert(CuratorIncentiveFacet.ActiveVenuePrincipal.selector);
        vault.renounceCuratorAffiliate();

        assertEq(vault.curator(), CURATOR, "active curator remains accountable");
        assertEq(vault.curatorAffiliate(), AFFILIATE, "active affiliate remains accountable");
    }
}

contract CuratorVaultIncentivesContinuationTest is CuratorVaultIncentivesFixture {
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
        vault.setCurator(address(this));
        vm.prank(AFFILIATE);
        vm.expectRevert();
        vault.acceptCuratorAffiliate();
        assertEq(vault.curatorAffiliate(), address(0));
    }

    function test_AffiliateCanRevokeFutureFeesAndLossLiabilityWithoutForfeitingBufferedPay() public {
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
        vault.withdrawBufferedFees(type(uint256).max);
        assertEq(cdt.balanceOf(AFFILIATE), 5e18, "historical buffered pay keeps its accepted beneficiary");

        _postUnownedBond(100e18);
        vm.prank(address(0xE11));
        registry.slash(address(vault), 100e18);
        assertEq(points.currentLossScore(AFFILIATE), 0, "revoked affiliate is not a later loss subject");
    }

    function test_CuratorCanRenounceAuthorityAndFutureLossLiability() public {
        _postUnownedBond(100e18);
        vm.prank(CURATOR);
        vault.renounceCurator();
        assertEq(vault.curator(), address(0));

        vm.prank(address(0xE11));
        registry.slash(address(vault), 100e18);
        assertEq(points.currentLossScore(CURATOR), 0, "renounced curator is not a later loss subject");
    }

    function test_RedemptionIncidentForfeitsAcceptedAffiliateWeight() public {
        _allocate(ALICE, 1000e18);
        _allocate(CURATOR, 100e18);
        _setCuratorFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 1e18);
        vm.prank(AFFILIATE);
        vault.acceptCuratorAffiliate();
        skip(90 days);
        _yield(100e18);
        uint256 earnedEpoch = points.currentEpoch();
        vault.settleProtocolPayment();
        assertGt(points.userWeight(earnedEpoch, PointsSystem.Class.RiskManager, AFFILIATE), 0);
        _postUnownedBond(100e18);

        vm.prank(address(0xE11));
        registry.slash(address(vault), 100e18);
        skip(90 days);
        vm.prank(AFFILIATE);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.RewardForfeited.selector, earnedEpoch, earnedEpoch));
        points.claim(earnedEpoch, PointsSystem.Class.RiskManager);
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

    function test_FeeBufferVestsAndWithdrawsExactlyOnce() public {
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
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 0, "unvested fee stays first-loss capital");
        skip(90 days);
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 10e18, "vested fee released");
        assertEq(cdt.balanceOf(CURATOR), 7e18, "curator receives vested net leg");
        assertEq(cdt.balanceOf(AFFILIATE), 3e18, "affiliate receives vested leg");
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 0, "fee cannot be withdrawn twice");
        assertEq(vault.feeBufferLedger(), 0);
    }

    function test_LossAbsorbsOldestFeeBucketBeforeLaterVesting() public {
        uint256 aliceShares = _allocate(ALICE, 1000e18);
        _setCuratorFee(1e17);

        _yield(100e18);
        vault.settleProtocolPayment(); // epoch 0: buffer 10
        skip(30 days);
        _yield(100e18);
        vault.settleProtocolPayment(); // epoch 1: buffer 10
        assertEq(vault.feeBufferLedger(), 20e18);

        // Prior fee pulls have retired a small amount of venue principal. Push
        // the remaining venue below that measured basis, but by less than one
        // ten-token bucket, so the full unwind must consume epoch 0 only.
        venue.markLoss(205e18);
        uint256 impairedQuote = vault.previewRedeem(aliceShares);
        vm.prank(ALICE);
        assertGt(allocator.unwind(address(vault), aliceShares), impairedQuote, "same-pull first loss is recovered");
        uint256 absorbed = 20e18 - vault.feeBufferLedger();
        assertGt(absorbed, 0, "principal loss consumes fee capital");
        assertLt(absorbed, 10e18, "loss stays within the oldest bucket");

        skip(60 days); // epoch 3: epoch 0 vested; epoch 1 still locked
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 10e18 - absorbed, "epoch-zero remainder releases first");
        assertEq(vault.feeBufferLedger(), 10e18, "later bucket remains first-loss capital");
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

    function test_RealizedLoss_BufferFirstAndPenaltiesExactlyOnce() public {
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
        assertGt(paidOnExit, impairedQuote, "loss-realizing redeemer receives first-loss recovery");
        assertEq(vault.pendingCuratorLoss(), 0, "successful exit processes the realized loss atomically");
        assertEq(
            vault.lastSettledAssets(),
            baselineBeforeExit - paidOnExit,
            "first-loss recovery closes the existing deficit without lifting the baseline"
        );
        uint256 bondAfter = registry.bondOf(address(vault));
        uint256 scoreAfter = points.lossScoreWad(CURATOR);
        uint256 affiliateScoreAfter = points.lossScoreWad(AFFILIATE);
        assertLt(bondAfter, 100e18, "real registry bond slashed");
        assertGt(scoreAfter, 0, "real points penalty recorded");
        assertGt(affiliateScoreAfter, 0, "affiliate loss penalty recorded");
        assertLt(vault.feeBufferLedger(), 10e18, "buffer absorbs realized loss first");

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
        assertGt(points.currentLossScore(CURATOR), 0, "forfeiture occurs after slash succeeds");
        assertEq(vault.pendingCuratorLoss(), 0, "successful retry clears durable pending loss");
        assertLt(vault.feeBufferLedger(), 10e18, "successful retry consumes buffer first");
    }

    function test_ProtocolFirstPartialLiquidity_ArrearsAndRevenueAreExactOnce() public {
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 75e18);
        _allocate(ALICE, 100e18); // 75 venue, 25 idle
        vm.prank(CURATOR);
        vault.declareProtocolRate(1e18);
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
