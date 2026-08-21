// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {
    PointsSystem,
    IVolWindowSource,
    ICdpPositionReader
} from "../contracts/PointsSystem.sol";
import {PointsSystemInvariants} from "../contracts/invariants/PointsSystemInvariants.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Volatility source mock: a single settable `anyVolatile` flag and a
///         no-op `observeMany`, matching the `IVolWindowSource` surface the
///         PointsSystem cranks.
contract MockTracker is IVolWindowSource {
    bool public flag;

    function setVolatile(bool v) external {
        flag = v;
    }

    function anyVolatile(bytes32[] calldata) external view returns (bool) {
        return flag;
    }

    function observeMany(bytes32[] calldata) external returns (uint256) {
        return 0;
    }
}

/// @notice CDP read-surface mock for `settleWindow`. Owner/debt are settable
///         per position; collateral returns a settable denom list (only the
///         asset array is consumed by PointsSystem).
contract MockCdp is ICdpPositionReader {
    mapping(uint256 => address) public ownerOf;
    mapping(uint256 => uint256) public debtOf;
    bytes32[] internal _assets;

    function setPosition(uint256 id, address owner_, uint256 debt) external {
        ownerOf[id] = owner_;
        debtOf[id] = debt;
    }

    function setAssets(bytes32[] calldata a) external {
        delete _assets;
        for (uint256 i = 0; i < a.length; ++i) {
            _assets.push(a[i]);
        }
    }

    function position(uint256 id)
        external
        view
        returns (uint256, address, uint256, uint256, uint256, uint256)
    {
        return (id, ownerOf[id], 0, 0, _assets.length, 0);
    }

    function positionDebt(uint256 id) external view returns (uint256) {
        return debtOf[id];
    }

    function positionCollateral(uint256, address)
        external
        view
        returns (
            bytes32[] memory,
            uint256[] memory,
            uint256[] memory,
            uint256[] memory,
            uint256,
            uint256,
            uint256,
            uint256,
            bool
        )
    {
        uint256[] memory empty;
        return (_assets, empty, empty, empty, 0, 0, 0, 0, false);
    }
}

/// @notice Curator-registry listing mock: the auth root for `awardCuratorFee`.
///         Any address can be toggled listed/unlisted.
contract MockCuratorRegistry {
    mapping(address => bool) public listed;

    function setListed(address vault, bool ok) external {
        listed[vault] = ok;
    }

    function isListed(address vault) external view returns (bool) {
        return listed[vault];
    }
}

