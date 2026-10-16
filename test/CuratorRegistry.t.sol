// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";

import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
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
    mapping(address => bool) public isCuratorVault;
    mapping(address => address) public carryLedgerOf;

    function setVault(address v, bool ok) external {
        recognized[v] = ok;
    }

    function setPrimaryCuratorVault(address v, bool primary, address ledger) external {
        isCuratorVault[v] = primary;
        carryLedgerOf[v] = ledger;
    }

    function isFactoryVault(address v) external view returns (bool) {
        return recognized[v];
    }
}

contract RegistryExposureLedgerMock {
    error WrongRegistry(address caller);

    address public immutable expectedRegistry;
    uint256 public calls;

    constructor(address expectedRegistry_) {
        expectedRegistry = expectedRegistry_;
    }

    function recordExposureCheckpoint(uint256, uint256) external {
        if (msg.sender != expectedRegistry) revert WrongRegistry(msg.sender);
        ++calls;
    }
}

/// @notice Stand-in RevenueDistributor sink — records the slash routing so the
///         test can assert both the CDT transfer AND the `recordRevenue` call.
contract MockRevDist is IRevDistRevenueRouter {
    bytes32 public lastAsset;
    uint256 public lastAmount;
    uint256 public totalRecorded;
    uint256 public callCount;
    bool public revertRecording;

    function setRevertRecording(bool value) external {
        revertRecording = value;
    }

    function recordRevenue(bytes32 asset, uint256 amount) external {
        if (revertRecording) revert("sink unavailable");
        lastAsset = asset;
        lastAmount = amount;
        totalRecorded += amount;
        callCount++;
    }
}

