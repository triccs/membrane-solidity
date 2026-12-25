// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract PhiIntegrationToken is ERC20 {
    uint8 private immutable _tokenDecimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _tokenDecimals;
    }

    function mint(address recipient, uint256 amount) external {
        _mint(recipient, amount);
    }
}

/// @dev Minimal ERC-4626-shaped venue whose accounted principal can remain
///      constant while instant paired-asset liquidity is moved out. This makes
///      real CuratorVault redemption under-service reproducible without a vault
///      or Registry mock.
contract PhiIlliquidVenue is ERC20 {
    IERC20 public immutable underlying;
    uint256 public lentOut;

    constructor(IERC20 underlying_) ERC20("Phi venue", "PHIV") {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this)) + lentOut;
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = totalSupply();
        return supply == 0 ? shares : (shares * totalAssets()) / supply;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 supply = totalSupply();
        uint256 assetsBefore = totalAssets();
        return supply == 0 || assetsBefore == 0 ? assets : (assets * supply) / assetsBefore;
    }

    function maxWithdraw(address account) external view returns (uint256) {
        uint256 owned = convertToAssets(balanceOf(account));
        uint256 liquid = underlying.balanceOf(address(this));
        return owned < liquid ? owned : liquid;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner_) external returns (uint256 shares) {
        uint256 assetsBefore = totalAssets();
        uint256 supply = totalSupply();
        shares = supply == 0 ? assets : (assets * supply + assetsBefore - 1) / assetsBefore;
        _burn(owner_, shares);
        underlying.transfer(receiver, assets);
    }

    function lend(uint256 assets) external {
        underlying.transfer(address(0x1E4D51), assets);
        lentOut += assets;
    }
}

/// @dev The phi composition never invokes CDP accounting. This narrow boundary
///      supplies the production allocator/vault wiring views while the real
///      RedemptionEngine remains the liquidation engine returned to the vault.
contract PhiIntegrationCdpSource {
    address public immutable curatorAllocator;
    address public liquidationEngine;

    constructor(address allocator_) {
        curatorAllocator = allocator_;
    }

    function setLiquidationEngine(address engine_) external {
        require(liquidationEngine == address(0), "engine already wired");
        liquidationEngine = engine_;
    }

    function bindCuratorAllocation(uint256, address, address, address) external {}

    function syncCuratorPrincipal(uint256, address, address) external {}
}

