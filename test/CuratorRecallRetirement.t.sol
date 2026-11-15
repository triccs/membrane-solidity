// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract RecallToken is ERC20 {
    uint8 private immutable _tokenDecimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _tokenDecimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Narrow Cdp boundary around a real Registry/Allocator/Vault/Transmuter
///      graph. This test contract is the live liquidation-engine authority.
contract RecallCdpSource {
    address public immutable curatorAllocator;
    address public immutable liquidationEngine;

    constructor(address allocator_, address engine_) {
        curatorAllocator = allocator_;
        liquidationEngine = engine_;
    }

    function bindCuratorAllocation(uint256, address, address, address) external {}
    function syncCuratorPrincipal(uint256, address, address) external {}
}

/// @dev A listed extra-factory vault-shaped caller. It exposes the exact
///      selector under test, but has no canonical primary-factory provenance.
contract ExtraFactoryRecallCaller {
    address public immutable recognizedVault;

    constructor() {
        recognizedVault = address(this);
    }

    function isFactoryVault(address vault) external view returns (bool) {
        return vault == recognizedVault;
    }

    function convertRecall(Transmuter transmuter, IERC20 paired, uint256 amount) external returns (uint256) {
        paired.approve(address(transmuter), amount);
        return transmuter.convertRecallForVault(amount);
    }
}

