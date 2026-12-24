// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {ICollateral} from "../contracts/interfaces/IPhaseD.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {ICuratorBondEscrow} from "../contracts/interfaces/ICuratorBondEscrow.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

/// @notice Minimal Collateral mock — every asset is valid, never onboarding.
contract DTMockCollateral is ICollateral {
    function requireWithdrawAllowed(bytes32) external pure {}
    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}

    function currentMaxLTV(bytes32) external pure returns (uint256) {
        return 0;
    }

    function isAssetInOnboarding(bytes32) external pure returns (bool) {
        return false;
    }

    function isValidCollateral(bytes32) external pure returns (bool) {
        return true;
    }
}

contract DTMockBondEscrow {
    function enforceCoverage(uint256) external pure {}
    function enforceCoverage(uint256, uint256) external pure {}
}

contract RawExposureCdp {
    address public immutable liquidationEngine = address(this);
}

contract RawExposureAllocator {
    address public immutable cdp;
    // Paired identity: CuratorVaultFactory._assertOrganIdentity reads these
    // from the registry's allocator, as it does from the real CuratorAllocator.
    address public immutable pairedAsset;
    uint8 public immutable pairedAssetDecimals;
    uint256 public immutable pairedScale;

    constructor(address cdp_, address pairedAsset_, uint8 pairedAssetDecimals_, uint256 pairedScale_) {
        cdp = cdp_;
        pairedAsset = pairedAsset_;
        pairedAssetDecimals = pairedAssetDecimals_;
        pairedScale = pairedScale_;
    }

    function onSharesBurned(address, uint256, uint256) external pure returns (uint256) {
        return 0;
    }
}

/// @notice Curator registry mock with a settable `isListed` bit (W4 seam).
contract MockCuratorRegistry {
    error CheckpointFailed();

    mapping(address => bool) public isListed;
    mapping(address => bool) public redemptionExposed;
    mapping(address => uint256) public redemptionExposure;
    address public transmuter;
    address public immutable defaultBondEscrow = address(new DTMockBondEscrow());
    mapping(address => address) public curatorBondEscrow;
    mapping(address => uint256) public trackedAum;
    mapping(address => uint256) public owedPhi;
    bool public rejectExposureSync;

    function setOwedPhi(address vault, uint256 amount) external {
        owedPhi[vault] = amount;
    }

    function setTransmuter(address transmuter_) external {
        transmuter = transmuter_;
    }

    function setRejectExposureSync(bool reject) external {
        rejectExposureSync = reject;
    }

    function setListed(address vault, bool listed) external {
        isListed[vault] = listed;
        if (listed) {
            redemptionExposed[vault] = true;
            curatorBondEscrow[vault] = defaultBondEscrow;
        }
    }

    function syncRedemptionExposure(address vault, uint256 next) external {
        require(msg.sender == transmuter, "only transmuter");
        if (rejectExposureSync) revert CheckpointFailed();
        redemptionExposure[vault] = next;
    }

    /// @dev This mock exercises the legacy CDT draw-budget seam only. Paired
    ///      bond sufficiency is covered against the real Registry separately.
    function enforcePairedBondCoverage(address) external pure {}
}

