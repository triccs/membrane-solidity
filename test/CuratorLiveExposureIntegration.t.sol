// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

contract ExposureFactory {
    mapping(address => bool) public isFactoryVault;

    function isCuratorVault(address) external pure returns (bool) {
        return false;
    }

    function carryLedgerOf(address) external pure returns (address) {
        return address(0);
    }

    function recognize(address vault) external {
        isFactoryVault[vault] = true;
    }
}

contract ExposureRevenueSink {
    function recordRevenue(bytes32, uint256) external {}
}

/// @dev Ownerless, immutable test template for the Registry/Transmuter seam.
///      CuratorVault service itself is exercised in its dedicated integration
///      suite; this fixture keeps the exposure lifecycle production-faithful.
contract ExposureVault {
    IERC20 public immutable cdt;
    IERC20 public immutable paired;
    address public immutable asset;
    bool public immutable redemptionCapable;

    constructor(IERC20 cdt_, IERC20 paired_, bool capable_) {
        cdt = cdt_;
        paired = paired_;
        asset = address(paired_);
        redemptionCapable = capable_;
    }

    function draw(Transmuter transmuter, uint256 amount) external returns (uint256) {
        cdt.approve(address(transmuter), amount);
        return transmuter.drawForVault(amount);
    }

    function retire(Transmuter transmuter, uint256 amount) external returns (uint256) {
        paired.approve(address(transmuter), amount);
        return transmuter.retireForVault(amount);
    }
}

contract CuratorLiveExposureIntegrationTest is Test {
    using stdStorage for StdStorage;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    MembraneToken internal cdt;
    MembraneToken internal paired;
    CuratorRegistry internal registry;
    Transmuter internal transmuter;
    RedemptionEngine internal engine;
    ExposureFactory internal factory;
    ExposureVault internal vault;

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("USDC", "USDC", OWNER);
        factory = new ExposureFactory();
        ExposureFactory primaryFactory = new ExposureFactory();
        ExposureRevenueSink sink = new ExposureRevenueSink();

        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(0),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(sink),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 0,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 0,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        transmuter = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        engine = new RedemptionEngine(address(registry), address(cdt), address(paired), address(transmuter));

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        paired.grantRole(paired.MINTER_ROLE(), OWNER);
        registry.initialize(address(sink), address(primaryFactory), address(engine), address(this));
        registry.addFactory(address(factory));
        registry.setTransmuter(address(transmuter));
        transmuter.setCuratorRegistry(address(registry));
        vm.stopPrank();

        vault = new ExposureVault(IERC20(address(cdt)), IERC20(address(paired)), true);
        factory.recognize(address(vault));
        registry.list(address(vault));

        vm.startPrank(OWNER);
        cdt.mint(address(vault), 1000e18);
        paired.mint(address(transmuter), 1000e18);
        vm.stopPrank();
    }

    function test_LiveExposureDrivesRedemptionWhileTrackedAumDoesNot() public {
        registry.creditAum(address(vault), 100e18);
        assertEq(registry.trackedAum(address(vault)), 100e18);
        assertEq(registry.redemptionExposure(address(vault)), 0);
        assertFalse(registry.inRedemptionSet(address(vault)));

        _importExposure(vault, 80e18);
        assertEq(transmuter.liveVaultExposure(address(vault)), 80e18);
        assertEq(registry.redemptionExposure(address(vault)), 80e18);
        assertEq(registry.redemptionBucketAum(0), 80e18);

        registry.creditAum(address(vault), 10e18);
        registry.debitAum(address(vault), 55e18);
        assertEq(registry.trackedAum(address(vault)), 55e18);
        assertEq(registry.redemptionExposure(address(vault)), 80e18);
        assertEq(registry.redemptionBucketAum(0), 80e18);
    }

    function test_MigratedRetireRedeemLifecycleLeavesNoGhostWeightAndCannotRedrawWithoutEscrow() public {
        _importExposure(vault, 100e18);
        vm.startPrank(OWNER);
        paired.mint(address(vault), 100e18);
        cdt.mint(address(transmuter), 100e18);
        vm.stopPrank();
        vault.retire(transmuter, 25e18);
        assertEq(registry.redemptionExposure(address(vault)), 75e18);

        vm.prank(address(engine));
        transmuter.recordVaultRedemption(address(vault), 40e18);
        assertEq(registry.redemptionExposure(address(vault)), 35e18);

        vault.retire(transmuter, 35e18);
        assertEq(registry.redemptionExposure(address(vault)), 0);
        assertFalse(registry.inRedemptionSet(address(vault)));
        assertEq(registry.redemptionBucketAum(0), 0);

        vm.expectRevert(CuratorRegistry.BondEscrowReadFailed.selector);
        vault.draw(transmuter, 60e18);
        assertEq(registry.redemptionExposure(address(vault)), 0);
        assertFalse(registry.inRedemptionSet(address(vault)));
        assertEq(registry.redemptionBucketAum(0), 0);
    }

    function test_DeclarationDoesNotMoveObservedRateBandOrExposure() public {
        _importExposure(vault, 70e18);
        vm.prank(address(vault));
        registry.declareRate(address(vault), 3e16);

        uint256 bucket = registry.bucketOf(address(vault));
        assertEq(bucket, 0, "declaration is an obligation, not observed rank");
        assertEq(registry.redemptionBucketAum(bucket), 70e18);
        (address[] memory members, uint256[] memory exposure,) = registry.redemptionBucketSlice(bucket, 0, 32);
        assertEq(members.length, 1);
        assertEq(members[0], address(vault));
        assertEq(exposure[0], 70e18);
    }

    function test_IncapableVaultCannotDrawButCanRetireMigratedExposure() public {
        ExposureVault incapable = new ExposureVault(IERC20(address(cdt)), IERC20(address(paired)), false);
        factory.recognize(address(incapable));
        registry.list(address(incapable));

        vm.prank(OWNER);
        cdt.mint(address(incapable), 50e18);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.VaultNotRedemptionCapable.selector, address(incapable)));
        incapable.draw(transmuter, 50e18);
        assertEq(transmuter.drawnOf(address(incapable)), 0);

        // Model exposure imported during a migration: retirement must remain
        // available even when new draws are disabled for the static class.
        stdstore.target(address(transmuter)).sig(transmuter.drawnOf.selector).with_key(address(incapable))
            .checked_write(50e18);
        vm.prank(address(transmuter));
        registry.syncRedemptionExposure(address(incapable), 50e18);
        assertFalse(registry.inRedemptionSet(address(incapable)), "incapable vault is never assigned");

        vm.startPrank(OWNER);
        paired.mint(address(incapable), 50e18);
        cdt.mint(address(transmuter), 50e18);
        vm.stopPrank();
        incapable.retire(transmuter, 50e18);
        assertEq(transmuter.liveVaultExposure(address(incapable)), 0);
        assertEq(registry.redemptionExposure(address(incapable)), 0);
    }

    function _importExposure(ExposureVault target, uint256 amount) internal {
        stdstore.target(address(transmuter)).sig(transmuter.drawnOf.selector).with_key(address(target))
            .checked_write(amount);
        vm.prank(address(transmuter));
        registry.syncRedemptionExposure(address(target), amount);
    }
}