contract PointsSystemTest is Test {
    PointsSystem internal points;
    MembraneToken internal mbrn;
    MockTracker internal tracker;
    MockCdp internal cdp;
    MockCuratorRegistry internal registry;

    address internal constant DISCO = address(0xD15C0);
    address internal constant TRANSMUTER = address(0x7A0);
    address internal constant MANAGER = address(0x111);
    address internal constant LENDER = address(0x222);
    address internal constant OWNER = address(0xB0B);
    address internal constant USER1 = address(0xA1);
    address internal constant USER2 = address(0xA2);
    address internal constant USER3 = address(0xA3);
    address internal constant STRANGER = address(0xBAD);
    address internal constant AFFILIATE = address(0xAFF);
    address internal constant CURATOR = address(0xC0);
    address internal constant VAULT = address(0xF00D);

    uint256 internal constant POS = 7;
    uint256 internal CLASS_BUDGET;

    function setUp() public {
        mbrn = new MembraneToken("Membrane", "MBRN", address(this));
        points = new PointsSystem(IERC20(address(mbrn)));
        tracker = new MockTracker();
        cdp = new MockCdp();
        registry = new MockCuratorRegistry();

        points.initialize(address(cdp), DISCO, TRANSMUTER, address(tracker), address(registry));
        // PointsSystem must hold MINTER_ROLE to lazily mint on claim.
        mbrn.grantRole(mbrn.MINTER_ROLE(), address(points));

        CLASS_BUDGET = points.CLASS_BUDGET();

        // A single collateral denom so settleWindow's tracker crank has input.
        bytes32[] memory a = new bytes32[](1);
        a[0] = bytes32("ATOM");
        cdp.setAssets(a);
    }

    function _denoms() internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = bytes32("ATOM");
    }

    // -----------------------------------------------------------------
    // Constructor + initialize
    // -----------------------------------------------------------------

    function test_Constructor_RejectsZeroToken() public {
        vm.expectRevert(PointsSystem.ZeroAddress.selector);
        new PointsSystem(IERC20(address(0)));
    }

    function test_Initialize_OnlyDeployer() public {
        PointsSystem p = new PointsSystem(IERC20(address(mbrn)));
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotDeployer.selector, STRANGER));
        p.initialize(address(cdp), DISCO, TRANSMUTER, address(tracker), address(registry));
    }

    function test_Initialize_OnlyOnce() public {
        vm.expectRevert(PointsSystem.AlreadyInitialized.selector);
        points.initialize(address(cdp), DISCO, TRANSMUTER, address(tracker), address(registry));
    }

    function test_Initialize_RejectsZeroAddress() public {
        PointsSystem p = new PointsSystem(IERC20(address(mbrn)));
        vm.expectRevert(PointsSystem.ZeroAddress.selector);
        p.initialize(address(0), DISCO, TRANSMUTER, address(tracker), address(registry));

        vm.expectRevert(PointsSystem.ZeroAddress.selector);
        p.initialize(address(cdp), address(0), TRANSMUTER, address(tracker), address(registry));

        vm.expectRevert(PointsSystem.ZeroAddress.selector);
        p.initialize(address(cdp), DISCO, address(0), address(tracker), address(registry));

        vm.expectRevert(PointsSystem.ZeroAddress.selector);
        p.initialize(address(cdp), DISCO, TRANSMUTER, address(0), address(registry));

        vm.expectRevert(PointsSystem.ZeroAddress.selector);
        p.initialize(address(cdp), DISCO, TRANSMUTER, address(tracker), address(0));
    }

    function test_Initialize_WiresState() public view {
        assertEq(points.cdp(), address(cdp));
        assertEq(points.ltvDisco(), DISCO);
        assertEq(points.transmuter(), TRANSMUTER);
        assertEq(address(points.volTracker()), address(tracker));
        assertEq(address(points.curatorRegistry()), address(registry));
        assertEq(points.currentEpoch(), 0);
    }

    // -----------------------------------------------------------------
    // awardManagerFee / awardLenderRevenue
    // -----------------------------------------------------------------

    function test_AwardManagerFee_OnlyLtvDisco() public {
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotLtvDisco.selector, STRANGER));
        points.awardManagerFee(MANAGER, 100e18);
    }

    function test_AwardLenderRevenue_OnlyLtvDisco() public {
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotLtvDisco.selector, STRANGER));
        points.awardLenderRevenue(LENDER, 100e18);
    }

    function test_AwardManagerFee_ZeroValueNoOp() public {
        vm.prank(DISCO);
        points.awardManagerFee(MANAGER, 0);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 0);
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, MANAGER), 0);
    }

    function test_AwardLenderRevenue_ZeroValueNoOp() public {
        vm.prank(DISCO);
        points.awardLenderRevenue(LENDER, 0);
        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 0);
    }

    function test_AwardManagerFee_RejectsZeroUser() public {
        vm.prank(DISCO);
        vm.expectRevert(PointsSystem.ZeroUser.selector);
        points.awardManagerFee(address(0), 100e18);
    }

    function test_AwardLenderRevenue_RejectsZeroUser() public {
        vm.prank(DISCO);
        vm.expectRevert(PointsSystem.ZeroUser.selector);
        points.awardLenderRevenue(address(0), 100e18);
    }

    function test_AwardManagerFee_LandsInCurrentEpochRiskManager() public {
        vm.prank(DISCO);
        points.awardManagerFee(MANAGER, 123e18);
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, MANAGER), 123e18);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 123e18);
        // Not credited to any other class.
        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 0);
    }

    function test_AwardLenderRevenue_LandsInCurrentEpochLender() public {
        vm.prank(DISCO);
        points.awardLenderRevenue(LENDER, 77e18);
        assertEq(points.userWeight(0, PointsSystem.Class.Lender, LENDER), 77e18);
        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 77e18);
    }

    function test_AwardLenderRevenue_TransmuterAllowed() public {
        // The Transmuter is a second authorized feeder (realized tranche
        // share-price appreciation), landing Lender-class weight.
        vm.prank(TRANSMUTER);
        points.awardLenderRevenue(LENDER, 88e18);
        assertEq(points.userWeight(0, PointsSystem.Class.Lender, LENDER), 88e18);
        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 88e18);
    }

    // -----------------------------------------------------------------
    // awardAffiliateFee — auth (ltvDisco OR cdp), class routing, guards
    // -----------------------------------------------------------------

    function test_AwardAffiliateFee_LtvDiscoAllowed() public {
        vm.prank(DISCO);
        points.awardAffiliateFee(AFFILIATE, 50e18, PointsSystem.Class.Lender);
        assertEq(points.userWeight(0, PointsSystem.Class.Lender, AFFILIATE), 50e18);
    }

    function test_AwardAffiliateFee_CdpAllowed() public {
        vm.prank(address(cdp));
        points.awardAffiliateFee(AFFILIATE, 20e18, PointsSystem.Class.Borrower);
        assertEq(points.userWeight(0, PointsSystem.Class.Borrower, AFFILIATE), 20e18);
    }

    function test_AwardAffiliateFee_TransmuterAllowed() public {
        // The Transmuter pays affiliate fees out of a depositor's realized
        // appreciation as Lender-class weight (pointed, not paid).
        vm.prank(TRANSMUTER);
        points.awardAffiliateFee(AFFILIATE, 30e18, PointsSystem.Class.Lender);
        assertEq(points.userWeight(0, PointsSystem.Class.Lender, AFFILIATE), 30e18);
    }

    function test_AwardAffiliateFee_RejectsForeignSource() public {
        vm.prank(STRANGER);
        vm.expectRevert(
            abi.encodeWithSelector(PointsSystem.NotAffiliateSource.selector, STRANGER)
        );
        points.awardAffiliateFee(AFFILIATE, 50e18, PointsSystem.Class.Lender);
    }

    function test_AwardAffiliateFee_ClassRouting() public {
        // The caller names the class; the fee lands in exactly that class.
        vm.startPrank(DISCO);
        points.awardAffiliateFee(AFFILIATE, 40e18, PointsSystem.Class.Lender);
        points.awardAffiliateFee(AFFILIATE, 60e18, PointsSystem.Class.Borrower);
        vm.stopPrank();

        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 40e18);
        assertEq(points.userWeight(0, PointsSystem.Class.Lender, AFFILIATE), 40e18);
        assertEq(points.classWeight(0, PointsSystem.Class.Borrower), 60e18);
        assertEq(points.userWeight(0, PointsSystem.Class.Borrower, AFFILIATE), 60e18);
        // Nothing leaked into the third class.
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 0);
    }

    function test_AwardAffiliateFee_ZeroValueNoOp() public {
        vm.prank(DISCO);
        points.awardAffiliateFee(AFFILIATE, 0, PointsSystem.Class.Lender);
        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 0);
    }

    function test_AwardAffiliateFee_RejectsZeroUser() public {
        vm.prank(DISCO);
        vm.expectRevert(PointsSystem.ZeroUser.selector);
        points.awardAffiliateFee(address(0), 50e18, PointsSystem.Class.Lender);
    }

    // -----------------------------------------------------------------
    // awardCuratorFee — auth via registry.isListed, RiskManager routing
    // -----------------------------------------------------------------

    function test_AwardCuratorFee_ListedVaultAccruesRiskManager() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 33e18);
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 33e18);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 33e18);
        // Curator weight never leaks to the other classes.
        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 0);
        assertEq(points.classWeight(0, PointsSystem.Class.Borrower), 0);
    }

    function test_AwardCuratorFee_RejectsUnlistedCaller() public {
        // VAULT not listed on the registry.
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotListedVault.selector, VAULT));
        points.awardCuratorFee(CURATOR, 33e18);
    }

    function test_AwardCuratorFee_ZeroValueNoOp() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 0);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 0);
    }

    function test_AwardCuratorFee_RejectsZeroUser() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        vm.expectRevert(PointsSystem.ZeroUser.selector);
        points.awardCuratorFee(address(0), 33e18);
    }

    // -----------------------------------------------------------------
    // onDebtAction — auth + volatility-window state machine
    // -----------------------------------------------------------------

    function test_OnDebtAction_OnlyCdp() public {
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotCdp.selector, STRANGER));
        points.onDebtAction(POS, OWNER, 100e18, _denoms());
    }

    function test_OnDebtAction_SnapshotOnceThenExitLower_Awards() public {
        tracker.setVolatile(true);

        // Enter at debt 100.
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 100e18, _denoms());
        (uint128 initial, bool active) = points.windowSnap(POS);
        assertTrue(active);
        assertEq(uint256(initial), 100e18);

        // Second in-window call at debt 50 must NOT overwrite the snapshot.
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 50e18, _denoms());
        (initial,) = points.windowSnap(POS);
        assertEq(uint256(initial), 100e18);

        // Exit at debt 40 => award = initial(100) - current(40) = 60.
        tracker.setVolatile(false);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 40e18, _denoms());

        (, active) = points.windowSnap(POS);
        assertFalse(active);
        assertEq(points.userWeight(0, PointsSystem.Class.Borrower, OWNER), 60e18);
        assertEq(points.classWeight(0, PointsSystem.Class.Borrower), 60e18);
    }

    function test_OnDebtAction_ExitHigher_ClearsZeroAward() public {
        tracker.setVolatile(true);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 100e18, _denoms());

        tracker.setVolatile(false);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 120e18, _denoms());

        (, bool active) = points.windowSnap(POS);
        assertFalse(active);
        assertEq(points.userWeight(0, PointsSystem.Class.Borrower, OWNER), 0);
    }

    function test_OnDebtAction_ExitEqual_ClearsZeroAward() public {
        tracker.setVolatile(true);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 100e18, _denoms());

        tracker.setVolatile(false);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 100e18, _denoms());

        assertEq(points.userWeight(0, PointsSystem.Class.Borrower, OWNER), 0);
    }

    function test_OnDebtAction_BorrowThenRepayFarm_NetsZero() public {
        tracker.setVolatile(true);

        // Enter at pre-borrow debt D. Snapshot = D.
        uint256 D = 100e18;
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, D, _denoms());

        // Borrow action: hook sees pre-action debt = D (still in window).
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, D, _denoms());

        // Repay action: hook sees pre-action debt = D + X (still in window).
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, D + 40e18, _denoms());

        // Exit back at D => award = D - D = 0.
        tracker.setVolatile(false);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, D, _denoms());

        assertEq(points.userWeight(0, PointsSystem.Class.Borrower, OWNER), 0);
        (, bool active) = points.windowSnap(POS);
        assertFalse(active);
    }

    // -----------------------------------------------------------------
    // settleWindow
    // -----------------------------------------------------------------

    function test_SettleWindow_NoActiveWindow_Reverts() public {
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NoActiveWindow.selector, POS));
        points.settleWindow(POS);
    }

    function _enterWindow(uint256 debt) internal {
        tracker.setVolatile(true);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, debt, _denoms());
    }

    function test_SettleWindow_StillVolatile_Reverts() public {
        _enterWindow(100e18);
        // tracker still volatile.
        vm.expectRevert(
            abi.encodeWithSelector(PointsSystem.StillInVolatileWindow.selector, POS)
        );
        points.settleWindow(POS);
    }

    function test_SettleWindow_SettlesAndAwardsFromCdpViews() public {
        _enterWindow(100e18);
        tracker.setVolatile(false);
        // CDP view now reports owner + current debt 40.
        cdp.setPosition(POS, OWNER, 40e18);

        points.settleWindow(POS);

        assertEq(points.userWeight(0, PointsSystem.Class.Borrower, OWNER), 60e18);
        (, bool active) = points.windowSnap(POS);
        assertFalse(active);
    }

    function test_SettleWindow_DeletedPosition_ClearsWithoutAward() public {
        _enterWindow(100e18);
        tracker.setVolatile(false);
        // Fully-closed position: owner 0, debt 0.
        cdp.setPosition(POS, address(0), 0);

        points.settleWindow(POS);

        // retired = 100 - 0, but owner == 0 => no accrual.
        assertEq(points.userWeight(0, PointsSystem.Class.Borrower, address(0)), 0);
        assertEq(points.classWeight(0, PointsSystem.Class.Borrower), 0);
        (, bool active) = points.windowSnap(POS);
        assertFalse(active);
    }

    // -----------------------------------------------------------------
    // claim
    // -----------------------------------------------------------------

    function test_Claim_EpochStillOpen_Reverts() public {
        vm.prank(DISCO);
        points.awardManagerFee(MANAGER, 100e18);
        // currentEpoch() == 0, claiming epoch 0 is not allowed yet.
        vm.prank(MANAGER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.EpochStillOpen.selector, uint256(0)));
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Claim_ProRata_TwoUsers_ExactBalances() public {
        // 75 / 25 split in RiskManager, epoch 0.
        vm.startPrank(DISCO);
        points.awardManagerFee(USER1, 75e18);
        points.awardManagerFee(USER2, 25e18);
        vm.stopPrank();

        skip(30 days); // close epoch 0

        vm.prank(USER1);
        uint256 a1 = points.claim(0, PointsSystem.Class.RiskManager);
        vm.prank(USER2);
        uint256 a2 = points.claim(0, PointsSystem.Class.RiskManager);

        uint256 expect1 = CLASS_BUDGET * 75 / 100;
        uint256 expect2 = CLASS_BUDGET * 25 / 100;
        assertEq(a1, expect1);
        assertEq(a2, expect2);
        assertEq(mbrn.balanceOf(USER1), expect1);
        assertEq(mbrn.balanceOf(USER2), expect2);

        // Sum of all claims never exceeds the class budget.
        assertLe(a1 + a2, CLASS_BUDGET);
    }

    function test_Claim_SecondClaim_NothingToClaim() public {
        vm.prank(DISCO);
        points.awardManagerFee(USER1, 100e18);
        skip(30 days);

        vm.prank(USER1);
        points.claim(0, PointsSystem.Class.RiskManager);
        // Weight zeroed; a second claim reverts.
        vm.prank(USER1);
        vm.expectRevert(PointsSystem.NothingToClaim.selector);
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Claim_ZeroWeightUser_NothingToClaim() public {
        vm.prank(DISCO);
        points.awardManagerFee(USER1, 100e18);
        skip(30 days);

        vm.prank(USER3); // never accrued
        vm.expectRevert(PointsSystem.NothingToClaim.selector);
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Claim_ClassesAreIndependentBudgets() public {
        // Sole claimant in each of two classes, same epoch: each pays full CB.
        vm.startPrank(DISCO);
        points.awardManagerFee(USER1, 10e18); // RiskManager
        points.awardLenderRevenue(USER2, 5e18); // Lender
        vm.stopPrank();

        skip(30 days);

        vm.prank(USER1);
        uint256 a1 = points.claim(0, PointsSystem.Class.RiskManager);
        vm.prank(USER2);
        uint256 a2 = points.claim(0, PointsSystem.Class.Lender);

        assertEq(a1, CLASS_BUDGET);
        assertEq(a2, CLASS_BUDGET);
    }

    function test_Claim_AcrossMultipleEpochs_ClaimableSeparately() public {
        // Epoch 0 weight.
        vm.prank(DISCO);
        points.awardManagerFee(USER1, 100e18);

        skip(30 days); // now epoch 1
        assertEq(points.currentEpoch(), 1);

        // Epoch 1 weight.
        vm.prank(DISCO);
        points.awardManagerFee(USER1, 40e18);

        skip(30 days); // now epoch 2, epoch 1 is closed

        vm.prank(USER1);
        uint256 a0 = points.claim(0, PointsSystem.Class.RiskManager);
        vm.prank(USER1);
        uint256 a1 = points.claim(1, PointsSystem.Class.RiskManager);

        // Sole claimant each epoch => full class budget each.
        assertEq(a0, CLASS_BUDGET);
        assertEq(a1, CLASS_BUDGET);
        assertEq(mbrn.balanceOf(USER1), CLASS_BUDGET * 2);
    }

    // -----------------------------------------------------------------
    // pendingReward view
    // -----------------------------------------------------------------

    function test_PendingReward_TracksProRata() public {
        vm.startPrank(DISCO);
        points.awardManagerFee(USER1, 75e18);
        points.awardManagerFee(USER2, 25e18);
        vm.stopPrank();

        assertEq(
            points.pendingReward(0, PointsSystem.Class.RiskManager, USER1), CLASS_BUDGET * 75 / 100
        );
        assertEq(points.pendingReward(0, PointsSystem.Class.RiskManager, USER3), 0);
    }

    // -----------------------------------------------------------------
    // Invariant library exercised against real claim outputs
    // -----------------------------------------------------------------

    function test_Invariants_ClaimedLeBudget_And_ClaimLeProRata() public {
        vm.startPrank(DISCO);
        points.awardManagerFee(USER1, 75e18);
        points.awardManagerFee(USER2, 25e18);
        vm.stopPrank();

        uint256 total = points.classWeight(0, PointsSystem.Class.RiskManager);
        uint256 w1 = points.userWeight(0, PointsSystem.Class.RiskManager, USER1);
        uint256 w2 = points.userWeight(0, PointsSystem.Class.RiskManager, USER2);

        skip(30 days);

        vm.prank(USER1);
        uint256 a1 = points.claim(0, PointsSystem.Class.RiskManager);
        vm.prank(USER2);
        uint256 a2 = points.claim(0, PointsSystem.Class.RiskManager);

        // Each claim equals its exact floored pro-rata share.
        assertTrue(PointsSystemInvariants.inv_claim_le_pro_rata(a1, w1, total));
        assertTrue(PointsSystemInvariants.inv_claim_le_pro_rata(a2, w2, total));

        // Total minted for the (epoch, class) never exceeds the budget.
        uint256 claimed = points.classClaimed(0, PointsSystem.Class.RiskManager);
        assertEq(claimed, a1 + a2);
        assertTrue(PointsSystemInvariants.inv_claimed_le_budget(claimed));
    }
}
