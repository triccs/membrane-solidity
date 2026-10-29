// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {PairedPegOracle} from "./PairedPegOracle.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {ICollateral} from "../contracts/interfaces/IPhaseD.sol";

/// @notice Minimal Collateral mock — every asset is valid, never onboarding.
contract DTMockCollateral is ICollateral {
    function requireWithdrawAllowed(bytes32) external pure {}
    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}
    function currentMaxLTV(bytes32) external pure returns (uint256) { return 0; }
    function isAssetInOnboarding(bytes32) external pure returns (bool) { return false; }
    function isValidCollateral(bytes32) external pure returns (bool) { return true; }
}

/// @notice Curator registry mock with a settable `isListed` bit (W4 seam).
contract MockCuratorRegistry {
    mapping(address => bool) public isListed;
    function setListed(address vault, bool listed) external { isListed[vault] = listed; }
}

/// @title  W4 — ITransmuterDrawTracker (per-vault draw/retire budget) tests.
/// @notice HP-12 (draw is the ONLY CDT→USDC vault terminus), HP-13
///         (public USDC→CDT fee; flat since T27), HP-23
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
    // usage_fee: charged only on a non-exempt CDT→paired swap (T27, Q26-FEE-ASYM).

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
        t.setPairedPriceOracle(address(new PairedPegOracle())); // T25: pegged ⇒ public path open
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
        a[0] = ASSET; j[0] = false; v[0] = pairedAmt;
        vm.startPrank(user);
        paired.approve(address(tr), pairedAmt);
        tr.enterVault(user, 0, pairedAmt, a, j, v, bytes32(0));
        vm.stopPrank();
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
        // Vault received USDC, paid CDT.
        assertEq(paired.balanceOf(VAULT), vaultUsdcBefore + 100e18);
        assertEq(paired.balanceOf(address(tr)), trPairedBefore - 100e18);
        assertEq(cdt.balanceOf(address(tr)), trCdtBefore + 100e18);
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
        // Vault received CDT, paid USDC; Transmuter sent CDT out.
        assertEq(cdt.balanceOf(VAULT), vaultCdtBefore + 60e18);
        assertEq(cdt.balanceOf(address(tr)), trCdtBefore - 60e18);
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
        _depositPairedLP(LP, 1_000e18);

        // Vault draws 500 (cdtIn direction — does NOT touch swappedIn).
        vm.prank(VAULT);
        tr.drawForVault(500e18);
        assertEq(tr.drawnOf(VAULT), 500e18);

        // Exhaust the public LP floor: allowlisted (fee-exempt) swap of the
        // full 1000 paired → CDT drives swappedIn == deposited.
        vm.prank(OWNER);
        tr.setSwapAllowlisted(ALLOW, true);
        vm.prank(ALLOW);
        tr.transmute(false, 1_000e18, ALLOW);
        assertEq(tr.cumulativePairedSwappedIn(), 1_000e18);
        assertEq(tr.cumulativePairedDeposited(), 1_000e18);

        // Public non-allowlisted paired→CDT now reverts on the floor. Buying
        // is fee-free (Q26-FEE-ASYM), so effectiveOffered = 10 and
        // requested = 1000 + 10 = 1010. (Floor check precedes the pull, so
        // LP needs no allowance to hit it.)
        vm.prank(LP);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.ExceedsUsdcLpFloor.selector, 1010e18, 1_000e18)
        );
        tr.transmute(false, 10e18, LP);

        // Vault retire (within budget) succeeds — EXEMPT from the floor, and
        // does NOT increment the accumulator.
        vm.prank(VAULT);
        uint256 cdtOut = tr.retireForVault(200e18);
        assertEq(cdtOut, 200e18);
        assertEq(tr.retiredOf(VAULT), 200e18);
        assertEq(tr.cumulativePairedSwappedIn(), 1_000e18); // unchanged by retire
    }

    // -----------------------------------------------------------------
    // T27 flat public fee (replaced the HP-13 utilization curve)
    // -----------------------------------------------------------------

    /// @notice Drives `cumulativePairedSwappedIn` to an EXACT value using a
    ///         fee-exempt (allowlisted) swap, so the utilization is exact.
    function _driveUtilization(uint256 deposited, uint256 swappedIn) internal {
        _depositPairedLP(LP, deposited);
        vm.prank(OWNER);
        tr.setSwapAllowlisted(ALLOW, true);
        if (swappedIn > 0) {
            vm.prank(ALLOW);
            tr.transmute(false, swappedIn, ALLOW); // fee-exempt ⇒ swappedIn exact
        }
        assertEq(tr.cumulativePairedSwappedIn(), swappedIn);
        assertEq(tr.cumulativePairedDeposited(), deposited);
    }

    function test_utilizationFee_atZeroEqualsBase() public {
        // No LP deposited: u = 0 ⇒ base.
        assertEq(tr.currentUtilizationFeeWad(), 0);
        // With LP but no swaps: still u = 0.
        _depositPairedLP(LP, 1_000e18);
        assertEq(tr.currentUtilizationFeeWad(), 0);
    }

    /// @notice Utilization no longer moves the buy fee: it is zero at u=0.5
    ///         (the HP-13 curve charged 2%).
    function test_utilizationFee_flatAtHalf() public {
        _driveUtilization(1_000e18, 500e18); // u = 0.5
        assertEq(tr.currentUtilizationFeeWad(), 0);
    }

    /// @notice At full utilization the buy fee is still zero, not the 5%
    ///         MAX_USAGE_FEE the curve reached.
    function test_utilizationFee_flatAtOne() public {
        _driveUtilization(1_000e18, 1_000e18); // u = 1.0
        assertEq(tr.currentUtilizationFeeWad(), 0);
        assertLt(tr.currentUtilizationFeeWad(), MembraneConstants.MAX_USAGE_FEE);
    }

    /// @notice A non-allowlisted paired→CDT swap at u=0.5 pays NO fee
    ///         (Q26-FEE-ASYM); vault draw/retire pay nothing either.
    function test_utilizationFee_appliedOnPublicSwapOnly() public {
        _driveUtilization(1_000e18, 500e18); // u = 0.5
        assertEq(tr.currentUtilizationFeeWad(), 0);

        // Public swap of 10 paired pays no fee (the curve charged 0.2).
        // (Re-approve: _driveUtilization's LP deposit consumed LP's allowance.)
        uint256 lpCdtBefore = cdt.balanceOf(LP);
        vm.startPrank(LP);
        paired.approve(address(tr), 10e18);
        (uint256 received, uint256 fee) = tr.transmute(false, 10e18, LP);
        vm.stopPrank();
        assertEq(fee, 0);
        assertEq(received, 10e18 - fee);
        // Balance delta, not just the return value: the buyer gets all 10 CDT.
        assertEq(cdt.balanceOf(LP) - lpCdtBefore, received);

        // Vault flows remain fee-exempt.
        registry.setListed(VAULT, true);
        vm.startPrank(VAULT);
        uint256 usdcOut = tr.drawForVault(50e18);
        assertEq(usdcOut, 50e18);
        uint256 cdtOut = tr.retireForVault(50e18);
        assertEq(cdtOut, 50e18);
        vm.stopPrank();
    }
}
