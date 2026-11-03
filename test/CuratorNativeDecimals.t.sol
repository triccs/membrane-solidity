// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {VaultLens} from "../contracts/lens/VaultLens.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {ITransmuterDrawTracker} from "../contracts/interfaces/ITransmuterDrawTracker.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorIncentiveFacet
} from "./mocks/MockDeploymentVaultProvenance.sol";
import {MockRegistry, MockToken, MockVenue} from "./CuratorVault.t.sol";

contract NativeDecimalsToken is ERC20 {
    uint8 private immutable _nativeDecimals;

    constructor(uint8 decimals_) ERC20("Paired", "PAIR") {
        _nativeDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _nativeDecimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract NativeDecimalsRegistry is MockRegistry {
    address public owner;

    constructor(address owner_) {
        owner = owner_;
    }
}

contract NativeDecimalsDrawTracker is ITransmuterDrawTracker {
    MockToken public immutable cdt;
    NativeDecimalsToken public immutable paired;
    uint256 public immutable pairedScale;
    uint256 public cumulativePairedDeposited = type(uint128).max;
    uint256 public cumulativePairedSwappedIn;
    uint256 public seniorRefillEscrow;
    mapping(address => uint256) public drawn;
    mapping(address => uint256) public retired;

    constructor(MockToken cdt_, NativeDecimalsToken paired_) {
        cdt = cdt_;
        paired = paired_;
        pairedScale = 10 ** (18 - paired_.decimals());
    }

    function setLpFloor(uint256 depositedNative, uint256 swappedNative) external {
        cumulativePairedDeposited = depositedNative;
        cumulativePairedSwappedIn = swappedNative;
    }

    function drawForVault(uint256 cdtIn) external returns (uint256 pairedOut) {
        cdt.transferFrom(msg.sender, address(this), cdtIn);
        pairedOut = cdtIn / pairedScale;
        drawn[msg.sender] += cdtIn;
        paired.mint(msg.sender, pairedOut);
    }

    function retireForVault(uint256 pairedIn) external returns (uint256 cdtOut) {
        paired.transferFrom(msg.sender, address(this), pairedIn);
        cdtOut = pairedIn * pairedScale;
        retired[msg.sender] += cdtOut;
        cdt.mint(msg.sender, cdtOut);
    }

    function convertRecallForVault(uint256 pairedIn) external returns (uint256 cdtOut) {
        paired.transferFrom(msg.sender, address(this), pairedIn);
        cdtOut = pairedIn * pairedScale;
        cdt.mint(msg.sender, cdtOut);
    }

    function transmute(bool cdtIn, uint256 amount, address recipient) external returns (uint256 received, uint256 fee) {
        address to = recipient == address(0) ? msg.sender : recipient;
        if (cdtIn) {
            cdt.transferFrom(msg.sender, address(this), amount);
            received = amount / pairedScale;
            paired.mint(to, received);
        } else {
            paired.transferFrom(msg.sender, address(this), amount);
            received = amount * pairedScale;
            cumulativePairedSwappedIn += amount;
            cdt.mint(to, received);
        }
    }

    function drawnOf(address vault) external view returns (uint256) {
        return drawn[vault];
    }

    function retiredOf(address vault) external view returns (uint256) {
        return retired[vault];
    }

    function liveVaultExposure(address vault) external view returns (uint256) {
        uint256 d = drawn[vault];
        uint256 r = retired[vault];
        return d > r ? d - r : 0;
    }

    function currentUtilizationFeeWad() external pure returns (uint256) {
        return 0;
    }
}

contract NativeDecimalsEngine {
    address public immutable servedAsset;
    MockToken public immutable cdt;

    constructor(address servedAsset_, MockToken cdt_) {
        servedAsset = servedAsset_;
        cdt = cdt_;
    }

    function serve(CuratorVault vault, uint256 nativeRequested, uint256 canonicalCdt, address receiver)
        external
        returns (uint256)
    {
        cdt.approve(address(vault), canonicalCdt);
        return vault.serveRedemption(nativeRequested, canonicalCdt, receiver);
    }

    function repay(CuratorVault vault, address user, uint256 canonicalAmount) external returns (uint256) {
        return vault.repayUserDebt(user, canonicalAmount);
    }
}

contract NativeDecimalsCdp {
    address public immutable curatorAllocator;
    address public immutable liquidationEngine;

    constructor(address allocator_, address engine_) {
        curatorAllocator = allocator_;
        liquidationEngine = engine_;
    }

    function bindCuratorAllocation(uint256, address, address, address) external {}
    function syncCuratorPrincipal(uint256, address, address) external {}
}

contract CuratorNativeDecimalsTest is Test {
    using stdStorage for StdStorage;
    address internal constant OWNER = address(0xA11CE);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALICE = address(0xA11);
    address internal constant REVENUE = address(0xD15A);
    uint256 internal constant SCALE = 1e12;

    MockToken internal cdt;
    NativeDecimalsToken internal paired;
    NativeDecimalsRegistry internal registry;
    CuratorAllocator internal allocator;
    NativeDecimalsDrawTracker internal tracker;
    NativeDecimalsEngine internal engine;
    CuratorVault internal vault;
    MockVenue internal venue;

    function setUp() public {
        cdt = new MockToken("CDT", "CDT");
        paired = new NativeDecimalsToken(6);
        registry = new NativeDecimalsRegistry(OWNER);
        registry.setCdt(address(cdt));
        registry.setRevenueDistributor(REVENUE);
        allocator = new CuratorAllocator(registry, address(cdt), address(paired));
        registry.setCuratorAllocator(address(allocator));
        tracker = new NativeDecimalsDrawTracker(cdt, paired);
        registry.setTransmuter(address(tracker));
        engine = new NativeDecimalsEngine(address(paired), cdt);
        registry.wireEngine(address(engine));
        vault = new CuratorVault(
            CuratorVault.CoreParams({
                owner: OWNER,
                asset: address(paired),
                name: "Native Curator Vault",
                symbol: "nCV",
                cdt: address(cdt),
                registry: address(registry),
                drawTracker: address(tracker),
                revenueDistributor: REVENUE,
                timelock: 1 days,
                bufferTargetWad: 0
            }),
            address(new AllowAllDeploymentVaultProvenance()),
            deployCuratorIncentiveFacet()
        );

        venue = new MockVenue(IERC20(address(paired)));
        vm.prank(OWNER);
        vault.setCurator(CURATOR);
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.setIsAllocator(address(this), true);
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 1_000_000e6);
        vm.warp(block.timestamp + 1 days);
        vault.acceptCap(address(venue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        vault.setSupplyQueue(queue);

        paired.mint(ALICE, 100e6);
        vm.startPrank(ALICE);
        paired.approve(address(allocator), 100e6);
        allocator.allocate(address(vault), 100e6);
        vm.stopPrank();
        cdt.mint(address(engine), 200e18);
        cdt.mint(address(tracker), 200e18);
    }

    function test_AllocatorPrincipalAumAndVaultNavUseTheirDeclaredUnits() public view {
        assertEq(vault.totalAssets(), 100e6, "ERC4626 NAV stays native");
        assertEq(vault.depositPrincipal(ALICE), 100e18, "vault principal is canonical");
        assertEq(allocator.principalOf(ALICE, address(vault)), 100e18, "allocator principal is canonical");
        assertEq(registry.trackedAum(address(vault)), 100e18, "registry AUM is canonical");
        assertEq(venue.totalAssets(), 100e6, "venue accounting stays native");
    }

    function test_RedemptionAndBufferRebalancePreserveNativeNavAndBaseline() public {
        uint256 baseline = vault.lastSettledAssets();
        uint256 served = engine.serve(vault, 40e6, 40e18, ALICE);

        assertEq(served, 40e6);
        assertEq(vault.cdtBufferLedger(), 40e18);
        assertEq(vault.totalAssets(), 100e6);
        assertEq(vault.lastSettledAssets(), baseline, "aligned redemption is baseline-neutral");

        stdstore.target(address(vault)).sig(vault.cdtBufferLedger.selector).checked_write(40e18 + 7);
        cdt.mint(address(vault), 7);

        vm.prank(CURATOR);
        vault.setBufferTargetWad(0.2e18);
        vault.rebalanceBuffer();

        assertEq(vault.cdtBufferLedger(), 20e18 + 7, "sub-scale dust remains in the buffer ledger");
        assertEq(vault.totalAssets(), 100e6);
        assertEq(cdt.allowance(address(vault), address(tracker)), 0, "draw approval cleared");
    }

    function test_LensAprPreviewUsesNativeSixDecimalAllowance() public {
        paired.mint(address(venue), 100e6);
        registry.setAprAllowance(address(vault), 10e18, 0);

        VaultLens lens = new VaultLens();
        assertEq(lens.pendingProtocolPayment(address(vault)), 10e6);
        assertEq(vault.assetDecimals(), 6);

        uint256 revenueBefore = cdt.balanceOf(REVENUE);
        vault.settleProtocolPayment();

        assertEq(registry.totalConsumed(), 10e18);
        assertEq(registry.totalRecorded(address(vault)), 10e18);
        assertEq(cdt.balanceOf(REVENUE) - revenueBefore, 10e18, "actual CDT recipient delta");
        assertEq(vault.owedProtocol(), 0);
    }

    function test_AprAllowanceIsConsumedCanonicallyWhileArrearsStayNative() public {
        paired.mint(address(venue), 10e6);
        registry.setAprAllowance(address(vault), 5e18, 0);

        vault.settleProtocolPayment();

        assertEq(registry.totalConsumed(), 5e18, "registry allowance consumption is canonical");
        assertEq(registry.totalRecorded(address(vault)), 5e18, "CDT payment is canonical");
        assertEq(vault.owedProtocol(), 0);
        assertEq(vault.totalAssets(), 105e6, "shareholder NAV remains native");
        assertEq(paired.allowance(address(vault), address(tracker)), 0, "swap approval cleared");
    }

    function test_RetrievableAndRepayConvertClaimGatherAndSpendExactlyOnce() public {
        NativeDecimalsCdp cdp = new NativeDecimalsCdp(address(allocator), address(engine));
        vm.prank(OWNER);
        allocator.setCdp(address(cdp));
        vm.prank(OWNER);
        vault.setCdpContract(address(cdp));

        assertEq(vault.retrievableCdt(ALICE), 95e18);
        uint256 engineBefore = cdt.balanceOf(address(engine));
        uint256 sent = engine.repay(vault, ALICE, 25e18);

        assertEq(sent, 25e18);
        assertEq(cdt.balanceOf(address(engine)) - engineBefore, 25e18);
        assertEq(vault.totalAssets(), 75e6);
        assertEq(vault.depositPrincipal(ALICE), 75e18);
        assertEq(vault.coverageOf(ALICE), 75e18);
        assertEq(paired.allowance(address(vault), address(tracker)), 0);
    }

    function test_RetrievableScalesNativeLpFloorOnlyAfterApplyingTheFloor() public {
        tracker.setLpFloor(12e6, 2e6);
        assertEq(vault.retrievableCdt(ALICE), 9.5e18, "10 native paired units less max fee, then scaled");
    }

    function test_SubNativeRecallDoesNotOverpayAndRetainsConversionDust() public {
        NativeDecimalsCdp cdp = new NativeDecimalsCdp(address(allocator), address(engine));
        vm.prank(OWNER);
        allocator.setCdp(address(cdp));
        vm.prank(OWNER);
        vault.setCdpContract(address(cdp));

        uint256 before = cdt.balanceOf(address(engine));
        assertEq(engine.repay(vault, ALICE, 1), 1);
        assertEq(cdt.balanceOf(address(engine)) - before, 1, "never overpays canonical request");
        assertEq(vault.cdtBufferLedger(), SCALE - 1, "unspent canonical conversion dust stays buffered");
        assertEq(paired.allowance(address(vault), address(tracker)), 0);
    }

    function test_AllocatorAcceptsEverySupportedPairedDecimalBoundary() public {
        uint8[7] memory supported = [uint8(0), 1, 6, 8, 12, 17, 18];
        for (uint256 i; i < supported.length; ++i) {
            NativeDecimalsToken token = new NativeDecimalsToken(supported[i]);
            CuratorAllocator candidate = new CuratorAllocator(registry, address(cdt), address(token));
            assertTrue(address(candidate) != address(0));
        }
    }

    function test_AllocatorAcceptsHighDecimalsThroughSeventySevenAndRejectsSeventyEight() public {
        uint8[3] memory supported = [uint8(19), 24, 77];
        for (uint256 i; i < supported.length; ++i) {
            NativeDecimalsToken token = new NativeDecimalsToken(supported[i]);
            CuratorAllocator candidate = new CuratorAllocator(registry, address(cdt), address(token));
            assertTrue(address(candidate) != address(0));
        }

        NativeDecimalsToken token78 = new NativeDecimalsToken(78);
        vm.expectRevert(abi.encodeWithSelector(CuratorAllocator.InvalidDecimals.selector, address(token78), uint8(78)));
        new CuratorAllocator(registry, address(cdt), address(token78));
    }
}
