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

    function test_retireForVault_doesNotMoveTheOutsideLedger() public {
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

        // Buys have no lifetime bound any more: only CDT inventory limits them.
        vm.startPrank(LP);
        paired.approve(address(tr), 10e18);
        tr.transmute(false, 10e18, LP);
        vm.stopPrank();
        int256 net = tr.outsideCdtNet();
        assertEq(net, -1_009.9e18);

        // A vault retirement is the end of a loan, not an outside swap.
        vm.prank(VAULT);
        uint256 cdtOut = tr.retireForVault(200e18);
        assertEq(cdtOut, 200e18);
        assertEq(tr.retiredOf(VAULT), 200e18);
        assertEq(registry.redemptionExposure(VAULT), 300e18);
        assertEq(tr.outsideCdtNet(), net); // unchanged by retire
    }

    // -----------------------------------------------------------------
    // Public swaps open both ways, one ledger for every route
    // (owner: T22, board Q295 to Q297)
    // -----------------------------------------------------------------

    address internal constant USER = address(0x5E11);

    function _give(uint256 cdtAmt, uint256 pairedAmt) internal {
        deal(address(cdt), USER, cdtAmt, true);
        deal(address(paired), USER, pairedAmt, true);
        vm.startPrank(USER);
        cdt.approve(address(tr), type(uint256).max);
        paired.approve(address(tr), type(uint256).max);
        vm.stopPrank();
    }

    function _noFee() internal {
        vm.prank(OWNER);
        tr.setSwapAllowlisted(USER, true); // fee-exempt, still an outside swapper
    }

    function _lend(uint256 cdtIn, uint256 pairedIn) internal {
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _seniorArrays(cdtIn + pairedIn);
        vm.prank(USER);
        tr.enterVault(USER, cdtIn, pairedIn, a, j, v, bytes32(0));
    }

    function _leave(Transmuter.WithdrawAs as_) internal {
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _seniorArrays(tr.userTranches(USER, ASSET, false));
        if (v[0] == 0) return;
        vm.prank(USER);
        tr.exitVault(USER, USER, a, j, v, as_);
    }

    function _seniorArrays(uint256 x) internal pure returns (bytes32[] memory a, bool[] memory j, uint256[] memory v) {
        a = new bytes32[](1);
        j = new bool[](1);
        v = new uint256[](1);
        a[0] = ASSET;
        v[0] = x;
    }

    function test_FeeIsFlatBothWays() public {
        _depositPairedLP(LP, 1000e18);
        _give(1000e18, 1000e18);
        vm.startPrank(USER);
        (uint256 got, uint256 fee) = tr.transmute(false, 900e18, USER);
        assertEq(got, 891e18);
        assertEq(fee, 9e18);
        assertEq(tr.currentUtilizationFeeWad(), BASE_FEE, "no curve");
        uint256 before = paired.balanceOf(USER);
        (got, fee) = tr.transmute(true, 100e18, USER);
        vm.stopPrank();
        assertEq(got, 99e18);
        assertEq(paired.balanceOf(USER) - before, 99e18);
    }

    /// @dev Attacker = a holder of CDT who wants lender USDC.
    function test_SellerCannotTakeLenderUsdc() public {
        _depositPairedLP(LP, 1000e18);
        _give(1000e18, 0);
        _noFee();
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsCdtInRoom.selector, 1e18, 0));
        tr.transmute(true, 1e18, USER);
    }

    /// @dev The stuck seller: a buy through a lender deposit must open the same
    ///      room as a swap.
    function test_BuyThroughLenderRouteOpensRoomForSellers() public {
        _depositPairedLP(LP, 1000e18);
        _give(1000e18, 200e18);
        _noFee();
        _lend(0, 200e18);
        _leave(Transmuter.WithdrawAs.CDT);
        assertEq(tr.cdtInRoom(), 200e18);
        uint256 before = paired.balanceOf(USER);
        vm.prank(USER);
        tr.transmute(true, 200e18, USER);
        assertEq(paired.balanceOf(USER) - before, 200e18);
        assertEq(tr.cdtInRoom(), 0);
    }

    /// @dev Loans do not move the ledger, and nothing is held back from them.
    function test_LoansDoNotMoveTheLedgerAndMayTakeBuyersUsdc() public {
        _give(0, 100e18);
        _noFee();
        vm.prank(USER);
        tr.transmute(false, 100e18, USER);
        int256 net = tr.outsideCdtNet();
        assertEq(net, -100e18);
        uint256 all = paired.balanceOf(address(tr));
        vm.prank(OWNER);
        cdt.mint(CDP, all);
        vm.startPrank(CDP);
        cdt.approve(address(tr), all);
        tr.transmute(true, all, CDP);
        vm.stopPrank();
        assertEq(paired.balanceOf(address(tr)), 0, "the borrower comes first");
        assertEq(tr.outsideCdtNet(), net);
    }

    /// @dev Two-sided (N10), every outside route in any order. Attacker = a
    ///      swapper that wants more USDC out than outsiders brought in.
    ///      Griefer = someone who wants sellers blocked: room must equal what
    ///      came in exactly, never less.
    function testFuzz_OneLedgerForEveryRoute(uint256[24] memory seeds) public {
        _depositPairedLP(LP, 500e18);
        _give(100_000e18, 100_000e18);
        _noFee();
        uint256 poolUsdc = paired.balanceOf(address(tr));
        for (uint256 i; i < seeds.length; ++i) {
            uint256 x = bound(seeds[i] >> 8, 1, 300e18);
            uint256 op = seeds[i] % 5;
            int256 net = tr.outsideCdtNet();
            if (op == 0) {
                if (cdt.balanceOf(address(tr)) < x) continue;
                vm.prank(USER);
                tr.transmute(false, x, USER);
                assertEq(tr.outsideCdtNet(), net - int256(x));
            } else if (op == 1) {
                uint256 room = tr.cdtInRoom();
                vm.prank(USER);
                if (x > room) {
                    vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsCdtInRoom.selector, x, room));
                    tr.transmute(true, x, USER);
                    continue;
                }
                tr.transmute(true, x, USER);
                assertEq(tr.outsideCdtNet(), net + int256(x));
            } else if (op == 2) {
                _lend(0, x);
            } else {
                _leave(Transmuter.WithdrawAs(op == 3 ? 1 : 2));
            }
            assertLe(tr.outsideCdtNet(), 0, "no margin is open in this fixture");
        }
        _leave(Transmuter.WithdrawAs.PAIRED);
        assertGe(paired.balanceOf(address(tr)), poolUsdc, "lender USDC never left through a swap route");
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