/// @title  W4 — ITransmuterDrawTracker (per-vault draw/retire budget) tests.
/// @notice HP-12 (draw is the ONLY CDT→USDC vault terminus), HP-13
///         (utilization-curve fee on the public USDC→CDT path), HP-23
///         (`retiredOf ≤ drawnOf`; external USDC creates no budget), and the
///         SET-ONCE registry wiring + NotWired guard.
contract TransmuterDrawTrackerTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    MembraneToken internal paired; // USDC
    DTMockCollateral internal collateral;
    MockCuratorRegistry internal registry;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant ACQ = address(0xACC);
    address internal constant REVDIST = address(0xDDD);
    address internal constant VAULT = address(0x7A17); // a "curator vault"
    address internal constant VAULT2 = address(0x7A18);
    address internal constant LP = address(0x1111); // LP / public swapper
    address internal constant ALLOW = address(0x2222); // allowlisted swapper

    bytes32 internal constant ASSET = bytes32("eth");

    uint256 internal constant BASE_FEE = 1e16; // 1%
    // MAX_USAGE_FEE = 5e16 (5%) — the curve ceiling.

    function _defaultConfig() internal view returns (Transmuter.TConfig memory) {
        return Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(collateral),
            acquisition_contract: ACQ,
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: BASE_FEE,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }

    function _deployTransmuter() internal returns (Transmuter t) {
        Transmuter.TConfig memory cfg = _defaultConfig();
        t = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(t));
        paired.grantRole(paired.MINTER_ROLE(), OWNER);
        paired.grantRole(paired.BURNER_ROLE(), address(t));
        vm.stopPrank();
    }

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("USDC", "USDC", OWNER);
        collateral = new DTMockCollateral();
        registry = new MockCuratorRegistry();

        tr = _deployTransmuter();
        registry.setTransmuter(address(tr));

        // Wire the registry (SET-ONCE) and list VAULT.
        vm.prank(OWNER);
        tr.setCuratorRegistry(address(registry));
        registry.setListed(VAULT, true);

        // Seed the Transmuter with CDT + paired inventory so draws/retires and
        // public swaps have counterparty liquidity.
        vm.startPrank(OWNER);
        cdt.mint(address(tr), 1_000_000e18);
        paired.mint(address(tr), 1_000_000e18);
        // Fund the vault + swappers.
        cdt.mint(VAULT, 1_000_000e18);
        paired.mint(VAULT, 1_000_000e18);
        cdt.mint(VAULT2, 1_000_000e18);
        paired.mint(LP, 1_000_000e18);
        paired.mint(ALLOW, 1_000_000e18);
        vm.stopPrank();

        // Standing approvals.
        vm.startPrank(VAULT);
        cdt.approve(address(tr), type(uint256).max);
        paired.approve(address(tr), type(uint256).max);
        vm.stopPrank();
        vm.prank(VAULT2);
        cdt.approve(address(tr), type(uint256).max);
        vm.prank(LP);
        paired.approve(address(tr), type(uint256).max);
        vm.prank(ALLOW);
        paired.approve(address(tr), type(uint256).max);
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @notice Deposit `pairedAmt` of paired asset as LP so
    ///         `cumulativePairedDeposited` grows (the HP-13 curve denominator
    ///         + the STEP-2b floor ceiling).
    function _depositPairedLP(address user, uint256 pairedAmt) internal {
        vm.prank(OWNER);
        paired.mint(user, pairedAmt);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = pairedAmt;
        vm.startPrank(user);
        paired.approve(address(tr), pairedAmt);
        tr.enterVault(user, 0, pairedAmt, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    function test_drawCarryForVault_onlyCdpAndFixedDestination() public {
        uint256 amount = 100e18;
        vm.prank(OWNER);
        cdt.mint(CDP, amount);
        vm.prank(CDP);
        cdt.approve(address(tr), amount);

        uint256 vaultBefore = paired.balanceOf(VAULT);
        vm.prank(LP);
        vm.expectRevert(Transmuter.NotCdp.selector);
        tr.drawCarryForVault(VAULT, amount);

        vm.prank(CDP);
        uint256 out = tr.drawCarryForVault(VAULT, amount);
        assertEq(out, amount);
        assertEq(paired.balanceOf(VAULT) - vaultBefore, amount, "output fixed to exposure vault");
        assertEq(paired.balanceOf(CDP), 0, "Cdp cannot redirect output to itself");
        assertEq(tr.drawnOf(VAULT), amount, "exposure attributed to output vault");
        assertEq(registry.redemptionExposure(VAULT), amount, "registry saw exact exposure");
    }

    function testFuzz_arbitraryCirculatingCdtCannotReachCarrySelector(address caller, uint96 rawAmount) public {
        vm.assume(caller != CDP && caller != address(0));
        uint256 amount = bound(uint256(rawAmount), 1, 1_000_000e18);
        vm.prank(OWNER);
        cdt.mint(caller, amount);
        // Delta, not absolute: the fuzzer draws callers from this file's
        // constants, and fixtures like ALLOW/LP/VAULT are pre-funded with paired.
        uint256 callerPairedBefore = paired.balanceOf(caller);
        uint256 trPairedBefore = paired.balanceOf(address(tr));
        vm.startPrank(caller);
        cdt.approve(address(tr), amount);
        vm.expectRevert(Transmuter.NotCdp.selector);
        tr.drawCarryForVault(VAULT, amount);
        vm.stopPrank();

        assertEq(tr.drawnOf(VAULT), 0, "unauthorized CDT created no carry exposure");
        assertEq(registry.redemptionExposure(VAULT), 0, "unauthorized CDT created no registry exposure");
        assertEq(paired.balanceOf(caller), callerPairedBefore, "unauthorized caller received no paired asset");
        assertEq(paired.balanceOf(address(tr)), trPairedBefore, "no paired left the Transmuter");
    }

    /// Pins the counterexample that made the absolute-balance version fail:
    /// a pre-funded fixture address (ALLOW) as the unauthorized caller.
    function test_carrySelector_prefundedFixtureCallerStillRejected() public {
        testFuzz_arbitraryCirculatingCdtCannotReachCarrySelector(ALLOW, 250786558);
    }

    // -----------------------------------------------------------------
    // SET-ONCE registry wiring + NotWired
    // -----------------------------------------------------------------

    function test_setCuratorRegistry_setOnce() public {
        Transmuter fresh = _deployTransmuter();
        // Non-owner cannot set.
        vm.prank(LP);
        vm.expectRevert();
        fresh.setCuratorRegistry(address(registry));
        // Zero reverts.
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        fresh.setCuratorRegistry(address(0));
        // Owner sets once.
        vm.prank(OWNER);
        fresh.setCuratorRegistry(address(registry));
        assertEq(fresh.curatorRegistry(), address(registry));
        // Second set reverts.
        vm.prank(OWNER);
        vm.expectRevert(Transmuter.RegistryAlreadyWired.selector);
        fresh.setCuratorRegistry(address(registry));
    }

    function test_drawForVault_revertsNotWiredWhileRegistryZero() public {
        Transmuter fresh = _deployTransmuter(); // registry unset
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        vm.expectRevert(Transmuter.NotWired.selector);
        fresh.drawForVault(1e18);
    }

    function test_retireForVault_revertsNotWiredWhileRegistryZero() public {
        Transmuter fresh = _deployTransmuter();
        vm.prank(VAULT);
        vm.expectRevert(Transmuter.NotWired.selector);
        fresh.retireForVault(1e18);
    }

    // -----------------------------------------------------------------
    // drawForVault
    // -----------------------------------------------------------------

    function test_drawForVault_happy() public {
        uint256 vaultUsdcBefore = paired.balanceOf(VAULT);
        uint256 trCdtBefore = cdt.balanceOf(address(tr));
        uint256 trPairedBefore = paired.balanceOf(address(tr));

        vm.prank(VAULT);
        uint256 usdcOut = tr.drawForVault(100e18);

        // Fee-exempt, 1:1.
        assertEq(usdcOut, 100e18);
        assertEq(tr.drawnOf(VAULT), 100e18);
        assertEq(registry.redemptionExposure(VAULT), 100e18);
        // Vault received USDC, paid CDT.
        assertEq(paired.balanceOf(VAULT), vaultUsdcBefore + 100e18);
        assertEq(paired.balanceOf(address(tr)), trPairedBefore - 100e18);
        assertEq(cdt.balanceOf(address(tr)), trCdtBefore + 100e18);
    }

    function test_drawForVault_checkpointFailureRollsBackTokensAndCounters() public {
        uint256 vaultCdtBefore = cdt.balanceOf(VAULT);
        uint256 vaultPairedBefore = paired.balanceOf(VAULT);
        uint256 transmuterCdtBefore = cdt.balanceOf(address(tr));
        uint256 transmuterPairedBefore = paired.balanceOf(address(tr));
        registry.setRejectExposureSync(true);

        vm.prank(VAULT);
        vm.expectRevert(MockCuratorRegistry.CheckpointFailed.selector);
        tr.drawForVault(100e18);

        assertEq(tr.drawnOf(VAULT), 0);
        assertEq(registry.redemptionExposure(VAULT), 0);
        assertEq(cdt.balanceOf(VAULT), vaultCdtBefore);
        assertEq(paired.balanceOf(VAULT), vaultPairedBefore);
        assertEq(cdt.balanceOf(address(tr)), transmuterCdtBefore);
        assertEq(paired.balanceOf(address(tr)), transmuterPairedBefore);
    }

    function test_drawForVault_revertsUnlistedCaller() public {
        // A never-listed EOA.
        vm.prank(LP);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.NotListedVault.selector, LP));
        tr.drawForVault(1e18);
    }

    function test_drawForVault_revertsAfterDelist() public {
        registry.setListed(VAULT, false);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.NotListedVault.selector, VAULT));
        tr.drawForVault(1e18);
    }

    function test_drawForVault_revertsInsufficientPaired() public {
        // Draw more than the Transmuter's paired inventory (1_000_000e18).
        vm.prank(OWNER);
        cdt.mint(VAULT, 2_000_000e18);
        vm.prank(VAULT);
        vm.expectRevert(Transmuter.InsufficientPairedBalance.selector);
        tr.drawForVault(1_000_001e18); // partial NOT allowed
    }

    function test_drawForVault_drawnAccountingIsMonotone() public {
        vm.startPrank(VAULT);
        tr.drawForVault(40e18);
        tr.drawForVault(60e18);
        vm.stopPrank();
        assertEq(tr.drawnOf(VAULT), 100e18);
        // Per-vault isolation: VAULT2 unaffected.
        registry.setListed(VAULT2, true);
        vm.prank(VAULT2);
        tr.drawForVault(25e18);
        assertEq(tr.drawnOf(VAULT2), 25e18);
        assertEq(tr.drawnOf(VAULT), 100e18);
        assertEq(registry.redemptionExposure(VAULT2), 25e18);
        assertEq(registry.redemptionExposure(VAULT), 100e18);
    }

    function test_owedPhiBlocksNewDrawButRetirementRemainsLive() public {
        vm.prank(VAULT);
        tr.drawForVault(100e18);
        registry.setOwedPhi(VAULT, 7e18);

        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.OutstandingPhi.selector, VAULT, 7e18));
        tr.drawForVault(1e18);
        assertEq(tr.drawnOf(VAULT), 100e18);

        vm.prank(VAULT);
        assertEq(tr.retireForVault(40e18), 40e18);
        assertEq(tr.retiredOf(VAULT), 40e18);
    }

    // -----------------------------------------------------------------
    // retireForVault
    // -----------------------------------------------------------------

    function test_retireForVault_withinBudget() public {
        vm.startPrank(VAULT);
        tr.drawForVault(100e18);
        uint256 trCdtBefore = cdt.balanceOf(address(tr));
        uint256 vaultCdtBefore = cdt.balanceOf(VAULT);
        uint256 cdtOut = tr.retireForVault(60e18);
        vm.stopPrank();

        assertEq(cdtOut, 60e18); // fee-exempt, 1:1
        assertEq(tr.retiredOf(VAULT), 60e18);
        assertEq(registry.redemptionExposure(VAULT), 40e18);
        // Vault received CDT, paid USDC; Transmuter sent CDT out.
        assertEq(cdt.balanceOf(VAULT), vaultCdtBefore + 60e18);
        assertEq(cdt.balanceOf(address(tr)), trCdtBefore - 60e18);
    }

    function test_retireForVault_checkpointFailureRollsBackTokensAndCounters() public {
        vm.prank(VAULT);
        tr.drawForVault(100e18);
        uint256 vaultCdtBefore = cdt.balanceOf(VAULT);
        uint256 vaultPairedBefore = paired.balanceOf(VAULT);
        uint256 transmuterCdtBefore = cdt.balanceOf(address(tr));
        uint256 transmuterPairedBefore = paired.balanceOf(address(tr));
        registry.setRejectExposureSync(true);

        vm.prank(VAULT);
        vm.expectRevert(MockCuratorRegistry.CheckpointFailed.selector);
        tr.retireForVault(60e18);

        assertEq(tr.retiredOf(VAULT), 0);
        assertEq(registry.redemptionExposure(VAULT), 100e18);
        assertEq(cdt.balanceOf(VAULT), vaultCdtBefore);
        assertEq(paired.balanceOf(VAULT), vaultPairedBefore);
        assertEq(cdt.balanceOf(address(tr)), transmuterCdtBefore);
        assertEq(paired.balanceOf(address(tr)), transmuterPairedBefore);
    }

    function test_retireForVault_revertsOverBudget() public {
        vm.startPrank(VAULT);
        tr.drawForVault(100e18);
        // 101 > 100 drawn.
        vm.expectRevert(abi.encodeWithSelector(Transmuter.RetireExceedsBudget.selector, 101e18, 100e18));
        tr.retireForVault(101e18);
        // Full budget OK, then one more wei over reverts.
        tr.retireForVault(100e18);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.RetireExceedsBudget.selector, 100e18 + 1, 100e18));
        tr.retireForVault(1);
        vm.stopPrank();
    }

    /// @notice HP-23: external USDC deposits create NO retirement budget.
    ///         The vault holds USDC and the Transmuter holds ample CDT, yet a
    ///         zero-`drawn` vault cannot retire a single wei.
    function test_retireForVault_externalUsdcCreatesNoBudget() public {
        // Deposit USDC into the Transmuter "externally" (not via a draw).
        vm.prank(OWNER);
        paired.mint(address(tr), 500_000e18);
        assertEq(tr.drawnOf(VAULT), 0);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.RetireExceedsBudget.selector, 1, 0));
        tr.retireForVault(1);
    }

    // -----------------------------------------------------------------
    // Guard-exemption proof: public path hits the LP floor at a state
    // where the vault retire (exempt) still succeeds.
    // -----------------------------------------------------------------

    function test_retireForVault_exemptFromLpFloor_whilePublicPathReverts() public {
        // Deposit 1000 paired as LP → cumulativePairedDeposited = 1000e18.
        _depositPairedLP(LP, 1000e18);

        // Vault draws 500 (cdtIn direction — does NOT touch swappedIn).
        vm.prank(VAULT);
        tr.drawForVault(500e18);
        assertEq(tr.drawnOf(VAULT), 500e18);

        // Exhaust the public LP floor: allowlisted (fee-exempt) swap of the
        // full 1000 paired → CDT drives swappedIn == deposited.
        vm.prank(OWNER);
        tr.setSwapAllowlisted(ALLOW, true);
        vm.prank(ALLOW);
        tr.transmute(false, 1000e18, ALLOW);
        assertEq(tr.cumulativePairedSwappedIn(), 1000e18);
        assertEq(tr.cumulativePairedDeposited(), 1000e18);

        // Public non-allowlisted paired→CDT now reverts on the bound. The flat
        // 1% fixture fee leaves 9.9 effective, so requested = 1009.9. (The
        // check precedes the pull, so LP needs no allowance to hit it.)
        vm.prank(LP);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsUsdcLpFloor.selector, 10_099e17, 1000e18));
        tr.transmute(false, 10e18, LP);

        // Vault retire (within budget) succeeds — EXEMPT from the floor, and
        // does NOT increment the accumulator.
        vm.prank(VAULT);
        uint256 cdtOut = tr.retireForVault(200e18);
        assertEq(cdtOut, 200e18);
        assertEq(tr.retiredOf(VAULT), 200e18);
        assertEq(registry.redemptionExposure(VAULT), 300e18);
        assertEq(tr.cumulativePairedSwappedIn(), 1000e18); // unchanged by retire
    }

    // -----------------------------------------------------------------
    // Public swaps open both ways: flat fee, pocket, peg borrows
    // (owner rulings T22, T27, T30. Board Q294)
    // -----------------------------------------------------------------

    function _publicBuy(uint256 pairedIn) internal returns (uint256 cdtOut) {
        vm.startPrank(LP);
        paired.approve(address(tr), pairedIn);
        (cdtOut,) = tr.transmute(false, pairedIn, LP);
        vm.stopPrank();
    }

    function _publicSell(uint256 cdtIn) internal returns (uint256 pairedOut) {
        vm.prank(VAULT2); // holds CDT, is not a listed vault: an ordinary user
        (pairedOut,) = tr.transmute(true, cdtIn, VAULT2);
    }

    function _pegBorrow(uint256 cdtIn) internal {
        vm.prank(OWNER);
        cdt.mint(CDP, cdtIn);
        vm.startPrank(CDP);
        cdt.approve(address(tr), cdtIn);
        tr.transmute(true, cdtIn, CDP);
        vm.stopPrank();
    }

    function test_PublicFeeIsFlatAndEqualInBothDirections() public {
        _depositPairedLP(LP, 1000e18);
        assertEq(tr.currentUtilizationFeeWad(), BASE_FEE);
        uint256 lpCdt = cdt.balanceOf(LP);
        assertEq(_publicBuy(900e18), 891e18);
        assertEq(cdt.balanceOf(LP) - lpCdt, 891e18);
        assertEq(tr.currentUtilizationFeeWad(), BASE_FEE, "no curve near the bound");

        uint256 userCdt = cdt.balanceOf(VAULT2);
        uint256 userPaired = paired.balanceOf(VAULT2);
        assertEq(_publicSell(100e18), 99e18);
        assertEq(userCdt - cdt.balanceOf(VAULT2), 100e18);
        assertEq(paired.balanceOf(VAULT2) - userPaired, 99e18);
        assertEq(tr.undistributedFees(), 1e18, "the sell fee stays in CDT (T33)");
    }

    function test_PublicSellIsBoundedByWhatBuyersBroughtIn() public {
        _depositPairedLP(LP, 1000e18);
        vm.prank(VAULT2);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsPublicPocket.selector, 99e18, 0));
        tr.transmute(true, 100e18, VAULT2);

        _publicBuy(100e18);
        assertEq(tr.publicExitCapacity(), 99e18);
        assertEq(_publicSell(100e18), 99e18);
        assertEq(tr.publicExitCapacity(), 0);
        vm.prank(VAULT2);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsPublicPocket.selector, 99e16, 0));
        tr.transmute(true, 1e18, VAULT2);
    }

    function test_CarryDrawAndPegBorrowCannotTakePocket() public {
        uint256 free = paired.balanceOf(address(tr));
        _publicBuy(100e18); // pocket 99, pending fee 1
        uint256 open = paired.balanceOf(address(tr)) - 99e18;
        assertGe(open, free);
        vm.prank(OWNER);
        cdt.mint(VAULT, 10_000_000e18);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.PocketReserved.selector, open + 1, open));
        tr.drawForVault(open + 1);
        vm.prank(OWNER);
        cdt.mint(CDP, open + 1);
        vm.startPrank(CDP);
        cdt.approve(address(tr), open + 1);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.PocketReserved.selector, open + 1, open));
        tr.transmute(true, open + 1, CDP);
        vm.stopPrank();
        vm.prank(VAULT);
        assertEq(tr.drawForVault(open), open);
        assertEq(_publicSell(100e18), 99e18, "sellers are still served");
    }

    /// @dev The loop of a peg borrower: draw USDC, later buy CDT to repay. It
    ///      must not move lender USDC into the pocket nor use up buy capacity.
    function test_PegBorrowThenBuyToRepayLeavesNoTrace() public {
        _depositPairedLP(LP, 1000e18);
        vm.prank(OWNER);
        tr.setSwapAllowlisted(ALLOW, true);
        for (uint256 i; i < 5; ++i) {
            _pegBorrow(600e18);
            assertEq(tr.pegPairedOut(), 600e18);
            vm.prank(ALLOW);
            tr.transmute(false, 600e18, ALLOW);
        }
        assertEq(tr.pegPairedOut(), 0);
        assertEq(tr.cumulativePairedSwappedIn(), 0);
    }

    /// @dev Vault flows keep their own budget and pay nothing.
    function test_VaultFlowsPayNoFeeAndDoNotMoveThePocket() public {
        _publicBuy(100e18);
        vm.startPrank(VAULT);
        assertEq(tr.drawForVault(50e18), 50e18);
        assertEq(tr.retireForVault(50e18), 50e18);
        vm.stopPrank();
        assertEq(tr.cumulativePairedSwappedIn(), 99e18);
        assertEq(registry.redemptionExposure(VAULT), 0);
    }

    /// @dev Two-sided (N10). Attacker = a seller who wants lender USDC: the
    ///      pocket may never pay out more than public buys brought in. Attacker
    ///      = a griefer who wants sellers stuck: what buys brought in beyond the
    ///      peg borrows must stay payable, whatever the order of calls.
    function testFuzz_PocketEqualsNetPublicInflow(uint8[24] memory ops, uint64[24] memory amounts) public {
        _depositPairedLP(LP, 500e18);
        uint256 pocket;
        uint256 pegOut;
        for (uint256 i; i < ops.length; ++i) {
            uint256 amount = bound(amounts[i], 1e12, 100e18);
            uint256 op = ops[i] % 4;
            if (op == 0) {
                uint256 net = amount - (amount * BASE_FEE) / 1e18;
                uint256 settled = net < pegOut ? net : pegOut;
                if (pocket + net - settled > 500e18) continue;
                _publicBuy(amount);
                pegOut -= settled;
                pocket += net - settled;
            } else if (op == 1) {
                uint256 out = amount - (amount * BASE_FEE) / 1e18;
                if (out > pocket) {
                    vm.prank(VAULT2);
                    vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsPublicPocket.selector, out, pocket));
                    tr.transmute(true, amount, VAULT2);
                    continue;
                }
                assertEq(_publicSell(amount), out);
                pocket -= out;
            } else if (op == 2) {
                _pegBorrow(amount);
                pegOut += amount;
            } else {
                vm.prank(VAULT);
                tr.drawForVault(amount);
            }
            assertEq(tr.cumulativePairedSwappedIn(), pocket);
            assertEq(tr.pegPairedOut(), pegOut);
            assertGe(paired.balanceOf(address(tr)), pocket, "the pocket is always backed");
        }
    }
}

contract TransmuterRawExposureIntegrationTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant REVENUE = address(0xDDD);

    MembraneToken internal cdt;
    MembraneToken internal paired;
    DTMockCollateral internal collateral;
    Transmuter internal transmuter;
    CuratorRegistry internal registry;
    CuratorVaultFactory internal factory;
    CuratorVault internal vault;
    CuratorCarryLedger internal ledger;
    RedemptionEngine internal engine;
    RawExposureCdp internal cdp;
    RawExposureAllocator internal allocator;

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("USDC", "USDC", OWNER);
        collateral = new DTMockCollateral();
        cdp = new RawExposureCdp();
        allocator = new RawExposureAllocator(address(cdp), address(paired), 18, 1);

        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(cdp),
            collateral_contract: address(collateral),
            acquisition_contract: address(0xACC),
            revenue_distributor: REVENUE,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        transmuter = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        engine = new RedemptionEngine(address(registry), address(cdt), address(paired), address(transmuter));
        factory = deployCuratorVaultFactory(address(0xD3F10));

        vm.startPrank(OWNER);
        registry.initialize(REVENUE, address(factory), address(engine), address(allocator));
        registry.setTransmuter(address(transmuter));
        transmuter.setCuratorRegistry(address(registry));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(transmuter));
        paired.grantRole(paired.MINTER_ROLE(), OWNER);
        paired.grantRole(paired.BURNER_ROLE(), address(transmuter));
        vm.stopPrank();

        CuratorVault.CoreParams memory params = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(paired),
            name: "raw exposure vault",
            symbol: "raw-exp",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(transmuter),
            revenueDistributor: REVENUE,
            timelock: 1 days,
            bufferTargetWad: 0
        });
        vault = CuratorVault(payable(factory.createCuratorVault(params, bytes32("raw-exposure"))));
        vm.startPrank(OWNER);
        vault.setCdpContract(address(cdp));
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
        registry.list(address(vault));
        ledger = CuratorCarryLedger(factory.carryLedgerOf(address(vault)));

        vm.startPrank(OWNER);
        cdt.mint(address(vault), 1000e18);
        cdt.mint(address(transmuter), 1000e18);
        paired.mint(address(transmuter), 1000e18);
        paired.mint(OWNER, 2000e18);
        ICuratorBondEscrow escrow = ICuratorBondEscrow(factory.bondEscrowOf(address(vault)));
        paired.approve(address(escrow), 2000e18);
        escrow.contribute(1000e18);
        escrow.contributeBridge(1000e18);
        vm.stopPrank();
        vm.startPrank(address(vault));
        cdt.approve(address(transmuter), type(uint256).max);
        paired.approve(address(transmuter), type(uint256).max);
        vm.stopPrank();
    }

    function test_ProductionDrawRetireRedeemWritesExactExposureHistory() public {
        uint64 drawAt = uint64(block.timestamp);
        vm.prank(address(vault));
        transmuter.drawForVault(100e18);
        uint64 retireAt = drawAt + 10;
        vm.warp(retireAt);
        vm.prank(address(vault));
        transmuter.retireForVault(40e18);
        uint64 redeemAt = retireAt + 5;
        vm.warp(redeemAt);
        vm.prank(address(engine));
        transmuter.recordVaultRedemption(address(vault), 25e18);

        assertEq(transmuter.drawnOf(address(vault)), 100e18);
        assertEq(transmuter.retiredOf(address(vault)), 40e18);
        assertEq(transmuter.redeemedOf(address(vault)), 25e18);
        assertEq(registry.redemptionExposure(address(vault)), 35e18);
        assertEq(ledger.liveExposure(), 35e18);
        assertEq(ledger.exposureCheckpointCount(), 3);
        assertEq(ledger.cumulativeExposureAt(drawAt), 0);
        assertEq(ledger.cumulativeExposureAt(retireAt), 1000e18);
        assertEq(ledger.cumulativeExposureAt(redeemAt), 1300e18);
    }

    function test_ProductionCheckpointFailureRollsBackDrawAndTokenMovement() public {
        address ledgerAddress = address(ledger);
        vm.mockCallRevert(
            ledgerAddress,
            abi.encodeWithSelector(ICuratorCarryLedger.recordExposureCheckpoint.selector),
            abi.encodeWithSelector(CuratorCarryLedger.NotRegistry.selector)
        );
        uint256 vaultCdtBefore = cdt.balanceOf(address(vault));
        uint256 vaultPairedBefore = paired.balanceOf(address(vault));
        uint256 transmuterCdtBefore = cdt.balanceOf(address(transmuter));
        uint256 transmuterPairedBefore = paired.balanceOf(address(transmuter));

        vm.prank(address(vault));
        vm.expectRevert(CuratorCarryLedger.NotRegistry.selector);
        transmuter.drawForVault(100e18);

        assertEq(transmuter.drawnOf(address(vault)), 0);
        assertEq(registry.redemptionExposure(address(vault)), 0);
        assertEq(ledger.exposureCheckpointCount(), 0);
        assertEq(cdt.balanceOf(address(vault)), vaultCdtBefore);
        assertEq(paired.balanceOf(address(vault)), vaultPairedBefore);
        assertEq(cdt.balanceOf(address(transmuter)), transmuterCdtBefore);
        assertEq(paired.balanceOf(address(transmuter)), transmuterPairedBefore);
        vm.clearMockedCalls();
    }

    function test_ProductionCheckpointFailureRollsBackRedemptionCounter() public {
        vm.prank(address(vault));
        transmuter.drawForVault(100e18);

        address ledgerAddress = address(ledger);
        vm.mockCallRevert(
            ledgerAddress,
            abi.encodeWithSelector(ICuratorCarryLedger.recordExposureCheckpoint.selector),
            abi.encodeWithSelector(CuratorCarryLedger.NotRegistry.selector)
        );

        vm.prank(address(engine));
        vm.expectRevert(CuratorCarryLedger.NotRegistry.selector);
        transmuter.recordVaultRedemption(address(vault), 25e18);

        assertEq(transmuter.drawnOf(address(vault)), 100e18);
        assertEq(transmuter.redeemedOf(address(vault)), 0);
        assertEq(registry.redemptionExposure(address(vault)), 100e18);
        assertEq(ledger.liveExposure(), 100e18);
        assertEq(ledger.exposureCheckpointCount(), 1);
        vm.clearMockedCalls();
    }
}
