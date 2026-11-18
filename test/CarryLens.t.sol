// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {CarryLens} from "../contracts/lens/CarryLens.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";

contract CarryLensToken is ERC20 {
    uint8 private immutable _decimals;

    constructor(uint8 decimals_) ERC20("Paired", "PAIR") {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract CarryLensVaultMock {
    address public curator;
    address public asset;
    address[] public withdrawQueue;
    mapping(address => uint256) public venueCap;
    mapping(address => uint64) public venueRedemptionRetryAt;

    constructor(address asset_, address curator_) {
        asset = asset_;
        curator = curator_;
    }

    function setCurator(address next) external {
        curator = next;
    }

    function setVenues(address[] calldata venues, uint256[] calldata caps, uint64[] calldata retries) external {
        delete withdrawQueue;
        for (uint256 i; i < venues.length; ++i) {
            withdrawQueue.push(venues[i]);
            venueCap[venues[i]] = caps[i];
            venueRedemptionRetryAt[venues[i]] = retries[i];
        }
    }

    function withdrawQueueLength() external view returns (uint256) {
        return withdrawQueue.length;
    }

    function onCuratorBondRecapitalized(uint256) external {}

    function debitBridge(CuratorBondEscrow escrow, uint256 fundingId, uint256 amount) external {
        escrow.debitBridgeForLenderYield(fundingId, amount);
    }
}

contract CarryLensFactoryMock {
    address public immutable carryLedgerImplementation;
    mapping(address => bool) public isCuratorVault;
    mapping(address => address) public carryLedgerOf;

    constructor(address implementation_) {
        carryLedgerImplementation = implementation_;
    }

    function deploy(address vault, address asset, address registry) external returns (address ledger) {
        ledger = Clones.clone(carryLedgerImplementation);
        ICuratorCarryLedger(ledger).initialize(vault, asset, registry);
        isCuratorVault[vault] = true;
        carryLedgerOf[vault] = ledger;
    }

    function setCanonical(address vault, bool value) external {
        isCuratorVault[vault] = value;
    }
}

contract CarryLensRateIndexMock {
    address public immutable registry;
    address public ledger;
    uint256 public bootstrapRate;
    uint256 public obligationCap;
    uint256 public rawRate;
    uint256 public observedRate;
    uint64 public lastRealized;
    uint64 public publishedAsOf;
    uint64 public publishedWindowStart;
    uint256 public publishedFunded;
    uint256 public publishedExposureSeconds;
    bool public refreshActive;
    uint64 public refreshAsOf;
    uint64 public refreshWindowStart;
    uint256 public refreshCursor;
    uint256 public refreshUpper;
    uint256 public refreshFunded;
    uint256 public refreshExposureSeconds;
    bool public bootstrapSet;

    constructor(address registry_) {
        registry = registry_;
    }

    function setPublished(
        address ledger_,
        uint256[4] calldata rates,
        uint64[3] calldata times,
        uint256 funded,
        uint256 exposureSeconds
    ) external {
        ledger = ledger_;
        bootstrapRate = rates[0];
        obligationCap = rates[1];
        rawRate = rates[2];
        observedRate = rates[3];
        lastRealized = times[0];
        publishedAsOf = times[1];
        publishedWindowStart = times[2];
        publishedFunded = funded;
        publishedExposureSeconds = exposureSeconds;
    }

    function setRefresh(bool active, uint64 asOf, uint64 windowStart, uint256 cursor, uint256 upper) external {
        refreshActive = active;
        refreshAsOf = asOf;
        refreshWindowStart = windowStart;
        refreshCursor = cursor;
        refreshUpper = upper;
    }

    function setBootstrap(bool value) external {
        bootstrapSet = value;
    }

    function publishedRateState(address)
        external
        view
        returns (address, uint256, uint256, uint256, uint256, uint64, uint64, uint64, uint256, uint256)
    {
        return (
            ledger,
            bootstrapRate,
            obligationCap,
            rawRate,
            observedRate,
            lastRealized,
            publishedAsOf,
            publishedWindowStart,
            publishedFunded,
            publishedExposureSeconds
        );
    }

    function rateRefreshState(address)
        external
        view
        returns (bool, uint64, uint64, uint256, uint256, uint256, uint256)
    {
        return (
            refreshActive,
            refreshAsOf,
            refreshWindowStart,
            refreshCursor,
            refreshUpper,
            refreshFunded,
            refreshExposureSeconds
        );
    }

    function bootstrapRecorded(address) external view returns (bool) {
        return bootstrapSet;
    }
}

contract CarryLensRegistryMock {
    bool public listed = true;
    uint256 public declared;
    uint256 public pendingDeclared;
    uint64 public pendingDeclaredValidAt;
    uint256 public raw;
    uint256 public ordinary;
    uint256 public effective;
    uint256 public avoidance;
    uint256 public phiRank;
    uint64 public phiLock;
    bool public sticky;
    uint256 public phiOwed;
    address public rateIndexAddress;
    address public factoryAddress;
    address public allocatorAddress;
    address public escrowAddress;
    uint256 public tracked;
    uint256 public exposure;

    function setListed(bool value) external {
        listed = value;
    }

    function configureRate(
        uint256 declared_,
        uint256 raw_,
        uint256 ordinary_,
        uint256 effective_,
        uint256 avoidance_,
        uint256 phiRank_,
        uint64 phiLock_,
        bool sticky_,
        uint256 phiOwed_
    ) external {
        declared = declared_;
        raw = raw_;
        ordinary = ordinary_;
        effective = effective_;
        avoidance = avoidance_;
        phiRank = phiRank_;
        phiLock = phiLock_;
        sticky = sticky_;
        phiOwed = phiOwed_;
    }

    function setBindings(address index, address factory, address allocator, address escrow) external {
        rateIndexAddress = index;
        factoryAddress = factory;
        allocatorAddress = allocator;
        escrowAddress = escrow;
    }

    function setCoverageInputs(uint256 tracked_, uint256 exposure_) external {
        tracked = tracked_;
        exposure = exposure_;
    }

    function setEffective(uint256 value) external {
        effective = value;
    }

    function setPendingRate(uint256 value, uint64 validAt) external {
        pendingDeclared = value;
        pendingDeclaredValidAt = validAt;
    }

    function setOwedPhi(uint256 value) external {
        phiOwed = value;
    }

    function isListed(address) external view returns (bool) {
        return listed;
    }

    function declaredRate(address) external view returns (uint256) {
        return declared;
    }

    function pendingRate(address) external view returns (uint256 rateWad, uint64 validAt) {
        return (pendingDeclared, pendingDeclaredValidAt);
    }

    function rawVenueRate(address) external view returns (uint256) {
        return raw;
    }

    function ordinaryRate(address) external view returns (uint256) {
        return ordinary;
    }

    function effectiveRate(address) external view returns (uint256) {
        return effective;
    }

    function avoidanceRate() external view returns (uint256) {
        return avoidance;
    }

    function phiRankRate(address) external view returns (uint256) {
        return phiRank;
    }

    function phiLockUntil(address) external view returns (uint64) {
        return phiLock;
    }

    function phiSticky(address) external view returns (bool) {
        return sticky;
    }

    function owedPhi(address) external view returns (uint256) {
        return phiOwed;
    }

    function rateIndex() external view returns (address) {
        return rateIndexAddress;
    }

    function vaultFactory() external view returns (address) {
        return factoryAddress;
    }

    function curatorAllocator() external view returns (address) {
        return allocatorAddress;
    }

    function curatorBondEscrow(address) external view returns (address) {
        return escrowAddress;
    }

    function trackedAum(address) external view returns (uint256) {
        return tracked;
    }

    function redemptionExposure(address) external view returns (uint256) {
        return exposure;
    }

    function recordExposure(CuratorCarryLedger ledger_, uint256 beforeExposure, uint256 afterExposure) external {
        ledger_.recordExposureCheckpoint(beforeExposure, afterExposure);
    }

    function debitLoss(CuratorBondEscrow escrow_, bytes32 incidentId, uint256 amount) external {
        escrow_.debitForLoss(incidentId, amount);
    }
}

contract CarryLensAllocatorMock {
    address public cdp;
    address public registry;
    mapping(address => mapping(address => uint256)) public shareOf;
    mapping(address => mapping(address => uint256)) public principalOf;
    mapping(address => mapping(address => uint256)) public boundPositionOf;

    constructor(address registry_) {
        registry = registry_;
    }

    function setCdp(address cdp_) external {
        cdp = cdp_;
    }

    function set(address user, address vault, uint256 shares, uint256 principal, uint256 positionId) external {
        shareOf[user][vault] = shares;
        principalOf[user][vault] = principal;
        boundPositionOf[user][vault] = positionId;
    }
}

contract CarryLensCdpMock {
    struct DeploymentVenue {
        address venue;
        uint256 deployedAmount;
    }
    address public curatorAllocator;
    uint256 public coverage;
    uint256 public id;
    address public owner;
    DeploymentVenue[] private _destinations;
    bool private _customDestinationCount;
    uint256 private _destinationCount;

    function setAllocator(address allocator) external {
        curatorAllocator = allocator;
    }

    function setPosition(uint256 id_, address owner_, uint256 coverage_) external {
        id = id_;
        owner = owner_;
        coverage = coverage_;
    }

    function setDestinations(address[] calldata vaults, uint256[] calldata amounts) external {
        delete _destinations;
        for (uint256 i; i < vaults.length; ++i) {
            _destinations.push(DeploymentVenue(vaults[i], amounts[i]));
        }
    }

    function setReportedDestinationCount(uint256 count) external {
        _customDestinationCount = true;
        _destinationCount = count;
    }

    function deployedToLength(uint256) external view returns (uint256) {
        return _customDestinationCount ? _destinationCount : _destinations.length;
    }

    function positionCoverage(uint256) external view returns (uint256) {
        return coverage;
    }

    function position(uint256) external view returns (uint256, address, uint256, uint256, uint256, uint256) {
        return (id, owner, 0, 0, 0, 0);
    }

    function getDeployedTo(uint256) external view returns (DeploymentVenue[] memory) {
        return _destinations;
    }
}

contract CarryLensMalformed {}

contract CarryLensPartialVenueMock {
    function withdrawQueueLength() external pure returns (uint256) {
        return 1;
    }

    function withdrawQueue(uint256) external pure returns (address) {
        return address(0x1234);
    }
}

contract CarryLensTest is Test {
    CarryLens internal lens;
    CarryLensRegistryMock internal registry;
    CarryLensToken internal token;
    CarryLensVaultMock internal vault;
    CuratorCarryLedger internal ledger;
    CarryLensFactoryMock internal factory;
    CarryLensRateIndexMock internal index;

    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    function setUp() public {
        vm.warp(30 days);
        lens = new CarryLens();
        registry = new CarryLensRegistryMock();
        token = new CarryLensToken(6);
        vault = new CarryLensVaultMock(address(token), ALICE);
        CuratorCarryLedger implementation = new CuratorCarryLedger();
        factory = new CarryLensFactoryMock(address(implementation));
        ledger = CuratorCarryLedger(factory.deploy(address(vault), address(token), address(registry)));
        index = new CarryLensRateIndexMock(address(registry));
        registry.setBindings(address(index), address(factory), address(0), address(0));
    }

    function test_RateHealthExactParityAndPhiStates() public {
        registry.configureRate(8e16, 7e16, 6e16, 9e16, 9e16, 9e16, uint64(block.timestamp + 12 hours), true, 123e6);
        registry.setPendingRate(10e16, uint64(block.timestamp + 7 days));
        uint64 realized = uint64(block.timestamp - 1 days);
        index.setPublished(
            address(ledger), [uint256(9e16), 8e16, 7e16, 6e16], [realized, realized, realized - 14 days], 44e6, 55e18
        );
        index.setRefresh(false, 0, 0, 0, 0);

        CarryLens.RateHealth memory h = lens.rateHealth(address(registry), address(vault));
        assertTrue(h.registryAvailable && h.rateIndexAvailable && h.listed);
        assertEq(h.declaredRate, 8e16);
        assertEq(h.pendingDeclaredRate, 10e16);
        assertEq(h.pendingDeclaredRateValidAt, uint64(block.timestamp + 7 days));
        assertFalse(h.pendingDeclaredRateMatured);
        assertEq(h.rawVenueRate, 7e16);
        assertEq(h.ordinaryRate, 6e16);
        assertEq(h.effectiveRate, 9e16);
        assertEq(h.avoidanceRate, 9e16);
        assertEq(h.phiRankRate, 9e16);
        assertEq(h.phiLockUntil, block.timestamp + 12 hours);
        assertTrue(h.phiSticky);
        assertEq(h.owedPhi, 123e6);
        assertEq(h.published.rawVenueRate, 7e16);
        assertEq(h.published.observedFundedRate, 6e16);
        assertEq(h.expectedAsOf, realized);
        assertEq(h.publicationAge, 1 days);
        assertTrue(h.staleHoldActive && h.publicationPolicyCurrent);
        assertFalse(h.durationAdjusted || h.publicationPending || h.bootstrap);
    }

    function test_RateHealthReportsMaturedPendingDeclaration() public {
        registry.setPendingRate(10e16, uint64(block.timestamp - 1));
        CarryLens.RateHealth memory h = lens.rateHealth(address(registry), address(vault));
        assertEq(h.declaredRate, 0, "active rate remains separately visible");
        assertEq(h.pendingDeclaredRate, 10e16);
        assertEq(h.pendingDeclaredRateValidAt, uint64(block.timestamp - 1));
        assertTrue(h.pendingDeclaredRateMatured);
        assertTrue(h.publicationPending, "matured declaration awaits an eligible materialization checkpoint");
        assertFalse(h.publicationPolicyCurrent, "published policy is stale while a matured declaration is pending");
    }

    function test_RateHealthBootstrapThenGradualDurationRequiresPublication() public {
        uint64 started = uint64(block.timestamp);
        registry.recordExposure(ledger, 0, 700);
        index.setBootstrap(true);
        index.setPublished(address(ledger), [uint256(5e16), 5e16, 0, 0], [uint64(0), 0, 0], 0, 0);
        CarryLens.RateHealth memory bootstrap = lens.rateHealth(address(registry), address(vault));
        assertTrue(bootstrap.bootstrap);
        assertTrue(bootstrap.publicationPolicyCurrent);
        assertFalse(bootstrap.staleHoldActive || bootstrap.durationAdjusted || bootstrap.publicationPending);

        uint64 realized = started + 1 days;
        vm.warp(realized + 7 days + 1);
        index.setPublished(address(ledger), [uint256(5e16), 5e16, 4e16, 4e16], [realized, realized, realized - 1], 1, 1);
        CarryLens.RateHealth memory stale = lens.rateHealth(address(registry), address(vault));
        assertEq(stale.expectedAsOf, realized + 1);
        assertTrue(stale.durationAdjusted && stale.publicationPending);
        assertFalse(stale.staleHoldActive || stale.publicationPolicyCurrent);

        index.setRefresh(true, realized + 1, 0, 3, 8);
        CarryLens.RateHealth memory refreshing = lens.rateHealth(address(registry), address(vault));
        assertTrue(refreshing.refresh.active && refreshing.publicationPending);
        assertEq(refreshing.refresh.cursor, 3);
        assertEq(refreshing.refresh.frozenUpperExclusive, 8);
    }

    function test_RateHealthRejectsEOAMalformedAndNonCanonicalLedger() public {
        assertFalse(lens.rateHealth(address(0xBEEF), address(vault)).registryAvailable);
        assertFalse(lens.rateHealth(address(new CarryLensMalformed()), address(vault)).registryAvailable);
        index.setPublished(address(0xCAFE), [uint256(0), 0, 0, 0], [uint64(0), 0, 0], 0, 0);
        assertFalse(lens.rateHealth(address(registry), address(vault)).rateIndexAvailable);
    }

    function test_RateHealthReportsExpiredNonStickyPhiReleasePending() public {
        registry.configureRate(1, 1, 1, 1, 1, 1, uint64(block.timestamp - 1), false, 0);
        registry.setBindings(address(0), address(factory), address(0), address(0));
        assertTrue(lens.rateHealth(address(registry), address(vault)).phiReleasePending);
        registry.setBindings(address(index), address(factory), address(0), address(0));
        index.setPublished(
            address(ledger),
            [uint256(1), 1, 1, 1],
            [uint64(block.timestamp), uint64(block.timestamp), uint64(block.timestamp)],
            1,
            1
        );
        CarryLens.RateHealth memory h = lens.rateHealth(address(registry), address(vault));
        assertTrue(h.phiReleasePending);
        registry.configureRate(1, 1, 1, 1, 1, 1, uint64(block.timestamp - 1), true, 0);
        assertFalse(lens.rateHealth(address(registry), address(vault)).phiReleasePending);
    }

    function test_RateHealthReportsZeroLockNonStickyPhiReleasePending() public {
        registry.configureRate(1, 1, 1, 1, 1, 1, 0, false, 0);
        CarryLens.RateHealth memory h = lens.rateHealth(address(registry), address(vault));
        assertTrue(h.phiReleasePending);

        registry.configureRate(1, 1, 1, 1, 1, 0, 0, false, 0);
        assertFalse(lens.rateHealth(address(registry), address(vault)).phiReleasePending);
    }

    function test_CoverageAndExposureRequireRegistryListing() public {
        CuratorBondEscrow escrow = _escrow(token);
        assertTrue(lens.coverageHealth(address(registry), address(vault), ALICE).available);
        assertTrue(lens.exposureHealth(address(registry), address(vault)).available);
        registry.setListed(false);
        assertFalse(lens.coverageHealth(address(registry), address(vault), ALICE).available);
        assertFalse(lens.exposureHealth(address(registry), address(vault)).available);
        assertEq(address(escrow).code.length > 0, true);
    }

    function test_RealLedgerAndEscrowSmokeThroughLens() public {
        registry.recordExposure(ledger, 0, 777);
        CuratorBondEscrow escrow = _escrow(token);
        token.mint(address(this), 25e6);
        token.approve(address(escrow), 25e6);
        escrow.contribute(10e6);
        escrow.contributeBridge(15e6);

        CarryLens.ExposureHealth memory exposure = lens.exposureHealth(address(registry), address(vault));
        CarryLens.CoverageHealth memory coverage = lens.coverageHealth(address(registry), address(vault), address(this));
        assertTrue(exposure.available && coverage.available);
        assertEq(exposure.ledger, address(ledger));
        assertEq(exposure.liveExposure, 777);
        assertEq(coverage.escrow, address(escrow));
        assertEq(coverage.totalBond, 10e6);
        assertEq(coverage.totalBridge, 15e6);
    }

    function test_ExposureHealthExactGraceAndMaturityBoundaries() public {
        uint64 start = uint64(block.timestamp);
        registry.recordExposure(ledger, 0, 700);
        CarryLens.ExposureHealth memory initial = lens.exposureHealth(address(registry), address(vault));
        assertTrue(initial.available && initial.graceActive);
        assertEq(initial.graceStartedAt, start);
        assertEq(initial.graceEndsAt, start + 7 days);
        assertEq(initial.liveExposure, 700);
        assertEq(initial.matureExposure, 0);
        assertEq(initial.maturingExposure, 700);
        assertEq(initial.avoidanceEligibleExposure, 0);

        vm.warp(uint256(start) + 7 days - 1);
        CarryLens.ExposureHealth memory beforeEnd = lens.exposureHealth(address(registry), address(vault));
        assertEq(beforeEnd.avoidanceEligibleExposure, 699);
        assertTrue(beforeEnd.graceActive);
        vm.warp(uint256(start) + 7 days);
        CarryLens.ExposureHealth memory ended = lens.exposureHealth(address(registry), address(vault));
        assertTrue(ended.graceComplete);
        assertEq(ended.matureExposure, 700);
        assertEq(ended.maturingExposure, 0);
        assertEq(ended.avoidanceEligibleExposure, 700);
    }

    function test_ExposureHealthUnavailableForWrongFactoryAndEOA() public {
        assertFalse(lens.exposureHealth(address(0xBEEF), address(vault)).available);
        CarryLensRegistryMock wrong = new CarryLensRegistryMock();
        wrong.setBindings(address(0), address(new CarryLensMalformed()), address(0), address(0));
        assertFalse(lens.exposureHealth(address(wrong), address(vault)).available);
    }

    function test_CoverageExactSourcesProRataAndWithdrawalWindows() public {
        CuratorBondEscrow escrow = _escrow(token);
        token.mint(address(this), 60e6);
        token.approve(address(escrow), type(uint256).max);
        escrow.contribute(20e6);
        escrow.contributeBridge(10e6);
        vault.setCurator(BOB);
        escrow.contribute(20e6);
        escrow.contributeBridge(10e6);
        registry.setCoverageInputs(10_000e18, 1000e18);
        registry.setEffective(5e16);

        vm.prank(ALICE);
        escrow.requestWithdrawal(10e6);
        vm.prank(ALICE);
        escrow.requestBridgeWithdrawal(5e6);

        CarryLens.CoverageHealth memory h = lens.coverageHealth(address(registry), address(vault), ALICE);
        assertTrue(h.available);
        assertEq(h.escrow, address(escrow));
        assertEq(h.pairedAsset, address(token));
        assertEq(h.pairedAssetDecimals, 6);
        assertEq(h.physicalBalance, 60e6);
        assertEq(h.totalBond, 40e6);
        assertEq(h.backedBond, 40e6);
        assertEq(h.totalBridge, 20e6);
        assertEq(h.backedBridge, 20e6);
        assertEq(h.account.bondClaim, 20e6);
        assertEq(h.account.bridgeClaim, 10e6);
        assertEq(h.account.bondUnlockTime, block.timestamp + 14 days);
        assertEq(h.account.bondExpiryTime, block.timestamp + 16 days);
        assertEq(h.account.bridgeUnlockTime, block.timestamp + 14 days);
        assertEq(h.account.bridgeExpiryTime, block.timestamp + 16 days);
        assertFalse(h.keeperFloorAvailable);

        vm.warp(block.timestamp + 14 days);
        CarryLens.CoverageHealth memory executable = lens.coverageHealth(address(registry), address(vault), ALICE);
        assertGt(executable.account.executableBond, 0);
        assertGt(executable.account.executableBridge, 0);
        vm.warp(block.timestamp + 2 days + 1);
        CarryLens.CoverageHealth memory expired = lens.coverageHealth(address(registry), address(vault), ALICE);
        assertEq(expired.account.executableBond, 0);
        assertEq(expired.account.executableBridge, 0);
    }

    function test_CoverageSufficientDeficientFullDepletionAndOwedPhiBlock() public {
        CuratorBondEscrow escrow = _escrow(token);
        token.mint(address(this), 100e6);
        token.approve(address(escrow), type(uint256).max);
        escrow.contribute(50e6);
        escrow.contributeBridge(50e6);
        registry.setCoverageInputs(10_000e18, 1000e18);
        registry.setEffective(5e16);
        CarryLens.CoverageHealth memory sufficient = lens.coverageHealth(address(registry), address(vault), ALICE);
        assertGt(sufficient.excessBond, 0);
        assertGt(sufficient.excessBridge, 0);

        registry.setCoverageInputs(200_000e18, 200_000e18);
        CarryLens.CoverageHealth memory deficient = lens.coverageHealth(address(registry), address(vault), ALICE);
        assertEq(deficient.excessBond, 0);
        assertEq(deficient.excessBridge, 0);
        assertGt(deficient.requiredBond, deficient.totalBond);
        assertGt(deficient.requiredBridge, deficient.totalBridge);
        assertEq(deficient.bondCoverageDeficit, deficient.requiredBond - deficient.backedBond);
        assertEq(deficient.bridgeCoverageDeficit, deficient.requiredBridge - deficient.backedBridge);

        registry.setCoverageInputs(0, 0);
        vm.prank(ALICE);
        escrow.requestWithdrawal(50e6);
        registry.setOwedPhi(1);
        vm.warp(block.timestamp + 14 days);
        assertEq(lens.coverageHealth(address(registry), address(vault), ALICE).account.executableBond, 0);
        registry.setOwedPhi(0);
        vault.debitBridge(escrow, 1, 50e6);
        CarryLens.CoverageHealth memory bridgeDepleted = lens.coverageHealth(address(registry), address(vault), ALICE);
        assertEq(bridgeDepleted.totalBridge, 0);
        assertEq(bridgeDepleted.backedBridge, 0);
        assertEq(bridgeDepleted.bridgeDeficit, 50e6);
        assertEq(bridgeDepleted.account.bridgeShares, 0);
        assertEq(bridgeDepleted.account.bridgeClaim, 0);
        registry.debitLoss(escrow, bytes32("loss"), 50e6);
        CarryLens.CoverageHealth memory depleted = lens.coverageHealth(address(registry), address(vault), ALICE);
        assertTrue(depleted.available);
        assertEq(depleted.totalBond, 0);
        assertEq(depleted.backedBond, 0);
        assertEq(depleted.account.bondShares, 0);
        assertEq(depleted.account.bondClaim, 0);
    }

    function test_CoverageDecimalsZeroSixEighteenSeventySevenAndUnavailableSeams() public {
        uint8[4] memory decimals = [uint8(0), 6, 18, 77];
        for (uint256 i; i < decimals.length; ++i) {
            CarryLensToken t = new CarryLensToken(decimals[i]);
            _escrow(t);
            CarryLens.CoverageHealth memory h = lens.coverageHealth(address(registry), address(vault), ALICE);
            assertTrue(h.available);
            assertEq(h.pairedAssetDecimals, decimals[i]);
            assertEq(h.physicalBalance, 0);
        }
        registry.setBindings(address(index), address(factory), address(0), address(0));
        assertFalse(lens.coverageHealth(address(registry), address(vault), ALICE).available);
        registry.setBindings(address(index), address(factory), address(0), address(0xBEEF));
        assertFalse(lens.coverageHealth(address(registry), address(vault), ALICE).available);
        registry.setBindings(address(index), address(factory), address(0), address(new CarryLensMalformed()));
        assertFalse(lens.coverageHealth(address(registry), address(vault), ALICE).available);
    }

    function test_BorrowerCarryExactBindingCoverageAndMismatch() public {
        CarryLensCdpMock cdp = new CarryLensCdpMock();
        CarryLensAllocatorMock allocator = new CarryLensAllocatorMock(address(registry));
        cdp.setAllocator(address(allocator));
        allocator.setCdp(address(cdp));
        registry.setBindings(address(index), address(factory), address(allocator), address(0));
        uint256 positionId = 7;
        cdp.setPosition(positionId, ALICE, 300e18);
        address[] memory vaults = new address[](2);
        vaults[0] = address(vault);
        vaults[1] = address(0x2222);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100e18;
        amounts[1] = 200e18;
        cdp.setDestinations(vaults, amounts);
        allocator.set(ALICE, vaults[0], 11, 100e18, positionId);
        allocator.set(ALICE, vaults[1], 22, 200e18, positionId);

        CarryLens.BorrowerCarry memory h =
            lens.borrowerCarry(address(cdp), address(allocator), positionId, ALICE, address(vault));
        assertTrue(h.cdpAvailable && h.allocatorAvailable && h.positionIdentityObserved);
        assertTrue(h.positionDataAvailable && h.coverageAvailable && h.destinationsAvailable);
        assertEq(h.positionOwner, ALICE);
        assertEq(h.currentPositionCoverage, 300e18);
        assertEq(h.destinations.length, 2);
        assertEq(h.destinations[0].allocatorShares, 11);
        assertEq(h.destinations[1].allocatorPrincipal, 200e18);
        assertTrue(h.requestedVaultPresent && h.currentBindingsMatch);

        allocator.set(ALICE, vaults[1], 22, 199e18, positionId);
        assertFalse(
            lens.borrowerCarry(address(cdp), address(allocator), positionId, ALICE, address(vault)).currentBindingsMatch
        );
        assertFalse(
            lens.borrowerCarry(address(cdp), address(0xBEEF), positionId, ALICE, address(vault)).allocatorAvailable
        );
    }

    function test_BorrowerCarryRejectsUnboundedDestinationArray() public {
        CarryLensCdpMock cdp = new CarryLensCdpMock();
        CarryLensAllocatorMock allocator = new CarryLensAllocatorMock(address(registry));
        cdp.setAllocator(address(allocator));
        allocator.setCdp(address(cdp));
        registry.setBindings(address(index), address(factory), address(allocator), address(0));
        address[] memory vaults = new address[](4);
        uint256[] memory amounts = new uint256[](4);
        cdp.setDestinations(vaults, amounts);
        CarryLens.BorrowerCarry memory h =
            lens.borrowerCarry(address(cdp), address(allocator), 1, ALICE, address(vault));
        assertEq(h.destinations.length, 0);
        assertFalse(h.destinationsAvailable);
        assertFalse(h.currentBindingsMatch);
    }

    function test_BorrowerCarryRetainedIdentityCannotProveCurrentBinding() public {
        CarryLensCdpMock cdp = new CarryLensCdpMock();
        CarryLensAllocatorMock allocator = new CarryLensAllocatorMock(address(registry));
        cdp.setAllocator(address(allocator));
        allocator.setCdp(address(cdp));
        registry.setBindings(address(index), address(factory), address(allocator), address(0));
        cdp.setPosition(7, ALICE, 0);
        address[] memory vaults = new address[](1);
        vaults[0] = address(vault);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 100;
        cdp.setDestinations(vaults, amounts);
        allocator.set(ALICE, address(vault), 1, 100, 7);
        CarryLens.BorrowerCarry memory h =
            lens.borrowerCarry(address(cdp), address(allocator), 7, ALICE, address(vault));
        assertTrue(h.positionIdentityObserved);
        assertFalse(h.currentBindingsMatch);
    }

    function test_BorrowerCarryPreflightsCountAndRejectsDecodeMismatch() public {
        CarryLensCdpMock cdp = new CarryLensCdpMock();
        CarryLensAllocatorMock allocator = new CarryLensAllocatorMock(address(registry));
        cdp.setAllocator(address(allocator));
        allocator.setCdp(address(cdp));
        registry.setBindings(address(index), address(factory), address(allocator), address(0));
        cdp.setReportedDestinationCount(4);
        assertFalse(
            lens.borrowerCarry(address(cdp), address(allocator), 1, ALICE, address(vault)).destinationsAvailable
        );
        cdp.setReportedDestinationCount(1);
        assertFalse(
            lens.borrowerCarry(address(cdp), address(allocator), 1, ALICE, address(vault)).destinationsAvailable
        );
    }

    function test_VenueRedemptionStatusBoundedPaginationAndExactFacts() public {
        address[] memory venues = new address[](3);
        uint256[] memory caps = new uint256[](3);
        uint64[] memory retries = new uint64[](3);
        for (uint256 i; i < 3; ++i) {
            venues[i] = address(uint160(0x100 + i));
            caps[i] = (i + 1) * 100e6;
            retries[i] = i == 1 ? uint64(block.timestamp + 12 hours) : uint64(0);
        }
        vault.setVenues(venues, caps, retries);
        CarryLens.VenueRedemptionPage memory p = lens.venueRedemptionStatus(address(registry), address(vault), 1, 2);
        assertTrue(p.vaultAvailable);
        assertEq(p.total, 3);
        assertEq(p.next, 3);
        assertEq(p.venues.length, 2);
        assertEq(p.venues[0].venue, venues[1]);
        assertTrue(p.venues[0].capAvailable && p.venues[0].retryAvailable && p.venues[0].retryBlocked);
        assertEq(p.venues[0].cap, caps[1]);
        assertEq(p.venues[0].retryAt, retries[1]);
        assertFalse(p.venues[1].retryBlocked);
        assertEq(lens.venueRedemptionStatus(address(registry), address(vault), 99, 2).next, 3);

        vm.expectRevert(abi.encodeWithSelector(CarryLens.PageTooLarge.selector, 11, 10));
        lens.venueRedemptionStatus(address(registry), address(vault), 0, 11);
        assertFalse(lens.venueRedemptionStatus(address(registry), address(0xBEEF), 0, 1).vaultAvailable);
        assertFalse(
            lens.venueRedemptionStatus(address(registry), address(new CarryLensMalformed()), 0, 1).vaultAvailable
        );
        CarryLensPartialVenueMock partialVault = new CarryLensPartialVenueMock();
        factory.setCanonical(address(partialVault), true);
        CarryLens.VenueRedemptionPage memory incompletePage =
            lens.venueRedemptionStatus(address(registry), address(partialVault), 0, 1);
        assertTrue(incompletePage.vaultAvailable);
        assertFalse(incompletePage.venues[0].capAvailable);
        assertFalse(incompletePage.venues[0].retryAvailable);
    }

    function test_GasSnapshots() public {
        uint256 before = gasleft();
        lens.rateHealth(address(registry), address(vault));
        uint256 rateGas = before - gasleft();
        before = gasleft();
        lens.exposureHealth(address(registry), address(vault));
        uint256 exposureGas = before - gasleft();
        emit log_named_uint("rateHealth gas", rateGas);
        emit log_named_uint("exposureHealth gas", exposureGas);
    }

    function _escrow(CarryLensToken paired) internal returns (CuratorBondEscrow escrow) {
        escrow = new CuratorBondEscrow(address(vault), address(registry), address(paired), address(0));
        registry.setBindings(address(index), address(factory), registry.allocatorAddress(), address(escrow));
    }
}