contract CuratorRegistryTest is Test {
    using stdStorage for StdStorage;

    event RateIncreaseDeclared(address indexed vault, uint256 rateWad, uint64 validAt);

    CuratorRegistry internal reg;
    MembraneToken internal cdt;
    MockFactory internal factory;
    MockFactory internal legacyFactory;
    MockRevDist internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ENGINE = address(0xE491E);
    address internal constant TRANSMUTER = address(0x7A115);

    /// @dev Stand-in for the `CuratorAllocator` organ — the SOLE writer of the
    ///      tracked-AUM ledger (T3/R15). A bare EOA is the RIGHT stub here, not
    ///      a shortcut: `creditAum`/`debitAum` authorize on
    ///      `msg.sender == curatorAllocator` and nothing else, so an EOA
    ///      exercises the registry's entire write policy. Deploying the real
    ///      allocator would drag an ERC-4626 vault, its asset, and a deposit
    ///      path into a unit test whose subject is the LEDGER, not the routing —
    ///      and would make these tests fail for reasons that are not the
    ///      registry's. The allocator's own behavior is covered end-to-end in
    ///      test/CuratorAllocator.t.sol.
    address internal constant ALLOCATOR = address(0xA110C);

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
        legacyFactory = new MockFactory();
        revdist = new MockRevDist();

        // Grant OWNER mint so we can fund bonders, and wire the served-asset
        // denom the way the deploy script does (slash revenue keys on it).
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        reg.setServedAssetDenom(SERVED_DENOM);
        reg.setTransmuter(TRANSMUTER);
        vm.stopPrank();

        // These bare-address fixtures exercise the Registry's generic ledger
        // behavior. Classify them through an approved extra factory so they do
        // not impersonate paired-asset CuratorVaults that require a canonical
        // bond escrow.
        legacyFactory.setVault(VAULT, true);
        legacyFactory.setVault(VAULT2, true);
    }

    function _init(address engine) internal {
        vm.startPrank(OWNER);
        reg.initialize(address(revdist), address(factory), engine, ALLOCATOR);
        reg.addFactory(address(legacyFactory));
        vm.stopPrank();
    }

    /// @dev Move tracked AUM the ONLY way it can now be moved: as the allocator
    ///      organ, naming the vault explicitly. Every AUM-seeding site in this
    ///      file goes through these two helpers so the auth shape is stated
    ///      once and cannot drift back to a vault self-report.
    function _credit(address vault, uint256 amount) internal {
        vm.prank(ALLOCATOR);
        reg.creditAum(vault, amount);
    }

    function _debit(address vault, uint256 amount) internal {
        vm.prank(ALLOCATOR);
        reg.debitAum(vault, amount);
    }

    function _syncExposure(address vault, uint256 amount) internal {
        vm.prank(TRANSMUTER);
        reg.syncRedemptionExposure(vault, amount);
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
    ///      PULLS the CDT to the RevenueDistributor and records the cumulative
    ///      payment). Extra-factory templates use this instead of the primary
    ///      template's transfer-then-record compatibility path.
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
        assertEq(reg.curatorAllocator(), ALLOCATOR);
        assertEq(reg.transmuter(), TRANSMUTER);
        assertTrue(reg.isInitialized());
    }

    function test_SetTransmuter_OnlyOwnerSetOnceAndNonzero() public {
        CuratorRegistry fresh = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));

        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        fresh.setTransmuter(TRANSMUTER);

        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        fresh.setTransmuter(address(0));

        vm.prank(OWNER);
        fresh.setTransmuter(TRANSMUTER);
        assertEq(fresh.transmuter(), TRANSMUTER);

        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        fresh.setTransmuter(address(0xBEEF));
        assertEq(fresh.transmuter(), TRANSMUTER);
    }

    function test_Initialize_OnlyOwner() public {
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        reg.initialize(address(revdist), address(factory), ENGINE, ALLOCATOR);
    }

    function test_Initialize_RejectsZeroRevDist() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        reg.initialize(address(0), address(factory), ENGINE, ALLOCATOR);
    }

    function test_Initialize_RejectsZeroFactory() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        reg.initialize(address(revdist), address(0), ENGINE, ALLOCATOR);
    }

    /// @dev The allocator is REQUIRED, unlike the redemption engine below.
    ///      A zero engine degrades one optional path (`slash` reverts until W3
    ///      ships); a zero allocator makes the ranking DENOMINATOR permanently
    ///      unwritable — `creditAum` would compare `msg.sender` against
    ///      `address(0)` and reject everyone, parking every listed vault at
    ///      bucket 0 forever with no setter to recover. `initialize` is
    ///      one-shot, so this must be caught at deploy, not after.
    function test_Initialize_RejectsZeroAllocator() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        reg.initialize(address(revdist), address(factory), ENGINE, address(0));
    }

    function test_Initialize_AllowsZeroEngine() public {
        _init(address(0));
        assertEq(reg.redemptionEngine(), address(0));
    }

    function test_Initialize_RevertsSecondCall() public {
        _init(ENGINE);
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        reg.initialize(address(revdist), address(factory), ENGINE, ALLOCATOR);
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
        factory.setVault(VAULT, true);
        reg.list(VAULT);
        assertTrue(reg.isListed(VAULT));
        assertTrue(reg.incentivesEnabled(VAULT), "canonical CuratorVault incentives activate on listing");
        assertEq(reg.aumCap(VAULT), BASE_CAP); // base cap, no bond
        assertEq(reg.allVaultsLength(), 1);
        // Listing alone creates no live redemption membership.
        (address[] memory vaults,) = reg.bucketMembers(0);
        assertEq(vaults.length, 0);
        assertFalse(reg.inRedemptionSet(VAULT));
    }

    function test_List_PermissionlessAutoEnablesCanonicalCuratorVault() public {
        _init(ENGINE);
        factory.setVault(VAULT, true);
        vm.prank(address(0x5157));
        reg.list(VAULT);
        assertTrue(reg.incentivesEnabled(VAULT), "canonical provenance makes activation permissionless");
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
        _listBonded(VAULT, 1000e18);
        // ramp 0 ⇒ curve 20% ⇒ incremental = bond × 5 = 5_000e18.
        assertEq(reg.rampOf(VAULT), 0);
        assertEq(reg.aumCap(VAULT), BASE_CAP + 5000e18);
    }

    function test_AumCap_Ramp50() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
        vm.warp(block.timestamp + 45 days); // half of 90d
        assertEq(reg.rampOf(VAULT), 5e17);
        // curve 12.5% ⇒ incremental = bond / 0.125 = bond × 8 = 8_000e18.
        assertEq(reg.aumCap(VAULT), BASE_CAP + 8000e18);
    }

    function test_AumCap_Ramp100() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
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
        _listBonded(VAULT, 1000e18);
        assertEq(reg.bondOf(VAULT), 1000e18);
        assertEq(reg.totalBonded(), 1000e18);
        assertEq(cdt.balanceOf(address(reg)), 1000e18);
    }

    // ================================================================
    // Unbond winddown (delay + cap check)
    // ================================================================

    function test_BeginUnbond_RejectsNonVault() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), VAULT));
        reg.beginUnbond(VAULT, BASE_CAP);
    }

    function test_BeginUnbond_RejectsCapNotLower() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
        uint256 cap = reg.aumCap(VAULT);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.InvalidNewCap.selector, cap, cap));
        reg.beginUnbond(VAULT, cap);
    }

    function test_CompleteUnbond_RevertsAtFourteenDaysMinusOne() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
        uint256 startedAt = block.timestamp;
        vm.prank(VAULT);
        reg.beginUnbond(VAULT, BASE_CAP); // wind fully down to base

        vm.warp(startedAt + 14 days - 1);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.UnbondNotReady.selector, uint64(startedAt + 14 days)));
        reg.completeUnbond(VAULT);
    }

    function test_CompleteUnbond_RevertsWhenAumExceedsCap() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
        vm.prank(VAULT);
        reg.beginUnbond(VAULT, BASE_CAP);
        // Track AUM above the declared cap ⇒ completion blocked.
        _credit(VAULT, BASE_CAP + 1);
        vm.warp(block.timestamp + 14 days);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.AumExceedsCap.selector, BASE_CAP + 1, BASE_CAP));
        reg.completeUnbond(VAULT);
    }

    function test_CompleteUnbond_ReleasesBondAtExactFourteenDays() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
        uint256 startedAt = block.timestamp;
        vm.prank(VAULT);
        reg.beginUnbond(VAULT, BASE_CAP); // full winddown ⇒ requiredBond 0
        _credit(VAULT, BASE_CAP); // at cap is allowed (<=)
        vm.warp(startedAt + 14 days);

        uint256 pre = cdt.balanceOf(VAULT);
        vm.prank(VAULT);
        reg.completeUnbond(VAULT);
        assertEq(reg.bondOf(VAULT), 0);
        assertEq(reg.totalBonded(), 0);
        assertEq(cdt.balanceOf(VAULT) - pre, 1000e18);
        assertEq(reg.aumCap(VAULT), BASE_CAP);
    }

    function test_CompleteUnbond_RevertsWithoutPending() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NoPendingUnbond.selector, VAULT));
        reg.completeUnbond(VAULT);
    }

    // ================================================================
    // creditAum / debitAum: auth, zero-guard, clamp (T3 — closes R15)
    //
    // The AUM ledger takes FLOWS, never a level. There is deliberately no
    // setter, so these two entrypoints are the whole write surface and their
    // guards are the whole write policy.
    //
    // The FIRST guard is the organ rule: `msg.sender == curatorAllocator`, and
    // nothing else. The vault named in the argument has no say at all — which
    // is the point, since the predecessor design let the vault write the
    // denominator it was ranked by.
    // ================================================================

    /// @dev THE property of the organ design: a LISTED, well-behaved vault —
    ///      the exact caller the predecessor `creditAum(uint256)` was built to
    ///      authorize — is now rejected outright. This is not an access-control
    ///      nicety: the vault is the measured subject, and a measured subject
    ///      that can write its own denominator can buy the top of the
    ///      redemption ladder by understating it (R15). Listing does not soften
    ///      the check, and neither does naming yourself in the argument.
    function test_CreditAum_RejectsListedVaultCaller() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotCuratorAllocator.selector, VAULT));
        reg.creditAum(VAULT, 1000e18);
        // And nothing moved.
        assertEq(reg.trackedAum(VAULT), 0, "rejected credit left the ledger untouched");
    }

    function test_DebitAum_RejectsListedVaultCaller() public {
        _init(ENGINE);
        reg.list(VAULT);
        _credit(VAULT, 1000e18);

        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotCuratorAllocator.selector, VAULT));
        reg.debitAum(VAULT, 1000e18);
        assertEq(reg.trackedAum(VAULT), 1000e18, "rejected debit left the ledger untouched");
    }

    /// @dev The owner is not a back door either. There is no privileged write
    ///      path to the ledger — only the organ.
    function test_CreditAum_RejectsOwnerCaller() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotCuratorAllocator.selector, OWNER));
        reg.creditAum(VAULT, 1000e18);
    }

    /// @dev The allocator still cannot credit a vault the registry does not
    ///      list. The organ check runs FIRST, so this asserts the SECOND guard
    ///      survived the auth rework rather than being subsumed by it.
    function test_CreditAum_RejectsUnlistedVault() public {
        _init(ENGINE);
        address stranger = address(0xDEAD01);
        vm.prank(ALLOCATOR);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotListedError.selector, stranger));
        reg.creditAum(stranger, 1000e18);
    }

    function test_DebitAum_RejectsUnlistedVault() public {
        _init(ENGINE);
        address stranger = address(0xDEAD02);
        vm.prank(ALLOCATOR);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotListedError.selector, stranger));
        reg.debitAum(stranger, 1000e18);
    }

    function test_CreditAum_RejectsZero() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(ALLOCATOR);
        vm.expectRevert(CuratorRegistry.ZeroAmount.selector);
        reg.creditAum(VAULT, 0);
    }

    function test_DebitAum_RejectsZero() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(ALLOCATOR);
        vm.expectRevert(CuratorRegistry.ZeroAmount.selector);
        reg.debitAum(VAULT, 0);
    }

    /// @dev An outflow larger than the tracked balance CLAMPS at zero rather
    ///      than reverting: bricking a vault's withdraw path to defend a
    ///      ranking number would trap depositors. The clamp must also keep the
    ///      gross legs honest — `trackedOutflow` records what was APPLIED, so
    ///      the `inflow - outflow == trackedAum` identity survives it.
    function test_DebitAum_ClampsInsteadOfUnderflowing() public {
        _init(ENGINE);
        reg.list(VAULT);

        _credit(VAULT, 100e18);
        assertEq(reg.trackedAum(VAULT), 100e18);

        _debit(VAULT, 250e18); // over-debit: must not underflow

        assertEq(reg.trackedAum(VAULT), 0, "clamped to zero, no underflow");
        assertEq(reg.trackedInflow(VAULT), 100e18, "gross inflow untouched");
        assertEq(reg.trackedOutflow(VAULT), 100e18, "outflow records the APPLIED amount");
        assertEq(
            reg.trackedInflow(VAULT) - reg.trackedOutflow(VAULT),
            reg.trackedAum(VAULT),
            "inflow - outflow == trackedAum survives the clamp"
        );
    }

    // ================================================================
    // recordPayment: authenticated actual-payment observability only
    // ================================================================

    function test_SettlePayment_RejectsUnlistedCaller() public {
        _init(ENGINE);
        // address(this) is not a listed vault ⇒ NotVault(caller, caller).
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), address(this)));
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
        _settle(VAULT, 1000e18);
        assertEq(cdt.balanceOf(address(revdist)) - rdBefore, 1000e18, "exact amount pulled");
        assertEq(cdt.balanceOf(VAULT), 0, "vault fully debited");
        assertEq(reg.totalPayments(VAULT), 1000e18, "cumulative payment recorded");
    }

    /// @notice With `servedAssetDenom` configured (setUp), settlePayment
    ///         attributes the pulled CDT via `recordRevenue(denom, amount)`.
    function test_SettlePayment_AttributesRevenueWhenDenomSet() public {
        _init(ENGINE);
        reg.list(VAULT);
        _settle(VAULT, 1000e18);
        assertEq(revdist.callCount(), 1, "recordRevenue called once");
        assertEq(revdist.lastAsset(), SERVED_DENOM, "attributed under the served denom");
        assertEq(revdist.lastAmount(), 1000e18);
        assertEq(revdist.totalRecorded(), 1000e18);
    }

    /// @notice With the denom unset, settlePayment still pulls the CDT but
    ///         SKIPS recordRevenue and emits PaymentRevenueUnattributed.
    function test_SettlePayment_EmitsUnattributedWhenDenomUnset() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(OWNER);
        reg.setServedAssetDenom(bytes32(0));

        vm.prank(OWNER);
        cdt.mint(VAULT, 1000e18);
        vm.prank(VAULT);
        cdt.approve(address(reg), 1000e18);

        vm.expectEmit(true, false, false, true, address(reg));
        emit CuratorRegistry.PaymentRevenueUnattributed(VAULT, 1000e18);
        vm.prank(VAULT);
        reg.settlePayment(1000e18);

        // CDT still moved; nothing attributed under any key.
        assertEq(cdt.balanceOf(address(revdist)), 1000e18, "CDT still transferred");
        assertEq(revdist.callCount(), 0, "recordRevenue skipped while denom unset");
        assertEq(reg.totalPayments(VAULT), 1000e18, "cumulative payment recorded");
    }

    function test_RecordPayment_RejectsForeignCaller() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), VAULT));
        reg.recordPayment(VAULT, 1e18);
    }

    function test_RecordPayment_RejectsZero() public {
        _init(ENGINE);
        factory.setVault(VAULT, true);
        reg.list(VAULT);
        vm.prank(VAULT);
        vm.expectRevert(CuratorRegistry.ZeroAmount.selector);
        reg.recordPayment(VAULT, 0);
    }

    function test_RecordPayment_AccumulatesWithoutChangingDeclaredRank() public {
        _init(ENGINE);
        reg.list(VAULT);
        _credit(VAULT, 100_000e18);
        factory.setVault(VAULT, true);
        _fund(VAULT, 125e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 3e16);
        uint256 bucketBefore = reg.bucketIndexOf(VAULT);

        vm.prank(VAULT);
        cdt.transfer(address(revdist), 100e18);
        uint256 revenueBalance = cdt.balanceOf(address(revdist));
        vm.prank(VAULT);
        reg.recordPayment(VAULT, 100e18);
        assertEq(cdt.balanceOf(address(revdist)), revenueBalance, "already-pushed CDT not pulled again");

        vm.prank(VAULT);
        cdt.transfer(address(revdist), 25e18);
        revenueBalance = cdt.balanceOf(address(revdist));
        vm.prank(VAULT);
        reg.recordPayment(VAULT, 25e18);
        assertEq(cdt.balanceOf(address(revdist)), revenueBalance, "second record also bookkeeping-only");

        assertEq(reg.totalPayments(VAULT), 125e18);
        assertEq(revdist.totalRecorded(), 125e18, "both pushed payments attributed");
        assertEq(revdist.lastAsset(), SERVED_DENOM);
        assertEq(reg.rateDenominator(VAULT), 100_000e18, "denominator = tracked AUM");
        assertEq(reg.declaredRate(VAULT), 3e16, "declared APR is canonical");
        assertEq(reg.bucketIndexOf(VAULT), bucketBefore, "payment cannot reorder rank");
    }

    function test_RecordPayment_UnsetDenomEmitsWithoutSecondTransferOrAttribution() public {
        _init(ENGINE);
        factory.setVault(VAULT, true);
        reg.list(VAULT);
        vm.prank(OWNER);
        reg.setServedAssetDenom(bytes32(0));
        _fund(VAULT, 100e18);
        vm.prank(VAULT);
        cdt.transfer(address(revdist), 100e18);
        uint256 revenueBalance = cdt.balanceOf(address(revdist));

        vm.expectEmit(true, false, false, true, address(reg));
        emit CuratorRegistry.PaymentRevenueUnattributed(VAULT, 100e18);
        vm.prank(VAULT);
        reg.recordPayment(VAULT, 100e18);

        assertEq(cdt.balanceOf(address(revdist)), revenueBalance, "record remains transfer-free");
        assertEq(revdist.callCount(), 0, "zero denom is deliberately unattributed");
        assertEq(reg.totalPayments(VAULT), 100e18, "delivery remains observable");
    }

    function test_DeclarationRemainsObligationAndDoesNotCreateObservedRank() public {
        _init(ENGINE);
        reg.list(VAULT);
        _credit(VAULT, 100_000e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 4e16);
        assertEq(reg.totalPayments(VAULT), 0);
        assertEq(reg.declaredRate(VAULT), 4e16);
        assertEq(reg.ordinaryRate(VAULT), 0);
        assertEq(reg.bucketOf(VAULT), 0);
        assertFalse(reg.inRedemptionSet(VAULT));
    }

    function test_SettlePayment_CumulativeObservabilityDoesNotDecay() public {
        _init(ENGINE);
        reg.list(VAULT);
        _settle(VAULT, 500e18);
        assertEq(reg.totalPayments(VAULT), 500e18);
        vm.warp(block.timestamp + 31 days);
        assertEq(reg.totalPayments(VAULT), 500e18, "lifetime total has no trailing ring");
    }

    function test_LiveMembershipDoesNotMoveOnDeclaration() public {
        _init(ENGINE);
        reg.list(VAULT);
        _credit(VAULT, 100_000e18);
        _syncExposure(VAULT, 100_000e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 4e16);

        uint256 b = reg.bucketOf(VAULT);
        assertEq(b, 0);
        assertEq(reg.bucketIndexOf(VAULT), b);

        (address[] memory zero,) = reg.bucketMembers(0);
        assertEq(zero.length, 1);
        (address[] memory members, uint256[] memory aums) = reg.bucketMembers(b);
        assertEq(members.length, 1);
        assertEq(members[0], VAULT);
        assertEq(aums[0], 100_000e18);
    }

    function test_DeclarationDoesNotReorderObservedBandMembers() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        _credit(VAULT, 10_000e18);
        _credit(VAULT2, 10_000e18);
        _syncExposure(VAULT, 10_000e18);
        _syncExposure(VAULT2, 10_000e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 12e15);
        vm.prank(VAULT2);
        reg.declareRate(VAULT2, 11e15);

        (address[] memory members,) = reg.bucketMembers(0);
        assertEq(members.length, 2);
        assertEq(members[0], VAULT);
        assertEq(members[1], VAULT2);

        vm.warp(block.timestamp + 7 days);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 11e15);
        (members,) = reg.bucketMembers(0);
        assertEq(members[0], VAULT, "obligation update preserves satellite membership");
        assertEq(members[1], VAULT2);
    }

    function test_MaxDeclarationCannotMoveObservedBand() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        _credit(VAULT, 10_000e18);
        _credit(VAULT2, 10_000e18);
        _syncExposure(VAULT, 10_000e18);
        _syncExposure(VAULT2, 10_000e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, type(uint256).max);
        vm.prank(VAULT2);
        reg.declareRate(VAULT2, type(uint256).max - 1);

        (address[] memory members,) = reg.bucketMembers(0);
        assertEq(members.length, 2);
        (address[] memory capped,) = reg.bucketMembers(reg.MAX_BUCKET_INDEX());
        assertEq(capped.length, 0);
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

    function test_PrimaryRateIncrease_NoticesForSevenDaysAndPermissionlessActivationIsBoundaryExact() public {
        _init(ENGINE);
        factory.setVault(VAULT, true);
        reg.list(VAULT);

        uint64 validAt = uint64(block.timestamp + 7 days);
        vm.expectEmit(true, false, false, true, address(reg));
        emit RateIncreaseDeclared(VAULT, 3e16, validAt);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 3e16);

        assertEq(reg.declaredRate(VAULT), 0, "old active rate protects users during notice");
        (uint256 pending, uint64 pendingValidAt) = reg.pendingRate(VAULT);
        assertEq(pending, 3e16);
        assertEq(pendingValidAt, validAt);
        assertFalse(reg.applyPendingRate(VAULT), "pre-boundary apply is a permissionless no-op");

        vm.warp(validAt - 1);
        assertFalse(reg.applyPendingRate(VAULT));
        vm.warp(validAt);
        vm.prank(address(0xA11CE55));
        assertTrue(reg.applyPendingRate(VAULT), "any caller materializes the noticed raise at t=7d");
        assertEq(reg.declaredRate(VAULT), 3e16);
        (pending, pendingValidAt) = reg.pendingRate(VAULT);
        assertEq(pending, 0);
        assertEq(pendingValidAt, 0);
        assertFalse(reg.applyPendingRate(VAULT), "activation is exact-once");
    }

    function test_PrimaryRateIncrease_HigherReplacementRestartsNoticeAndEqualityCancels() public {
        _init(ENGINE);
        factory.setVault(VAULT, true);
        reg.list(VAULT);

        vm.prank(VAULT);
        reg.declareRate(VAULT, 2e16);
        (, uint64 initialValidAt) = reg.pendingRate(VAULT);
        vm.warp(initialValidAt);
        reg.applyPendingRate(VAULT);
        _credit(VAULT, 1000e18);
        // Seed nonzero accrued state before proving proposal-only calls are inert.
        uint256 checkpointAt = uint256(initialValidAt) + 1 days + 1;
        vm.warp(checkpointAt);
        reg.checkpointAprAllowance(VAULT);

        uint64 checkpointBefore = reg.lastAllowanceCheckpoint(VAULT);
        uint256 allowanceBefore = reg.accruedAprAllowance(VAULT);
        uint256 remainderBefore = reg.aprAllowanceRemainder(VAULT);
        uint256 firstDeclaredAt = checkpointAt + 1 days;
        vm.warp(firstDeclaredAt);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 3e16);
        (, uint64 firstValidAt) = reg.pendingRate(VAULT);
        assertEq(reg.lastAllowanceCheckpoint(VAULT), checkpointBefore, "staging cannot move checkpoint time");
        uint256 replacementDeclaredAt = firstDeclaredAt + 3 days;
        vm.warp(replacementDeclaredAt);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 4e16);
        (uint256 pending, uint64 replacementValidAt) = reg.pendingRate(VAULT);
        assertEq(pending, 4e16);
        assertEq(replacementValidAt, uint64(replacementDeclaredAt + 7 days));
        assertGt(replacementValidAt, firstValidAt, "replacement restarts the full notice window");
        assertEq(reg.lastAllowanceCheckpoint(VAULT), checkpointBefore, "replacement cannot move checkpoint time");
        assertEq(reg.accruedAprAllowance(VAULT), allowanceBefore, "replacement cannot accrue allowance");
        assertEq(reg.aprAllowanceRemainder(VAULT), remainderBefore, "replacement cannot move remainder");

        vm.warp(firstValidAt);
        assertFalse(reg.applyPendingRate(VAULT), "replaced proposal cannot retain its old deadline");
        assertEq(reg.lastAllowanceCheckpoint(VAULT), checkpointBefore, "pre-maturity apply is a state no-op");
        vm.prank(VAULT);
        reg.declareRate(VAULT, 2e16);
        uint64 validAt;
        (pending, validAt) = reg.pendingRate(VAULT);
        assertEq(pending, 0, "equality with the active rate cancels the pending raise");
        assertEq(validAt, 0);
        assertEq(reg.lastAllowanceCheckpoint(VAULT), checkpointBefore, "cancellation cannot move checkpoint time");
        assertEq(reg.accruedAprAllowance(VAULT), allowanceBefore);
        assertEq(reg.aprAllowanceRemainder(VAULT), remainderBefore);
        vm.warp(replacementValidAt);
        assertFalse(reg.applyPendingRate(VAULT));
        assertEq(reg.declaredRate(VAULT), 2e16);
    }

    function test_PrimaryLateActivationCanonicalizesSaturatedAllowanceRemainder() public {
        uint256 denominator = 1e18 * 365 days;
        _init(ENGINE);
        factory.setVault(VAULT, true);
        reg.list(VAULT);
        _credit(VAULT, 1);

        vm.prank(VAULT);
        reg.declareRate(VAULT, denominator + 1);
        (, uint64 validAt) = reg.pendingRate(VAULT);
        stdstore.target(address(reg)).sig(reg.accruedAprAllowance.selector).with_key(VAULT)
            .checked_write(type(uint256).max - 1);
        stdstore.target(address(reg)).sig(reg.aprAllowanceRemainder.selector).with_key(VAULT)
            .checked_write(denominator - 1);

        vm.warp(uint256(validAt) + 1);
        assertTrue(reg.applyPendingRate(VAULT));
        assertEq(reg.accruedAprAllowance(VAULT), type(uint256).max);
        assertEq(reg.aprAllowanceRemainder(VAULT), 0, "saturation retains the canonical zero remainder");
    }

    function test_PrimaryRateDecrease_IsImmediateAfterNoticedRateActivates() public {
        _init(ENGINE);
        factory.setVault(VAULT, true);
        reg.list(VAULT);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 4e16);
        vm.warp(block.timestamp + 7 days);
        reg.applyPendingRate(VAULT);

        vm.prank(VAULT);
        reg.declareRate(VAULT, 2e16);
        assertEq(reg.declaredRate(VAULT), 2e16);
        (uint256 pending, uint64 validAt) = reg.pendingRate(VAULT);
        assertEq(pending, 0);
        assertEq(validAt, 0);
    }

    function test_PrimaryRateLateActivation_SplitsAprAllowanceExactlyAtNoticeBoundary() public {
        uint256 denominator = 1e18 * 365 days;
        uint256 aum = 12_345e18;
        uint256 oldRate = 3e16;
        uint256 newRate = 7e16;
        _init(ENGINE);
        factory.setVault(VAULT, true);
        reg.list(VAULT);

        vm.prank(VAULT);
        reg.declareRate(VAULT, oldRate);
        vm.warp(block.timestamp + 7 days);
        reg.applyPendingRate(VAULT);
        _credit(VAULT, aum);

        vm.prank(VAULT);
        reg.declareRate(VAULT, newRate);
        (, uint64 validAt) = reg.pendingRate(VAULT);
        uint256 target = uint256(validAt) + 3 days + 17;
        vm.warp(target);
        assertEq(block.timestamp, target, "fixture crosses the authoritative notice boundary");

        uint256 numerator = oldRate * aum * 7 days + newRate * aum * (3 days + 17);
        assertEq(reg.aprAllowance(VAULT), numerator / denominator, "preview uses old/new segments at validAt");
        assertEq(
            reg.checkpointAprAllowance(VAULT),
            numerator / denominator,
            "the settlement checkpoint materializes a matured raise automatically"
        );
        assertEq(reg.accruedAprAllowance(VAULT), numerator / denominator);
        assertEq(reg.aprAllowanceRemainder(VAULT), numerator % denominator, "one exact remainder spans both rates");
        assertEq(reg.declaredRate(VAULT), newRate);
        assertEq(reg.lastDeclareTime(VAULT), validAt, "late crank records the economic activation boundary");
    }

    function test_PrimaryRateActivationAtExactBoundary_ChargesOldRateThroughNotice() public {
        uint256 aum = 1000e18;
        uint256 oldRate = 2e16;
        uint256 newRate = 8e16;
        _init(ENGINE);
        factory.setVault(VAULT, true);
        reg.list(VAULT);
        vm.prank(VAULT);
        reg.declareRate(VAULT, oldRate);
        vm.warp(block.timestamp + 7 days);
        reg.applyPendingRate(VAULT);
        _credit(VAULT, aum);

        vm.prank(VAULT);
        reg.declareRate(VAULT, newRate);
        (, uint64 validAt) = reg.pendingRate(VAULT);
        vm.warp(validAt);

        uint256 expected = oldRate * aum * 7 days / (1e18 * 365 days);
        assertEq(reg.checkpointAprAllowance(VAULT), expected, "new rate owns zero elapsed seconds at validAt");
        assertEq(reg.declaredRate(VAULT), newRate);
    }

    function test_DeclareRate_RejectsForeignCaller() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), VAULT));
        reg.declareRate(VAULT, 3e16);
    }

    function test_RedemptionIndexWrappersReadSatelliteMembership() public {
        _init(ENGINE);
        reg.list(VAULT);
        vm.prank(VAULT);
        reg.declareRate(VAULT, type(uint256).max);
        _credit(VAULT, 100e18);
        _syncExposure(VAULT, 100e18);

        assertEq(reg.nextRedemptionBucket(0), 0);
        assertEq(reg.redemptionBucketAum(0), 100e18);
        (address[] memory vaults, uint256[] memory aums, uint256 nextIndex) = reg.redemptionBucketSlice(0, 0, 1);
        assertEq(vaults.length, 1);
        assertEq(vaults[0], VAULT);
        assertEq(aums[0], 100e18);
        assertEq(nextIndex, 1);
    }

    function _assertRedemptionEntryMatchesSlice(uint256 bucket, uint256 cursor) internal view {
        (bool found, address vault, uint256 liveExposure) =
            CuratorRateIndex(reg.rateIndex()).bandMemberAtOrNone(bucket, cursor);
        (address[] memory vaults, uint256[] memory exposures,) = reg.redemptionBucketSlice(bucket, cursor, 1);
        assertEq(found, vaults.length != 0);
        assertEq(vault, found ? vaults[0] : address(0));
        assertEq(liveExposure, found ? exposures[0] : 0);
    }

    function test_RedemptionScalarEntryMatchesSliceIncludingSwapPop() public {
        _init(ENGINE);
        reg.list(VAULT);
        reg.list(VAULT2);
        _credit(VAULT, 100e18);
        _credit(VAULT2, 200e18);
        _syncExposure(VAULT, 7e18);
        _syncExposure(VAULT2, 13e18);
        _assertRedemptionEntryMatchesSlice(0, 0);
        _assertRedemptionEntryMatchesSlice(0, 1);
        _assertRedemptionEntryMatchesSlice(0, 2);
        _assertRedemptionEntryMatchesSlice(0, type(uint256).max);
        _assertRedemptionEntryMatchesSlice(1, 0);
        _assertRedemptionEntryMatchesSlice(1, type(uint256).max);

        _syncExposure(VAULT, 0);
        (bool found, address replacement, uint256 exposure) = CuratorRateIndex(reg.rateIndex()).bandMemberAtOrNone(0, 0);
        assertTrue(found);
        assertEq(replacement, VAULT2);
        assertEq(exposure, 13e18, "scalar must report live exposure, not tracked AUM");
        _assertRedemptionEntryMatchesSlice(0, 0);
        _assertRedemptionEntryMatchesSlice(0, 1);
        _assertRedemptionEntryMatchesSlice(0, type(uint256).max);
    }

    function test_RedemptionScalarEntryInvalidBandMatchesSlice() public {
        _init(ENGINE);
        uint256 invalidBand = type(uint256).max;
        (bool scalarOk, bytes memory scalarRevert) = address(reg.rateIndex())
            .staticcall(abi.encodeCall(CuratorRateIndex.bandMemberAtOrNone, (invalidBand, type(uint256).max)));
        (bool sliceOk, bytes memory sliceRevert) =
            address(reg).staticcall(abi.encodeCall(reg.redemptionBucketSlice, (invalidBand, type(uint256).max, 1)));
        assertFalse(scalarOk);
        assertFalse(sliceOk);
        assertEq(scalarRevert, sliceRevert);
        assertEq(scalarRevert, abi.encodeWithSignature("InvalidBand(uint256)", invalidBand));
    }

    function test_RedemptionExposure_OnlyTransmuterAndTrackedAumHasNoEffect() public {
        _init(ENGINE);
        reg.list(VAULT);
        _credit(VAULT, 100e18);

        assertEq(reg.trackedAum(VAULT), 100e18);
        assertEq(reg.redemptionExposure(VAULT), 0);
        assertFalse(reg.inRedemptionSet(VAULT));
        assertEq(reg.nextRedemptionBucket(0), reg.noBucketSentinel());

        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotTransmuter.selector, address(this)));
        reg.syncRedemptionExposure(VAULT, 100e18);

        _syncExposure(VAULT, 40e18);
        assertEq(reg.redemptionExposure(VAULT), 40e18);
        assertEq(reg.redemptionBucketAum(0), 40e18);

        _credit(VAULT, 10e18);
        _debit(VAULT, 55e18);
        assertEq(reg.trackedAum(VAULT), 55e18);
        assertEq(reg.redemptionExposure(VAULT), 40e18);
        assertEq(reg.redemptionBucketAum(0), 40e18);
    }

    function test_RedemptionExposure_PrimaryVaultCannotSyncWithoutLedger() public {
        _init(ENGINE);
        reg.list(VAULT);
        factory.setPrimaryCuratorVault(VAULT, true, address(0));

        vm.prank(TRANSMUTER);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.MissingCuratorCarryLedger.selector, VAULT));
        reg.syncRedemptionExposure(VAULT, 1);
        assertEq(reg.redemptionExposure(VAULT), 0);
    }

    function test_RedemptionExposure_MismatchedPrimaryLedgerRevertsAtomically() public {
        _init(ENGINE);
        reg.list(VAULT);
        RegistryExposureLedgerMock foreignLedger = new RegistryExposureLedgerMock(address(0xBAD));
        factory.setPrimaryCuratorVault(VAULT, true, address(foreignLedger));

        vm.prank(TRANSMUTER);
        vm.expectRevert(abi.encodeWithSelector(RegistryExposureLedgerMock.WrongRegistry.selector, address(reg)));
        reg.syncRedemptionExposure(VAULT, 1);
        assertEq(reg.redemptionExposure(VAULT), 0);
        assertEq(foreignLedger.calls(), 0);
    }

    function test_RedemptionExposure_NonPrimaryFamilyCannotChooseLedger() public {
        _init(ENGINE);
        reg.list(VAULT);
        RegistryExposureLedgerMock candidate = new RegistryExposureLedgerMock(address(reg));
        factory.setPrimaryCuratorVault(VAULT, false, address(candidate));

        _syncExposure(VAULT, 1);
        assertEq(reg.redemptionExposure(VAULT), 1);
        assertEq(candidate.calls(), 0, "non-primary family selected a carry ledger");
    }

    function test_RedemptionExposure_PartialFullRedrawAndRateMoveHaveNoDrift() public {
        _init(ENGINE);
        reg.list(VAULT);
        reg.list(VAULT2);
        _credit(VAULT, 100e18);
        _credit(VAULT2, 100e18);

        _syncExposure(VAULT, 70e18);
        _syncExposure(VAULT2, 30e18);
        assertEq(reg.redemptionBucketAum(0), 100e18);

        _syncExposure(VAULT, 20e18);
        assertEq(reg.redemptionBucketAum(0), 50e18);
        _syncExposure(VAULT, 0);
        assertFalse(reg.inRedemptionSet(VAULT));
        assertEq(reg.redemptionBucketAum(0), 30e18);

        _syncExposure(VAULT, 25e18);
        assertTrue(reg.inRedemptionSet(VAULT));
        assertEq(reg.redemptionBucketAum(0), 55e18);

        vm.prank(VAULT);
        reg.declareRate(VAULT, 2e16);
        uint256 movedBucket = reg.bucketOf(VAULT);
        assertEq(movedBucket, 0, "declaration remains outside redemption rank");
        assertEq(reg.redemptionBucketAum(0), 55e18);
        assertEq(reg.redemptionBucketAum(movedBucket), 55e18);
        (address[] memory moved, uint256[] memory weights,) = reg.redemptionBucketSlice(movedBucket, 0, 32);
        assertEq(moved.length, 2);
        assertEq(moved[0], VAULT2, "swap-pop survivor retains its slot");
        assertEq(weights[0], 30e18);
        assertEq(moved[1], VAULT);
        assertEq(weights[1], 25e18);

        for (uint256 i; i < 4; ++i) {
            _syncExposure(VAULT, 0);
            _syncExposure(VAULT, 25e18);
        }
        assertEq(reg.redemptionBucketAum(movedBucket), 55e18);
        (moved, weights,) = reg.redemptionBucketSlice(movedBucket, 0, 32);
        assertEq(moved.length, 2, "no duplicate membership after repeated cycles");
        assertEq(moved[0], VAULT2);
        assertEq(weights[0], 30e18);
        assertEq(moved[1], VAULT);
        assertEq(weights[1], 25e18);
    }

    // ================================================================
    // slashOnLoss (S3 allocation-loss bridge)
    // ================================================================

    function test_SlashOnLoss_OnlyTheVaultItself() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(0xBAD), VAULT));
        reg.slashOnLoss(VAULT, 1e17);
    }

    function test_SlashOnLoss_RejectsUnlisted() public {
        _init(ENGINE);
        vm.prank(VAULT); // factory-recognized but never listed
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotListedError.selector, VAULT));
        reg.slashOnLoss(VAULT, 1e17);
    }

    /// @notice Pro-rata: slashed = bond x lossRatio (no 10% incident cap —
    ///         allocation losses bleed the bond exactly as share capital).
    function test_SlashOnLoss_ProRataRoutesAndResetsRamp() public {
        _init(ENGINE);
        _listBonded(VAULT, 1000e18);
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

    function test_SlashAmountOnLoss_UsesExactIncidentDeltaAndVaultAuth() public {
        _init(ENGINE);
        _listBonded(VAULT, 100e18);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), VAULT));
        reg.slashAmountOnLoss(VAULT, 37e18, 37e16);

        vm.prank(VAULT);
        assertEq(reg.slashAmountOnLoss(VAULT, 37e18, 37e16), 37e18);
        assertEq(reg.bondOf(VAULT), 63e18, "registry applies the vault-derived incident delta exactly");
        assertEq(cdt.balanceOf(address(reg)), reg.totalBonded(), "exact slash preserves bond custody");
    }

    // ================================================================
    // Avoidance rate (IAvoidanceRateSource, HP-35 / HP-35b)
    // ================================================================

    function _seedRate(address vault, uint256 aum, uint256 rate) internal {
        _credit(vault, aum); // fresh vault ⇒ a credit from 0 IS the level
        vm.prank(vault);
        reg.declareRate(vault, rate);
    }

    function test_Avoidance_GenesisSeedBeforeAnyPayment() public {
        _init(ENGINE);
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
        assertEq(reg.avoidanceRate(), 1e16); // 1% (§A11 pin)
    }

    function test_AvoidanceIgnoresTrackedAumAndDeclarationsWithoutEligibleCarry() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        _seedRate(VAULT, 5000e18, 1e16); // cheapest 5% of 100k
        _seedRate(VAULT2, 95_000e18, 3e16); // only 4k reaches the 9k boundary
        _syncExposure(VAULT, 5000e18);
        _syncExposure(VAULT2, 95_000e18);

        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
    }

    function test_Avoidance_HoldsLastWhenNoExposedAum() public {
        _init(ENGINE);
        // A CDT-denominated vault is NOT redemption-exposed (HP-35): even listed
        // + declared, it never enters the discovery set ⇒ rate holds genesis.
        MockCdtVault cdtVault = new MockCdtVault(address(cdt));
        factory.setVault(address(cdtVault), true);
        _listBonded(address(cdtVault), 0);
        _seedRate(address(cdtVault), 100_000e18, 10e16);

        assertFalse(reg.redemptionExposed(address(cdtVault)));
        assertEq(reg.avoidanceRate(), 1e16); // still genesis (hold-last)
    }

    function test_AvoidanceUsesObservedBandsRatherThanDeclaredOrder() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        // Both fall in bucket 2, but VAULT2 has the cheaper exact APR. The
        // cheapest 9% is wholly inside VAULT2, so address/list order cannot win.
        _seedRate(VAULT, 50_000e18, 12e15);
        _seedRate(VAULT2, 50_000e18, 11e15);
        _syncExposure(VAULT, 50_000e18);
        _syncExposure(VAULT2, 50_000e18);
        assertEq(reg.bucketOf(VAULT), reg.bucketOf(VAULT2));
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
    }

    function test_Avoidance_FloorsNinePercentTargetAndHoldsWhenZero() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _seedRate(VAULT, 11, 7e16); // floor(11 * 9%) == 0
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
    }

    function test_AvoidanceCannotBeChangedByTrackedAumCorruption() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _seedRate(VAULT, 100, 2e16);
        _syncExposure(VAULT, 100);
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());

        // Corrupt only the member AUM to model a stale/inconsistent aggregate:
        // aggregate target remains 9 while the walk can fill only 1. A partial
        // computation must never overwrite the last complete observation.
        stdstore.target(address(reg)).sig(reg.trackedAum.selector).with_key(VAULT).checked_write(1);
        vm.warp(block.timestamp + 7 days);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 4e16);
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
    }

    function test_MaxDeclarationCannotOverflowOrSetAvoidance() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        // target=floor(100*9%)=9. Slice: 4 at MAX-2 plus 5 at MAX.
        // Exact floor mean is MAX-1 and requires cross-term remainder carry.
        _seedRate(VAULT, 4, type(uint256).max - 2);
        _seedRate(VAULT2, 96, type(uint256).max);
        _syncExposure(VAULT, 4);
        _syncExposure(VAULT2, 96);
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
    }

    function testFuzz_Avoidance_MatchesSortedCheapestNinePercentReference(
        uint256 rate1,
        uint256 rate2,
        uint256 aum1,
        uint256 aum2
    ) public {
        rate1 = bound(rate1, 0, 10e18);
        rate2 = bound(rate2, 0, 10e18);
        aum1 = bound(aum1, 1e18, 50_000e18);
        aum2 = bound(aum2, 1e18, 50_000e18);
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        _seedRate(VAULT, aum1, rate1);
        _seedRate(VAULT2, aum2, rate2);

        _syncExposure(VAULT, aum1);
        _syncExposure(VAULT2, aum2);
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
    }

    function test_Avoidance_CdtVaultExcludedFromWeighting() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _seedRate(VAULT, 100_000e18, 2e16);

        MockCdtVault cdtVault = new MockCdtVault(address(cdt));
        factory.setVault(address(cdtVault), true);
        _listBonded(address(cdtVault), 0);
        _seedRate(address(cdtVault), 100_000e18, 1); // would drag the blend

        _syncExposure(VAULT, 100_000e18);
        // Neither tracked AUM nor declaration can enter observed discovery;
        // the non-redemption CDT vault is excluded as well.
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD());
    }

    // ================================================================
    // Segmented declared-APR allowance
    // ================================================================

    function test_AprAllowance_CheckpointsBeforeRateAndAumChanges() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _credit(VAULT, 10_000e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 10e16); // 10%

        vm.warp(block.timestamp + 182 days);
        _credit(VAULT, 10_000e18); // closes 10% × 10k × 182d
        uint256 first = (uint256(10e16) * 10_000e18 * 182 days) / (1e18 * 365 days);
        assertEq(reg.accruedAprAllowance(VAULT), first);

        vm.warp(block.timestamp + 183 days);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 20e16); // closes 10% × 20k × 183d
        uint256 second = (uint256(10e16) * 20_000e18 * 183 days) / (1e18 * 365 days);
        assertEq(reg.accruedAprAllowance(VAULT), first + second);
    }

    function test_AprAllowance_ConsumeCarriesUnusedAllowanceAndRemainder() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _credit(VAULT, 1000e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 1e17);
        vm.warp(block.timestamp + 182 days + 12 hours);
        assertEq(reg.checkpointAprAllowance(VAULT), 50e18);
        uint256 remainder = reg.aprAllowanceRemainder(VAULT);

        vm.prank(VAULT);
        assertEq(reg.consumeAprAllowance(VAULT, 20e18), 30e18);

        assertEq(reg.accruedAprAllowance(VAULT), 30e18, "unused allowance carries");
        assertEq(reg.aprAllowanceRemainder(VAULT), remainder, "division remainder carries");
    }

    function test_AprAllowance_ConsumeRejectsForeignAndOverdraw() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);

        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotVault.selector, address(this), VAULT));
        reg.consumeAprAllowance(VAULT, 1);

        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.InsufficientAprAllowance.selector, 0, 1));
        reg.consumeAprAllowance(VAULT, 1);
    }

    function test_AprAllowance_RemainderCarriesAcrossCheckpoints() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _credit(VAULT, 1);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 1e18);

        vm.warp(block.timestamp + 182 days);
        reg.checkpointAprAllowance(VAULT);
        assertEq(reg.accruedAprAllowance(VAULT), 0);
        assertGt(reg.aprAllowanceRemainder(VAULT), 0);

        vm.warp(block.timestamp + 183 days);
        reg.checkpointAprAllowance(VAULT);
        assertEq(reg.accruedAprAllowance(VAULT), 1, "two segments equal one exact year");
        assertEq(reg.aprAllowanceRemainder(VAULT), 0);
    }

    function test_AprAllowance_OneSecondWindowsEqualOneAggregateWindow() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        _credit(VAULT, 1000e18);
        _credit(VAULT2, 1000e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 0.137e18);
        vm.prank(VAULT2);
        reg.declareRate(VAULT2, 0.137e18);

        for (uint256 i; i < 1000; ++i) {
            skip(1);
            reg.checkpointAprAllowance(VAULT);
        }
        reg.checkpointAprAllowance(VAULT2);

        assertEq(reg.accruedAprAllowance(VAULT), reg.accruedAprAllowance(VAULT2));
        assertEq(reg.aprAllowanceRemainder(VAULT), reg.aprAllowanceRemainder(VAULT2));
    }

    function test_AprAllowance_IrregularAndLongWindowsEqualOneAggregateWindow() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _listBonded(VAULT2, 0);
        _credit(VAULT, 9876e18);
        _credit(VAULT2, 9876e18);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 0.07123456789e18);
        vm.prank(VAULT2);
        reg.declareRate(VAULT2, 0.07123456789e18);

        uint256[8] memory spans = [uint256(1), 7 days, 14 days, 30 days, 365 days, 10 * 365 days, 97, 1_234_567];
        uint256 totalElapsed;
        for (uint256 i; i < spans.length; ++i) {
            skip(spans[i]);
            totalElapsed += spans[i];
            reg.checkpointAprAllowance(VAULT);
        }
        reg.checkpointAprAllowance(VAULT2);

        uint256 denominator = 1e18 * 365 days;
        uint256 exactNumerator = uint256(0.07123456789e18) * 9876e18 * totalElapsed;
        assertEq(reg.accruedAprAllowance(VAULT), exactNumerator / denominator, "whole assets round down");
        assertEq(reg.aprAllowanceRemainder(VAULT), exactNumerator % denominator, "fraction remains sub-asset state");
        assertEq(reg.accruedAprAllowance(VAULT), reg.accruedAprAllowance(VAULT2));
        assertEq(reg.aprAllowanceRemainder(VAULT), reg.aprAllowanceRemainder(VAULT2));
    }

    function test_AprAllowance_HighLimbSaturatesExactly() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        vm.prank(VAULT);
        reg.declareRate(VAULT, type(uint256).max);
        stdstore.target(address(reg)).sig(reg.trackedAum.selector).with_key(VAULT).checked_write(type(uint256).max);

        vm.warp(block.timestamp + 1);
        reg.checkpointAprAllowance(VAULT);
        assertEq(reg.accruedAprAllowance(VAULT), type(uint256).max);
        assertEq(reg.aprAllowanceRemainder(VAULT), 0);
    }

    function test_AprAllowance_IntegerFitsButFractionSaturates() public {
        uint256 denom = 1e18 * 365 days;
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _credit(VAULT, 1);
        vm.prank(VAULT);
        reg.declareRate(VAULT, denom + 1); // q=1, r=1 per second
        stdstore.target(address(reg)).sig(reg.accruedAprAllowance.selector).with_key(VAULT)
            .checked_write(type(uint256).max - 1);
        stdstore.target(address(reg)).sig(reg.aprAllowanceRemainder.selector).with_key(VAULT).checked_write(denom - 1);

        vm.warp(block.timestamp + 1);
        reg.checkpointAprAllowance(VAULT);
        assertEq(reg.accruedAprAllowance(VAULT), type(uint256).max);
        assertEq(reg.aprAllowanceRemainder(VAULT), 0);
    }

    function test_AprAllowance_MaxCanonicalizesRemainder() public {
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _credit(VAULT, 1);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 1e18);
        stdstore.target(address(reg)).sig(reg.accruedAprAllowance.selector).with_key(VAULT)
            .checked_write(type(uint256).max);
        stdstore.target(address(reg)).sig(reg.aprAllowanceRemainder.selector).with_key(VAULT).checked_write(123);

        vm.warp(block.timestamp + 1);
        reg.checkpointAprAllowance(VAULT);
        assertEq(reg.accruedAprAllowance(VAULT), type(uint256).max);
        assertEq(reg.aprAllowanceRemainder(VAULT), 0);
    }

    function testFuzz_AprAllowance_MatchesExactSingleSegment(uint256 rate, uint256 aum, uint64 elapsed) public {
        rate = bound(rate, 0, 10e18);
        aum = bound(aum, 1, 100_000e18);
        elapsed = uint64(bound(elapsed, 1, 10 * 365 days));
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _credit(VAULT, aum);
        vm.prank(VAULT);
        reg.declareRate(VAULT, rate);

        vm.warp(block.timestamp + elapsed);
        uint256 expected = (rate * aum * elapsed) / (1e18 * 365 days);
        assertEq(reg.aprAllowance(VAULT), expected, "live preview matches exact reference");
        assertEq(reg.checkpointAprAllowance(VAULT), expected, "checkpoint matches preview");
        assertLt(reg.aprAllowanceRemainder(VAULT), 1e18 * 365 days);
    }

    function testFuzz_AprAllowance_MatchesTwoSegmentReference(
        uint256 rate1,
        uint256 rate2,
        uint256 aum1,
        uint256 extraAum,
        uint64 elapsed1,
        uint64 elapsed2
    ) public {
        rate1 = bound(rate1, 0, 10e18);
        rate2 = bound(rate2, 0, 10e18);
        aum1 = bound(aum1, 1e18, 50_000e18);
        extraAum = bound(extraAum, 1e18, 50_000e18);
        elapsed1 = uint64(bound(elapsed1, 7 days, 10 * 365 days));
        elapsed2 = uint64(bound(elapsed2, 1, 10 * 365 days));
        _init(ENGINE);
        _listBonded(VAULT, 0);
        _credit(VAULT, aum1);
        vm.prank(VAULT);
        reg.declareRate(VAULT, rate1);

        vm.warp(block.timestamp + elapsed1);
        vm.prank(VAULT);
        reg.declareRate(VAULT, rate2); // closes rate1 × aum1
        _credit(VAULT, extraAum); // zero-time close before AUM mutation
        vm.warp(block.timestamp + elapsed2);
        reg.checkpointAprAllowance(VAULT); // closes rate2 × (aum1 + extra)

        uint256 denominator = 1e18 * 365 days;
        uint256 numerator = rate1 * aum1 * elapsed1 + rate2 * (aum1 + extraAum) * elapsed2;
        assertEq(reg.accruedAprAllowance(VAULT), numerator / denominator);
        assertEq(reg.aprAllowanceRemainder(VAULT), numerator % denominator);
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
