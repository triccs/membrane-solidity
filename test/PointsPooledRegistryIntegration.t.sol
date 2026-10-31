// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {KeeperExecutionReserveLedger} from "../contracts/vaults/KeeperExecutionReserveLedger.sol";
import {DiscoVault} from "../contracts/vaults/DiscoVault.sol";
import {DiscoVaultFactory} from "../contracts/DiscoVaultFactory.sol";
import {TrancheVault} from "../contracts/vaults/TrancheVault.sol";
import {TrancheVaultFactory} from "../contracts/TrancheVaultFactory.sol";
import {TrancheShareHistory} from "../contracts/vaults/TrancheShareHistory.sol";
import {RuleVaultFactory, LqBidderDeployer} from "../contracts/vaults/rulevaults/RuleVaultFactory.sol";
import {PassiveVenue4626} from "../contracts/vaults/rulevaults/PassiveVenue4626.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorIncentiveFacet,
    deployCuratorInitCodeStores
} from "./mocks/MockDeploymentVaultProvenance.sol";

/// @dev Vault-side Cdp wiring seam required by ownerless factory admission.
///      The allocator stays unwired so this accounting suite can exercise its
///      intentional positionless allocation overload.
contract PointsCuratorCdpSource {
    address public immutable liquidationEngine = address(this);
    address public immutable curatorAllocator;

    constructor(address allocator_) {
        curatorAllocator = allocator_;
    }
}

