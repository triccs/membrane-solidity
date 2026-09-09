// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {
    PointsSystem,
    IVolWindowSource,
    ICdpPositionReader
} from "../contracts/PointsSystem.sol";
import {PointsSystemInvariants} from "../contracts/invariants/PointsSystemInvariants.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";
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
    mapping(address => bool) public incentivesEnabled;

    function setListed(address vault, bool ok) external {
        listed[vault] = ok;
        incentivesEnabled[vault] = ok;
    }

    function setIncentivesEnabled(address vault, bool ok) external {
        incentivesEnabled[vault] = ok;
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
    // Cached in setUp: an inline `points.OWNER_TBD_*()` getter in an
    // argument list is an external staticcall that CONSUMES a pending
    // vm.prank before the outer call runs (the NotListedVault trap).
    uint256 internal SKIN_FLOOR;
    uint256 internal SKIN_TARGET;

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
        SKIN_FLOOR = points.OWNER_TBD_SKIN_FLOOR_WAD();
        SKIN_TARGET = points.OWNER_TBD_SKIN_TARGET_WAD();

        // A single collateral denom so settleWindow's tracker crank has input.
        bytes32[] memory a = new bytes32[](1);
        a[0] = bytes32("ATOM");
        cdp.setAssets(a);
    }

    function _denoms() internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = bytes32("ATOM");
    }

    /// @dev Seed RiskManager-class weight for `user` via the surviving
    ///      `awardCuratorFee` entrypoint (auth: a registry-listed vault),
    ///      replacing the deleted `awardManagerFee` seeding path.
    ///      Passes skin == SKIN_TARGET so the L1 multiplier is EXACTLY 2x
    ///      (isqrt(1e36) == 1e18): resulting weight is `2 * v`, and all
    ///      pro-rata ratios between seeded users are preserved.
    function _seedRiskManager(address user, uint256 v) internal {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(user, v, SKIN_TARGET, 0);
    }

    /// @dev Report a realized loss for `user` from the listed vault.
    function _reportLoss(address user, uint256 lossRatioWad) internal {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.reportCuratorLoss(user, lossRatioWad);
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
    // awardLenderRevenue
    // -----------------------------------------------------------------

    function test_AwardLenderRevenue_OnlyLtvDisco() public {
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotLtvDisco.selector, STRANGER));
        points.awardLenderRevenue(LENDER, 100e18);
    }

    function test_AwardLenderRevenue_ZeroValueNoOp() public {
        vm.prank(DISCO);
        points.awardLenderRevenue(LENDER, 0);
        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 0);
    }

    function test_AwardLenderRevenue_RejectsZeroUser() public {
        vm.prank(DISCO);
        vm.expectRevert(PointsSystem.ZeroUser.selector);
        points.awardLenderRevenue(address(0), 100e18);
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
    // awardCuratorFee — auth via registry.isListed, RiskManager routing,
    // L1 skin multiplier + L3 loss discount (S2 alignment layer)
    // -----------------------------------------------------------------

    function test_AwardCuratorFee_ListedVaultAccruesRiskManager() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        // Skin at target => exactly 2x multiplier, no loss score => no discount.
        points.awardCuratorFee(CURATOR, 33e18, SKIN_TARGET, 0);
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 66e18);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 66e18);
        // Curator weight never leaks to the other classes.
        assertEq(points.classWeight(0, PointsSystem.Class.Lender), 0);
        assertEq(points.classWeight(0, PointsSystem.Class.Borrower), 0);
    }

    function test_AwardCuratorFee_RejectsUnlistedCaller() public {
        // VAULT not listed on the registry.
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotListedVault.selector, VAULT));
        points.awardCuratorFee(CURATOR, 33e18, 1e17, 0);
    }

    function test_AwardCuratorFee_RejectsListedButDisabledCaller() public {
        registry.setListed(VAULT, true);
        registry.setIncentivesEnabled(VAULT, false);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotListedVault.selector, VAULT));
        points.awardCuratorFee(CURATOR, 33e18, SKIN_TARGET, 0);
    }

    function test_AwardCuratorFee_ZeroValueNoOp() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 0, 1e17, 0);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 0);
    }

    function test_AwardCuratorFee_RejectsZeroUser() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        vm.expectRevert(PointsSystem.ZeroUser.selector);
        points.awardCuratorFee(address(0), 33e18, 1e17, 0);
    }

    // ----- L1: skin floor + sqrt multiplier curve -----

    function test_AwardCuratorFee_SkinBelowFloor_ZeroWeight() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        // 1 wei below the floor: fee still paid at the vault, weight = 0.
        points.awardCuratorFee(CURATOR, 100e18, SKIN_FLOOR - 1, 0);
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 0);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 0);
    }

    function test_AwardCuratorFee_ZeroSkin_ZeroWeight() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 100e18, 0, 0);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 0);
    }

    function test_AwardCuratorFee_SkinAtFloor_SqrtCurveValue() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 100e18, SKIN_FLOOR, 0);
        // f = 1e18 + sqrtWad(FLOOR/TARGET) = 1e18 + isqrt(1e17 * 1e18)
        //   = 1e18 + isqrt(1e35) ~= 1.3162e18 (the doc's own formula; its
        //   prose "1x at the floor" is approximate).
        uint256 mult = 1e18 + MembraneMath.isqrt(
            (points.OWNER_TBD_SKIN_FLOOR_WAD() * 1e18 / points.OWNER_TBD_SKIN_TARGET_WAD()) * 1e18
        );
        assertEq(
            points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 100e18 * mult / 1e18
        );
        // Sanity: the curve value at the floor is ~1.316x with proposed params.
        assertEq(mult, 1e18 + MembraneMath.isqrt(1e35));
        assertGt(mult, 13e17);
        assertLt(mult, 14e17);
    }

    function test_AwardCuratorFee_SkinAtTarget_Exactly2x() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 100e18, SKIN_TARGET, 0);
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 200e18);
    }

    function test_AwardCuratorFee_SkinAboveTarget_CappedAt2x() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        // 50% skin: clamped to TARGET before the sqrt => still exactly 2x.
        points.awardCuratorFee(CURATOR, 100e18, 5e17, 0);
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 200e18);
    }

    // ----- L3: loss score accrual, discount, earn-back, decay, cap -----

    function test_ReportCuratorLoss_RejectsUnlistedCaller() public {
        vm.prank(STRANGER);
        vm.expectRevert(
            abi.encodeWithSelector(PointsSystem.NotListedVault.selector, STRANGER)
        );
        points.reportCuratorLoss(CURATOR, 1e16);
    }

    function test_ReportCuratorLoss_RejectsZeroUser() public {
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        vm.expectRevert(PointsSystem.ZeroUser.selector);
        points.reportCuratorLoss(address(0), 1e16);
    }

    /// @notice S3: the CuratorRegistry ITSELF may report (the redemption
    ///         `slash()` forfeiture path) — it IS the auth trust root.
    function test_ReportCuratorLoss_AcceptsRegistryCaller() public {
        vm.prank(address(registry));
        points.reportCuratorLoss(CURATOR, 0); // pure forfeiture signal
        (uint64 e, bool set) = points.forfeitMarker(CURATOR);
        assertTrue(set, "marker set by the registry path");
        assertEq(e, 0, "marker at the report epoch");
    }

    function test_LossScore_AccruesAndDiscountsAward() public {
        // 4% realized loss reported at epoch 0, award in epoch 1: the score
        // decays once (4% -> 2%), discount = SLOPE * 2% = 10%.
        _reportLoss(CURATOR, 4e16);
        assertEq(points.lossScoreWad(CURATOR), 4e16);

        skip(30 days); // epoch 1
        assertEq(points.currentLossScore(CURATOR), 2e16);

        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 100e18, SKIN_TARGET, 0);
        // weight = 100 * 2x * (1 - 0.10) = 180.
        assertEq(points.userWeight(1, PointsSystem.Class.RiskManager, CURATOR), 180e18);
    }

    function test_LossScore_EarnBack_ReducesScoreFlooredAtZero() public {
        _reportLoss(CURATOR, 1e16); // 1% loss => score 1e16
        registry.setListed(VAULT, true);

        // Same-epoch award reporting a 0.5% realized gain: score 1e16 -> 5e15,
        // discount = 5 * 0.5% = 2.5%.
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 1000e18, SKIN_TARGET, 5e15);
        assertEq(points.lossScoreWad(CURATOR), 5e15);
        // weight = 1000 * 2 * 0.975 = 1950.
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 1950e18);

        // Gain larger than the remaining score floors it at zero.
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 0, 0, 1e18);
        assertEq(points.lossScoreWad(CURATOR), 0);
    }

    function test_LossScore_EarnBack_AppliesEvenBelowSkinFloor() public {
        // The gain is real whether or not the fee earns weight: a zero-skin
        // award still repairs the score (and accrues nothing).
        _reportLoss(CURATOR, 1e16);
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 100e18, 0, 1e16);
        assertEq(points.lossScoreWad(CURATOR), 0);
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 0);
    }

    function test_LossScore_DecaysPerEpoch_Exact() public {
        _reportLoss(CURATOR, 1e17);
        assertEq(points.currentLossScore(CURATOR), 1e17);
        skip(30 days);
        assertEq(points.currentLossScore(CURATOR), 5e16); // one halving
        skip(30 days);
        assertEq(points.currentLossScore(CURATOR), 25e15); // two halvings
        skip(10 * 30 days);
        assertEq(points.currentLossScore(CURATOR), 1e17 >> 12); // twelve halvings
    }

    function test_LossScore_DiscountCapBinds() public {
        // 100% realized loss: SLOPE * score = 5e18 >> cap; discount = 75%.
        _reportLoss(CURATOR, 1e18);
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 100e18, SKIN_TARGET, 0);
        // weight = 100 * 2 * 0.25 = 50 (the 0.25x floor: the curator always
        // keeps marginal upside — L2's forfeiture is the big-loss deterrent).
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 50e18);
    }

    function test_Sacrifice_StacksOnTopOfSkinAndLossFactors() public {
        // Order: base fee -> skin (2x) -> loss discount (0.5x) -> sacrifice 2x.
        vm.prank(CURATOR);
        points.setSacrifice(PointsSystem.Class.RiskManager, 1e18); // (1+1) = 2x

        _reportLoss(CURATOR, 2e17); // 20% loss at epoch 0
        skip(30 days); // decays to 10% => discount = 50%

        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardCuratorFee(CURATOR, 100e18, SKIN_TARGET, 0);
        // 100 * 2 (skin) * 0.5 (loss) * 2 (sacrifice) = 200.
        assertEq(points.userWeight(1, PointsSystem.Class.RiskManager, CURATOR), 200e18);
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
        _seedRiskManager(MANAGER, 100e18);
        // currentEpoch() == 0, claiming epoch 0 is not allowed yet.
        vm.prank(MANAGER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.EpochStillOpen.selector, uint256(0)));
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Claim_ProRata_TwoUsers_ExactBalances() public {
        // 75 / 25 split in RiskManager, epoch 0.
        _seedRiskManager(USER1, 75e18);
        _seedRiskManager(USER2, 25e18);

        skip(90 days); // close epoch 0 AND clear the L2 vesting window (K=3)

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
        _seedRiskManager(USER1, 100e18);
        skip(90 days); // epoch closed + vested

        vm.prank(USER1);
        points.claim(0, PointsSystem.Class.RiskManager);
        // Weight zeroed; a second claim reverts.
        vm.prank(USER1);
        vm.expectRevert(PointsSystem.NothingToClaim.selector);
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Claim_ZeroWeightUser_NothingToClaim() public {
        _seedRiskManager(USER1, 100e18);
        skip(90 days); // epoch closed + vested

        vm.prank(USER3); // never accrued
        vm.expectRevert(PointsSystem.NothingToClaim.selector);
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Claim_ClassesAreIndependentBudgets() public {
        // Sole claimant in each of two classes, same epoch: each pays full CB.
        _seedRiskManager(USER1, 10e18); // RiskManager
        vm.prank(DISCO);
        points.awardLenderRevenue(USER2, 5e18); // Lender

        skip(90 days); // RiskManager needs the vesting window; Lender does not

        vm.prank(USER1);
        uint256 a1 = points.claim(0, PointsSystem.Class.RiskManager);
        vm.prank(USER2);
        uint256 a2 = points.claim(0, PointsSystem.Class.Lender);

        assertEq(a1, CLASS_BUDGET);
        assertEq(a2, CLASS_BUDGET);
    }

    function test_Claim_AcrossMultipleEpochs_ClaimableSeparately() public {
        // Epoch 0 weight.
        _seedRiskManager(USER1, 100e18);

        skip(30 days); // now epoch 1
        assertEq(points.currentEpoch(), 1);

        // Epoch 1 weight.
        _seedRiskManager(USER1, 40e18);

        skip(90 days); // now epoch 4: epoch 0 vested at 3, epoch 1 vests at 4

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
        _seedRiskManager(USER1, 75e18);
        _seedRiskManager(USER2, 25e18);

        assertEq(
            points.pendingReward(0, PointsSystem.Class.RiskManager, USER1), CLASS_BUDGET * 75 / 100
        );
        assertEq(points.pendingReward(0, PointsSystem.Class.RiskManager, USER3), 0);
    }

    // -----------------------------------------------------------------
    // Invariant library exercised against real claim outputs
    // -----------------------------------------------------------------

    function test_Invariants_ClaimedLeBudget_And_ClaimLeProRata() public {
        _seedRiskManager(USER1, 75e18);
        _seedRiskManager(USER2, 25e18);

        uint256 total = points.classWeight(0, PointsSystem.Class.RiskManager);
        uint256 w1 = points.userWeight(0, PointsSystem.Class.RiskManager, USER1);
        uint256 w2 = points.userWeight(0, PointsSystem.Class.RiskManager, USER2);

        skip(90 days); // epoch closed + vested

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

    // -----------------------------------------------------------------
    // S2 alignment constants — lock the OWNER-TBD placeholder values
    // -----------------------------------------------------------------

    function test_AlignmentConstants_PlaceholderValuesLocked() public view {
        // Locked so cross-contract mirrors cannot drift silently:
        // VenueVault.TODO_S3_SKIN_FLOOR_WAD and the
        // PointsSystemInvariants lib mirrors must move WITH these.
        assertEq(points.OWNER_TBD_VESTING_EPOCHS(), 3);
        assertEq(points.OWNER_TBD_SKIN_FLOOR_WAD(), 1e16);
        assertEq(points.OWNER_TBD_SKIN_TARGET_WAD(), 1e17);
        assertEq(points.OWNER_TBD_SKIN_MULT_CAP_WAD(), 2e18);
        assertEq(points.OWNER_TBD_DISCOUNT_CAP_WAD(), 75e16);
        assertEq(points.OWNER_TBD_LOSS_DECAY_WAD(), 5e17);
        assertEq(points.OWNER_TBD_LOSS_SLOPE_WAD(), 5e18);
        assertEq(points.LOSS_DECAY_MAX_ITER(), 32);
        // Lib mirrors (the shadowed-constant trick).
        assertEq(PointsSystemInvariants.VESTING_EPOCHS, points.OWNER_TBD_VESTING_EPOCHS());
        assertEq(
            PointsSystemInvariants.SKIN_MULT_CAP_WAD, points.OWNER_TBD_SKIN_MULT_CAP_WAD()
        );
    }

    // -----------------------------------------------------------------
    // L2 — RiskManager vesting gate
    // -----------------------------------------------------------------

    function test_Vesting_ClaimBeforeWindowReverts_ThenSucceeds() public {
        _seedRiskManager(CURATOR, 100e18);

        // Epochs 1 and 2: closed but not vested (K = 3).
        for (uint256 i = 1; i <= 2; ++i) {
            skip(30 days);
            assertEq(points.currentEpoch(), i);
            vm.prank(CURATOR);
            vm.expectRevert(
                abi.encodeWithSelector(
                    PointsSystem.RewardStillVesting.selector, uint256(0), uint256(3)
                )
            );
            points.claim(0, PointsSystem.Class.RiskManager);
        }

        // Epoch 3: vested — sole claimant takes the full class budget.
        skip(30 days);
        vm.prank(CURATOR);
        uint256 a = points.claim(0, PointsSystem.Class.RiskManager);
        assertEq(a, CLASS_BUDGET);
    }

    function test_Vesting_BorrowerAndLenderClassesUnaffected() public {
        // Lender claims one epoch after accrual, exactly as before S2.
        vm.prank(DISCO);
        points.awardLenderRevenue(LENDER, 10e18);
        // Borrower weight via a window settle at epoch 0.
        tracker.setVolatile(true);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 100e18, _denoms());
        tracker.setVolatile(false);
        vm.prank(address(cdp));
        points.onDebtAction(POS, OWNER, 40e18, _denoms());

        skip(30 days); // epoch 1 — closed, and no vesting for these classes

        vm.prank(LENDER);
        assertEq(points.claim(0, PointsSystem.Class.Lender), CLASS_BUDGET);
        vm.prank(OWNER);
        assertEq(points.claim(0, PointsSystem.Class.Borrower), CLASS_BUDGET);
    }

    function test_Vesting_AppliesToRiskManagerAffiliateWeight() public {
        // A listed vault's RiskManager-class affiliate leg rides the same
        // class claims, so it vests identically (doc note: it only
        // FORFEITS on a report against the affiliate's own address).
        registry.setListed(VAULT, true);
        vm.prank(VAULT);
        points.awardAffiliateFee(AFFILIATE, 40e18, PointsSystem.Class.RiskManager);

        skip(30 days);
        vm.prank(AFFILIATE);
        vm.expectRevert(
            abi.encodeWithSelector(
                PointsSystem.RewardStillVesting.selector, uint256(0), uint256(3)
            )
        );
        points.claim(0, PointsSystem.Class.RiskManager);

        skip(60 days); // epoch 3: vested
        vm.prank(AFFILIATE);
        assertEq(points.claim(0, PointsSystem.Class.RiskManager), CLASS_BUDGET);
    }

    // -----------------------------------------------------------------
    // L2 — loss-linked forfeiture
    // -----------------------------------------------------------------

    function test_Forfeiture_KillsUnvestedEpochs() public {
        _seedRiskManager(CURATOR, 100e18); // epoch 0

        skip(60 days); // epoch 2 — epoch 0 still unvested (vests at 3)
        _reportLoss(CURATOR, 1e16);

        // Weight is eagerly zeroed for the whole window [0, 2].
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 0);
        // The pro-rata denominator is deliberately untouched.
        assertEq(points.classWeight(0, PointsSystem.Class.RiskManager), 200e18);

        // Even past vesting, the claim reverts on the marker.
        skip(90 days); // epoch 5
        vm.prank(CURATOR);
        vm.expectRevert(
            abi.encodeWithSelector(
                PointsSystem.RewardForfeited.selector, uint256(0), uint256(2)
            )
        );
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Forfeiture_VestedEpochsUnaffected() public {
        _seedRiskManager(CURATOR, 100e18); // epoch 0

        skip(120 days); // epoch 4 — epoch 0 vested at epoch 3
        _reportLoss(CURATOR, 1e16); // marker 4 kills [1, 4] only

        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 200e18);
        vm.prank(CURATOR);
        assertEq(points.claim(0, PointsSystem.Class.RiskManager), CLASS_BUDGET);
    }

    function test_Forfeiture_OtherClassesUntouched() public {
        vm.prank(DISCO);
        points.awardLenderRevenue(CURATOR, 10e18); // curator also lends

        _reportLoss(CURATOR, 1e16);

        assertEq(points.userWeight(0, PointsSystem.Class.Lender, CURATOR), 10e18);
        skip(30 days);
        vm.prank(CURATOR);
        assertEq(points.claim(0, PointsSystem.Class.Lender), CLASS_BUDGET);
    }

    function test_Forfeiture_PostReportAccrualInReportEpoch_CaughtByMarker() public {
        _reportLoss(CURATOR, 1e16); // marker at epoch 0, no weight yet

        // Weight accrued to epoch 0 AFTER the report: eager zeroing missed
        // it, the marker check catches it.
        _seedRiskManager(CURATOR, 100e18);
        assertGt(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 0);

        skip(90 days); // epoch 3: vested
        vm.prank(CURATOR);
        vm.expectRevert(
            abi.encodeWithSelector(
                PointsSystem.RewardForfeited.selector, uint256(0), uint256(0)
            )
        );
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Forfeiture_StackedReports_OldKillStaysPermanent() public {
        _reportLoss(CURATOR, 1e16); // marker at epoch 0
        _seedRiskManager(CURATOR, 100e18); // post-report accrual to epoch 0

        skip(150 days); // epoch 5 — a second report moves the marker OUT of
        _reportLoss(CURATOR, 1e16); // epoch 0's [0, 3] check range...

        // ...but the new report re-zeroed the old marker epoch first, so
        // the old forfeiture stays permanent (NothingToClaim, not a leak).
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 0);
        vm.prank(CURATOR);
        vm.expectRevert(PointsSystem.NothingToClaim.selector);
        points.claim(0, PointsSystem.Class.RiskManager);
    }

    function test_Forfeiture_BudgetInvariantHolds_ForfeitedShareNeverMints() public {
        // Two curators, 1:3 weight split; the larger one forfeits.
        _seedRiskManager(USER1, 100e18); // weight 200
        _seedRiskManager(USER2, 300e18); // weight 600
        _reportLoss(USER2, 5e16);

        skip(120 days); // epoch 4: epoch 0 vested

        vm.prank(USER1);
        uint256 a1 = points.claim(0, PointsSystem.Class.RiskManager);
        // Denominator unchanged: USER1 still gets exactly 200/800 of the pie.
        assertEq(a1, CLASS_BUDGET / 4);

        vm.prank(USER2);
        vm.expectRevert(
            abi.encodeWithSelector(
                PointsSystem.RewardForfeited.selector, uint256(0), uint256(0)
            )
        );
        points.claim(0, PointsSystem.Class.RiskManager);

        // Forfeited share is never minted; the budget bound still holds.
        uint256 claimed = points.classClaimed(0, PointsSystem.Class.RiskManager);
        assertEq(claimed, a1);
        assertTrue(PointsSystemInvariants.inv_claimed_le_budget(claimed));
        assertEq(mbrn.totalSupply(), a1);
    }

    function test_Forfeiture_SacrificedWeightForfeitsIdentically() public {
        // Sacrificed RiskManager fees ride the same userWeight entries, so
        // a loss report kills the boosted weight too (survival signal).
        vm.prank(CURATOR);
        points.setSacrifice(PointsSystem.Class.RiskManager, 1e18); // 2x boost
        _seedRiskManager(CURATOR, 100e18); // 100 * 2 (skin) * 2 (sacrifice)
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 400e18);

        skip(30 days);
        _reportLoss(CURATOR, 1e16);
        assertEq(points.userWeight(0, PointsSystem.Class.RiskManager, CURATOR), 0);
    }
}
