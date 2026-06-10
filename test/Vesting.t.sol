// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vesting, IStakingClaimer, IGovernanceForwarder} from "../contracts/Vesting.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @title MockStaking
/// @notice Simple mock that records the last `claimRewards` recipient.
contract MockStaking is IStakingClaimer {
    address public lastRecipient;
    uint256 public claimCount;

    function claimRewards(address recipient) external {
        lastRecipient = recipient;
        claimCount += 1;
    }
}

/// @title MockGovernance
/// @notice Simple mock that records the last forward call.
contract MockGovernance is IGovernanceForwarder {
    address public lastProposer;
    string public lastTitle;
    string public lastDescription;
    address public lastVoter;
    uint256 public lastProposalId;

    function submitProposalOnBehalf(address proposer, string calldata title, string calldata description) external {
        lastProposer = proposer;
        lastTitle = title;
        lastDescription = description;
    }

    function castVoteOnBehalf(address voter, uint256 proposalId) external {
        lastVoter = voter;
        lastProposalId = proposalId;
    }
}

contract VestingTest is Test {
    Vesting internal vesting;
    MembraneToken internal mbrn;
    MockStaking internal staking;
    MockGovernance internal gov;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant NEUTRON = address(0xCAFE);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant CAROL = address(0x3333);

    uint256 internal constant CAP = 1_000_000e18;

    function setUp() public {
        mbrn = new MembraneToken("Membrane", "MBRN", OWNER);
        vesting = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);

        bytes32 minterRole = mbrn.MINTER_ROLE();
        vm.prank(OWNER);
        mbrn.grantRole(minterRole, address(vesting));

        staking = new MockStaking();
        gov = new MockGovernance();

        // Phase O Stream 3.A — fold setNeutronProxy / setStakingContract /
        // setGovernanceContract into a single `initialize`.
        vm.prank(OWNER);
        vesting.initialize(address(gov), NEUTRON, address(staking));

        // Make times non-zero so cliff comparisons against `start_time = 0`
        // do not race a freshly-warped test environment.
        vm.warp(1_700_000_000);
    }

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    function test_Constructor_RejectsZeroMbrn() public {
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        new Vesting(OWNER, GOV, IERC20(address(0)), CAP);
    }

    function test_Constructor_StoresCap() public view {
        assertEq(vesting.total_allocation_cap(), CAP);
        assertEq(address(vesting.mbrn()), address(mbrn));
        assertEq(vesting.owner(), OWNER);
        assertEq(vesting.governance(), GOV);
    }

    // ---------------------------------------------------------------
    // addRecipient / removeRecipient
    // ---------------------------------------------------------------

    function test_AddRecipient_HappyPath() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        assertTrue(vesting.isRecipient(ALICE));
        assertEq(vesting.recipientCount(), 1);
        assertEq(vesting.recipients(0), ALICE);
    }

    function test_AddRecipient_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        vesting.addRecipient(ALICE);
    }

    function test_AddRecipient_RejectsZero() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        vesting.addRecipient(address(0));
    }

    function test_AddRecipient_RejectsDuplicate() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Vesting.RecipientAlreadyExists.selector, ALICE));
        vesting.addRecipient(ALICE);
    }

    function test_RemoveRecipient_HappyPath_Tail() public {
        vm.startPrank(OWNER);
        vesting.addRecipient(ALICE);
        vesting.addRecipient(BOB);
        vesting.removeRecipient(BOB);
        vm.stopPrank();
        assertFalse(vesting.isRecipient(BOB));
        assertTrue(vesting.isRecipient(ALICE));
        assertEq(vesting.recipientCount(), 1);
    }

    function test_RemoveRecipient_HappyPath_HeadSwapPop() public {
        vm.startPrank(OWNER);
        vesting.addRecipient(ALICE);
        vesting.addRecipient(BOB);
        vesting.addRecipient(CAROL);
        vesting.removeRecipient(ALICE); // head removal exercises swap-and-pop
        vm.stopPrank();
        assertFalse(vesting.isRecipient(ALICE));
        assertEq(vesting.recipientCount(), 2);
        // After swap-and-pop, recipients[0] should be CAROL (former tail), [1] = BOB.
        assertEq(vesting.recipients(0), CAROL);
        assertEq(vesting.recipients(1), BOB);
    }

    function test_RemoveRecipient_OnlyOwner() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        vesting.removeRecipient(ALICE);
    }

    function test_RemoveRecipient_RejectsUnknown() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Vesting.RecipientNotFound.selector, ALICE));
        vesting.removeRecipient(ALICE);
    }

    function test_RemoveRecipient_RejectsWithAllocation() public {
        vm.startPrank(OWNER);
        vesting.addRecipient(ALICE);
        vesting.addAllocation(ALICE, 1_000e18, true, Vesting.VestingPeriod({cliff_days: 1, linear_days: 10}));
        vm.expectRevert(abi.encodeWithSelector(Vesting.RecipientHasAllocation.selector, ALICE));
        vesting.removeRecipient(ALICE);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // addAllocation
    // ---------------------------------------------------------------

    function test_AddAllocation_OwnerPath_FirstTime() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(OWNER);
        vesting.addAllocation(ALICE, 100e18, true, Vesting.VestingPeriod({cliff_days: 7, linear_days: 30}));
        Vesting.Allocation memory a = vesting.getAllocation(ALICE);
        assertEq(a.amount, 100e18);
        assertEq(a.amount_withdrawn, 0);
        assertEq(a.vesting_period.cliff_days, 7);
        assertEq(a.vesting_period.linear_days, 30);
        assertTrue(a.exists);
        assertEq(vesting.totalAllocated(), 100e18);
    }

    function test_AddAllocation_TopUp_PermissionlessPath() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(OWNER);
        vesting.addAllocation(ALICE, 100e18, true, Vesting.VestingPeriod({cliff_days: 7, linear_days: 30}));

        // Top-up by non-owner with vp_provided=false is allowed and reuses the VP.
        vm.prank(BOB);
        vesting.addAllocation(ALICE, 50e18, false, Vesting.VestingPeriod({cliff_days: 0, linear_days: 0}));
        Vesting.Allocation memory a = vesting.getAllocation(ALICE);
        assertEq(a.amount, 150e18);
        assertEq(a.vesting_period.cliff_days, 7); // unchanged
        assertEq(a.vesting_period.linear_days, 30);
        assertEq(vesting.totalAllocated(), 150e18);
    }

    function test_AddAllocation_VpProvidedNonOwnerReverts() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        vesting.addAllocation(ALICE, 1e18, true, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    function test_AddAllocation_RejectsZero() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(OWNER);
        vm.expectRevert(Vesting.ZeroAmount.selector);
        vesting.addAllocation(ALICE, 0, true, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    function test_AddAllocation_RejectsUnknownRecipient() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Vesting.RecipientNotFound.selector, ALICE));
        vesting.addAllocation(ALICE, 1e18, true, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    function test_AddAllocation_RejectsAboveCap() public {
        vm.startPrank(OWNER);
        vesting.addRecipient(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Vesting.AllocationCapExceeded.selector, CAP + 1, CAP));
        vesting.addAllocation(ALICE, CAP + 1, true, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // _unlockedAmount via withdrawUnlocked
    // ---------------------------------------------------------------

    function _seedAlice(uint256 amount, uint64 cliffDays, uint64 linearDays) internal {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(OWNER);
        vesting.addAllocation(ALICE, amount, true, Vesting.VestingPeriod({cliff_days: cliffDays, linear_days: linearDays}));
    }

    function test_WithdrawUnlocked_BeforeCliff_Reverts() public {
        _seedAlice(100e18, 7, 30);
        // No time elapsed → cliff not met.
        vm.prank(ALICE);
        vm.expectRevert(Vesting.NothingUnlocked.selector);
        vesting.withdrawUnlocked();
    }

    function test_WithdrawUnlocked_DuringLinear() public {
        _seedAlice(100e18, 7, 30); // 7-day cliff, 30-day linear
        // Warp to cliff + 15 days (half of linear).
        vm.warp(block.timestamp + 7 days + 15 days);
        vm.prank(ALICE);
        vesting.withdrawUnlocked();
        // 100e18 * 15 days / 30 days = 50e18.
        assertEq(mbrn.balanceOf(ALICE), 50e18);
        Vesting.Allocation memory a = vesting.getAllocation(ALICE);
        assertEq(a.amount_withdrawn, 50e18);
    }

    function test_WithdrawUnlocked_AfterFullVest() public {
        _seedAlice(100e18, 1, 1); // 1-day cliff, 1-day linear
        vm.warp(block.timestamp + 30 days);
        vm.prank(ALICE);
        vesting.withdrawUnlocked();
        assertEq(mbrn.balanceOf(ALICE), 100e18);
    }

    function test_WithdrawUnlocked_LinearZero_AllOnCliff() public {
        _seedAlice(100e18, 1, 0); // pure cliff
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(ALICE);
        vesting.withdrawUnlocked();
        assertEq(mbrn.balanceOf(ALICE), 100e18);
    }

    function test_WithdrawUnlocked_TwoStagedClaims() public {
        _seedAlice(100e18, 1, 10);
        vm.warp(block.timestamp + 1 days + 5 days);
        vm.prank(ALICE);
        vesting.withdrawUnlocked();
        uint256 first = mbrn.balanceOf(ALICE);
        assertEq(first, 50e18);
        // Advance another 5 days → fully vested.
        vm.warp(block.timestamp + 5 days);
        vm.prank(ALICE);
        vesting.withdrawUnlocked();
        assertEq(mbrn.balanceOf(ALICE), 100e18);
    }

    function test_WithdrawUnlocked_NotRecipient_Reverts() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Vesting.RecipientNotFound.selector, BOB));
        vesting.withdrawUnlocked();
    }

    function test_WithdrawUnlocked_NoAllocation_Reverts() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Vesting.NoAllocation.selector, ALICE));
        vesting.withdrawUnlocked();
    }

    function test_WithdrawUnlocked_NothingNew_Reverts() public {
        _seedAlice(100e18, 1, 1);
        vm.warp(block.timestamp + 30 days);
        vm.prank(ALICE);
        vesting.withdrawUnlocked();
        // Second call: nothing newly unlocked.
        vm.prank(ALICE);
        vm.expectRevert(Vesting.NothingUnlocked.selector);
        vesting.withdrawUnlocked();
    }

    function test_WithdrawUnlocked_NothingNew_WithinLinear_Reverts() public {
        // Inside the linear window: claim, then immediately re-claim — second
        // call hits the linear-branch `unlocked == withdrawn → return 0` path.
        _seedAlice(100e18, 1, 10);
        vm.warp(block.timestamp + 1 days + 5 days);
        vm.prank(ALICE);
        vesting.withdrawUnlocked();
        vm.prank(ALICE);
        vm.expectRevert(Vesting.NothingUnlocked.selector);
        vesting.withdrawUnlocked();
    }

    // ---------------------------------------------------------------
    // unlockedFor view
    // ---------------------------------------------------------------

    function test_UnlockedFor_ZeroForUnknown() public view {
        assertEq(vesting.unlockedFor(ALICE, block.timestamp), 0);
    }

    function test_UnlockedFor_PreStartTime() public {
        _seedAlice(100e18, 1, 1);
        // Pretend "now" is before allocation start; should be 0.
        assertEq(vesting.unlockedFor(ALICE, 1), 0);
    }

    // ---------------------------------------------------------------
    // addVestedTransmutation
    // ---------------------------------------------------------------

    function _wireNeutron() internal {
        // Phase O Stream 3.A — neutron proxy is wired in setUp via
        // `initialize`. Kept as a callable no-op to preserve test bodies.
    }

    function test_AddVestedTransmutation_FirstWeek() public {
        _wireNeutron();
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 100e18, Vesting.VestingPeriod({cliff_days: 1, linear_days: 30}));
        uint64 weekId = uint64(block.timestamp / 604_800);
        Vesting.VestingSchedule memory s = vesting.getSchedule(ALICE, weekId);
        assertEq(s.user, ALICE);
        assertEq(s.week_id, weekId);
        assertEq(s.mbrn_to_mint, 100e18);
        assertEq(s.amount_withdrawn, 0);
        assertEq(s.transmutation_count, 1);
        assertTrue(s.exists);
        assertEq(vesting.oldMbrnReceived(), 100e18);
        assertEq(vesting.totalOldMbrn(), 100e18);
        assertEq(vesting.mintedMbrn(), 0);
        uint64[] memory weeks_ = vesting.getScheduleWeeks(ALICE);
        assertEq(weeks_.length, 1);
        assertEq(weeks_[0], weekId);
    }

    function test_AddVestedTransmutation_TopUp_SameWeek() public {
        _wireNeutron();
        vm.startPrank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 100e18, Vesting.VestingPeriod({cliff_days: 1, linear_days: 30}));
        vesting.addVestedTransmutation(ALICE, 50e18, Vesting.VestingPeriod({cliff_days: 99, linear_days: 99}));
        vm.stopPrank();
        uint64 weekId = uint64(block.timestamp / 604_800);
        Vesting.VestingSchedule memory s = vesting.getSchedule(ALICE, weekId);
        assertEq(s.mbrn_to_mint, 150e18);
        assertEq(s.transmutation_count, 2);
        // Existing schedule's vesting_period must NOT be overwritten.
        assertEq(s.vesting_period.cliff_days, 1);
        assertEq(s.vesting_period.linear_days, 30);
        // schedule list should still have one entry.
        uint64[] memory weeks_ = vesting.getScheduleWeeks(ALICE);
        assertEq(weeks_.length, 1);
        assertEq(vesting.oldMbrnReceived(), 150e18);
        assertEq(vesting.totalOldMbrn(), 150e18);
    }

    function test_AddVestedTransmutation_NewWeek_AppendsKey() public {
        _wireNeutron();
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 100e18, Vesting.VestingPeriod({cliff_days: 1, linear_days: 30}));
        // Advance one week.
        vm.warp(block.timestamp + 7 days);
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 50e18, Vesting.VestingPeriod({cliff_days: 1, linear_days: 30}));
        uint64[] memory weeks_ = vesting.getScheduleWeeks(ALICE);
        assertEq(weeks_.length, 2);
    }

    function test_AddVestedTransmutation_ProxyUnset_Reverts() public {
        // Phase O Stream 3.A — fresh Vesting with neutron-proxy slot zero.
        Vesting v2 = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);
        vm.prank(OWNER);
        v2.initialize(address(gov), address(0), address(staking));
        vm.prank(NEUTRON);
        vm.expectRevert(Vesting.NeutronProxyNotSet.selector);
        v2.addVestedTransmutation(ALICE, 1e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    function test_AddVestedTransmutation_NotProxy_Reverts() public {
        _wireNeutron();
        vm.prank(BOB);
        vm.expectRevert(Vesting.NotNeutronProxy.selector);
        vesting.addVestedTransmutation(ALICE, 1e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    function test_AddVestedTransmutation_ZeroRecipient_Reverts() public {
        _wireNeutron();
        vm.prank(NEUTRON);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        vesting.addVestedTransmutation(address(0), 1e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    function test_AddVestedTransmutation_ZeroAmount_Reverts() public {
        _wireNeutron();
        vm.prank(NEUTRON);
        vm.expectRevert(Vesting.ZeroAmount.selector);
        vesting.addVestedTransmutation(ALICE, 0, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    // ---------------------------------------------------------------
    // withdrawVestedUnlocked
    // ---------------------------------------------------------------

    function test_WithdrawVestedUnlocked_HappyPath_SingleWeek() public {
        _wireNeutron();
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 100e18, Vesting.VestingPeriod({cliff_days: 1, linear_days: 10}));

        vm.warp(block.timestamp + 1 days + 5 days);
        vm.prank(ALICE);
        vesting.withdrawVestedUnlocked();

        // Half-vested → 50e18.
        assertEq(mbrn.balanceOf(ALICE), 50e18);
        assertEq(vesting.mintedMbrn(), 50e18);
        // totalOldMbrn = 100 - 50.
        assertEq(vesting.totalOldMbrn(), 50e18);
        assertEq(vesting.oldMbrnReceived(), 100e18);
    }

    function test_WithdrawVestedUnlocked_AcrossTwoWeeks() public {
        _wireNeutron();
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 100e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
        vm.warp(block.timestamp + 7 days);
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 200e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));

        // Advance long past both linear periods.
        vm.warp(block.timestamp + 30 days);
        vm.prank(ALICE);
        vesting.withdrawVestedUnlocked();
        assertEq(mbrn.balanceOf(ALICE), 300e18);
        assertEq(vesting.mintedMbrn(), 300e18);
        assertEq(vesting.totalOldMbrn(), 0);
    }

    function test_WithdrawVestedUnlocked_PartialAcrossWeeks_OneZero() public {
        _wireNeutron();
        // First schedule with 0/30 vesting period (no cliff).
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 100e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 30}));
        vm.warp(block.timestamp + 7 days);
        // Second schedule, fresh start — has not unlocked anything yet.
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 50e18, Vesting.VestingPeriod({cliff_days: 30, linear_days: 30}));

        // Advance time so first is partly unlocked, second is still in cliff.
        vm.warp(block.timestamp + 1 days);
        vm.prank(ALICE);
        vesting.withdrawVestedUnlocked();

        // First: 8d/30d * 100 = 26.66.. → mulDiv floor = 26666666666666666666.
        assertEq(mbrn.balanceOf(ALICE), uint256(26_666_666_666_666_666_666));
        // The second contributed 0; the loop's `unlocked != 0` branch must handle it.
    }

    function test_WithdrawVestedUnlocked_ProxyUnset_Reverts() public {
        // Phase O Stream 3.A — fresh Vesting with neutron-proxy slot zero.
        Vesting v2 = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);
        vm.prank(OWNER);
        v2.initialize(address(gov), address(0), address(staking));
        vm.prank(ALICE);
        vm.expectRevert(Vesting.NeutronProxyNotSet.selector);
        v2.withdrawVestedUnlocked();
    }

    function test_WithdrawVestedUnlocked_NoSchedules_Reverts() public {
        _wireNeutron();
        vm.prank(ALICE);
        vm.expectRevert(Vesting.NothingUnlocked.selector);
        vesting.withdrawVestedUnlocked();
    }

    function test_WithdrawVestedUnlocked_NothingClaimable_Reverts() public {
        _wireNeutron();
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 100e18, Vesting.VestingPeriod({cliff_days: 30, linear_days: 30}));
        // Still inside cliff.
        vm.prank(ALICE);
        vm.expectRevert(Vesting.NothingUnlocked.selector);
        vesting.withdrawVestedUnlocked();
    }

    // ---------------------------------------------------------------
    // unlockedTransmutationFor view
    // ---------------------------------------------------------------

    function test_UnlockedTransmutationFor_AggregatesAcrossWeeks() public {
        _wireNeutron();
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 100e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
        vm.warp(block.timestamp + 7 days);
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 50e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
        vm.warp(block.timestamp + 30 days);
        assertEq(vesting.unlockedTransmutationFor(ALICE, block.timestamp), 150e18);
    }

    // ---------------------------------------------------------------
    // Forwarders — staking + governance
    // ---------------------------------------------------------------

    function test_ClaimFeesForContract_HappyPath() public {
        vesting.claimFeesForContract();
        assertEq(staking.lastRecipient(), address(vesting));
        assertEq(staking.claimCount(), 1);
    }

    function test_ClaimFeesForContract_StakingUnset_Reverts() public {
        // Phase O Stream 3.A — stand up a fresh Vesting with the staking
        // slot left zero in `initialize`.
        Vesting v2 = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);
        vm.prank(OWNER);
        v2.initialize(address(gov), NEUTRON, address(0));
        vm.expectRevert(Vesting.StakingNotSet.selector);
        v2.claimFeesForContract();
    }

    function test_ClaimFeesForRecipient_HappyPath() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(ALICE);
        vesting.claimFeesForRecipient();
        assertEq(staking.lastRecipient(), ALICE);
    }

    function test_ClaimFeesForRecipient_NotRecipient_Reverts() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Vesting.RecipientNotFound.selector, BOB));
        vesting.claimFeesForRecipient();
    }

    function test_ClaimFeesForRecipient_StakingUnset_Reverts() public {
        // Phase O Stream 3.A — fresh Vesting with staking slot zero.
        Vesting v2 = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);
        vm.prank(OWNER);
        v2.initialize(address(gov), NEUTRON, address(0));
        vm.prank(OWNER);
        v2.addRecipient(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(Vesting.StakingNotSet.selector);
        v2.claimFeesForRecipient();
    }

    function test_SubmitProposal_HappyPath() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(ALICE);
        vesting.submitProposal("title", "description");
        assertEq(gov.lastProposer(), ALICE);
        assertEq(gov.lastTitle(), "title");
        assertEq(gov.lastDescription(), "description");
    }

    function test_SubmitProposal_NotRecipient_Reverts() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Vesting.RecipientNotFound.selector, BOB));
        vesting.submitProposal("t", "d");
    }

    function test_SubmitProposal_GovUnset_Reverts() public {
        // Phase O Stream 3.A — fresh Vesting with governance slot zero.
        Vesting v2 = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);
        vm.prank(OWNER);
        v2.initialize(address(0), NEUTRON, address(staking));
        vm.prank(OWNER);
        v2.addRecipient(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(Vesting.GovernanceForwarderNotSet.selector);
        v2.submitProposal("t", "d");
    }

    function test_CastVote_HappyPath() public {
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(ALICE);
        vesting.castVote(42);
        assertEq(gov.lastVoter(), ALICE);
        assertEq(gov.lastProposalId(), 42);
    }

    function test_CastVote_NotRecipient_Reverts() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Vesting.RecipientNotFound.selector, BOB));
        vesting.castVote(1);
    }

    function test_CastVote_GovUnset_Reverts() public {
        // Phase O Stream 3.A — fresh Vesting with governance slot zero.
        Vesting v2 = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);
        vm.prank(OWNER);
        v2.initialize(address(0), NEUTRON, address(staking));
        vm.prank(OWNER);
        v2.addRecipient(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(Vesting.GovernanceForwarderNotSet.selector);
        v2.castVote(1);
    }

    // ---------------------------------------------------------------
    // Admin: initialize (Phase O Stream 3.A)
    // ---------------------------------------------------------------

    function test_Initialize_OnlyOwner() public {
        Vesting v2 = new Vesting(OWNER, GOV, IERC20(address(mbrn)), CAP);
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        v2.initialize(address(gov), NEUTRON, address(staking));
        vm.prank(OWNER);
        v2.initialize(address(gov), NEUTRON, address(staking));
        assertEq(v2.neutronProxy(), NEUTRON);
        assertEq(address(v2.stakingContract()), address(staking));
        assertEq(address(v2.governanceContract()), address(gov));
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        vesting.initialize(address(gov), NEUTRON, address(staking));
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        vesting.renounceOwnership();
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        vesting.addRecipient(ALICE);
    }

    // ---------------------------------------------------------------
    // Timelocked config changes
    // ---------------------------------------------------------------

    function test_ApplyConfig_TotalAllocationCap_HappyPath() public {
        bytes32 fid = bytes32("vesting.total_allocation_cap");
        bytes memory newVal = abi.encode(uint256(2_000_000e18));
        vm.prank(OWNER);
        vesting.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vesting.executeConfigChange(fid);
        assertEq(vesting.total_allocation_cap(), 2_000_000e18);
    }

    function test_ApplyConfig_TotalAllocationCap_RejectsBelowAllocated() public {
        // Allocate something then try to lower the cap below it.
        vm.prank(OWNER);
        vesting.addRecipient(ALICE);
        vm.prank(OWNER);
        vesting.addAllocation(ALICE, 1_000e18, true, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));

        bytes32 fid = bytes32("vesting.total_allocation_cap");
        bytes memory newVal = abi.encode(uint256(500e18));
        vm.prank(OWNER);
        vesting.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert(abi.encodeWithSelector(Vesting.AllocationCapExceeded.selector, uint256(1_000e18), uint256(500e18)));
        vesting.executeConfigChange(fid);
    }

    function test_ApplyConfig_UnknownField_Reverts() public {
        bytes32 fid = bytes32("vesting.bogus");
        bytes memory newVal = abi.encode(uint256(1));
        vm.prank(OWNER);
        vesting.requestConfigChange(fid, newVal);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert(abi.encodeWithSelector(Vesting.UnknownConfigField.selector, fid));
        vesting.executeConfigChange(fid);
    }

    // ---------------------------------------------------------------
    // verifyTransmutationBalance modifier — synthetic break path
    // ---------------------------------------------------------------

    function test_VerifyTransmutationBalance_ProtectsPaths() public {
        // Honest path: invariant holds throughout. Cover the modifier's true branch.
        _wireNeutron();
        vm.prank(NEUTRON);
        vesting.addVestedTransmutation(ALICE, 1e18, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
        // Wait until fully unlocked.
        vm.warp(block.timestamp + 30 days);
        vm.prank(ALICE);
        vesting.withdrawVestedUnlocked();
        // Final state: oldMbrnReceived == mintedMbrn, totalOldMbrn == 0.
        assertEq(vesting.oldMbrnReceived(), 1e18);
        assertEq(vesting.mintedMbrn(), 1e18);
        assertEq(vesting.totalOldMbrn(), 0);
    }

    function test_VerifyTransmutationBalance_RevertsOnReceivedLessThanMinted() public {
        // Force-break invariant via vm.store: mintedMbrn > oldMbrnReceived.
        // Slot layout: see _readVestingSlots() comment.
        _wireNeutron();
        // Slot for `mintedMbrn` — corrupt it to a huge value.
        bytes32 mintedSlot = bytes32(uint256(_mintedMbrnSlot()));
        vm.store(address(vesting), mintedSlot, bytes32(uint256(1e30)));
        vm.prank(NEUTRON);
        vm.expectRevert();
        vesting.addVestedTransmutation(ALICE, 1, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    function test_VerifyTransmutationBalance_RevertsOnDeltaMismatch() public {
        _wireNeutron();
        // Corrupt `totalOldMbrn` to a value that doesn't match
        // `oldMbrnReceived - mintedMbrn`.
        bytes32 totalSlot = bytes32(uint256(_totalOldMbrnSlot()));
        vm.store(address(vesting), totalSlot, bytes32(uint256(99)));
        vm.prank(NEUTRON);
        vm.expectRevert();
        vesting.addVestedTransmutation(ALICE, 1, Vesting.VestingPeriod({cliff_days: 0, linear_days: 1}));
    }

    /// @dev Returns the storage slot index of `mintedMbrn`. Hard-coded based
    ///      on Vesting.sol declaration order:
    ///      slot 0:  owner (MembraneAccessControl)
    ///      slot 1:  governance
    ///      slot 2:  pendingOwner
    ///      slot 3:  pendingChanges (mapping)
    ///      slot 4:  total_allocation_cap
    ///      slot 5:  neutronProxy
    ///      slot 6:  stakingContract
    ///      slot 7:  governanceContract
    ///      slot 8:  recipients (dynamic array length)
    ///      slot 9:  isRecipient (mapping)
    ///      slot 10: _allocations (mapping)
    ///      slot 11: totalAllocated
    ///      slot 12: _schedules (mapping)
    ///      slot 13: _scheduleWeeks (mapping)
    ///      slot 14: oldMbrnReceived
    ///      slot 15: mintedMbrn
    ///      slot 16: totalOldMbrn
    function _mintedMbrnSlot() internal pure returns (uint256) {
        return 15;
    }

    function _totalOldMbrnSlot() internal pure returns (uint256) {
        return 16;
    }
}