/// @notice Stage 3.1 liquidation-recall regressions over real CuratorRegistry,
///         CuratorAllocator, CuratorVaultFactory, CuratorVault, and Transmuter
///         organs. Only the Cdp/engine caller boundary is a narrow test seam.
contract CuratorRecallRetirementTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOVERNANCE = address(0xBEEF);
    address internal constant CURATOR = address(0xCA);
    address internal constant ALICE = address(0xA11);
    uint256 internal constant USAGE_FEE = 5e16;

    struct Env {
        RecallToken cdt;
        RecallToken paired;
        CuratorRegistry registry;
        CuratorAllocator allocator;
        CuratorVaultFactory factory;
        Transmuter transmuter;
        CuratorVault vault;
        CuratorBondEscrow escrow;
        uint256 scale;
    }

    Env internal env;

    function setUp() public {
        vm.warp(1 days);
        env = _deploy(6, bytes32("recall-six"));
    }

    /// @notice Instance regression: a recall larger than live exposure retires
    ///         the exact exposure, converts the unencumbered remainder, and
    ///         charges neither leg the public utilization fee.
    function test_RecallRetiresExactExposureAndConvertsRemainderFeeFree() public {
        _deposit(env, 60e6);
        _draw(env, 40e6);
        env.cdt.mint(address(env.transmuter), 20e18);

        uint256 receiverBefore = env.cdt.balanceOf(address(this));
        uint256 publicUtilBefore = env.transmuter.cumulativePairedSwappedIn();
        uint256 sharesBefore = env.vault.balanceOf(ALICE);

        uint256 sent = env.vault.repayUserDebt(ALICE, 100e18);

        assertEq(sent, 60e18, "partial request service equals actual paired recall");
        assertEq(env.cdt.balanceOf(address(this)) - receiverBefore, 60e18, "exact fee-free CDT delivered");
        assertEq(env.transmuter.currentUtilizationFeeWad(), USAGE_FEE, "public fee is live for the negative control");
        assertEq(env.transmuter.retiredOf(address(env.vault)), 40e18, "only live exposure retired");
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 0, "live exposure closed exactly");
        assertEq(env.registry.redemptionExposure(address(env.vault)), 0, "registry cache closed atomically");
        assertEq(
            env.transmuter.cumulativePairedSwappedIn(), publicUtilBefore, "recall never touched public utilization"
        );
        assertEq(env.transmuter.pendingPairedRevenue(), 0, "no paired fee routed");
        assertEq(env.transmuter.undistributedFees(), 0, "no CDT fee accrued");
        assertLt(env.vault.balanceOf(ALICE), sharesBefore, "successful recall burns shares");
        assertEq(env.vault.depositPrincipal(ALICE), 0, "full actual claim consumes principal");
    }

    /// @notice Partial service may retire only the paired value actually
    ///         converted; remaining live exposure stays open.
    function test_PartialServiceReducesExposureOnlyByActualConvertedValue() public {
        _deposit(env, 25e6);
        _draw(env, 40e6);

        uint256 sent = env.vault.repayUserDebt(ALICE, 100e18);

        assertEq(sent, 25e18, "service is capped to the user's actual claim");
        assertEq(env.transmuter.retiredOf(address(env.vault)), 25e18, "retirement equals actual paired consumed");
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 15e18, "unserved exposure remains live");
        assertEq(env.registry.redemptionExposure(address(env.vault)), 15e18, "registry mirrors remaining exposure");
    }

    function test_ZeroRecallPreservesSharesPrincipalAndExposure() public {
        _deposit(env, 25e6);
        _draw(env, 10e6);
        uint256 sharesBefore = env.vault.balanceOf(ALICE);
        uint256 principalBefore = env.vault.depositPrincipal(ALICE);

        assertEq(env.vault.repayUserDebt(ALICE, 0), 0);
        assertEq(env.vault.balanceOf(ALICE), sharesBefore);
        assertEq(env.vault.depositPrincipal(ALICE), principalBefore);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 10e18);
        assertEq(env.transmuter.retiredOf(address(env.vault)), 0);
    }

    /// @notice The retirement leg succeeds locally before the unencumbered
    ///         conversion discovers insufficient CDT. The later failure must
    ///         roll the entire transaction back, including exposure and shares.
    function test_DownstreamRecallConversionFailureRollsBackEverything() public {
        _deposit(env, 60e6);
        _draw(env, 40e6); // leaves exactly 40 CDT in the Transmuter

        uint256 sharesBefore = env.vault.balanceOf(ALICE);
        uint256 principalBefore = env.vault.depositPrincipal(ALICE);
        uint256 vaultPairedBefore = env.paired.balanceOf(address(env.vault));
        uint256 transmuterPairedBefore = env.paired.balanceOf(address(env.transmuter));
        uint256 transmuterCdtBefore = env.cdt.balanceOf(address(env.transmuter));

        vm.expectRevert();
        env.vault.repayUserDebt(ALICE, 100e18);

        assertEq(env.vault.balanceOf(ALICE), sharesBefore, "shares rolled back");
        assertEq(env.vault.depositPrincipal(ALICE), principalBefore, "principal rolled back");
        assertEq(env.transmuter.retiredOf(address(env.vault)), 0, "retired ledger rolled back");
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 40e18, "live exposure rolled back");
        assertEq(env.registry.redemptionExposure(address(env.vault)), 40e18, "registry cache rolled back");
        assertEq(env.paired.balanceOf(address(env.vault)), vaultPairedBefore, "vault paired balance rolled back");
        assertEq(env.paired.balanceOf(address(env.transmuter)), transmuterPairedBefore, "paired pull rolled back");
        assertEq(env.cdt.balanceOf(address(env.transmuter)), transmuterCdtBefore, "CDT delivery rolled back");
    }

    /// @notice Hard registry-sync failure is downstream of Transmuter transfer
    ///         and retirement accounting; all of it remains atomic.
    function test_ExposureSyncFailureRollsBackRetirementSharesAndPrincipal() public {
        _deposit(env, 25e6);
        _draw(env, 25e6);
        uint256 sharesBefore = env.vault.balanceOf(ALICE);
        uint256 principalBefore = env.vault.depositPrincipal(ALICE);

        vm.mockCallRevert(
            address(env.registry),
            abi.encodeWithSelector(env.registry.syncRedemptionExposure.selector, address(env.vault), uint256(0)),
            "sync failed"
        );
        vm.expectRevert("sync failed");
        env.vault.repayUserDebt(ALICE, 25e18);
        vm.clearMockedCalls();

        assertEq(env.vault.balanceOf(ALICE), sharesBefore);
        assertEq(env.vault.depositPrincipal(ALICE), principalBefore);
        assertEq(env.transmuter.retiredOf(address(env.vault)), 0);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), 25e18);
        assertEq(env.registry.redemptionExposure(address(env.vault)), 25e18);
    }

    /// @notice Bug-class detector: for arbitrary actual paired service and live
    ///         exposure, retirement is exactly min(actual, exposure), while
    ///         public utilization remains unchanged. This fails on both the old
    ///         all-public route and an all-retirement over-close mutant.
    function testFuzz_ClassDetector_RetirementEqualsMinActualAndExposure(uint32 actualSeed, uint32 exposureSeed)
        public
    {
        uint256 actualNative = bound(uint256(actualSeed), 1, 100e6);
        uint256 exposureNative = bound(uint256(exposureSeed), 1, 100e6);
        _deposit(env, actualNative);
        _draw(env, exposureNative);
        if (actualNative > exposureNative) {
            env.cdt.mint(address(env.transmuter), (actualNative - exposureNative) * env.scale);
        }

        uint256 utilizationBefore = env.transmuter.cumulativePairedSwappedIn();
        env.vault.repayUserDebt(ALICE, type(uint256).max);

        uint256 expectedRetiredNative = actualNative < exposureNative ? actualNative : exposureNative;
        uint256 expectedRetired = expectedRetiredNative * env.scale;
        assertEq(env.transmuter.retiredOf(address(env.vault)), expectedRetired);
        assertEq(env.transmuter.liveVaultExposure(address(env.vault)), exposureNative * env.scale - expectedRetired);
        assertEq(env.transmuter.cumulativePairedSwappedIn(), utilizationBefore);
    }

    /// @notice Negative control for the bug class: the public paired→CDT path
    ///         charges the configured fee and consumes public utilization.
    ///         Liquidation recall must therefore never route through it.
    function test_NegativeControl_PublicPathChargesFeeAndUtilization() public {
        uint256 pairedIn = 10e6;
        uint256 grossCdt = pairedIn * env.scale;
        env.paired.mint(ALICE, pairedIn);
        env.cdt.mint(address(env.transmuter), grossCdt);

        vm.startPrank(ALICE);
        env.paired.approve(address(env.transmuter), pairedIn);
        (uint256 cdtOut,) = env.transmuter.transmute(false, pairedIn, ALICE);
        vm.stopPrank();

        assertLt(cdtOut, grossCdt, "public path charges the live utilization fee");
        assertGt(env.transmuter.cumulativePairedSwappedIn(), 0, "public path consumes utilization");
        assertEq(env.transmuter.retiredOf(address(env.vault)), 0, "public path cannot retire vault exposure");
    }

    /// @notice Authorization regression: Registry listing through an approved
    ///         extra factory does not grant the primary CuratorVault-only,
    ///         fee-free liquidation-recall conversion capability.
    function test_ListedExtraFactoryCallerCannotConvertRecall() public {
        ExtraFactoryRecallCaller extra = new ExtraFactoryRecallCaller();
        vm.startPrank(OWNER);
        env.registry.addFactory(address(extra));
        vm.stopPrank();
        env.registry.list(address(extra));

        uint256 pairedIn = 10e6;
        env.paired.mint(address(extra), pairedIn);
        env.cdt.mint(address(env.transmuter), pairedIn * env.scale);

        vm.expectRevert(abi.encodeWithSelector(Transmuter.NotPrimaryCuratorVault.selector, address(extra)));
        extra.convertRecall(env.transmuter, IERC20(address(env.paired)), pairedIn);

        assertEq(env.paired.balanceOf(address(extra)), pairedIn, "rejected caller keeps paired funds");
        assertEq(env.cdt.balanceOf(address(extra)), 0, "rejected caller receives no fee-free CDT");
        assertEq(env.transmuter.cumulativePairedSwappedIn(), 0, "rejection leaves utilization untouched");
    }

    function test_RecallRetirementIsExactAtDecimalBoundaries() public {
        _assertDecimalBoundary(_deploy(0, bytes32("recall-zero")), 3, 2);
        _assertDecimalBoundary(_deploy(18, bytes32("recall-eighteen")), 3e18, 2e18);
    }

    function _assertDecimalBoundary(Env memory target, uint256 actualNative, uint256 exposureNative) internal {
        _deposit(target, actualNative);
        _draw(target, exposureNative);
        target.cdt.mint(address(target.transmuter), (actualNative - exposureNative) * target.scale);

        uint256 sent = target.vault.repayUserDebt(ALICE, type(uint256).max);

        assertEq(sent, actualNative * target.scale);
        assertEq(target.transmuter.retiredOf(address(target.vault)), exposureNative * target.scale);
        assertEq(target.transmuter.liveVaultExposure(address(target.vault)), 0);
        assertEq(target.transmuter.cumulativePairedSwappedIn(), 0);
    }

    function _deposit(Env memory target, uint256 nativeAmount) internal {
        target.paired.mint(ALICE, nativeAmount);
        vm.startPrank(ALICE);
        target.paired.approve(address(target.allocator), nativeAmount);
        target.allocator.allocate(1, address(target.vault), nativeAmount);
        vm.stopPrank();
    }

    function _draw(Env memory target, uint256 nativeAmount) internal {
        uint256 canonicalAmount = nativeAmount * target.scale;
        target.cdt.mint(address(target.vault), canonicalAmount);
        target.paired.mint(address(target.transmuter), nativeAmount);
        vm.prank(address(target.vault));
        target.cdt.approve(address(target.transmuter), canonicalAmount);
        vm.prank(address(target.vault));
        target.transmuter.drawForVault(canonicalAmount);
    }

    function _deploy(uint8 pairedDecimals, bytes32 salt) internal returns (Env memory target) {
        target.cdt = new RecallToken("Credit", "CDT", 18);
        target.paired = new RecallToken("Paired", "PAIR", pairedDecimals);
        target.scale = 10 ** (18 - pairedDecimals);
        target.factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        target.registry = new CuratorRegistry(OWNER, GOVERNANCE, IERC20(address(target.cdt)));
        target.allocator = new CuratorAllocator(target.registry, address(target.cdt), address(target.paired));
        RecallCdpSource cdp = new RecallCdpSource(address(target.allocator), address(this));
        target.transmuter = new Transmuter(
            OWNER, GOVERNANCE, _config(address(cdp)), IERC20(address(target.cdt)), IERC20(address(target.paired))
        );

        vm.startPrank(OWNER);
        target.registry.initialize(address(this), address(target.factory), address(0), address(target.allocator));
        target.registry.setTransmuter(address(target.transmuter));
        target.allocator.setCdp(address(cdp));
        target.transmuter.setCuratorRegistry(address(target.registry));
        vm.stopPrank();

        CuratorVault.CoreParams memory params = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(target.paired),
            name: "Recall Vault",
            symbol: "rcv",
            cdt: address(target.cdt),
            registry: address(target.registry),
            drawTracker: address(target.transmuter),
            revenueDistributor: address(this),
            timelock: 1 days,
            bufferTargetWad: 0
        });
        target.vault = CuratorVault(payable(target.factory.createCuratorVault(params, salt)));

        vm.startPrank(OWNER);
        target.vault.setCdpContract(address(cdp));
        target.vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        target.vault.acceptCurator();
        vm.prank(OWNER);
        target.vault.renounceOwnership();
        target.registry.list(address(target.vault));
        target.escrow = CuratorBondEscrow(target.factory.bondEscrowOf(address(target.vault)));

        uint256 bond = target.escrow.requiredBondForAum(100e18);
        uint256 bridge = target.escrow.requiredBridgeForAum(100e18);
        target.paired.mint(CURATOR, bond + bridge);
        vm.startPrank(CURATOR);
        target.paired.approve(address(target.escrow), bond + bridge);
        target.escrow.contribute(bond);
        target.escrow.contributeBridge(bridge);
        vm.stopPrank();
    }

    function _config(address cdp) internal pure returns (Transmuter.TConfig memory cfg) {
        cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: cdp,
            collateral_contract: address(0),
            acquisition_contract: address(0),
            revenue_distributor: address(0xD157),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("PAIR"),
            usage_fee: USAGE_FEE,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 0,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }
}
