// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract CanonicalPairedRevenueToken is ERC20 {
    uint256 public feeBps;

    constructor() ERC20("Paired", "PAIR") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFeeBps(uint256 next) external {
        feeBps = next;
    }

    function _update(address from, address to, uint256 value) internal override {
        uint256 fee = from != address(0) && to != address(0) ? value * feeBps / 10_000 : 0;
        if (fee != 0) super._update(from, address(0), fee);
        super._update(from, to, value - fee);
    }
}

contract CanonicalRevenueCdpMock {
    address public immutable liquidationEngine;

    constructor(address engine) {
        liquidationEngine = engine;
    }
}

contract CanonicalRevenueAllocatorMock {
    address public immutable cdp;

    constructor(address cdp_) {
        cdp = cdp_;
    }
}

contract AlternateRevenueRegistryMock {
    address public immutable curatorAllocator;
    address public immutable transmuter;

    constructor(address allocator_, address transmuter_) {
        curatorAllocator = allocator_;
        transmuter = transmuter_;
    }

    function trackedAum(address) external pure returns (uint256) {
        return 0;
    }
}

contract ExtraRevenueFactoryMock {
    mapping(address vault => bool recognized) public isFactoryVault;

    function setRecognized(address vault, bool recognized) external {
        isFactoryVault[vault] = recognized;
    }
}

contract ExtraFactoryRevenueCaller {
    address public immutable registry;
    address public immutable drawTracker;
    address public immutable revenueDistributor;
    address public immutable asset;

    constructor(address registry_, address drawTracker_, address revenueDistributor_, address asset_) {
        registry = registry_;
        drawTracker = drawTracker_;
        revenueDistributor = revenueDistributor_;
        asset = asset_;
    }

    function route(IERC20 paired, uint256 amount) external {
        paired.approve(revenueDistributor, amount);
        RevenueDistributor(revenueDistributor).recordPairedRevenue(amount);
    }
}

contract MalformedCuratorRegistryTransmuter {
    fallback() external {
        assembly ("memory-safe") {
            mstore(0, 1)
            return(31, 1)
        }
    }
}