/// @notice Real factories, registry, allocator, tokens, revenue and points.
/// The pooled underlying-organ addresses are inert because these tests exercise
/// listing/auth/payment boundaries, not the families' underlying investments.
contract PointsPooledRegistryIntegrationTest is Test {
    MembraneToken cdt;
    MembraneToken usdc;
    MembraneToken mbrn;
    CuratorRegistry registry;
    CuratorAllocator allocator;
    RuleVaultFactory primary;
    DiscoVaultFactory discoFactory;
    TrancheVaultFactory trancheFactory;
    RevenueDistributor revenue;
    PointsSystem points;
    CuratorVault current;
    DiscoVault discoPool;
    TrancheVault tranchePool;
    PassiveVenue4626 venue;
    address constant GOVERNANCE = address(0xBEEF);
    bytes32 constant DENOM = bytes32("USDC");

    function setUp() public {
        vm.warp(100 days);
        cdt = new MembraneToken("CDT", "CDT", address(this));
        usdc = new MembraneToken("USDC", "USDC", address(this));
        mbrn = new MembraneToken("MBRN", "MBRN", address(this));
        cdt.grantRole(cdt.MINTER_ROLE(), address(this));
        (address headStore, address tailStore) = deployCuratorInitCodeStores();
        primary = new RuleVaultFactory(
            new LqBidderDeployer(),
            address(new AllowAllDeploymentVaultProvenance()),
            deployCuratorIncentiveFacet(),
            headStore,
            tailStore,
            address(new CuratorCarryLedger()),
            address(new BridgeRecoveryLedger()),
            address(new KeeperExecutionReserveLedger())
        );
        discoFactory = new DiscoVaultFactory();
        trancheFactory = new TrancheVaultFactory(address(new TrancheShareHistory()));
        registry = new CuratorRegistry(address(this), GOVERNANCE, IERC20(address(cdt)));
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        revenue = new RevenueDistributor(
            address(this),
            GOVERNANCE,
            IERC20(address(cdt)),
            RevenueDistributor.RevenueSplit(0, 0, 0, 1e18),
            address(0),
            0
        );
        registry.initialize(address(revenue), address(primary), address(0x1005), address(allocator));
        registry.setTransmuter(address(0x1006));
        registry.addFactory(address(discoFactory));
        registry.addFactory(address(trancheFactory));
        registry.setServedAssetDenom(DENOM);
        revenue.setRevenueSource(address(registry), true);
        points = new PointsSystem(IERC20(address(mbrn)));
        points.initialize(address(0x1001), address(0x1002), address(0x1003), address(0x1004), address(registry));
        registry.setPointsSystem(address(points));
        current = CuratorVault(
            payable(primary.createCuratorVault(
                    CuratorVault.CoreParams(
                        address(this),
                        address(cdt),
                        "Current curator",
                        "CV",
                        address(cdt),
                        address(registry),
                        address(0x1006),
                        address(revenue),
                        1 days,
                        0
                    ),
                    bytes32("current")
                ))
        );
        PointsCuratorCdpSource cdpSource = new PointsCuratorCdpSource(address(allocator));
        // Ownerless admission needs vault-side canonical Cdp wiring, while the
        // allocator remains positionless for this suite's accounting subject.
        vm.mockCall(address(allocator), abi.encodeWithSignature("cdp()"), abi.encode(address(cdpSource)));
        current.setCdpContract(address(cdpSource));
        current.setCurator(address(this));
        discoPool = DiscoVault(
            discoFactory.createDiscoVault(
                DiscoVault.CoreParams(
                    address(this),
                    address(mbrn),
                    "Pooled backing",
                    "DB",
                    address(registry),
                    address(0x1002),
                    address(cdt)
                ),
                bytes32("disco")
            )
        );
        tranchePool = TrancheVault(
            trancheFactory.createTrancheVault(
                TrancheVault.CoreParams(
                    address(this),
                    address(cdt),
                    "Pooled tranche",
                    "TV",
                    address(registry),
                    address(0x1003),
                    address(mbrn),
                    DENOM
                ),
                bytes32("tranche")
            )
        );
        registry.list(address(discoPool));
        registry.list(address(tranchePool));
        venue = new PassiveVenue4626(IERC20(address(cdt)), "Yield venue", "YV");
        current.submitCap(address(venue), 100_000e18);
        vm.warp(block.timestamp + 1 days);
        current.acceptCap(address(venue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        current.setSupplyQueue(queue);
        current.renounceOwnership();
        vm.clearMockedCalls();
        registry.list(address(current));
        current.declareProtocolRate(1e17);
        assertTrue(registry.incentivesEnabled(address(current)));
        assertFalse(registry.incentivesEnabled(address(discoPool)));
        assertFalse(registry.incentivesEnabled(address(tranchePool)));
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(allocator), 1000e18);
        allocator.allocate(address(current), 1000e18);
    }

    function test_OneCurrentCuratorPlusDistinctNonCoveragePools() public view {
        assertEq(registry.vaultFactory(), address(primary));
        assertEq(registry.extraFactoriesLength(), 2);
        assertTrue(primary.isFactoryVault(address(current)));
        assertFalse(primary.isFactoryVault(address(discoPool)));
        assertFalse(primary.isFactoryVault(address(tranchePool)));
        assertTrue(registry.isListed(address(discoPool)));
        assertTrue(registry.isListed(address(tranchePool)));
        assertFalse(registry.redemptionExposed(address(discoPool)));
        assertFalse(registry.redemptionExposed(address(tranchePool)));
        assertEq(registry.trackedAum(address(current)), 1000e18);
        assertEq(allocator.shareOf(address(this), address(current)), current.balanceOf(address(this)));
    }

    function test_CurrentCuratorTransferAttributesAndRecordsOnceWithoutPrincipalDebit() public {
        vm.warp(block.timestamp + 365 days);
        // Isolate payment effects from the pending seven-day declaration maturing.
        registry.checkpointAprAllowance(address(current));
        uint256 declaredBefore = registry.declaredRate(address(current));
        uint256 bucketBefore = registry.bucketOf(address(current));
        uint256 revenueBalanceBefore = cdt.balanceOf(address(revenue));
        cdt.mint(address(venue), 100e18);
        uint256 paid = current.settleProtocolPayment();
        assertGt(paid, 0);
        assertEq(
            cdt.balanceOf(address(revenue)) - revenueBalanceBefore,
            paid,
            "recordPayment must not pull the already-pushed CDT twice"
        );
        assertEq(registry.totalPayments(address(current)), paid);
        assertEq(registry.declaredRate(address(current)), declaredBefore, "payment must not change declared APR");
        assertEq(registry.bucketOf(address(current)), bucketBefore, "payment must not change rank bucket");
        assertEq(registry.trackedAum(address(current)), 1000e18, "gain fee never debits principal basis");
        assertEq(cdt.allowance(address(current), address(registry)), 0, "no duplicate pull");
        assertEq(revenue.perAssetRevenueAttribution(DENOM), paid, "primary push is attributed once");
        assertEq(current.settleProtocolPayment(), 0);
    }

    /// @dev Direct registry API boundary. Pooled templates have no production
    /// protocol-payment leg; impersonation tests the auth root and token flow,
    /// not a claim that their reward settlement calls this reserved API.
    function test_AtomicRegistryPaymentPullsAttributesAndRecordsOnce() public {
        uint256 declaredBefore = registry.declaredRate(address(discoPool));
        uint256 bucketBefore = registry.bucketOf(address(discoPool));
        cdt.mint(address(discoPool), 10e18);
        vm.prank(address(discoPool));
        cdt.approve(address(registry), 10e18);
        vm.prank(address(discoPool));
        registry.settlePayment(10e18);
        assertEq(cdt.balanceOf(address(discoPool)), 0);
        assertEq(cdt.balanceOf(address(revenue)), 10e18);
        assertEq(registry.totalPayments(address(discoPool)), 10e18);
        assertEq(registry.declaredRate(address(discoPool)), declaredBefore, "payment must not change declared APR");
        assertEq(registry.bucketOf(address(discoPool)), bucketBefore, "payment must not change rank bucket");
        assertEq(revenue.perAssetRevenueAttribution(DENOM), 10e18);
        assertEq(cdt.allowance(address(discoPool), address(registry)), 0);
        assertEq(registry.trackedAum(address(discoPool)), 0, "payments do not invent counted deposits");
    }

    function test_ExtraFactoryCannotClaimLegacyUnfundedPayment() public {
        vm.prank(address(tranchePool));
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotFactoryVault.selector, address(tranchePool)));
        registry.recordPayment(address(tranchePool), 10e18);
        assertEq(registry.totalPayments(address(tranchePool)), 0);
    }

    function test_AtomicRegistryPaymentRollsBackWhenRevenueAuthorizationMissing() public {
        revenue.setRevenueSource(address(registry), false);
        cdt.mint(address(discoPool), 10e18);
        vm.prank(address(discoPool));
        cdt.approve(address(registry), 10e18);
        vm.prank(address(discoPool));
        vm.expectRevert();
        registry.settlePayment(10e18);
        assertEq(cdt.balanceOf(address(discoPool)), 10e18);
        assertEq(cdt.allowance(address(discoPool), address(registry)), 10e18);
        assertEq(cdt.balanceOf(address(revenue)), 0);
        assertEq(registry.totalPayments(address(discoPool)), 0);
    }

    function test_CurrentCuratorIncentivesReachRealPointsSystem() public {
        current.declareCuratorFee(1e17);
        // This fixture's original 1,000-share allocation is owned by the
        // curator (`address(this)`). Age that owned position across the full
        // skin window so the positive points assertion cannot be satisfied by
        // an unowned permissionless registry bond.
        vm.warp(block.timestamp + 90 days);
        cdt.mint(address(venue), 100e18);
        current.settleProtocolPayment();
        assertGt(points.userWeight(points.currentEpoch(), PointsSystem.Class.RiskManager, address(this)), 0);
    }
}
