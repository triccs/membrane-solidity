// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PointsSystem, IPointsAwardable} from "../contracts/PointsSystem.sol";
import {PointsSystemInvariants} from "../contracts/invariants/PointsSystemInvariants.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @notice Minimal ERC-20 mock with mintable supply for redemption tests.
contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    bool public failTransfer;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (failTransfer) return false;
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function setFailTransfer(bool v) external {
        failTransfer = v;
    }
}

/// @notice ERC-20 that returns no data on transfer (USDT-style).
contract MockNoReturnERC20 {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    /// @dev Returns no data — must be tolerated by `_safeTransfer`.
    function transfer(address to, uint256 amount) external {
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }
}

/// @notice ERC-20 that returns `false` on transfer.
contract MockFalseReturnERC20 {
    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }
}

contract PointsSystemTest is Test {
    PointsSystem internal points;
    MockERC20 internal mbrn;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);

    // Fake organ contract addresses (any nonzero address suffices for auth).
    address internal constant CDP_LIKE = address(0xCDC0);
    address internal constant TRANSMUTER_LIKE = address(0x77AA);
    address internal constant LTV_DISCO_LIKE = address(0xD15C0);
    address internal constant REVDIST_LIKE = address(0xCAFE);
    address internal constant LIQ_ENGINE_LIKE = address(0x11BAD);

    uint256 internal constant ONE = 1e18;

    function setUp() public {
        points = new PointsSystem(OWNER, GOV);
        mbrn = new MockERC20();

        // Wire allowlists: CDP -> management, RevDist/Tm/Disco -> affiliate,
        // Disco -> manager, LiqEngine -> generic.
        vm.startPrank(OWNER);
        points.setManagementSource(CDP_LIKE, true);
        points.setAffiliateSource(REVDIST_LIKE, true);
        points.setAffiliateSource(TRANSMUTER_LIKE, true);
        points.setAffiliateSource(LTV_DISCO_LIKE, true);
        points.setManagerSource(LTV_DISCO_LIKE, true);
        points.setActionSource(LIQ_ENGINE_LIKE, true);

        points.addRewardToken(address(mbrn));
        vm.stopPrank();

        // Set redemption rate via timelock: 1 point -> 1 mbrn unit (rate = 1e18).
        _setRedemptionRate(address(mbrn), ONE);

        // Seed the points contract with reward token inventory.
        mbrn.mint(address(points), 1e30);
    }

    function _setRedemptionRate(address token, uint256 rate) internal {
        bytes32 fid = bytes32("points.redemption_rate");
        bytes memory payload = abi.encode(token, rate);
        vm.prank(OWNER);
        points.requestConfigChange(fid, payload);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        points.executeConfigChange(fid);
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    function test_Constructor_SetsRoles() public view {
        assertEq(points.owner(), OWNER);
        assertEq(points.governance(), GOV);
        assertEq(points.MANAGEMENT_POINTS_PER_ACTION(), 5_000_000);
    }

    // -----------------------------------------------------------------
    // Allowlist setters
    // -----------------------------------------------------------------

    function test_SetManagementSource_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        points.setManagementSource(CDP_LIKE, false);
    }

    function test_SetAffiliateSource_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        points.setAffiliateSource(TRANSMUTER_LIKE, false);
    }

    function test_SetManagerSource_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        points.setManagerSource(LTV_DISCO_LIKE, false);
    }

    function test_SetActionSource_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        points.setActionSource(LIQ_ENGINE_LIKE, false);
    }

    function test_SetSource_RevertsOnZeroAddress() public {
        vm.startPrank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.setManagementSource(address(0), true);

        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.setAffiliateSource(address(0), true);

        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.setManagerSource(address(0), true);

        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.setActionSource(address(0), true);
        vm.stopPrank();
    }

    function test_SetSource_RevokeRemovesAccess() public {
        vm.prank(OWNER);
        points.setManagementSource(CDP_LIKE, false);

        vm.prank(CDP_LIKE);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotManagementSource.selector, CDP_LIKE));
        points.awardManagementPoints(ALICE);
    }

    // -----------------------------------------------------------------
    // awardManagementPoints
    // -----------------------------------------------------------------

    function test_AwardManagementPoints_HappyPath() public {
        vm.prank(CDP_LIKE);
        points.awardManagementPoints(ALICE);
        assertEq(points.balances(ALICE), 5_000_000);
        assertEq(points.totalPointsOutstanding(), 5_000_000);
    }

    function test_AwardManagementPoints_AccumulatesOnRepeat() public {
        vm.startPrank(CDP_LIKE);
        points.awardManagementPoints(ALICE);
        points.awardManagementPoints(ALICE);
        points.awardManagementPoints(ALICE);
        vm.stopPrank();
        assertEq(points.balances(ALICE), 15_000_000);
        assertEq(points.totalPointsOutstanding(), 15_000_000);
    }

    function test_AwardManagementPoints_RevertsForUnauthorizedCaller() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotManagementSource.selector, BOB));
        points.awardManagementPoints(ALICE);
    }

    function test_AwardManagementPoints_RevertsOnZeroUser() public {
        vm.prank(CDP_LIKE);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.awardManagementPoints(address(0));
    }

    // -----------------------------------------------------------------
    // awardAffiliateFee
    // -----------------------------------------------------------------

    function test_AwardAffiliateFee_FromRevDist() public {
        vm.prank(REVDIST_LIKE);
        points.awardAffiliateFee(ALICE, 1234);
        assertEq(points.balances(ALICE), 1234);
    }

    function test_AwardAffiliateFee_FromTransmuter() public {
        vm.prank(TRANSMUTER_LIKE);
        points.awardAffiliateFee(ALICE, 999);
        assertEq(points.balances(ALICE), 999);
    }

    function test_AwardAffiliateFee_FromLtvDisco() public {
        vm.prank(LTV_DISCO_LIKE);
        points.awardAffiliateFee(ALICE, 555);
        assertEq(points.balances(ALICE), 555);
    }

    function test_AwardAffiliateFee_RevertsForUnauthorizedCaller() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotAffiliateSource.selector, BOB));
        points.awardAffiliateFee(ALICE, 1);
    }

    function test_AwardAffiliateFee_ZeroValueIsNoOp() public {
        vm.prank(REVDIST_LIKE);
        points.awardAffiliateFee(ALICE, 0);
        assertEq(points.balances(ALICE), 0);
        assertEq(points.totalPointsOutstanding(), 0);
    }

    function test_AwardAffiliateFee_RevertsOnZeroUser() public {
        vm.prank(REVDIST_LIKE);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.awardAffiliateFee(address(0), 1);
    }

    // -----------------------------------------------------------------
    // awardManagerFee
    // -----------------------------------------------------------------

    function test_AwardManagerFee_FromDisco() public {
        vm.prank(LTV_DISCO_LIKE);
        points.awardManagerFee(BOB, 4242);
        assertEq(points.balances(BOB), 4242);
    }

    function test_AwardManagerFee_RevertsForUnauthorizedCaller() public {
        // RevDist is on the affiliate allowlist but NOT manager.
        vm.prank(REVDIST_LIKE);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotManagerSource.selector, REVDIST_LIKE));
        points.awardManagerFee(ALICE, 1);
    }

    function test_AwardManagerFee_ZeroValueIsNoOp() public {
        vm.prank(LTV_DISCO_LIKE);
        points.awardManagerFee(ALICE, 0);
        assertEq(points.balances(ALICE), 0);
    }

    function test_AwardManagerFee_RevertsOnZeroUser() public {
        vm.prank(LTV_DISCO_LIKE);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.awardManagerFee(address(0), 1);
    }

    // -----------------------------------------------------------------
    // awardActionPoints
    // -----------------------------------------------------------------

    function test_AwardActionPoints_FromLiqEngine() public {
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 1234567);
        assertEq(points.balances(ALICE), 1234567);
    }

    function test_AwardActionPoints_RevertsForUnauthorizedCaller() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.NotActionSource.selector, BOB));
        points.awardActionPoints(ALICE, 1);
    }

    function test_AwardActionPoints_ZeroValueIsNoOp() public {
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 0);
        assertEq(points.balances(ALICE), 0);
    }

    function test_AwardActionPoints_RevertsOnZeroUser() public {
        vm.prank(LIQ_ENGINE_LIKE);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.awardActionPoints(address(0), 1);
    }

    // -----------------------------------------------------------------
    // addRewardToken
    // -----------------------------------------------------------------

    function test_AddRewardToken_OwnerHappyPath() public {
        MockERC20 second = new MockERC20();
        vm.prank(OWNER);
        points.addRewardToken(address(second));
        assertTrue(points.rewardTokenRegistered(address(second)));
        // mbrn was added in setUp; second is the second entry.
        assertEq(points.rewardTokenCount(), 2);
        assertEq(points.rewardTokens(1), address(second));
    }

    function test_AddRewardToken_RevertsOnZeroAddress() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        points.addRewardToken(address(0));
    }

    function test_AddRewardToken_RevertsOnDuplicate() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.TokenAlreadyRegistered.selector, address(mbrn)));
        points.addRewardToken(address(mbrn));
    }

    function test_AddRewardToken_NonOwnerReverts() public {
        MockERC20 second = new MockERC20();
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        points.addRewardToken(address(second));
    }

    // -----------------------------------------------------------------
    // Timelock — redemption rate
    // -----------------------------------------------------------------

    function test_SetRedemptionRate_TimelockHappyPath() public {
        // setUp installed rate=1e18; flip to 2e18 via timelock.
        _setRedemptionRate(address(mbrn), 2 * ONE);
        assertEq(points.redemptionRates(address(mbrn)), 2 * ONE);
    }

    function test_SetRedemptionRate_RevertsForUnregisteredToken() public {
        MockERC20 unreg = new MockERC20();
        bytes32 fid = bytes32("points.redemption_rate");
        bytes memory payload = abi.encode(address(unreg), uint256(ONE));
        vm.prank(OWNER);
        points.requestConfigChange(fid, payload);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.TokenNotRegistered.selector, address(unreg)));
        points.executeConfigChange(fid);
    }

    function test_SetRedemptionRate_TooEarlyReverts() public {
        bytes32 fid = bytes32("points.redemption_rate");
        bytes memory payload = abi.encode(address(mbrn), uint256(2 * ONE));

        // First clear setUp's prior pending change for this field id, since
        // _setRedemptionRate executed it. Now request fresh:
        vm.prank(OWNER);
        points.requestConfigChange(fid, payload);
        // Advance only 1 day — well before the 14-day unlock.
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(); // TimelockNotElapsed
        points.executeConfigChange(fid);
    }

    function test_RequestConfigChange_NonOwnerReverts() public {
        bytes32 fid = bytes32("points.redemption_rate");
        bytes memory payload = abi.encode(address(mbrn), uint256(ONE));
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        points.requestConfigChange(fid, payload);
    }

    function test_ApplyConfigChange_UnknownFieldReverts() public {
        bytes32 fid = bytes32("unknown.field");
        vm.prank(OWNER);
        points.requestConfigChange(fid, abi.encode(uint256(0)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.UnknownConfigField.selector, fid));
        points.executeConfigChange(fid);
    }

    // -----------------------------------------------------------------
    // pauseRedemptions — governance-direct
    // -----------------------------------------------------------------

    function test_PauseRedemptions_GovernanceCanPause() public {
        vm.prank(GOV);
        points.pauseRedemptions(true);
        assertTrue(points.redemptionsPaused());
    }

    function test_PauseRedemptions_GovernanceCanUnpause() public {
        vm.prank(GOV);
        points.pauseRedemptions(true);
        vm.prank(GOV);
        points.pauseRedemptions(false);
        assertFalse(points.redemptionsPaused());
    }

    function test_PauseRedemptions_NonGovernanceReverts() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotGovernance.selector);
        points.pauseRedemptions(true);
    }

    function test_PauseRedemptions_ViaTimelockField() public {
        bytes32 fid = bytes32("points.paused");
        vm.prank(OWNER);
        points.requestConfigChange(fid, abi.encode(true));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        points.executeConfigChange(fid);
        assertTrue(points.redemptionsPaused());
    }

    // -----------------------------------------------------------------
    // redeem
    // -----------------------------------------------------------------

    function test_Redeem_HappyPath() public {
        // Award 1000 points to ALICE, then redeem 600 at rate 1:1.
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 1000);

        vm.prank(ALICE);
        points.redeem(address(mbrn), 600);

        assertEq(points.balances(ALICE), 400);
        assertEq(points.totalPointsOutstanding(), 400);
        assertEq(mbrn.balanceOf(ALICE), 600);
    }

    function test_Redeem_FullBalance() public {
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 777);
        vm.prank(ALICE);
        points.redeem(address(mbrn), 777);
        assertEq(points.balances(ALICE), 0);
        assertEq(mbrn.balanceOf(ALICE), 777);
    }

    function test_Redeem_NonOneToOneRate() public {
        // Set rate = 0.5e18 -> 1 point -> 0.5 mbrn-unit (rounded down).
        _setRedemptionRate(address(mbrn), ONE / 2);
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 1000);
        vm.prank(ALICE);
        points.redeem(address(mbrn), 1000);
        assertEq(mbrn.balanceOf(ALICE), 500);
    }

    function test_Redeem_RevertsWhenPaused() public {
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 1000);
        vm.prank(GOV);
        points.pauseRedemptions(true);

        vm.prank(ALICE);
        vm.expectRevert(PointsSystem.RedemptionsArePaused.selector);
        points.redeem(address(mbrn), 100);
    }

    function test_Redeem_RevertsForUnregisteredToken() public {
        MockERC20 unreg = new MockERC20();
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 1000);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.TokenNotRegistered.selector, address(unreg)));
        points.redeem(address(unreg), 100);
    }

    function test_Redeem_RevertsForZeroPoints() public {
        vm.prank(ALICE);
        vm.expectRevert(PointsSystem.ZeroPoints.selector);
        points.redeem(address(mbrn), 0);
    }

    function test_Redeem_RevertsWhenInsufficientBalance() public {
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 50);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.InsufficientPoints.selector, 50, 100));
        points.redeem(address(mbrn), 100);
    }

    function test_Redeem_RevertsWhenRateZero() public {
        // Register a fresh token but never set rate.
        MockERC20 fresh = new MockERC20();
        vm.prank(OWNER);
        points.addRewardToken(address(fresh));

        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 1000);

        vm.prank(ALICE);
        vm.expectRevert(PointsSystem.ZeroRate.selector);
        points.redeem(address(fresh), 100);
    }

    function test_Redeem_RevertsOnTokenTransferFailure() public {
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 1000);
        mbrn.setFailTransfer(true);

        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(PointsSystem.TokenTransferFailed.selector, address(mbrn), ALICE, 600)
        );
        points.redeem(address(mbrn), 600);
    }

    function test_Redeem_RevertsOnBoolFalseReturnTransfer() public {
        // Register a token whose transfer returns false (no revert).
        MockFalseReturnERC20 fr = new MockFalseReturnERC20();
        vm.prank(OWNER);
        points.addRewardToken(address(fr));
        _setRedemptionRate(address(fr), ONE);

        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 100);

        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(PointsSystem.TokenTransferFailed.selector, address(fr), ALICE, 100)
        );
        points.redeem(address(fr), 100);
    }

    function test_Redeem_AcceptsNoReturnDataERC20() public {
        // USDT-style: transfer returns nothing. _safeTransfer must accept.
        MockNoReturnERC20 noret = new MockNoReturnERC20();
        vm.prank(OWNER);
        points.addRewardToken(address(noret));
        _setRedemptionRate(address(noret), ONE);
        noret.mint(address(points), 1e24);

        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 500);

        vm.prank(ALICE);
        points.redeem(address(noret), 500);
        assertEq(noret.balanceOf(ALICE), 500);
        assertEq(points.balances(ALICE), 0);
    }

    /// @notice Finding #3 FIX: `redeem` now REVERTS ZeroRedemption when the
    ///         math floors to zero, instead of silently burning points.
    function test_Redeem_AmountZeroRevertsZeroRedemption() public {
        _setRedemptionRate(address(mbrn), 1); // 1 wei per point
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 100);
        // 100 * 1 / 1e18 == 0 → ZeroRedemption revert protects the user.
        vm.prank(ALICE);
        vm.expectRevert(PointsSystem.ZeroRedemption.selector);
        points.redeem(address(mbrn), 100);
        // Points are intact — no silent burn.
        assertEq(points.balances(ALICE), 100);
    }

    /// @notice Finding #4 FIX: removeRewardToken pops the registry entry.
    function test_RemoveRewardToken_OwnerHappyPath() public {
        // Add a second token, then remove the first.
        MockERC20 second = new MockERC20();
        vm.prank(OWNER);
        points.addRewardToken(address(second));
        assertEq(points.rewardTokenCount(), 2);
        vm.prank(OWNER);
        points.removeRewardToken(address(mbrn));
        assertEq(points.rewardTokenCount(), 1);
        assertFalse(points.rewardTokenRegistered(address(mbrn)));
        // Future redeem against removed token reverts TokenNotRegistered.
        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(ALICE, 1000);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.TokenNotRegistered.selector, address(mbrn)));
        points.redeem(address(mbrn), 100);
    }

    function test_RemoveRewardToken_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        points.removeRewardToken(address(mbrn));
    }

    function test_RemoveRewardToken_RejectsUnknown() public {
        MockERC20 unreg = new MockERC20();
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.TokenNotRegistered.selector, address(unreg)));
        points.removeRewardToken(address(unreg));
    }

    // -----------------------------------------------------------------
    // previewRedeem
    // -----------------------------------------------------------------

    function test_PreviewRedeem_HappyPath() public view {
        assertEq(points.previewRedeem(address(mbrn), 1000), 1000); // rate 1:1
    }

    function test_PreviewRedeem_RevertsForUnregisteredToken() public {
        MockERC20 unreg = new MockERC20();
        vm.expectRevert(abi.encodeWithSelector(PointsSystem.TokenNotRegistered.selector, address(unreg)));
        points.previewRedeem(address(unreg), 100);
    }

    function test_PreviewRedeem_RevertsForZeroRate() public {
        MockERC20 fresh = new MockERC20();
        vm.prank(OWNER);
        points.addRewardToken(address(fresh));
        vm.expectRevert(PointsSystem.ZeroRate.selector);
        points.previewRedeem(address(fresh), 100);
    }

    // -----------------------------------------------------------------
    // Views / invariant library
    // -----------------------------------------------------------------

    function test_TotalPointsOutstanding_TracksMintsAndBurns() public {
        vm.prank(CDP_LIKE);
        points.awardManagementPoints(ALICE);

        vm.prank(LIQ_ENGINE_LIKE);
        points.awardActionPoints(BOB, 3_000_000);

        assertEq(points.totalPointsOutstanding(), 8_000_000);

        vm.prank(ALICE);
        points.redeem(address(mbrn), 5_000_000);
        assertEq(points.totalPointsOutstanding(), 3_000_000);
        assertEq(points.balances(ALICE), 0);
        assertEq(points.balances(BOB), 3_000_000);
    }

    function test_Invariants_ManagementPointsConstant() public pure {
        assertTrue(PointsSystemInvariants.inv_management_points_constant(5_000_000));
        assertFalse(PointsSystemInvariants.inv_management_points_constant(1));
    }

    function test_Invariants_OwnerGovernanceDistinct() public pure {
        PointsSystemInvariants.Config memory good =
            PointsSystemInvariants.Config({owner: address(0xA), governance: address(0xB)});
        assertTrue(PointsSystemInvariants.inv_owner_governance_distinct(good));

        PointsSystemInvariants.Config memory bad =
            PointsSystemInvariants.Config({owner: address(0xA), governance: address(0xA)});
        assertFalse(PointsSystemInvariants.inv_owner_governance_distinct(bad));

        PointsSystemInvariants.Config memory zero =
            PointsSystemInvariants.Config({owner: address(0), governance: address(0xB)});
        assertFalse(PointsSystemInvariants.inv_owner_governance_distinct(zero));
    }

    function test_Invariants_BalanceTotalEqSum() public pure {
        uint256[] memory balances = new uint256[](3);
        balances[0] = 100;
        balances[1] = 200;
        balances[2] = 50;
        assertTrue(PointsSystemInvariants.inv_balance_total_eq_sum(balances, 350));
        assertFalse(PointsSystemInvariants.inv_balance_total_eq_sum(balances, 351));
    }

    function test_Invariants_NoUnilateralCapitalLoss() public pure {
        PointsSystemInvariants.Config memory c =
            PointsSystemInvariants.Config({owner: address(0xA), governance: address(0xB)});
        assertTrue(PointsSystemInvariants.inv_no_unilateral_capital_loss_path_PS(c));
    }

    // -----------------------------------------------------------------
    // Owner / governance transfer paths inherited from MembraneAccessControl
    // (smoke-tested to reach the inherited code).
    // -----------------------------------------------------------------

    function test_OwnerTransfer_TwoStep() public {
        vm.prank(OWNER);
        points.proposeOwnerTransfer(ALICE);
        assertEq(points.pendingOwner(), ALICE);

        vm.prank(ALICE);
        points.acceptOwnerTransfer();
        assertEq(points.owner(), ALICE);
        assertEq(points.pendingOwner(), address(0));
    }

    function test_GovernanceUpdate() public {
        vm.prank(GOV);
        points.updateGovernance(BOB);
        assertEq(points.governance(), BOB);
    }
}