/// @notice Real RevenueDistributor -> Transmuter custody tests for the dormant
///         automatic primary CuratorVault provenance branch.
contract RevenueDistributorCanonicalCuratorRevenueTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant WRONG_REVENUE_DISTRIBUTOR = address(0xBAD5EED);
    address internal constant WRONG_DRAW_TRACKER = address(0xBAD4A9);

    MembraneToken internal cdt;
    CanonicalPairedRevenueToken internal paired;
    RevenueDistributor internal distributor;
    Transmuter internal transmuter;
    CuratorRegistry internal registry;
    CuratorVaultFactory internal factory;
    CanonicalRevenueCdpMock internal cdp;
    CanonicalRevenueAllocatorMock internal allocator;

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new CanonicalPairedRevenueToken();
        cdp = new CanonicalRevenueCdpMock(address(this));
        allocator = new CanonicalRevenueAllocatorMock(address(cdp));

        distributor = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _split(), address(0), 0);
        transmuter = new Transmuter(
            OWNER,
            GOV,
            _transmuterConfig(address(distributor), address(cdp)),
            IERC20(address(cdt)),
            IERC20(address(paired))
        );
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));

        vm.startPrank(OWNER);
        distributor.initialize(address(cdp), address(0), address(transmuter));
        registry.initialize(address(distributor), address(factory), address(0), address(allocator));
        registry.setTransmuter(address(transmuter));
        transmuter.setCuratorRegistry(address(registry));
        vm.stopPrank();
    }

    function test_CanonicalListedPrimaryVaultRoutesExactNativeAmountWithoutAdminToggle() public {
        CuratorVault vault =
            _createOwnerlessVault(address(registry), address(transmuter), address(distributor), keccak256("canonical"));
        registry.list(address(vault));

        uint256 amount = 7_000_001;
        paired.mint(address(vault), amount);
        vm.prank(address(vault));
        paired.approve(address(distributor), amount);

        uint256 vaultBefore = paired.balanceOf(address(vault));
        uint256 transmuterBefore = paired.balanceOf(address(transmuter));
        vm.prank(address(vault));
        distributor.recordPairedRevenue(amount);

        assertEq(vaultBefore - paired.balanceOf(address(vault)), amount);
        assertEq(paired.balanceOf(address(transmuter)) - transmuterBefore, amount);
        assertEq(paired.balanceOf(address(distributor)), 0);
        assertEq(paired.allowance(address(distributor), address(transmuter)), 0);
        assertEq(transmuter.unallocatedPairedRevenue(), amount);
        assertFalse(distributor.transmuterOnlyRevenueSources(address(vault)));
    }

    function test_ExplicitAuthorizedSourceStillRoutes() public {
        uint256 amount = 3_000_007;
        paired.mint(address(this), amount);
        paired.approve(address(distributor), amount);
        vm.prank(OWNER);
        distributor.setTransmuterOnlyRevenueSource(address(this), true);

        distributor.recordPairedRevenue(amount);

        assertEq(paired.balanceOf(address(this)), 0);
        assertEq(paired.balanceOf(address(transmuter)), amount);
        assertEq(transmuter.unallocatedPairedRevenue(), amount);
    }

    function test_UnlistedPrimaryVaultIsRejectedBeforePull() public {
        CuratorVault vault =
            _createOwnerlessVault(address(registry), address(transmuter), address(distributor), keccak256("unlisted"));
        uint256 amount = 1_000_003;
        paired.mint(address(vault), amount);
        vm.prank(address(vault));
        paired.approve(address(distributor), amount);

        vm.prank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(vault)));
        distributor.recordPairedRevenue(amount);

        assertEq(paired.balanceOf(address(vault)), amount);
        assertEq(paired.balanceOf(address(transmuter)), 0);
        assertEq(transmuter.unallocatedPairedRevenue(), 0);
    }

    function test_ListedExtraFactoryCallerCannotMasqueradeAsPrimaryCuratorVault() public {
        ExtraRevenueFactoryMock extraFactory = new ExtraRevenueFactoryMock();
        ExtraFactoryRevenueCaller caller = new ExtraFactoryRevenueCaller(
            address(registry), address(transmuter), address(distributor), address(paired)
        );
        extraFactory.setRecognized(address(caller), true);
        vm.prank(OWNER);
        registry.addFactory(address(extraFactory));
        registry.list(address(caller));
        assertTrue(registry.isListed(address(caller)));

        uint256 amount = 2_000_009;
        paired.mint(address(caller), amount);
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(caller)));
        caller.route(IERC20(address(paired)), amount);

        assertEq(paired.balanceOf(address(caller)), amount);
        assertEq(transmuter.unallocatedPairedRevenue(), 0);
    }

    function test_PrimaryVaultBoundToDifferentRegistryIsRejected() public {
        AlternateRevenueRegistryMock alternate =
            new AlternateRevenueRegistryMock(address(allocator), address(transmuter));
        CuratorVault vault = _createOwnerlessVault(
            address(alternate), address(transmuter), address(distributor), keccak256("other-registry")
        );
        assertTrue(factory.isFactoryVault(address(vault)));
        assertFalse(registry.isListed(address(vault)));

        uint256 amount = 4_000_011;
        paired.mint(address(vault), amount);
        vm.prank(address(vault));
        paired.approve(address(distributor), amount);
        vm.prank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(vault)));
        distributor.recordPairedRevenue(amount);

        assertEq(paired.balanceOf(address(vault)), amount);
        assertEq(transmuter.unallocatedPairedRevenue(), 0);
    }

    function test_ListedPrimaryVaultWithWrongDistributorWireIsRejected() public {
        CuratorVault vault = _createOwnerlessVault(
            address(registry), address(transmuter), WRONG_REVENUE_DISTRIBUTOR, keccak256("wrong-distributor")
        );
        registry.list(address(vault));
        assertTrue(registry.isListed(address(vault)));

        uint256 amount = 5_000_013;
        paired.mint(address(vault), amount);
        vm.prank(address(vault));
        paired.approve(address(distributor), amount);
        vm.prank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(vault)));
        distributor.recordPairedRevenue(amount);

        assertEq(paired.balanceOf(address(vault)), amount);
        assertEq(transmuter.unallocatedPairedRevenue(), 0);
    }

    function test_PrimaryVaultWithWrongDrawTrackerIsRejected() public {
        CuratorVault vault = _createOwnerlessVault(
            address(registry), WRONG_DRAW_TRACKER, address(distributor), keccak256("wrong-draw-tracker")
        );
        assertTrue(factory.isCuratorVault(address(vault)));
        assertFalse(factory.isFactoryVault(address(vault)));
        assertFalse(registry.isListed(address(vault)));

        uint256 amount = 6_000_019;
        paired.mint(address(vault), amount);
        vm.prank(address(vault));
        paired.approve(address(distributor), amount);
        vm.prank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(vault)));
        distributor.recordPairedRevenue(amount);

        assertEq(paired.balanceOf(address(vault)), amount);
        assertEq(transmuter.unallocatedPairedRevenue(), 0);
    }

    function test_ListedPrimaryCdtVaultCannotRouteAsPairedRevenue() public {
        CuratorVault vault = _createOwnerlessVaultWithAsset(
            address(cdt), address(registry), address(transmuter), address(distributor), keccak256("wrong-asset")
        );
        registry.list(address(vault));
        assertTrue(registry.isListed(address(vault)));

        uint256 amount = 8e18 + 1;
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(address(vault), amount);
        vm.stopPrank();
        vm.prank(address(vault));
        cdt.approve(address(distributor), amount);
        vm.prank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(vault)));
        distributor.recordPairedRevenue(amount);

        assertEq(cdt.balanceOf(address(vault)), amount);
        assertEq(paired.balanceOf(address(transmuter)), 0);
        assertEq(transmuter.unallocatedPairedRevenue(), 0);
    }

    function test_OwnerfulPrimaryFactoryVaultIsRejected() public {
        CuratorVault vault = _createVault(
            address(paired), address(registry), address(transmuter), address(distributor), keccak256("ownerful")
        );
        assertTrue(factory.isCuratorVault(address(vault)));
        assertFalse(factory.isFactoryVault(address(vault)));
        assertFalse(registry.isListed(address(vault)));

        uint256 amount = 10_000_021;
        paired.mint(address(vault), amount);
        vm.prank(address(vault));
        paired.approve(address(distributor), amount);
        vm.prank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(vault)));
        distributor.recordPairedRevenue(amount);

        assertEq(paired.balanceOf(address(vault)), amount);
        assertEq(transmuter.unallocatedPairedRevenue(), 0);
    }

    function test_MalformedCanonicalGraphReturndataIsRejectedBeforePull() public {
        MalformedCuratorRegistryTransmuter malformed = new MalformedCuratorRegistryTransmuter();
        RevenueDistributor malformedDistributor =
            new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _split(), address(0), 0);
        vm.prank(OWNER);
        malformedDistributor.initialize(address(cdp), address(0), address(malformed));
        ExtraFactoryRevenueCaller caller = new ExtraFactoryRevenueCaller(
            address(registry), address(malformed), address(malformedDistributor), address(paired)
        );

        uint256 amount = 11_000_023;
        paired.mint(address(caller), amount);
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(caller)));
        caller.route(IERC20(address(paired)), amount);

        assertEq(paired.balanceOf(address(caller)), amount);
        assertEq(paired.balanceOf(address(malformedDistributor)), 0);
        assertEq(paired.balanceOf(address(malformed)), 0);
    }

    function test_CanonicalVaultFeeOnTransferPullRevertsAtomically() public {
        CuratorVault vault = _createOwnerlessVault(
            address(registry), address(transmuter), address(distributor), keccak256("fee-on-transfer")
        );
        registry.list(address(vault));

        uint256 amount = 9_000_017;
        paired.mint(address(vault), amount);
        paired.setFeeBps(100);
        vm.prank(address(vault));
        paired.approve(address(distributor), amount);

        uint256 expectedReceived = amount - amount / 100;
        vm.prank(address(vault));
        vm.expectRevert(
            abi.encodeWithSelector(RevenueDistributor.PairedTransferMismatch.selector, amount, expectedReceived)
        );
        distributor.recordPairedRevenue(amount);

        assertEq(paired.balanceOf(address(vault)), amount);
        assertEq(paired.balanceOf(address(distributor)), 0);
        assertEq(paired.balanceOf(address(transmuter)), 0);
        assertEq(transmuter.unallocatedPairedRevenue(), 0);
    }

    function _createOwnerlessVault(address vaultRegistry, address drawTracker, address revenueDistributor, bytes32 salt)
        internal
        returns (CuratorVault vault)
    {
        vault = _createOwnerlessVaultWithAsset(address(paired), vaultRegistry, drawTracker, revenueDistributor, salt);
    }

    function _createOwnerlessVaultWithAsset(
        address vaultAsset,
        address vaultRegistry,
        address drawTracker,
        address revenueDistributor,
        bytes32 salt
    ) internal returns (CuratorVault vault) {
        vault = _createVault(vaultAsset, vaultRegistry, drawTracker, revenueDistributor, salt);

        vm.startPrank(OWNER);
        vault.setCdpContract(address(cdp));
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
    }

    function _createVault(
        address vaultAsset,
        address vaultRegistry,
        address drawTracker,
        address revenueDistributor,
        bytes32 salt
    ) internal returns (CuratorVault vault) {
        CuratorVault.CoreParams memory params = CuratorVault.CoreParams({
            owner: OWNER,
            asset: vaultAsset,
            name: "Curator Paired Vault",
            symbol: "cvPAIR",
            cdt: address(cdt),
            registry: vaultRegistry,
            drawTracker: drawTracker,
            revenueDistributor: revenueDistributor,
            timelock: 1 days,
            bufferTargetWad: 0
        });
        vault = CuratorVault(payable(factory.createCuratorVault(params, salt)));
    }

    function _split() internal pure returns (RevenueDistributor.RevenueSplit memory) {
        return RevenueDistributor.RevenueSplit({
            disco_ratio: 16e16, junior_ratio: 50e16, senior_ratio: 30e16, reserve_ratio: 4e16
        });
    }

    function _transmuterConfig(address revenueDistributor, address cdpAddress)
        internal
        pure
        returns (Transmuter.TConfig memory)
    {
        return Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: cdpAddress,
            collateral_contract: address(0),
            acquisition_contract: address(0),
            revenue_distributor: revenueDistributor,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("PAIR"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: true,
            revenue_distributor_fee_percentage: 5e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }
}