/// @title CuratorPhiIntegrationTest
/// @notice Real Registry -> canonical paired bond escrow -> RevenueDistributor
///         -> Transmuter phi settlement driven by a real share redemption.
contract CuratorPhiIntegrationTest is Test {
    using stdStorage for StdStorage;

    address internal constant GOVERNANCE = address(0xBEEF);
    address internal constant CURATOR = address(0xCA);
    address internal constant SUCCESSOR = address(0xCA11);
    address internal constant LENDER = address(0x1EAD);
    address internal constant LOW_DEPOSITOR = address(0x10);
    address internal constant ANCHOR_DEPOSITOR = address(0x20);
    address internal constant PHI_PAYER = address(0xF1);

    bytes32 internal constant PAIRED_DENOM = bytes32("USDC");
    uint256 internal constant PAIRED_SCALE = 1e12;
    uint256 internal constant LOW_AUM = 50e18;
    uint256 internal constant ANCHOR_AUM = 950e18;
    uint256 internal constant ANCHOR_EXPOSURE = 190e18;
    uint256 internal constant LOW_RATE = 5e15; // 0.5% APR
    uint256 internal constant ANCHOR_RATE = 2e16; // 2% APR
    uint256 internal constant REDEEM_CANONICAL = 10e18;
    uint256 internal constant REDEEM_NATIVE = REDEEM_CANONICAL / PAIRED_SCALE;
    uint256 internal constant EXACT_PHI_NATIVE = 25_000; // 0.05% of 50 USDC

    PhiIntegrationToken internal cdt;
    PhiIntegrationToken internal paired;
    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    CuratorVaultFactory internal factory;
    RevenueDistributor internal revenue;
    Transmuter internal transmuter;
    RedemptionEngine internal redemptionEngine;
    PhiIntegrationCdpSource internal cdpSource;

    CuratorVault internal lowVault;
    CuratorVault internal anchorVault;
    CuratorBondEscrow internal lowEscrow;
    CuratorBondEscrow internal anchorEscrow;
    PhiIlliquidVenue internal lowVenue;

    function setUp() public {
        vm.warp(1 days);
        cdt = new PhiIntegrationToken("Credit", "CDT", 18);
        paired = new PhiIntegrationToken("USD Coin", "USDC", 6);
        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        registry = new CuratorRegistry(address(this), GOVERNANCE, IERC20(address(cdt)));
        allocator = new CuratorAllocator(registry, address(cdt), address(paired));
        cdpSource = new PhiIntegrationCdpSource(address(allocator));

        revenue = new RevenueDistributor(
            address(this),
            GOVERNANCE,
            IERC20(address(cdt)),
            RevenueDistributor.RevenueSplit(0, 0, 0, 1e18),
            address(0),
            0
        );
        transmuter = new Transmuter(
            address(this), GOVERNANCE, _transmuterConfig(), IERC20(address(cdt)), IERC20(address(paired))
        );
        redemptionEngine = new RedemptionEngine(address(registry), address(cdt), address(paired), address(transmuter));
        cdpSource.setLiquidationEngine(address(redemptionEngine));

        registry.initialize(address(revenue), address(factory), address(redemptionEngine), address(allocator));
        registry.setTransmuter(address(transmuter));
        registry.setServedAssetDenom(PAIRED_DENOM);
        allocator.setCdp(address(cdpSource));
        revenue.initialize(address(cdpSource), address(0), address(transmuter));
        revenue.setRevenueSource(address(registry), true);
        // Phi is paired-only revenue. This independent permission is required;
        // the ordinary CDT `revenueSources` allowlist does not authorize it.
        revenue.setTransmuterOnlyRevenueSource(address(registry), true);
        transmuter.setCuratorRegistry(address(registry));

        (lowVault, lowEscrow) = _createVault(bytes32("low-phi"), "Low phi vault", "lpv");
        (anchorVault, anchorEscrow) = _createVault(bytes32("anchor"), "Anchor vault", "apv");
        lowVenue = new PhiIlliquidVenue(IERC20(address(paired)));
        vm.prank(CURATOR);
        lowVault.submitCap(address(lowVenue), type(uint192).max);
        vm.warp(block.timestamp + 1 days);
        lowVault.acceptCap(address(lowVenue));
        address[] memory lowQueue = new address[](1);
        lowQueue[0] = address(lowVenue);
        vm.prank(CURATOR);
        lowVault.setSupplyQueue(lowQueue);

        vm.prank(CURATOR);
        lowVault.declareProtocolRate(LOW_RATE);
        vm.prank(CURATOR);
        anchorVault.declareProtocolRate(ANCHOR_RATE);

        _fundCoverage(lowEscrow, LOW_AUM);
        _fundCoverage(anchorEscrow, ANCHOR_AUM);
        _allocate(LOW_DEPOSITOR, lowVault, 1, LOW_AUM / PAIRED_SCALE);
        _allocate(ANCHOR_DEPOSITOR, anchorVault, 2, ANCHOR_AUM / PAIRED_SCALE);

        assertEq(lowEscrow.requiredBondForAum(LOW_AUM), EXACT_PHI_NATIVE, "exact 0.05% ordinary bond");

        _seedLenderShares(REDEEM_CANONICAL);
        _drawVaultExposure(lowVault, REDEEM_CANONICAL);
        _drawVaultExposure(anchorVault, ANCHOR_EXPOSURE);
        _mockOrdinary(lowVault, LOW_RATE);
        _mockOrdinary(anchorVault, ANCHOR_RATE);
        vm.warp(block.timestamp + 7 days);
        registry.pokeRank(address(lowVault));
        registry.pokeRank(address(anchorVault));

        // The low vault is smaller than the cheapest 9% depth, so the
        // higher observed anchor rate raises avoidance above LOW_RATE.
        assertGt(registry.avoidanceRate(), LOW_RATE, "fixture must assign below avoidance");
        assertLt(registry.avoidanceRate(), ANCHOR_RATE, "avoidance remains inside the two-rate depth");
    }

    /// @notice Q58-B (owner 2026-11-09): on the REAL stack, the first complete
    ///         publication with selected depth marks the avoidance rate as
    ///         DISCOVERED, which is what lets Cdp anchor on it at launch
    ///         instead of smoothing up from the 1 % genesis seed (board Q53).
    function test_Q58_RealStackPublicationMarksAvoidanceDiscovered() public view {
        assertTrue(registry.avoidanceRateDiscovered(), "selected-depth publication is a discovery");
        assertTrue(
            registry.avoidanceRate() != registry.GENESIS_AVOIDANCE_RATE_WAD(), "discovered rate replaced the seed"
        );
    }

    function test_FullyServedShareRedemptionDoesNotTripPhi() public {
        assertTrue(
            revenue.transmuterOnlyRevenueSources(address(registry)),
            "Registry explicitly enabled on paired-only revenue route"
        );

        uint256 bridgeBefore = lowEscrow.bridgeAvailable();
        uint256 vaultPairedBefore = paired.balanceOf(address(lowVault));
        uint256 venuePairedBefore = paired.balanceOf(address(lowVenue));
        uint256 lenderPairedBefore = paired.balanceOf(LENDER);
        uint256 vaultCdtBefore = cdt.balanceOf(address(lowVault));

        vm.prank(LENDER);
        (uint256 pairedOut, uint256 sharesBurned, uint256 canonicalServed) =
            transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, REDEEM_NATIVE, 8);

        assertEq(pairedOut, REDEEM_NATIVE, "lender receives full native paired asset");
        assertEq(canonicalServed, REDEEM_CANONICAL, "full normalized CDT assigned");
        assertEq(sharesBurned, REDEEM_CANONICAL, "only fully served shares burn");
        assertEq(paired.balanceOf(LENDER) - lenderPairedBefore, REDEEM_NATIVE, "paired balance delta");
        assertEq(cdt.balanceOf(address(lowVault)) - vaultCdtBefore, REDEEM_CANONICAL, "vault receives CDT");
        assertEq(lowVault.cdtBufferLedger(), REDEEM_CANONICAL, "vault books normalized CDT");
        assertEq(paired.balanceOf(address(lowVault)), vaultPairedBefore, "untracked vault donation is untouched");
        assertEq(venuePairedBefore - paired.balanceOf(address(lowVenue)), REDEEM_NATIVE, "venue funds service");

        assertEq(lowEscrow.totalBonded(), EXACT_PHI_NATIVE, "successful service leaves ordinary bond intact");
        assertEq(lowEscrow.bridgeAvailable(), bridgeBefore, "lender bridge is never charged");
        assertEq(registry.owedPhi(address(lowVault)), 0, "successful service creates no phi debt");
        assertEq(revenue.transmuterOnlyRevenueSources(address(registry)), true, "paired route remains authorized");
        assertEq(transmuter.unallocatedPairedRevenue(), 0, "successful service routes no phi revenue");
        assertEq(paired.balanceOf(address(revenue)), 0, "RevenueDistributor retains no paired asset");
        assertEq(registry.declaredRate(address(lowVault)), LOW_RATE, "successful service preserves declaration");
        assertEq(registry.phiRankRate(address(lowVault)), 0, "successful service creates no phi rank");
        assertEq(transmuter.liveVaultExposure(address(lowVault)), 0, "assignment closes exact exposure");
        assertEq(transmuter.userTranches(LENDER, PAIRED_DENOM, false), 0, "served lender shares burn");
    }

    function test_FullyFundedRecordedIncidentPaysExactPhiFromOrdinaryBond() public {
        uint256 avoidance = registry.avoidanceRate();
        uint256 bridgeBefore = lowEscrow.bridgeAvailable();

        vm.prank(address(redemptionEngine));
        (bool tripped, uint256 paid, uint256 charge) = registry.recordPhiBreach(address(lowVault), 1e18);

        assertTrue(tripped, "authenticated under-service incident trips phi");
        assertEq(paid, EXACT_PHI_NATIVE, "ordinary paired bond pays full phi");
        assertEq(charge, EXACT_PHI_NATIVE, "charge is 0.05% of tracked AUM");
        assertEq(lowEscrow.totalBonded(), 0, "ordinary paired bond is consumed");
        assertEq(lowEscrow.bridgeAvailable(), bridgeBefore, "lender bridge is never charged");
        assertEq(registry.owedPhi(address(lowVault)), 0, "fully funded phi leaves no debt");
        assertEq(transmuter.unallocatedPairedRevenue(), EXACT_PHI_NATIVE, "paired-only route credits Transmuter");
        assertEq(registry.declaredRate(address(lowVault)), avoidance, "declared rate snaps to avoidance");
        assertEq(registry.phiRankRate(address(lowVault)), avoidance, "phi rank snaps to avoidance");
    }

    function test_PhiForcedDeclarationClearsPendingRaiseAtOrBelowForcedRate() public {
        uint256 avoidance = registry.avoidanceRate();
        uint64 checkpointBefore = registry.lastAllowanceCheckpoint(address(lowVault));
        uint256 allowanceBefore = registry.accruedAprAllowance(address(lowVault));
        uint256 remainderBefore = registry.aprAllowanceRemainder(address(lowVault));
        vm.prank(CURATOR);
        lowVault.declareProtocolRate(avoidance);
        (uint256 pending, uint64 validAt) = registry.pendingRate(address(lowVault));
        assertEq(pending, avoidance);
        assertGt(validAt, block.timestamp);

        uint256 incidentAt = uint256(checkpointBefore) + 1 days;
        vm.warp(incidentAt);
        vm.prank(address(redemptionEngine));
        registry.recordPhiBreach(address(lowVault), 1e18);

        assertEq(registry.declaredRate(address(lowVault)), avoidance, "phi consequence is immediate");
        (pending, validAt) = registry.pendingRate(address(lowVault));
        assertEq(pending, 0, "forced active rate subsumes the pending raise");
        assertEq(validAt, 0);

        // Cross the incident boundary so the forced declaration owns elapsed time.
        vm.warp(incidentAt + 1 days);
        registry.checkpointAprAllowance(address(lowVault));
        uint256 denominator = 1e18 * 365 days;
        uint256 numerator = remainderBefore + LOW_RATE * LOW_AUM * (incidentAt - checkpointBefore)
            + avoidance * LOW_AUM * 1 days;
        assertEq(registry.accruedAprAllowance(address(lowVault)), allowanceBefore + numerator / denominator);
        assertEq(registry.aprAllowanceRemainder(address(lowVault)), numerator % denominator);
    }

    function test_PhiForcedDeclarationPreservesHigherPendingRaiseAndOriginalDeadline() public {
        uint256 avoidance = registry.avoidanceRate();
        uint256 noticedRate = avoidance + 1e16;
        uint64 checkpointBefore = registry.lastAllowanceCheckpoint(address(lowVault));
        uint256 allowanceBefore = registry.accruedAprAllowance(address(lowVault));
        uint256 remainderBefore = registry.aprAllowanceRemainder(address(lowVault));
        vm.prank(CURATOR);
        lowVault.declareProtocolRate(noticedRate);
        (, uint64 originalValidAt) = registry.pendingRate(address(lowVault));

        uint256 incidentAt = uint256(checkpointBefore) + 1 days;
        vm.warp(incidentAt);
        vm.prank(address(redemptionEngine));
        registry.recordPhiBreach(address(lowVault), 1e18);

        assertEq(registry.declaredRate(address(lowVault)), avoidance, "phi raises only to the incident snapshot");
        (uint256 pending, uint64 validAt) = registry.pendingRate(address(lowVault));
        assertEq(pending, noticedRate, "independently noticed higher raise survives");
        assertEq(validAt, originalValidAt, "phi cannot restart the user's notice clock");

        // Cross the incident boundary while the independent higher notice remains pending.
        vm.warp(incidentAt + 1 days);
        registry.checkpointAprAllowance(address(lowVault));
        uint256 denominator = 1e18 * 365 days;
        uint256 numerator = remainderBefore + LOW_RATE * LOW_AUM * (incidentAt - checkpointBefore)
            + avoidance * LOW_AUM * 1 days;
        assertEq(registry.accruedAprAllowance(address(lowVault)), allowanceBefore + numerator / denominator);
        assertEq(registry.aprAllowanceRemainder(address(lowVault)), numerator % denominator);
        (pending, validAt) = registry.pendingRate(address(lowVault));
        assertEq(pending, noticedRate, "post-incident checkpoint keeps the independently noticed raise");
        assertEq(validAt, originalValidAt);
    }

    function test_PendingRateNoticeIsVaultScopedAcrossCuratorSuccession() public {
        uint256 noticedRate = registry.declaredRate(address(lowVault)) + 1e16;
        uint64 checkpointBefore = registry.lastAllowanceCheckpoint(address(lowVault));
        uint256 allowanceBefore = registry.accruedAprAllowance(address(lowVault));
        uint256 remainderBefore = registry.aprAllowanceRemainder(address(lowVault));
        vm.prank(CURATOR);
        lowVault.declareProtocolRate(noticedRate);
        (uint256 pendingBefore, uint64 validAtBefore) = registry.pendingRate(address(lowVault));

        vm.prank(CURATOR);
        lowVault.setCurator(SUCCESSOR);
        vm.prank(SUCCESSOR);
        lowVault.acceptCurator();

        (uint256 pendingAfter, uint64 validAtAfter) = registry.pendingRate(address(lowVault));
        assertEq(pendingAfter, pendingBefore);
        assertEq(validAtAfter, validAtBefore, "role succession cannot rewrite the vault's user notice");

        uint256 target = uint256(validAtBefore) + 1 days;
        vm.warp(target);
        vm.prank(address(0xA11CE55));
        assertTrue(registry.applyPendingRate(address(lowVault)), "permissionless activation survives succession");
        (pendingAfter, validAtAfter) = registry.pendingRate(address(lowVault));
        assertEq(pendingAfter, 0);
        assertEq(validAtAfter, 0);
        assertEq(registry.declaredRate(address(lowVault)), noticedRate);

        uint256 denominator = 1e18 * 365 days;
        uint256 numerator = remainderBefore + LOW_RATE * LOW_AUM * (uint256(validAtBefore) - checkpointBefore)
            + noticedRate * LOW_AUM * (target - uint256(validAtBefore));
        assertEq(registry.accruedAprAllowance(address(lowVault)), allowanceBefore + numerator / denominator);
        assertEq(registry.aprAllowanceRemainder(address(lowVault)), numerator % denominator);
    }

    function test_RateRefreshSnapshotsActiveRateAndCheckpointMaterializesMaturedNotice() public {
        uint256 noticedRate = LOW_RATE + 1e16;
        vm.prank(CURATOR);
        lowVault.declareProtocolRate(noticedRate);
        (uint256 pending, uint64 validAt) = registry.pendingRate(address(lowVault));

        uint64 checkpointBefore = registry.lastAllowanceCheckpoint(address(lowVault));
        uint256 allowanceBefore = registry.accruedAprAllowance(address(lowVault));
        uint256 remainderBefore = registry.aprAllowanceRemainder(address(lowVault));
        vm.warp(block.timestamp + 3 days);
        uint256 oldRateNumerator = LOW_RATE * registry.trackedAum(address(lowVault)) * 3 days;
        uint256 denominator = 1e18 * 365 days;
        uint256 expectedNumerator = remainderBefore + oldRateNumerator;
        assertTrue(registry.beginRateRefresh(address(lowVault)), "empty receipt page finalizes atomically");

        CuratorRateIndex index = CuratorRateIndex(registry.rateIndex());
        (,, uint256 frozenCap,,,,,,,) = index.publishedRateState(address(lowVault));
        assertEq(frozenCap, LOW_RATE, "pre-maturity refresh snapshots the active obligation");
        assertEq(registry.declaredRate(address(lowVault)), LOW_RATE);
        (uint256 pendingAfterRefresh, uint64 validAtAfterRefresh) = registry.pendingRate(address(lowVault));
        assertEq(pendingAfterRefresh, pending, "refresh cannot consume an immature notice");
        assertEq(validAtAfterRefresh, validAt);
        assertEq(registry.lastAllowanceCheckpoint(address(lowVault)), checkpointBefore + 3 days);
        assertEq(
            registry.accruedAprAllowance(address(lowVault)),
            allowanceBefore + expectedNumerator / denominator,
            "pre-maturity refresh accrues only the old active rate"
        );
        assertEq(
            registry.aprAllowanceRemainder(address(lowVault)),
            expectedNumerator % denominator,
            "pre-maturity refresh carries only the old-rate remainder"
        );

        (bool finalized, uint256 cursor) = registry.checkpointVaultRate(address(lowVault), 1);
        assertTrue(finalized);
        assertEq(cursor, 0);
        (pendingAfterRefresh, validAtAfterRefresh) = registry.pendingRate(address(lowVault));
        assertEq(pendingAfterRefresh, pending, "redemption checkpoint cannot consume an immature notice");
        assertEq(validAtAfterRefresh, validAt);
        assertEq(registry.lastAllowanceCheckpoint(address(lowVault)), checkpointBefore + 3 days);
        assertEq(registry.aprAllowanceRemainder(address(lowVault)), expectedNumerator % denominator);

        vm.warp(validAt);
        registry.checkpointVaultRate(address(lowVault), 1);
        assertEq(registry.declaredRate(address(lowVault)), noticedRate, "matured notice activates on checkpoint");
        (pendingAfterRefresh, validAtAfterRefresh) = registry.pendingRate(address(lowVault));
        assertEq(pendingAfterRefresh, 0);
        assertEq(validAtAfterRefresh, 0);
        (,, uint256 unchangedFrozenCap,,,,,,,) = index.publishedRateState(address(lowVault));
        assertEq(unchangedFrozenCap, LOW_RATE, "checkpoint cannot rewrite the completed refresh snapshot");

        assertTrue(registry.beginRateRefresh(address(lowVault)), "next empty refresh finalizes atomically");
        (,, uint256 refreshedCap,,,,,,,) = index.publishedRateState(address(lowVault));
        assertEq(refreshedCap, noticedRate, "a refresh begun after maturity snapshots the new active rate");
    }

    function test_PaginatedRefreshKeepsFrozenCapWhileMaturityActivatesExactRateSplit() public {
        CuratorCarryLedger ledger = CuratorCarryLedger(factory.carryLedgerOf(address(lowVault)));
        address syntheticVenue = address(0xC011EC7);
        uint256 observationTime = block.timestamp;
        for (uint256 i; i < 33; ++i) {
            vm.prank(address(lowVault));
            ledger.recordVenueSupply(syntheticVenue, 1, 0, 1, 1);
            observationTime += 1;
            vm.warp(observationTime);
            vm.prank(address(lowVault));
            ledger.recordVenueWithdrawal(syntheticVenue, 2, 1, 1, 1);
        }
        assertEq(ledger.rawObservationLotCount(), 33, "fixture must require two bounded pages");

        uint256 noticedRate = LOW_RATE + 1e16;
        uint64 checkpointBefore = registry.lastAllowanceCheckpoint(address(lowVault));
        uint256 allowanceBefore = registry.accruedAprAllowance(address(lowVault));
        uint256 remainderBefore = registry.aprAllowanceRemainder(address(lowVault));
        vm.prank(CURATOR);
        lowVault.declareProtocolRate(noticedRate);
        (, uint64 validAt) = registry.pendingRate(address(lowVault));

        assertFalse(registry.beginRateRefresh(address(lowVault)), "33 observations cannot publish in begin");
        CuratorRateIndex index = CuratorRateIndex(registry.rateIndex());
        (,, uint256 frozenCap,,,,,,,) = index.publishedRateState(address(lowVault));
        assertEq(frozenCap, LOW_RATE, "refresh freezes the pre-notice active rate");

        uint256 target = uint256(validAt) + 1 days;
        vm.warp(target);
        (bool finalized, uint256 cursor) = registry.continueRateRefresh(address(lowVault), 32);
        assertFalse(finalized, "first bounded page leaves one frozen observation");
        assertEq(cursor, 32, "notice maturity cannot discard completed page work");
        assertEq(registry.declaredRate(address(lowVault)), noticedRate, "maturity materializes before page work");
        (uint256 pending, uint64 pendingValidAt) = registry.pendingRate(address(lowVault));
        assertEq(pending, 0);
        assertEq(pendingValidAt, 0);

        uint256 denominator = 1e18 * 365 days;
        uint256 numerator = remainderBefore + LOW_RATE * LOW_AUM * (uint256(validAt) - checkpointBefore)
            + noticedRate * LOW_AUM * (target - uint256(validAt));
        assertEq(registry.accruedAprAllowance(address(lowVault)), allowanceBefore + numerator / denominator);
        assertEq(registry.aprAllowanceRemainder(address(lowVault)), numerator % denominator);
        (,, uint256 capDuringSecondPage,,,,,,,) = index.publishedRateState(address(lowVault));
        assertEq(capDuringSecondPage, LOW_RATE, "activation cannot rewrite the in-flight frozen cap");

        (finalized, cursor) = registry.continueRateRefresh(address(lowVault), 1);
        assertFalse(finalized, "final-boundary validation restarts the stale observation window");
        assertEq(cursor, 0, "window restart preserves policy activation but resets observation work");
        (finalized, cursor) = registry.continueRateRefresh(address(lowVault), 32);
        assertFalse(finalized);
        assertEq(cursor, 32);
        (finalized, cursor) = registry.continueRateRefresh(address(lowVault), 1);
        assertTrue(finalized);
        assertEq(cursor, 33);
        (,, uint256 publishedFrozenCap,,,,,,,) = index.publishedRateState(address(lowVault));
        assertEq(publishedFrozenCap, LOW_RATE, "publication retains the cap frozen at begin");

        assertFalse(registry.beginRateRefresh(address(lowVault)), "next 33-lot refresh remains paginated");
        (,, uint256 nextFrozenCap,,,,,,,) = index.publishedRateState(address(lowVault));
        assertEq(nextFrozenCap, noticedRate, "next refresh snapshots the activated declaration");
    }

    function test_PartialServiceThroughRealRouteTripsPhiAndUpdatesExactLedgers() public {
        // The low vault deployed 50 USDC. Leave four native USDC instantly
        // available against a ten-USDC Transmuter exposure.
        lowVenue.lend(46e6);
        assertEq(lowVenue.maxWithdraw(address(lowVault)), 4e6, "fixture has exact partial liquidity");
        uint256 avoidanceBefore = registry.avoidanceRate();
        uint256 lenderPairedBefore = paired.balanceOf(LENDER);
        uint256 vaultCdtBefore = cdt.balanceOf(address(lowVault));

        vm.prank(LENDER);
        (uint256 pairedOut, uint256 sharesBurned, uint256 canonicalServed) =
            transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, 0, 1);

        assertEq(pairedOut, 4e6, "actual paired service is returned");
        assertEq(canonicalServed, 4e18, "native service normalizes exactly");
        assertEq(sharesBurned, 4e18, "only the served lender claim burns");
        assertEq(transmuter.userTranches(LENDER, PAIRED_DENOM, false), 6e18, "unserved lender shares survive");
        assertEq(transmuter.liveVaultExposure(address(lowVault)), 6e18, "only served exposure closes");
        assertEq(paired.balanceOf(LENDER) - lenderPairedBefore, 4e6, "lender receives exact partial service");
        assertEq(cdt.balanceOf(address(lowVault)) - vaultCdtBefore, 4e18, "vault pulls only matching CDT");
        assertEq(lowVault.cdtBufferLedger(), 4e18, "vault books only matching CDT");
        assertEq(lowEscrow.totalBonded(), 0, "one phi incident consumes the ordinary bond");
        assertEq(registry.owedPhi(address(lowVault)), 0, "funded incident leaves no remainder");
        assertEq(transmuter.unallocatedPairedRevenue(), EXACT_PHI_NATIVE, "exact phi reaches lender reserve");
        uint256 incidentRate = registry.phiRankRate(address(lowVault));
        assertGt(incidentRate, avoidanceBefore, "served-exposure closure refreshes avoidance before the incident");
        assertGe(registry.avoidanceRate(), incidentRate, "phi reindex cannot lower the incident's avoidance rate");
        assertEq(registry.declaredRate(address(lowVault)), incidentRate, "incident snaps obligation");
    }

    /// @dev Attacker = a lender that asks for one unit while the venue is empty.
    ///      Through the real route it costs the vault one unit, not a full phi.
    function test_OneUnitAskThroughRealRouteCostsOneUnit() public {
        lowVenue.lend(LOW_AUM / PAIRED_SCALE);
        uint256 bonded = lowEscrow.totalBonded();
        vm.prank(LENDER);
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, PAIRED_SCALE, LENDER, 0, 1);
        assertEq(bonded - lowEscrow.totalBonded(), 1);
        assertEq(transmuter.unallocatedPairedRevenue(), 1, "lenders receive it");
        vm.prank(LENDER);
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, 0, 1);
        assertEq(transmuter.unallocatedPairedRevenue(), EXACT_PHI_NATIVE, "the real miss pays the rest");
    }

    function test_ZeroServiceThroughRealRouteTripsPhiAndRoutesExactFundedCharge() public {
        lowVenue.lend(LOW_AUM / PAIRED_SCALE);
        assertEq(lowVenue.maxWithdraw(address(lowVault)), 0, "fixture has zero instant liquidity");
        uint256 avoidance = registry.avoidanceRate();
        uint256 lenderPairedBefore = paired.balanceOf(LENDER);
        uint256 vaultCdtBefore = cdt.balanceOf(address(lowVault));

        vm.prank(LENDER);
        (uint256 pairedOut, uint256 sharesBurned, uint256 canonicalServed) =
            transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, 0, 1);

        assertEq(pairedOut, 0);
        assertEq(canonicalServed, 0);
        assertEq(sharesBurned, 0, "zero service burns no lender shares");
        assertEq(transmuter.userTranches(LENDER, PAIRED_DENOM, false), REDEEM_CANONICAL);
        assertEq(transmuter.liveVaultExposure(address(lowVault)), REDEEM_CANONICAL, "zero service closes no exposure");
        assertEq(paired.balanceOf(LENDER), lenderPairedBefore, "lender receives no paired asset");
        assertEq(cdt.balanceOf(address(lowVault)), vaultCdtBefore, "vault pulls no CDT");
        assertEq(lowVault.cdtBufferLedger(), 0, "vault books no CDT");
        assertEq(lowEscrow.totalBonded(), 0, "one phi incident consumes the ordinary bond");
        assertEq(registry.owedPhi(address(lowVault)), 0, "funded incident leaves no remainder");
        assertEq(transmuter.unallocatedPairedRevenue(), EXACT_PHI_NATIVE, "exact phi reaches lender reserve");
        assertEq(registry.declaredRate(address(lowVault)), avoidance);
        assertEq(registry.phiRankRate(address(lowVault)), avoidance);
    }

    function test_UnderfundedRecordedIncidentCreatesExactOwedPhi() public {
        uint256 paid = 7000;
        uint256 removed = EXACT_PHI_NATIVE - paid;
        uint256 bridgeBefore = lowEscrow.bridgeAvailable();
        vm.prank(address(lowVault));
        registry.debitPairedBondForLoss(address(lowVault), keccak256("pre-redemption-loss"), removed, 1);
        assertEq(lowEscrow.totalBonded(), paid, "fixture leaves a partially funded ordinary bond");

        uint256 avoidance = registry.avoidanceRate();
        vm.prank(address(redemptionEngine));
        (bool tripped, uint256 actualPaid, uint256 charge) = registry.recordPhiBreach(address(lowVault), 1e18);

        assertTrue(tripped);
        assertEq(actualPaid, paid);
        assertEq(charge, EXACT_PHI_NATIVE);
        assertEq(lowEscrow.totalBonded(), 0, "remaining ordinary bond is consumed");
        assertEq(lowEscrow.bridgeAvailable(), bridgeBefore, "bridge remains segregated");
        assertEq(registry.owedPhi(address(lowVault)), removed, "exact unpaid phi is recorded");
        assertEq(transmuter.unallocatedPairedRevenue(), paid, "only actually paid paired revenue is credited");
        assertEq(registry.declaredRate(address(lowVault)), avoidance, "declared rate snaps despite underfunding");
        assertEq(registry.phiRankRate(address(lowVault)), avoidance, "phi rank snaps despite underfunding");
    }

    function test_UnderfundedPhiCanBeRepaidPermissionlesslyThroughRealPairedRoute() public {
        uint256 initiallyPaid = 7000;
        uint256 owed = EXACT_PHI_NATIVE - initiallyPaid;
        vm.prank(address(lowVault));
        registry.debitPairedBondForLoss(address(lowVault), keccak256("pre-repayment-loss"), owed, 1);

        vm.prank(address(redemptionEngine));
        registry.recordPhiBreach(address(lowVault), 1e18);
        assertEq(registry.owedPhi(address(lowVault)), owed, "recorded incident creates exact liability");
        assertEq(transmuter.unallocatedPairedRevenue(), initiallyPaid, "funded portion already reached reserve");

        paired.mint(PHI_PAYER, owed + 1);
        vm.startPrank(PHI_PAYER);
        paired.approve(address(registry), owed + 1);
        (uint256 paid, uint256 remaining) = registry.repayPhi(address(lowVault), owed + 1);
        vm.stopPrank();

        assertEq(paid, owed, "repayment is capped at exact outstanding phi");
        assertEq(remaining, 0, "returned liability is cleared");
        assertEq(registry.owedPhi(address(lowVault)), 0, "stored liability is cleared");
        assertEq(paired.balanceOf(PHI_PAYER), 1, "payer supplies only the outstanding amount");
        assertEq(transmuter.unallocatedPairedRevenue(), EXACT_PHI_NATIVE, "repayment reaches the same paired reserve");
        assertEq(paired.balanceOf(address(registry)), 0, "Registry retains no repayment custody");
        assertEq(paired.balanceOf(address(revenue)), 0, "RevenueDistributor retains no repayment custody");
    }

    function test_HigherAvoidanceBandsRatchetAtThreeAndElevenHoursWithoutRechargingOrExtending() public {
        vm.prank(address(redemptionEngine));
        registry.recordPhiBreach(address(lowVault), 1e18);
        uint64 originalDeadline = registry.phiLockUntil(address(lowVault));
        uint256 routedAfterIncident = transmuter.unallocatedPairedRevenue();

        vm.warp(uint256(originalDeadline) - 9 hours);
        _mockOrdinary(anchorVault, 4e16);
        registry.pokeRank(address(anchorVault));
        uint256 threeHourAvoidance = registry.avoidanceRate();
        vm.prank(address(redemptionEngine));
        (bool tripped, uint256 paid, uint256 charge) = registry.recordPhiBreach(address(lowVault), 1e18);

        assertTrue(tripped, "higher rounded band updates the active incident");
        assertEq(paid, 0, "ratchet debits no second phi");
        assertEq(charge, 0, "ratchet computes no second full-AUM fee");
        assertEq(registry.declaredRate(address(lowVault)), threeHourAvoidance, "obligation ratchets immediately");
        assertEq(registry.phiRankRate(address(lowVault)), threeHourAvoidance, "rank ratchets immediately");
        assertEq(registry.phiLockUntil(address(lowVault)), originalDeadline, "three-hour ratchet preserves deadline");
        assertEq(registry.owedPhi(address(lowVault)), 0, "ratchet creates no unpaid fee");
        assertEq(transmuter.unallocatedPairedRevenue(), routedAfterIncident, "ratchet routes no added revenue");

        vm.warp(uint256(originalDeadline) - 1 hours);
        _mockOrdinary(anchorVault, 6e16);
        registry.pokeRank(address(anchorVault));
        uint256 elevenHourAvoidance = registry.avoidanceRate();
        vm.prank(address(redemptionEngine));
        (tripped, paid, charge) = registry.recordPhiBreach(address(lowVault), 1e18);

        assertTrue(tripped);
        assertEq(paid, 0);
        assertEq(charge, 0);
        assertGt(elevenHourAvoidance / 1e15, threeHourAvoidance / 1e15, "fixture crosses another 0.1% band");
        assertEq(registry.declaredRate(address(lowVault)), elevenHourAvoidance);
        assertEq(registry.phiRankRate(address(lowVault)), elevenHourAvoidance);
        assertEq(registry.phiLockUntil(address(lowVault)), originalDeadline, "eleven-hour ratchet preserves deadline");
        assertEq(registry.owedPhi(address(lowVault)), 0);
        assertEq(transmuter.unallocatedPairedRevenue(), routedAfterIncident);
    }

    function test_AutoReturnIsLazyAtExactTwelveHoursAndPreservesOwedPhiOnRealStack() public {
        uint256 funded = 7000;
        uint256 owed = EXACT_PHI_NATIVE - funded;
        vm.prank(address(lowVault));
        registry.debitPairedBondForLoss(address(lowVault), keccak256("twelve-hour-partial-bond"), owed, 1);

        vm.prank(address(redemptionEngine));
        registry.recordPhiBreach(address(lowVault), 1e18);
        uint64 deadline = registry.phiLockUntil(address(lowVault));
        uint256 incidentRate = registry.phiRankRate(address(lowVault));
        assertEq(registry.owedPhi(address(lowVault)), owed);

        vm.warp(uint256(deadline) - 1);
        assertFalse(registry.checkpointPhi(address(lowVault)), "t=12h-1s remains locked");
        assertEq(registry.phiRankRate(address(lowVault)), incidentRate);

        vm.warp(deadline);
        assertEq(registry.phiRankRate(address(lowVault)), incidentRate, "time alone performs no state call");
        assertTrue(registry.checkpointPhi(address(lowVault)), "t=12h is the first eligible boundary");
        assertEq(registry.phiRankRate(address(lowVault)), 0, "lazy checkpoint clears only rank override");
        assertEq(registry.phiLockUntil(address(lowVault)), deadline, "original deadline remains historical state");
        assertEq(registry.owedPhi(address(lowVault)), owed, "rank return cannot forgive unpaid phi");
        assertFalse(registry.checkpointPhi(address(lowVault)), "return is exact-once");
    }

    function test_StickyOptOutSurvivesDeadlineUntilCuratorExplicitlyDisablesItOnRealStack() public {
        vm.prank(address(redemptionEngine));
        registry.recordPhiBreach(address(lowVault), 1e18);
        uint64 deadline = registry.phiLockUntil(address(lowVault));
        uint256 incidentRate = registry.phiRankRate(address(lowVault));

        vm.prank(CURATOR);
        assertFalse(registry.setPhiSticky(address(lowVault), true));
        assertTrue(registry.phiSticky(address(lowVault)));

        vm.warp(deadline + 1 days);
        assertFalse(registry.checkpointPhi(address(lowVault)), "sticky opt-out suppresses automatic return");
        assertEq(registry.phiRankRate(address(lowVault)), incidentRate);

        vm.prank(CURATOR);
        assertTrue(registry.setPhiSticky(address(lowVault), false), "disabling sticky is an eligible checkpoint");
        assertFalse(registry.phiSticky(address(lowVault)));
        assertEq(registry.phiRankRate(address(lowVault)), 0);
        assertEq(registry.owedPhi(address(lowVault)), 0);
    }

    function test_OnlyActualPostDeadlineFailedRedemptionChargesANewIncidentOnRealStack() public {
        // Keep this positive redemption exposure below the $5 avoidance floor.
        // It remains serviceable but cannot move the avoidance snapshot when
        // phi temporarily changes its redemption band.
        stdstore.target(address(transmuter)).sig(transmuter.redeemedOf.selector).with_key(address(lowVault))
            .checked_write(6e18);
        vm.prank(address(transmuter));
        registry.syncRedemptionExposure(address(lowVault), 4e18);
        assertEq(transmuter.liveVaultExposure(address(lowVault)), 4e18);

        uint256 unchangedAvoidance = registry.avoidanceRate();
        uint256 unchangedOrdinary = registry.ordinaryRate(address(lowVault));
        uint256 declarationVersionBefore = registry.declarationVersion(address(lowVault));
        lowVenue.lend(LOW_AUM / PAIRED_SCALE);

        vm.recordLogs();
        vm.prank(LENDER);
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, 0, 1);
        bytes32 firstIncidentId = _phiIncidentId(vm.getRecordedLogs());

        uint64 firstDeadline = registry.phiLockUntil(address(lowVault));
        uint256 firstRevenue = transmuter.unallocatedPairedRevenue();
        assertEq(firstRevenue, EXACT_PHI_NATIVE);
        assertEq(registry.avoidanceRate(), unchangedAvoidance, "zero service leaves avoidance unchanged");
        assertEq(registry.ordinaryRate(address(lowVault)), unchangedOrdinary, "incident never raises ordinary rate");

        paired.mint(CURATOR, EXACT_PHI_NATIVE);
        vm.startPrank(CURATOR);
        paired.approve(address(lowEscrow), EXACT_PHI_NATIVE);
        lowEscrow.contribute(EXACT_PHI_NATIVE);
        vm.stopPrank();

        vm.warp(firstDeadline);
        (bool finalized, uint256 nextCursor) = registry.checkpointVaultRate(address(lowVault), 1);
        assertTrue(finalized, "scan-free rate checkpoint completes atomically");
        assertEq(nextCursor, 0);
        assertEq(registry.phiRankRate(address(lowVault)), 0, "released rank falls back to ordinary");
        assertEq(registry.ordinaryRate(address(lowVault)), unchangedOrdinary, "no curator rate change occurred");
        assertEq(registry.avoidanceRate(), unchangedAvoidance, "same avoidance is retained at release");
        assertEq(
            registry.declarationVersion(address(lowVault)),
            declarationVersionBefore,
            "automatic release does not manufacture a declaration"
        );

        // Isolate incident identity from the engine's persistent scan cursor:
        // begin the later bounded redemption at the same live low-rate vault.
        stdstore.target(address(redemptionEngine)).sig(redemptionEngine.cursorBucket.selector).checked_write(uint256(0));
        stdstore.target(address(redemptionEngine)).sig(redemptionEngine.cursorIndex.selector).checked_write(uint256(0));
        vm.recordLogs();
        vm.prank(LENDER);
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, 0, 1);
        bytes32 secondIncidentId = _phiIncidentId(vm.getRecordedLogs());

        assertTrue(firstIncidentId != secondIncidentId, "same-rate later failure has a distinct incident id");
        assertEq(
            transmuter.unallocatedPairedRevenue(), firstRevenue + EXACT_PHI_NATIVE, "actual later failure charges once"
        );
        assertEq(lowEscrow.totalBonded(), 0);
        assertEq(registry.owedPhi(address(lowVault)), 0);
        assertEq(registry.phiLockUntil(address(lowVault)), uint64(block.timestamp + 12 hours));
        assertEq(registry.ordinaryRate(address(lowVault)), unchangedOrdinary);
        assertEq(registry.avoidanceRate(), unchangedAvoidance);
    }

    /// @notice Q88-T16 (owner, 2026-11-13 and 2026-11-15: cap the unpaid
    ///         failed-recall charge; "do not charge a curator for something it
    ///         cannot learn to avoid"). While `owedPhi > 0` a new failed
    ///         recall brings NO new charge. The rank still moves to the
    ///         avoidance rate. After `repayPhi` clears the debt, a new failure
    ///         charges again.
    /// @dev    REAL stack: every incident is a real failed
    ///         `Transmuter.redeemTrancheShares` through the RedemptionEngine.
    ///         The bond is refilled before the second failure, so the second
    ///         charge COULD be paid in cash. That is what makes this bite: on
    ///         the pre-fix code the second failure takes the refilled bond.
    ///         N10 direction: lenders want the charge taken (it is their
    ///         revenue), the curator wants none. The rule is one open incident
    ///         at a time, so both a second charge while unpaid and a missing
    ///         charge after repayment are failures. Each is asserted on the
    ///         escrow and on the paired reserve.
    function test_Q88T16_NoNewPhiChargeWhileOwedPhiIsUnpaid_ThenChargesAgainAfterRepay() public {
        stdstore.target(address(transmuter)).sig(transmuter.redeemedOf.selector).with_key(address(lowVault))
            .checked_write(6e18);
        vm.prank(address(transmuter));
        registry.syncRedemptionExposure(address(lowVault), 4e18);
        lowVenue.lend(LOW_AUM / PAIRED_SCALE);

        // The loss debit below frees 18,000 native that the first recall can
        // serve, so the lender's shares fall a little. Later recalls ask less.
        uint256 LATER_REDEEM = 4e18;

        // Leave 7,000 of the 25,000 bond, so the first incident is underfunded.
        uint256 firstPaid = 7000;
        uint256 owed = EXACT_PHI_NATIVE - firstPaid;
        vm.prank(address(lowVault));
        registry.debitPairedBondForLoss(address(lowVault), keccak256("q88-t16-loss"), owed, 1);

        // Incident 1: charge 25,000, paid 7,000, owed 18,000.
        vm.prank(LENDER);
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, 0, 1);
        assertEq(registry.owedPhi(address(lowVault)), owed, "incident 1 leaves the unpaid part as debt");
        assertEq(transmuter.unallocatedPairedRevenue(), firstPaid, "incident 1 paid what the bond held");
        assertEq(lowEscrow.totalBonded(), 0, "incident 1 emptied the bond");
        uint64 firstDeadline = registry.phiLockUntil(address(lowVault));

        // The curator refills the bond. The debt stays unpaid.
        paired.mint(CURATOR, EXACT_PHI_NATIVE);
        vm.startPrank(CURATOR);
        paired.approve(address(lowEscrow), EXACT_PHI_NATIVE);
        lowEscrow.contribute(EXACT_PHI_NATIVE);
        vm.stopPrank();
        assertEq(lowEscrow.totalBonded(), EXACT_PHI_NATIVE, "bond refilled");

        // Incident 2, after the 12-hour lock: a real failed recall again.
        vm.warp(firstDeadline);
        registry.checkpointVaultRate(address(lowVault), 1);
        assertEq(registry.phiRankRate(address(lowVault)), 0, "rank released at the deadline");
        _resetRedemptionCursor();
        uint256 escrowPairedBefore = paired.balanceOf(address(lowEscrow));
        vm.prank(LENDER);
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, LATER_REDEEM, LENDER, 0, 1);

        assertEq(registry.owedPhi(address(lowVault)), owed, "no new debt while the first is unpaid");
        assertEq(lowEscrow.totalBonded(), EXACT_PHI_NATIVE, "the refilled bond is not charged");
        assertEq(paired.balanceOf(address(lowEscrow)), escrowPairedBefore, "no token left the escrow");
        assertEq(transmuter.unallocatedPairedRevenue(), firstPaid, "no new charge reached the reserve");
        assertEq(
            registry.phiRankRate(address(lowVault)), registry.avoidanceRate(), "the rank still moves to avoidance"
        );
        uint64 secondDeadline = registry.phiLockUntil(address(lowVault));
        assertEq(secondDeadline, uint64(block.timestamp + 12 hours), "the incident still latches the 12-hour lock");

        // The debt is repaid. Anyone may pay it.
        paired.mint(PHI_PAYER, owed);
        vm.startPrank(PHI_PAYER);
        paired.approve(address(registry), owed);
        registry.repayPhi(address(lowVault), owed);
        vm.stopPrank();
        assertEq(registry.owedPhi(address(lowVault)), 0, "debt cleared");
        assertEq(transmuter.unallocatedPairedRevenue(), EXACT_PHI_NATIVE, "the repayment reached the reserve");

        // Incident 3: charged in full again, from the bond.
        vm.warp(secondDeadline);
        registry.checkpointVaultRate(address(lowVault), 1);
        _resetRedemptionCursor();
        vm.prank(LENDER);
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, LATER_REDEEM, LENDER, 0, 1);

        assertEq(registry.owedPhi(address(lowVault)), 0, "incident 3 was paid in full");
        assertEq(lowEscrow.totalBonded(), 0, "incident 3 took the bond");
        assertEq(
            transmuter.unallocatedPairedRevenue(), 2 * EXACT_PHI_NATIVE, "a new failure charges again after repayment"
        );
    }

    /// @dev Start the engine's bounded walk at the low-rate vault again, as
    ///      `test_OnlyActualPostDeadlineFailedRedemptionChargesANewIncidentOnRealStack` does.
    function _resetRedemptionCursor() internal {
        stdstore.target(address(redemptionEngine)).sig(redemptionEngine.cursorBucket.selector).checked_write(uint256(0));
        stdstore.target(address(redemptionEngine)).sig(redemptionEngine.cursorIndex.selector).checked_write(uint256(0));
    }

    /// @notice R59 (owner, 2026-11-13: "the bond should be the same for all
    ///         vaults"; USDC-paired vaults carry the CDT registry bond). A
    ///         paired vault's AUM is capped by `aumCap` — the bond-free base
    ///         plus what its CDT bond backs — like every other vault. Its
    ///         paired escrow (phi bond and bridge) is checked as well.
    /// @dev    REAL Registry, Allocator, CuratorVault and CuratorBondEscrow.
    ///         The paired escrow is funded for far more than the allocation,
    ///         so the only thing that can stop the credit is the CDT bond cap.
    ///         N10 direction: a curator wants AUM above what its bond backs
    ///         (free capacity, no skin). A cap that also blocked AUM the bond
    ///         DOES back would be the opposite error. Both sides are run.
    function test_R59_PairedVaultAumIsCappedByTheCdtRegistryBond() public {
        address vault = address(anchorVault);
        uint256 cap = registry.aumCap(vault);
        assertEq(cap, registry.BASE_CAP(), "no CDT bond posted: the cap is the bond-free base");
        assertEq(registry.bondOf(vault), 0, "no CDT bond posted");

        // The paired escrow covers 200,000 of AUM. It is not the binding check.
        _fundCoverage(anchorEscrow, 200_000e18);

        // Up to the cap: admitted.
        uint256 toCap = cap - registry.trackedAum(vault);
        _allocate(ANCHOR_DEPOSITOR, anchorVault, 2, toCap / PAIRED_SCALE);
        assertEq(registry.trackedAum(vault), cap, "AUM filled to the bond-free base");

        // Past the cap with no CDT bond: refused, and no token moves.
        uint256 extra = 1_000e18;
        uint256 extraNative = extra / PAIRED_SCALE;
        paired.mint(ANCHOR_DEPOSITOR, extraNative);
        uint256 depositorBefore = paired.balanceOf(ANCHOR_DEPOSITOR);
        uint256 vaultBefore = paired.balanceOf(vault);
        vm.startPrank(ANCHOR_DEPOSITOR);
        paired.approve(address(allocator), extraNative);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.AumExceedsCap.selector, cap + extra, cap));
        allocator.allocate(2, vault, extraNative);
        vm.stopPrank();
        assertEq(paired.balanceOf(ANCHOR_DEPOSITOR), depositorBefore, "the depositor kept the paired asset");
        assertEq(paired.balanceOf(vault), vaultBefore, "the vault received nothing");
        assertEq(registry.trackedAum(vault), cap, "AUM unchanged");

        // The CDT bond for the extra capacity, at the vault's place on the curve.
        uint256 curve = registry.bondCurveWad(registry.rampOf(vault));
        uint256 bond = (extra * curve) / 1e18 + 1;
        cdt.mint(CURATOR, bond);
        vm.startPrank(CURATOR);
        cdt.approve(address(registry), bond);
        registry.postBond(vault, bond);
        vm.stopPrank();
        assertGe(registry.aumCap(vault), cap + extra, "the CDT bond backs the extra capacity");

        // The same allocation is now admitted.
        vm.prank(ANCHOR_DEPOSITOR);
        allocator.allocate(2, vault, extraNative);
        assertEq(registry.trackedAum(vault), cap + extra, "AUM credited once the bond backs it");
        assertEq(depositorBefore - paired.balanceOf(ANCHOR_DEPOSITOR), extraNative, "the depositor paid");
    }

    function test_ScanFreeCheckpointRetainsPublishedK1UntilCompletedRefresh() public {
        vm.clearMockedCalls();
        paired.mint(address(lowVenue), 1e6);

        vm.prank(LENDER);
        (,, uint256 served) =
            transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, REDEEM_NATIVE, 8);
        assertEq(served, REDEEM_CANONICAL, "real service records an authenticated receipt");
        _drawVaultExposure(lowVault, REDEEM_CANONICAL);

        _completeRateRefresh(lowVault);
        CuratorRateIndex index = CuratorRateIndex(registry.rateIndex());
        (,,,, uint256 publishedRate, uint64 receiptAt, uint64 publishedAsOf,,,) =
            index.publishedRateState(address(lowVault));
        assertGt(publishedRate, 0, "measured receipt publishes positive authority");
        assertEq(registry.ordinaryRate(address(lowVault)), publishedRate);

        vm.warp(uint256(receiptAt) + 21 days + 1);
        (bool checkpointed, uint256 cursor) = registry.checkpointVaultRate(address(lowVault), 1);
        assertTrue(checkpointed, "scan-free membership checkpoint completes");
        assertEq(cursor, 0);
        assertEq(registry.ordinaryRate(address(lowVault)), publishedRate, "checkpoint retains cached K1 authority");
        (,,,,,, uint64 checkpointPublishedAsOf,,,) = index.publishedRateState(address(lowVault));
        assertEq(checkpointPublishedAsOf, publishedAsOf, "checkpoint does not manufacture a publication");

        _completeRateRefresh(lowVault);
        assertEq(registry.ordinaryRate(address(lowVault)), 0, "completed stale refresh publishes zero");
        (,,,, uint256 refreshedRate,, uint64 refreshedAsOf,,,) = index.publishedRateState(address(lowVault));
        assertEq(refreshedRate, 0);
        assertGt(refreshedAsOf, publishedAsOf, "freshness advances only on complete publication");
    }

    function test_AfterPhiReleaseRedemptionRankFallsBackToOrdinaryRate() public {
        vm.prank(address(redemptionEngine));
        registry.recordPhiBreach(address(lowVault), 1e18);
        uint64 releaseAt = registry.phiLockUntil(address(lowVault));

        vm.warp(releaseAt);
        vm.prank(CURATOR);
        lowVault.declareProtocolRate(LOW_RATE);

        assertEq(registry.phiRankRate(address(lowVault)), 0, "manual release clears phi override");
        assertEq(
            registry.redemptionBucketOf(address(lowVault)),
            LOW_RATE / registry.BUCKET_WIDTH_WAD(),
            "released vault falls back to its ordinary rate"
        );
        assertEq(
            registry.redemptionBucketIndexOf(address(lowVault)),
            LOW_RATE / registry.BUCKET_WIDTH_WAD(),
            "stored redemption membership follows ordinary rate"
        );
    }

    function test_PhiRevenueRouteFailureRollsBackRealUnderServiceAtomically() public {
        assertTrue(revenue.transmuterOnlyRevenueSources(address(registry)), "paired route starts explicitly enabled");
        lowVenue.lend(46e6);
        revenue.setTransmuterOnlyRevenueSource(address(registry), false);

        uint256 lenderSharesBefore = transmuter.userTranches(LENDER, PAIRED_DENOM, false);
        uint256 exposureBefore = transmuter.liveVaultExposure(address(lowVault));
        uint256 bondBefore = lowEscrow.totalBonded();
        uint256 bridgeBefore = lowEscrow.bridgeAvailable();
        uint256 declaredBefore = registry.declaredRate(address(lowVault));
        uint256 rankBefore = registry.phiRankRate(address(lowVault));
        uint256 vaultIdleBefore = lowVault.idleLedger();
        uint256 vaultBufferBefore = lowVault.cdtBufferLedger();
        uint256 vaultPairedBefore = paired.balanceOf(address(lowVault));
        uint256 vaultCdtBefore = cdt.balanceOf(address(lowVault));
        uint256 lenderPairedBefore = paired.balanceOf(LENDER);
        uint256 cursorBucketBefore = redemptionEngine.cursorBucket();
        uint256 cursorIndexBefore = redemptionEngine.cursorIndex();
        uint256 venueLiquidBefore = paired.balanceOf(address(lowVenue));
        uint256 venueSharesBefore = lowVenue.balanceOf(address(lowVault));

        vm.prank(LENDER);
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(registry)));
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, REDEEM_CANONICAL, LENDER, 0, 1);

        assertEq(transmuter.userTranches(LENDER, PAIRED_DENOM, false), lenderSharesBefore, "shares roll back");
        assertEq(transmuter.liveVaultExposure(address(lowVault)), exposureBefore, "exposure rolls back");
        assertEq(lowEscrow.totalBonded(), bondBefore, "ordinary bond debit rolls back");
        assertEq(lowEscrow.bridgeAvailable(), bridgeBefore, "bridge remains untouched");
        assertEq(registry.declaredRate(address(lowVault)), declaredBefore, "declared rate rolls back");
        assertEq(registry.phiRankRate(address(lowVault)), rankBefore, "phi rank rolls back");
        assertEq(registry.owedPhi(address(lowVault)), 0, "owed phi rolls back");
        assertEq(lowVault.idleLedger(), vaultIdleBefore, "vault service ledger rolls back");
        assertEq(lowVault.cdtBufferLedger(), vaultBufferBefore, "vault CDT ledger rolls back");
        assertEq(paired.balanceOf(address(lowVault)), vaultPairedBefore, "vault paired balance rolls back");
        assertEq(cdt.balanceOf(address(lowVault)), vaultCdtBefore, "vault CDT balance rolls back");
        assertEq(paired.balanceOf(LENDER), lenderPairedBefore, "lender receives nothing on failure");
        assertEq(paired.balanceOf(address(lowVenue)), venueLiquidBefore, "venue withdrawal rolls back");
        assertEq(lowVenue.balanceOf(address(lowVault)), venueSharesBefore, "venue shares roll back");
        assertEq(transmuter.unallocatedPairedRevenue(), 0, "paired revenue accounting rolls back");
        assertEq(paired.balanceOf(address(revenue)), 0, "RevenueDistributor strands nothing");
        assertEq(cdt.balanceOf(address(redemptionEngine)), 0, "engine custody is untouched");
        assertEq(paired.balanceOf(address(redemptionEngine)), 0, "engine paired custody is untouched");
        assertEq(redemptionEngine.cursorBucket(), cursorBucketBefore, "bucket cursor rolls back");
        assertEq(redemptionEngine.cursorIndex(), cursorIndexBefore, "index cursor rolls back");
    }

    function test_AcceptPairedRevenueStillRejectsUnauthorizedDirectCall() public {
        paired.mint(address(this), 1);
        paired.approve(address(transmuter), 1);
        uint256 callerBefore = paired.balanceOf(address(this));
        uint256 transmuterBefore = paired.balanceOf(address(transmuter));

        vm.expectRevert(Transmuter.NotRevenueDistributor.selector);
        transmuter.acceptPairedRevenue(1);

        assertEq(paired.balanceOf(address(this)), callerBefore, "unauthorized caller keeps paired asset");
        assertEq(paired.balanceOf(address(transmuter)), transmuterBefore, "Transmuter pulls nothing");
        assertEq(transmuter.unallocatedPairedRevenue(), 0, "reserve accounting remains unchanged");
    }

    function test_ScanFreeRedemptionCheckpointColdAndWarmGasStayInsideCap() public {
        uint256 beforeGas = gasleft();
        registry.checkpointVaultRate(address(lowVault), 1);
        uint256 coldGas = beforeGas - gasleft();

        beforeGas = gasleft();
        registry.checkpointVaultRate(address(lowVault), 1);
        uint256 warmGas = beforeGas - gasleft();

        emit log_named_uint("scan-free cold checkpoint gas", coldGas);
        emit log_named_uint("scan-free warm checkpoint gas", warmGas);
        assertLt(coldGas, redemptionEngine.RATE_CHECKPOINT_GAS());
        assertLt(warmGas, redemptionEngine.RATE_CHECKPOINT_GAS());
        assertLe(warmGas, coldGas);
    }

    function test_WorstBandExpiryCheckpointFitsRealRedemptionGasCap() public {
        uint256 releaseAt = _stageWorstBandExpiry();

        vm.warp(releaseAt);
        vm.cool(address(registry));
        vm.cool(registry.rateIndex());
        uint256 beforeGas = gasleft();
        vm.prank(LENDER);
        transmuter.redeemTrancheShares(PAIRED_DENOM, false, 1e18, LENDER, 0, 1);
        uint256 routeGas = beforeGas - gasleft();

        emit log_named_uint("worst-band real redemption route gas", routeGas);
        assertEq(registry.phiRankRate(address(lowVault)), 0, "deadline releases the phi override");
        assertEq(registry.redemptionBucketIndexOf(address(lowVault)), 0, "real Engine checkpoint publishes band zero");
    }

    function test_Gas_WorstBandExpiryCheckpointPersistentColdState() public {
        uint256 releaseAt = _stageWorstBandExpiry();
        vm.warp(releaseAt);
        vm.cool(address(registry));
        vm.cool(registry.rateIndex());

        uint256 beforeGas = gasleft();
        registry.checkpointVaultRate(address(lowVault), 1);
        uint256 checkpointGas = beforeGas - gasleft();

        emit log_named_uint("persistent cold worst-band checkpoint gas", checkpointGas);
        assertLt(checkpointGas, redemptionEngine.RATE_CHECKPOINT_GAS());
        assertEq(registry.redemptionBucketIndexOf(address(lowVault)), 0);
    }

    function _stageWorstBandExpiry() internal returns (uint256 releaseAt) {
        // Leave one live candidate so the Engine must checkpoint this vault.
        stdstore.target(address(transmuter)).sig(transmuter.redeemedOf.selector).with_key(address(anchorVault))
            .checked_write(ANCHOR_EXPOSURE);
        vm.prank(address(transmuter));
        registry.syncRedemptionExposure(address(anchorVault), 0);

        // Establish a persistent active-phi membership at the highest supported
        // band, then cross its time boundary before the measured Engine call.
        _mockOrdinary(lowVault, 0);
        uint256 highestRate = registry.MAX_BUCKET_INDEX() * registry.BUCKET_WIDTH_WAD();
        releaseAt = block.timestamp + 12 hours;
        stdstore.target(address(registry)).sig(registry.phiRankRate.selector).with_key(address(lowVault))
            .checked_write(highestRate);
        stdstore.target(address(registry)).sig(registry.phiLockUntil.selector).with_key(address(lowVault))
            .checked_write(releaseAt);
        registry.pokeRank(address(lowVault));
        assertEq(registry.redemptionBucketIndexOf(address(lowVault)), registry.MAX_BUCKET_INDEX());
    }

    function _createVault(bytes32 salt, string memory name_, string memory symbol_)
        internal
        returns (CuratorVault vault, CuratorBondEscrow escrow)
    {
        CuratorVault.CoreParams memory params = CuratorVault.CoreParams({
            owner: address(this),
            asset: address(paired),
            name: name_,
            symbol: symbol_,
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(transmuter),
            revenueDistributor: address(revenue),
            timelock: 1 days,
            bufferTargetWad: 0
        });
        vault = CuratorVault(payable(factory.createCuratorVault(params, salt)));
        vault.setCdpContract(address(cdpSource));
        vault.setCurator(CURATOR);
        vm.prank(CURATOR);
        vault.acceptCurator();
        vault.renounceOwnership();
        registry.list(address(vault));
        escrow = CuratorBondEscrow(factory.bondEscrowOf(address(vault)));
        assertTrue(address(escrow) != address(0), "paired primary vault has canonical escrow");
    }

    function _fundCoverage(CuratorBondEscrow escrow, uint256 canonicalAum) internal {
        uint256 bond = escrow.requiredBondForAum(canonicalAum);
        uint256 bridge = escrow.requiredBridgeForAum(canonicalAum);
        paired.mint(CURATOR, bond + bridge);
        vm.startPrank(CURATOR);
        paired.approve(address(escrow), bond + bridge);
        escrow.contribute(bond);
        escrow.contributeBridge(bridge);
        vm.stopPrank();
    }

    function _allocate(address depositor, CuratorVault vault, uint256 positionId, uint256 nativeAmount) internal {
        paired.mint(depositor, nativeAmount);
        vm.startPrank(depositor);
        paired.approve(address(allocator), nativeAmount);
        allocator.allocate(positionId, address(vault), nativeAmount);
        vm.stopPrank();
    }

    function _seedLenderShares(uint256 canonicalAmount) internal {
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = PAIRED_DENOM;
        juniors[0] = false;
        amounts[0] = canonicalAmount;

        cdt.mint(LENDER, canonicalAmount);
        vm.startPrank(LENDER);
        cdt.approve(address(transmuter), canonicalAmount);
        transmuter.enterVault(LENDER, canonicalAmount, 0, assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
    }

    function _drawVaultExposure(CuratorVault vault, uint256 canonicalAmount) internal {
        cdt.mint(address(vault), canonicalAmount);
        paired.mint(address(transmuter), canonicalAmount / PAIRED_SCALE);
        vm.prank(address(vault));
        cdt.approve(address(transmuter), canonicalAmount);
        vm.prank(address(vault));
        assertEq(transmuter.drawForVault(canonicalAmount), canonicalAmount / PAIRED_SCALE, "exact draw exposure");
        assertEq(transmuter.liveVaultExposure(address(vault)), canonicalAmount, "live redemption assignment");
    }

    function _mockOrdinary(CuratorVault vault, uint256 rate) internal {
        vm.mockCall(
            registry.rateIndex(), abi.encodeCall(CuratorRateIndex.ordinaryRate, (address(vault))), abi.encode(rate)
        );
    }

    function _completeRateRefresh(CuratorVault vault) internal {
        bool finalized = registry.beginRateRefresh(address(vault));
        while (!finalized) (finalized,) = registry.continueRateRefresh(address(vault), 32);
    }

    function _phiIncidentId(Vm.Log[] memory logs) internal returns (bytes32 incidentId) {
        bytes32 phiTripped = keccak256("PhiTripped(address,bytes32,uint256,uint256,uint256,uint256,uint64)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(registry) && logs[i].topics.length == 3 && logs[i].topics[0] == phiTripped) {
                return logs[i].topics[2];
            }
        }
        fail("missing PhiTripped event");
    }

    function _transmuterConfig() internal view returns (Transmuter.TConfig memory cfg) {
        cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(cdpSource),
            collateral_contract: address(0),
            acquisition_contract: address(0),
            revenue_distributor: address(revenue),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: PAIRED_DENOM,
            usage_fee: 0,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 0,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }
}
