// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorRegistry, IFactoryView, IRevDistRevenueRouter} from "../contracts/CuratorRegistry.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

// =====================================================================
// Mocks
// =====================================================================

/// @notice Stand-in for DeploymentVaultFactory's `isFactoryVault` getter.
contract MockFactory is IFactoryView {
    mapping(address => bool) public recognized;

    function setVault(address v, bool ok) external {
        recognized[v] = ok;
    }

    function isFactoryVault(address v) external view returns (bool) {
        return recognized[v];
    }
}

/// @notice Stand-in RevenueDistributor sink — records the slash routing so the
///         test can assert both the CDT transfer AND the `recordRevenue` call.
contract MockRevDist is IRevDistRevenueRouter {
    bytes32 public lastAsset;
    uint256 public lastAmount;
    uint256 public totalRecorded;
    uint256 public callCount;

    function recordRevenue(bytes32 asset, uint256 amount) external {
        lastAsset = asset;
        lastAmount = amount;
        totalRecorded += amount;
        callCount++;
    }
}

contract CuratorRegistryTest is Test {
    CuratorRegistry internal reg;
    MembraneToken internal cdt;
    MockFactory internal factory;
    MockRevDist internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ENGINE = address(0xE491E);

    // Curator vaults are just addresses that record on their own behalf.
    address internal constant VAULT = address(0xA017);
    address internal constant VAULT2 = address(0xA022);
    address internal constant BONDER = address(0xB0FDE);

    uint256 internal constant BASE_CAP = 100_000e18;

    /// @dev The served-asset denom slash revenue is attributed under (mirrors
    ///      DeployFullSystem._wireCurator: USDC == Transmuter.paired_asset_denom).
    bytes32 internal constant SERVED_DENOM = bytes32("USDC");

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        reg = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        factory = new MockFactory();
        revdist = new MockRevDist();

        // Grant OWNER mint so we can fund bonders, and wire the served-asset
        // denom the way the deploy script does (slash revenue keys on it).
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        reg.setServedAssetDenom(SERVED_DENOM);
        vm.stopPrank();

        factory.setVault(VAULT, true);
        factory.setVault(VAULT2, true);
    }

    function _init(address engine) internal {
        vm.prank(OWNER);
        reg.initialize(address(revdist), address(factory), engine);
    }

    function _fund(address who, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(who, amount);
        vm.prank(who);
        cdt.approve(address(reg), type(uint256).max);
    }

    function _listBonded(address vault, uint256 bond) internal {
        vm.prank(address(this));
        reg.list(vault);
        if (bond > 0) {
            _fund(BONDER, bond);
            vm.prank(BONDER);
            reg.postBond(vault, bond);
        }
    }

    /// @dev The new atomic settlement shape: fund the vault with CDT, approve
    ///      the registry, and call settlePayment as the vault (the registry
    ///      PULLS the CDT to the RevenueDistributor and records the ranking
    ///      slot). Replaces every old self-reported `recordPayment(vault, amt)`.
    function _settle(address vault, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(vault, amount);
        vm.prank(vault);
        cdt.approve(address(reg), amount);
        vm.prank(vault);
        reg.settlePayment(amount);
    }

    // ================================================================
    // Init / SET-ONCE
    // ================================================================

    function test_Initialize_HappyPath() public {
        _init(ENGINE);
        assertEq(reg.revenueDistributor(), address(revdist));
        assertEq(reg.vaultFactory(), address(factory));
        assertEq(reg.redemptionEngine(), ENGINE);
        assertTrue(reg.isInitialized());
    }

    function test_Initialize_OnlyOwner() public {
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        reg.initialize(address(revdist), address(factory), ENGINE);
    }

    function test_Initialize_RejectsZeroRevDist() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        reg.initialize(address(0), address(factory), ENGINE);
    }

    function test_Initialize_RejectsZeroFactory() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        reg.initialize(address(revdist), address(0), ENGINE);
    }

    function test_Initialize_AllowsZeroEngine() public {
        _init(address(0));
        assertEq(reg.redemptionEngine(), address(0));
    }

    function test_Initialize_RevertsSecondCall() public {
        _init(ENGINE);
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        reg.initialize(address(revdist), address(factory), ENGINE);
    }

    // ================================================================
    // setPointsSystem — SET-ONCE house sink
    // ================================================================

    function test_SetPointsSystem_SetOnceThenReverts() public {
        address ps = address(0x9015);
        vm.prank(OWNER);
        reg.setPointsSystem(ps);
        assertEq(reg.pointsSystem(), ps);

        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        reg.setPointsSystem(address(0x9016));
        // First wiring stands.
        assertEq(reg.pointsSystem(), ps);
    }

    function test_SetPointsSystem_RejectsZero() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        reg.setPointsSystem(address(0));
    }

    function test_SetPointsSystem_OnlyOwner() public {
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        reg.setPointsSystem(address(0x9015));
    }

    // ================================================================
    // Listing (factory-gated, dedupe)
    // ================================================================

    function test_List_HappyPath() public {
        _init(ENGINE);
        reg.list(VAULT);
        assertTrue(reg.isListed(VAULT));
        assertEq(reg.aumCap(VAULT), BASE_CAP); // base cap, no bond
        assertEq(reg.allVaultsLength(), 1);
        // Fresh vault lands in bucket 0.
        (address[] memory vaults,) = reg.bucketMembers(0);
        assertEq(vaults.length, 1);
        assertEq(vaults[0], VAULT);
    }

    function test_List_RejectsNonFactoryVault() public {
        _init(ENGINE);
        address stranger = address(0xDEAD);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotFactoryVault.selector, stranger));
        reg.list(stranger);
    }

    function test_List_RejectsDuplicate() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.AlreadyListed.selector, VAULT));
        reg.list(VAULT);
    }

    function test_List_RevertsBeforeInitialize() public {
        vm.expectRevert(MembraneAccessControl.NotInitialized.selector);
        reg.list(VAULT);
    }

    // ================================================================
    // Bond + cap math at ramp 0% / 50% / 100% (curve 20% / 12.5% / 5%)
    // ================================================================

    function test_BondCurve_Endpoints() public view {
        assertEq(reg.bondCurveWad(0), 20e16); // 20%
        assertEq(reg.bondCurveWad(5e17), 125e15); // 12.5% at ramp 50%
        assertEq(reg.bondCurveWad(1e18), 5e16); // 5%
    }

    function test_AumCap_Ramp0() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        // ramp 0 ⇒ curve 20% ⇒ incremental = bond × 5 = 5_000e18.
        assertEq(reg.rampOf(VAULT), 0);
        assertEq(reg.aumCap(VAULT), BASE_CAP + 5_000e18);
    }

    function test_AumCap_Ramp50() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.warp(block.timestamp + 45 days); // half of 90d
        assertEq(reg.rampOf(VAULT), 5e17);
        // curve 12.5% ⇒ incremental = bond / 0.125 = bond × 8 = 8_000e18.
        assertEq(reg.aumCap(VAULT), BASE_CAP + 8_000e18);
    }

    function test_AumCap_Ramp100() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.warp(block.timestamp + 90 days);
        assertEq(reg.rampOf(VAULT), 1e18);
        // curve 5% ⇒ incremental = bond × 20 = 20_000e18.
        assertEq(reg.aumCap(VAULT), BASE_CAP + 20_000e18);
    }

    function test_PostBond_RejectsUnlisted() public {
        _init(ENGINE);
        _fund(BONDER, 1e18);
        vm.prank(BONDER);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotListedError.selector, VAULT));
        reg.postBond(VAULT, 1e18);
    }

    function test_PostBond_RejectsZero() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.expectRevert(CuratorRegistry.ZeroAmount.selector);
        reg.postBond(VAULT, 0);
    }

    function test_PostBond_CustodyAndConservation() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        assertEq(reg.bondOf(VAULT), 1_000e18);
        assertEq(reg.totalBonded(), 1_000e18);
        assertEq(cdt.balanceOf(address(reg)), 1_000e18);
    }

    // ================================================================
    // Unbond winddown (delay + cap check)
    // ================================================================

    function test_BeginUnbond_RejectsNonVault() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), VAULT));
        reg.beginUnbond(VAULT, BASE_CAP);
    }

    function test_BeginUnbond_RejectsCapNotLower() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        uint256 cap = reg.aumCap(VAULT);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.InvalidNewCap.selector, cap, cap));
        reg.beginUnbond(VAULT, cap);
    }

    function test_CompleteUnbond_RevertsBeforeDelay() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.prank(VAULT);
        reg.beginUnbond(VAULT, BASE_CAP); // wind fully down to base
        vm.prank(VAULT);
        vm.expectRevert();
        reg.completeUnbond(VAULT);
    }

    function test_CompleteUnbond_RevertsWhenAumExceedsCap() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.prank(VAULT);
        reg.beginUnbond(VAULT, BASE_CAP);
        // Report AUM above the declared cap ⇒ completion blocked.
        vm.prank(VAULT);
        reg.setAum(BASE_CAP + 1);
        vm.warp(block.timestamp + 7 days + 1);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.AumExceedsCap.selector, BASE_CAP + 1, BASE_CAP));
        reg.completeUnbond(VAULT);
    }

    function test_CompleteUnbond_ReleasesBondAfterDelay() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.prank(VAULT);
        reg.beginUnbond(VAULT, BASE_CAP); // full winddown ⇒ requiredBond 0
        vm.prank(VAULT);
        reg.setAum(BASE_CAP); // at cap is allowed (<=)
        vm.warp(block.timestamp + 7 days + 1);

        uint256 pre = cdt.balanceOf(VAULT);
        vm.prank(VAULT);
        reg.completeUnbond(VAULT);
        assertEq(reg.bondOf(VAULT), 0);
        assertEq(reg.totalBonded(), 0);
        assertEq(cdt.balanceOf(VAULT) - pre, 1_000e18);
        assertEq(reg.aumCap(VAULT), BASE_CAP);
    }

    function test_CompleteUnbond_RevertsWithoutPending() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NoPendingUnbond.selector, VAULT));
        reg.completeUnbond(VAULT);
    }

    // ================================================================
    // settlePayment: auth, pull, attribution + trailing rate / bucket
    // ================================================================

    function test_SettlePayment_RejectsUnlistedCaller() public {
        _init(ENGINE);
        // address(this) is not a listed vault ⇒ NotVault(caller, caller).
        vm.expectRevert(
            abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), address(this))
        );
        reg.settlePayment(1e18);
    }

    function test_SettlePayment_RejectsZero() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(VAULT);
        vm.expectRevert(CuratorRegistry.ZeroAmount.selector);
        reg.settlePayment(0);
    }

    /// @notice The registry PULLS exactly `amt` from the calling vault to the
    ///         RevenueDistributor (atomic pay+record) — no self-report.
    function test_SettlePayment_PullsExactAmountToRevenueDistributor() public {
        _init(ENGINE);
        reg.list(VAULT);
        uint256 rdBefore = cdt.balanceOf(address(revdist));
        _settle(VAULT, 1_000e18);
        assertEq(cdt.balanceOf(address(revdist)) - rdBefore, 1_000e18, "exact amount pulled");
        assertEq(cdt.balanceOf(VAULT), 0, "vault fully debited");
        assertEq(reg.trailingPayments(VAULT), 1_000e18, "ranking slot recorded");
    }

    /// @notice With `servedAssetDenom` configured (setUp), settlePayment
    ///         attributes the pulled CDT via `recordRevenue(denom, amount)`.
    function test_SettlePayment_AttributesRevenueWhenDenomSet() public {
        _init(ENGINE);
        reg.list(VAULT);
        _settle(VAULT, 1_000e18);
        assertEq(revdist.callCount(), 1, "recordRevenue called once");
        assertEq(revdist.lastAsset(), SERVED_DENOM, "attributed under the served denom");
        assertEq(revdist.lastAmount(), 1_000e18);
        assertEq(revdist.totalRecorded(), 1_000e18);
    }

    /// @notice With the denom unset, settlePayment still pulls the CDT but
    ///         SKIPS recordRevenue and emits PaymentRevenueUnattributed.
    function test_SettlePayment_EmitsUnattributedWhenDenomUnset() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(OWNER);
        reg.setServedAssetDenom(bytes32(0));

        vm.prank(OWNER);
        cdt.mint(VAULT, 1_000e18);
        vm.prank(VAULT);
        cdt.approve(address(reg), 1_000e18);

        vm.expectEmit(true, false, false, true, address(reg));
        emit CuratorRegistry.PaymentRevenueUnattributed(VAULT, 1_000e18);
        vm.prank(VAULT);
        reg.settlePayment(1_000e18);

        // CDT still moved; nothing attributed under any key.
        assertEq(cdt.balanceOf(address(revdist)), 1_000e18, "CDT still transferred");
        assertEq(revdist.callCount(), 0, "recordRevenue skipped while denom unset");
        assertEq(reg.trailingPayments(VAULT), 1_000e18, "ranking still recorded");
    }

    function test_RealizedRate_TrailingAnnualized() public {
        _init(ENGINE);
        reg.list(VAULT);
        // AUM 1,000,000e18; pay 1,000e18 over the trailing 30-day window.
        vm.prank(VAULT);
        reg.setAum(1_000_000e18);
        _settle(VAULT, 1_000e18);

        // annualized = 1_000e18 × YEAR / 30days ; rate = annualized × 1e18 / aum
        uint256 annualized =
            MembraneMath.mulRatio(1_000e18, MembraneMath.SECONDS_PER_YEAR, 30 days);
        uint256 expected = MembraneMath.mulRatio(annualized, 1e18, 1_000_000e18);
        assertEq(reg.realizedRate(VAULT), expected);
    }

    function test_RealizedRate_ZeroWithoutPayments() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(VAULT);
        reg.setAum(1_000_000e18);
        assertEq(reg.realizedRate(VAULT), 0);
        assertEq(reg.bucketOf(VAULT), 0);
    }

    function test_SettlePayment_TrailingDecaysOutOfWindow() public {
        _init(ENGINE);
        reg.list(VAULT);
        _settle(VAULT, 500e18);
        assertEq(reg.trailingPayments(VAULT), 500e18);
        // Past the 30-day window the old payment rolls off.
        vm.warp(block.timestamp + 31 days);
        assertEq(reg.trailingPayments(VAULT), 0);
    }

    function test_Bucket_AssignmentAndMembershipMove() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(VAULT);
        reg.setAum(1_000_000e18);
        // Choose a payment that lands the vault in a nonzero bucket.
        _settle(VAULT, 10_000e18);

        uint256 b = reg.bucketOf(VAULT);
        assertGt(b, 0);
        assertEq(reg.bucketIndexOf(VAULT), b); // settled membership tracks live

        // Membership moved out of bucket 0 into bucket b.
        (address[] memory zero,) = reg.bucketMembers(0);
        assertEq(zero.length, 0);
        (address[] memory members, uint256[] memory aums) = reg.bucketMembers(b);
        assertEq(members.length, 1);
        assertEq(members[0], VAULT);
        assertEq(aums[0], 1_000_000e18);
    }

    function test_PokeRank_RefreshesAfterDecay() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(VAULT);
        reg.setAum(1_000_000e18);
        _settle(VAULT, 10_000e18);
        uint256 b = reg.bucketIndexOf(VAULT);
        assertGt(b, 0);

        // Time decays payments out of window; live bucket is now 0 but the
        // settled membership is stale until poked.
        vm.warp(block.timestamp + 31 days);
        assertEq(reg.bucketOf(VAULT), 0);
        assertEq(reg.bucketIndexOf(VAULT), b); // still stale

        reg.pokeRank(VAULT);
        assertEq(reg.bucketIndexOf(VAULT), 0);
        (address[] memory members,) = reg.bucketMembers(0);
        assertEq(members.length, 1);
        assertEq(members[0], VAULT);
    }

    // ================================================================
    // declareRate 7d gate
    // ================================================================

    function test_DeclareRate_FirstAllowedThenGated() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 3e16);
        assertEq(reg.declaredRate(VAULT), 3e16);

        // Second declare within 7d reverts.
        vm.prank(VAULT);
        vm.expectRevert();
        reg.declareRate(VAULT, 4e16);

        // After 7d it's allowed.
        vm.warp(block.timestamp + 7 days);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 4e16);
        assertEq(reg.declaredRate(VAULT), 4e16);
    }

    function test_DeclareRate_RejectsForeignCaller() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), VAULT));
        reg.declareRate(VAULT, 3e16);
    }

    // ================================================================
    // slash: auth, 10% cap, RevDist routing, ramp reset
    // ================================================================

    function test_Slash_OnlyRedemptionEngine() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotRedemptionEngine.selector, address(this)));
        reg.slash(VAULT, 100e18);
    }

    function test_Slash_RevertsWhenEngineUnset() public {
        _init(address(0)); // engine unwired
        _listBonded(VAULT, 1_000e18);
        vm.prank(ENGINE);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotRedemptionEngine.selector, ENGINE));
        reg.slash(VAULT, 100e18);
    }

    function test_Slash_CapsAtTenPercentOfBond() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        // failedAmount 500e18 but cap is bond/10 = 100e18.
        vm.prank(ENGINE);
        uint256 slashed = reg.slash(VAULT, 500e18);
        assertEq(slashed, 100e18);
        assertEq(reg.bondOf(VAULT), 900e18);
        assertEq(reg.totalBonded(), 900e18);
    }

    function test_Slash_UnderCapTakesFullAmount() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.prank(ENGINE);
        uint256 slashed = reg.slash(VAULT, 50e18); // below 100e18 cap
        assertEq(slashed, 50e18);
        assertEq(reg.bondOf(VAULT), 950e18);
    }

    function test_Slash_RoutesToRevenueDistributor() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.prank(ENGINE);
        reg.slash(VAULT, 500e18);

        // CDT physically moved to the distributor AND recordRevenue called.
        assertEq(cdt.balanceOf(address(revdist)), 100e18);
        assertEq(revdist.totalRecorded(), 100e18);
        // INVERTED: the old pin asserted `lastAsset == bytes32("CDT")` — the
        // undeliverable canonical key that permanently stranded slash revenue in
        // the RevenueDistributor's held* ledgers. Slash revenue now keys on the
        // configured served-asset denom.
        assertEq(revdist.lastAsset(), SERVED_DENOM);
        assertEq(revdist.lastAmount(), 100e18);
        assertEq(revdist.callCount(), 1);
    }

    /// @notice UNSET-denom guard (load-bearing): with `servedAssetDenom` at
    ///         bytes32(0), a slash must STILL succeed and move the CDT (slashing
    ///         liveness is sacred), but must SKIP `recordRevenue` (attributing
    ///         under a zero key would be silent misfiling) and emit the
    ///         `SlashRevenueUnattributed` diagnostic instead.
    function test_Slash_UnsetDenom_SkipsRecordRevenue_EmitsUnattributed() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);

        // Un-wire the denom (fresh registries start unset; this reverts to it).
        vm.prank(OWNER);
        reg.setServedAssetDenom(bytes32(0));

        vm.expectEmit(true, false, false, true, address(reg));
        emit CuratorRegistry.SlashRevenueUnattributed(VAULT, 100e18);
        vm.prank(ENGINE);
        uint256 slashed = reg.slash(VAULT, 500e18);

        // The slash itself is fully live: capped amount, bond debited, CDT moved.
        assertEq(slashed, 100e18, "slash executed at the 10% cap");
        assertEq(reg.bondOf(VAULT), 900e18, "bond debited");
        assertEq(cdt.balanceOf(address(revdist)), 100e18, "CDT still transferred to the distributor");
        // But NO attribution happened — the CDT sits unattributed until the
        // denom is configured (then a permissionless flush can deliver it).
        assertEq(revdist.callCount(), 0, "recordRevenue skipped while the denom is unset");
        assertEq(revdist.totalRecorded(), 0, "nothing attributed under any key");
    }

    function test_Slash_ResetsRampClock() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.warp(block.timestamp + 90 days);
        assertEq(reg.rampOf(VAULT), 1e18); // fully ramped

        vm.prank(ENGINE);
        reg.slash(VAULT, 10e18);
        assertEq(reg.rampOf(VAULT), 0); // ramp clock reset
        // cap now uses the strict 20% curve again on the surviving bond.
        assertEq(reg.aumCap(VAULT), BASE_CAP + (1_000e18 - 10e18) * 5);
    }

    function test_Slash_ZeroBond_NoRoutingNoRevert() public {
        _init(ENGINE);
        reg.list(VAULT); // no bond
        vm.prank(ENGINE);
        uint256 slashed = reg.slash(VAULT, 100e18);
        assertEq(slashed, 0);
        assertEq(revdist.callCount(), 0); // recordRevenue not called on zero
    }

    // ================================================================
    // slashOnLoss (S3 allocation-loss bridge) + slash() points forfeiture
    // ================================================================

    function test_SlashOnLoss_OnlyTheVaultItself() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.prank(address(0xBAD));
        vm.expectRevert(
            abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(0xBAD), VAULT)
        );
        reg.slashOnLoss(VAULT, 1e17);
    }

    function test_SlashOnLoss_RejectsUnlisted() public {
        _init(ENGINE);
        vm.prank(VAULT); // factory-recognized but never listed
        vm.expectRevert(
            abi.encodeWithSelector(CuratorRegistry.NotListedError.selector, VAULT)
        );
        reg.slashOnLoss(VAULT, 1e17);
    }

    /// @notice Pro-rata: slashed = bond x lossRatio (no 10% incident cap —
    ///         allocation losses bleed the bond exactly as share capital).
    function test_SlashOnLoss_ProRataRoutesAndResetsRamp() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.warp(block.timestamp + 90 days);
        assertEq(reg.rampOf(VAULT), 1e18);

        vm.prank(VAULT);
        uint256 slashed = reg.slashOnLoss(VAULT, 2e17); // 20% loss
        assertEq(slashed, 200e18, "bond x ratio");
        assertEq(reg.bondOf(VAULT), 800e18);
        assertEq(reg.totalBonded(), 800e18);
        assertEq(cdt.balanceOf(address(revdist)), 200e18, "CDT routed to revdist");
        assertEq(revdist.lastAsset(), SERVED_DENOM, "attributed under the served denom");
        assertEq(reg.rampOf(VAULT), 0, "any slash resets the ramp");
        assertEq(cdt.balanceOf(address(reg)), reg.totalBonded(), "bond conservation");
    }

    function test_SlashOnLoss_RatioClampedAtWad() public {
        _init(ENGINE);
        _listBonded(VAULT, 100e18);
        vm.prank(VAULT);
        uint256 slashed = reg.slashOnLoss(VAULT, 3e18); // >100% clamps to all
        assertEq(slashed, 100e18);
        assertEq(reg.bondOf(VAULT), 0);
    }

    function test_SlashOnLoss_ZeroBondNoRevert() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(VAULT);
        assertEq(reg.slashOnLoss(VAULT, 5e17), 0);
        assertEq(revdist.callCount(), 0);
    }

    /// @notice The redemption-incident slash() forfeits the curator's points:
    ///         it resolves vault -> curator and reports lossRatio 0 (pure
    ///         forfeiture) to the wired PointsSystem.
    function test_Slash_FiresPointsForfeiture() public {
        _init(ENGINE);
        MockPointsSink pts = new MockPointsSink();
        vm.prank(OWNER);
        reg.setPointsSystem(address(pts));

        // A vault with a curator() getter (the IVaultCurator probe target).
        MockCuratorVaultShell shell = new MockCuratorVaultShell(address(0xC0));
        factory.setVault(address(shell), true);
        _listBonded(address(shell), 1_000e18);

        vm.prank(ENGINE);
        reg.slash(address(shell), 10e18);

        assertEq(pts.calls(), 1, "reportCuratorLoss fired");
        assertEq(pts.lastCurator(), address(0xC0), "resolved via curator()");
        assertEq(pts.lastRatio(), 0, "pure forfeiture signal");
    }

    /// @notice A bare-address vault (no curator() code) skips the points
    ///         report but the slash itself is untouched — liveness is sacred.
    function test_Slash_PointsProbeFailureNeverBricksSlash() public {
        _init(ENGINE);
        MockPointsSink pts = new MockPointsSink();
        vm.prank(OWNER);
        reg.setPointsSystem(address(pts));
        _listBonded(VAULT, 1_000e18); // bare address, no curator() to probe

        vm.prank(ENGINE);
        uint256 slashed = reg.slash(VAULT, 10e18);
        assertEq(slashed, 10e18, "slash proceeds");
        assertEq(pts.calls(), 0, "probe failed silently, no report");
    }

    // ================================================================
    // Bond conservation invariant across a slash
    // ================================================================

    function test_BondConservation_HoldsThroughSlash() public {
        _init(ENGINE);
        _listBonded(VAULT, 1_000e18);
        vm.prank(ENGINE);
        reg.slash(VAULT, 500e18);
        assertEq(cdt.balanceOf(address(reg)), reg.totalBonded());
        assertEq(reg.totalBonded(), 900e18);
    }

    // ================================================================
    // Avoidance rate (IAvoidanceRateSource, HP-35 / HP-35b)
    // ================================================================

    /// @dev Give a listed vault an AUM + one payment (small ⇒ realizedRate stays
    ///      under 0.5% ⇒ bucket 0), so several such vaults co-locate in the
    ///      lowest bucket and exercise the AUM-weighted average.
    function _seedRate(address vault, uint256 aum, uint256 pay) internal {
        vm.prank(vault);
        reg.setAum(aum);
        _settle(vault, pay);
    }

    function test_Avoidance_GenesisSeedBeforeAnyPayment() public {
        _init(ENGINE);
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
        assertEq(reg.avoidanceRate(), 1e16); // 1% (§A11 pin)
    }

    function test_Avoidance_LowestBucketAumWeighted() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        _seedRate(VAULT, 100_000e18, 10e18);
        _seedRate(VAULT2, 200_000e18, 30e18);

        uint256 r1 = reg.realizedRate(VAULT);
        uint256 r2 = reg.realizedRate(VAULT2);
        // both under 0.5% ⇒ both in bucket 0 (the discovery set).
        assertEq(reg.bucketOf(VAULT), 0);
        assertEq(reg.bucketOf(VAULT2), 0);
        uint256 expected = (r1 * 100_000e18 + r2 * 200_000e18) / (300_000e18);
        assertEq(reg.avoidanceRate(), expected);
    }

    function test_Avoidance_HoldsLastWhenNoExposedAum() public {
        _init(ENGINE);
        // A CDT-denominated vault is NOT redemption-exposed (HP-35): even listed
        // + paying, it never enters the discovery set ⇒ rate holds genesis.
        MockCdtVault cdtVault = new MockCdtVault(address(cdt));
        factory.setVault(address(cdtVault), true);
        _listBonded(address(cdtVault), 0);
        _seedRate(address(cdtVault), 100_000e18, 10e18);

        assertFalse(reg.redemptionExposed(address(cdtVault)));
        assertEq(reg.avoidanceRate(), 1e16); // still genesis (hold-last)
    }

    // --- G4 de-minimis floor stress: 3% of total exposed AUM ---
    //
    // A dust vault parked in the lowest bucket (rate ≈ 0) tries to drag the
    // borrower avoidance rate down. The 3% floor decides whether it can. These
    // two cases bracket the pinned 3% — below it the dust is ignored (the legit
    // vault sets the rate), at/above it the vault is a real participant. Gaming
    // the rate therefore costs ≥ 3% of exposed TVL in bonded capital.

    function test_Avoidance_DeMinimisFloor_BlocksDustBelow3pct() public {
        _init(ENGINE);
        _listBonded(VAULT, 0); // legit, larger
        _listBonded(VAULT2, 0); // dust
        _seedRate(VAULT, 97_000e18, 97e18); // ~1.2% ⇒ a higher bucket
        _seedRate(VAULT2, 2_000e18, 1); // ~0% ⇒ bucket 0; 2% of 99k < 3% floor

        assertEq(reg.bucketOf(VAULT2), 0); // dust sits in the lowest bucket
        assertGt(reg.bucketOf(VAULT), 0); // legit is higher
        // Dust is excluded ⇒ the LOWEST QUALIFYING bucket (the legit vault) wins,
        // NOT the dust's ~0 in bucket 0.
        assertEq(reg.avoidanceRate(), reg.realizedRate(VAULT));
        assertGt(reg.avoidanceRate(), 0);
    }

    function test_Avoidance_DeMinimisFloor_AdmitsVaultAbove3pct() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        _seedRate(VAULT, 97_000e18, 97e18); // higher bucket
        _seedRate(VAULT2, 5_000e18, 1); // bucket 0; ~4.9% of 102k ≥ 3% floor

        // Now the low-bucket vault QUALIFIES and sets the rate (its ~0), dragging
        // the avoidance rate below the legit vault's — it is a real participant,
        // not dust.
        assertEq(reg.bucketOf(VAULT2), 0);
        assertEq(reg.avoidanceRate(), reg.realizedRate(VAULT2));
        assertLt(reg.avoidanceRate(), reg.realizedRate(VAULT));
    }

    function test_Avoidance_CdtVaultExcludedFromWeighting() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _seedRate(VAULT, 100_000e18, 10e18);

        MockCdtVault cdtVault = new MockCdtVault(address(cdt));
        factory.setVault(address(cdtVault), true);
        _listBonded(address(cdtVault), 0);
        _seedRate(address(cdtVault), 100_000e18, 40e18); // would drag the blend

        // Only the exposed vault sets the rate; the CDT vault is skipped.
        assertEq(reg.avoidanceRate(), reg.realizedRate(VAULT));
    }
}

/// @dev PointsSystem loss-report sink for the slash forfeiture wiring.
contract MockPointsSink {
    address public lastCurator;
    uint256 public lastRatio;
    uint256 public calls;

    function reportCuratorLoss(address curator, uint256 lossRatioWad) external {
        lastCurator = curator;
        lastRatio = lossRatioWad;
        calls++;
    }
}

/// @dev Minimal vault shell exposing curator() for the IVaultCurator probe.
contract MockCuratorVaultShell {
    address public immutable curator;

    constructor(address c) {
        curator = c;
    }
}

/// @dev A CDT-denominated curator vault: asset()==cdt ⇒ not redemption-exposed.
contract MockCdtVault {
    address private immutable _cdt;

    constructor(address cdt_) {
        _cdt = cdt_;
    }

    function asset() external view returns (address) {
        return _cdt;
    }
}
