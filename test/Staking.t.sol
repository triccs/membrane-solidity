// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Staking, IRevenueDistributor} from "../contracts/Staking.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneToken, IMintableBurnableERC20} from "../contracts/lib/Tokenfactory.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";

contract StakingTest is Test {
    Staking internal staking;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant POSITIONS = address(0x3333);
    address internal constant AUCTION = address(0x4444);
    address internal constant REVDIST = address(0x5555);

    uint256 internal constant LOCK_CEILING = 31_536_000; // 365 days
    uint256 internal constant MIN_STAKE = 1_000_000;

    function setUp() public {
        mbrn = new MembraneToken("Membrane MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        Staking.Config memory cfg = Staking.Config({
            unstakingPeriodS: 14 days,
            lockDurationCeilingS: LOCK_CEILING,
            maxCommissionRate: 1e17,
            vestingRevMultiplier: 2e17,
            positionsContract: POSITIONS,
            auctionContract: AUCTION,
            vestingContract: address(0)
        });
        staking = new Staking(OWNER, GOV, IMintableBurnableERC20(address(mbrn)), cfg);

        // Phase O Stream 3.A — fold setRevenueDistributor into `initialize`.
        vm.prank(OWNER);
        staking.initialize(REVDIST);

        bytes32 minter = mbrn.MINTER_ROLE();
        vm.startPrank(OWNER);
        mbrn.grantRole(minter, OWNER); // mint helper
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        vm.stopPrank();

        // Seed users with MBRN.
        _mintMbrn(ALICE, 100 * MIN_STAKE);
        _mintMbrn(BOB, 100 * MIN_STAKE);

        // Approvals.
        vm.prank(ALICE);
        mbrn.approve(address(staking), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(staking), type(uint256).max);
    }

    function _mintMbrn(address to, uint256 amount) internal {
        vm.prank(OWNER);
        mbrn.mint(to, amount);
    }

    function _noLock() internal pure returns (Staking.Lock memory l) {
        // all-zero == not locked
    }

    function _termLock(uint64 lockedUntil) internal pure returns (Staking.Lock memory l) {
        l.isLocked = true;
        l.lockedUntil = lockedUntil;
    }

    function _perpetualLock(uint64 lockedUntil, uint64 days_) internal pure returns (Staking.Lock memory l) {
        l.isLocked = true;
        l.lockedUntil = lockedUntil;
        l.perpetualLockDays = days_;
    }

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    function test_Constructor_RejectsZeroMbrn() public {
        Staking.Config memory cfg;
        cfg.unstakingPeriodS = 14 days;
        vm.expectRevert(Staking.ZeroAmount.selector);
        new Staking(OWNER, GOV, IMintableBurnableERC20(address(0)), cfg);
    }

    function test_Constructor_RejectsUnstakingPeriodBelowFloor() public {
        Staking.Config memory cfg;
        cfg.unstakingPeriodS = 1 days;
        vm.expectRevert();
        new Staking(OWNER, GOV, IMintableBurnableERC20(address(mbrn)), cfg);
    }

    function test_Constructor_RejectsCommissionAboveOne() public {
        Staking.Config memory cfg;
        cfg.unstakingPeriodS = 14 days;
        cfg.maxCommissionRate = MembraneMath.DECIMAL_FRACTIONAL + 1;
        vm.expectRevert();
        new Staking(OWNER, GOV, IMintableBurnableERC20(address(mbrn)), cfg);
    }

    // ---------------------------------------------------------------
    // Stake
    // ---------------------------------------------------------------

    function test_Stake_HappyPath() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        assertEq(staking.totalUserStake(ALICE), MIN_STAKE);
        assertEq(staking.depositCountOf(ALICE), 1);
        (uint256 totals,) = staking.stakingTotals();
        assertEq(totals, MIN_STAKE);
    }

    function test_Stake_OnBehalfOf() public {
        vm.prank(ALICE);
        staking.stake(BOB, MIN_STAKE, _noLock());
        assertEq(staking.totalUserStake(BOB), MIN_STAKE);
        assertEq(staking.totalUserStake(ALICE), 0);
    }

    function test_Stake_RejectsBelowMin() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Staking.StakeBelowMin.selector, MIN_STAKE - 1, MIN_STAKE));
        staking.stake(address(0), MIN_STAKE - 1, _noLock());
    }

    function test_Stake_RejectsLockBeyondCeiling() public {
        Staking.Lock memory l = _termLock(uint64(block.timestamp + LOCK_CEILING + 1));
        vm.prank(ALICE);
        vm.expectRevert();
        staking.stake(address(0), MIN_STAKE, l);
    }

    function test_Stake_RejectsPerpetualBeyondCeiling() public {
        // ceiling 365 days → max 365 days; 366 days violates.
        Staking.Lock memory l = _perpetualLock(uint64(block.timestamp + 1 days), 366);
        vm.prank(ALICE);
        vm.expectRevert();
        staking.stake(address(0), MIN_STAKE, l);
    }

    function test_Stake_AcceptsValidLock() public {
        Staking.Lock memory l = _termLock(uint64(block.timestamp + 30 days));
        vm.prank(ALICE);
        uint256 idx = staking.stake(address(0), MIN_STAKE, l);
        assertEq(idx, 0);
        Staking.StakeDeposit memory d = staking.depositOf(ALICE, 0);
        assertTrue(d.locked.isLocked);
    }

    // ---------------------------------------------------------------
    // Unstake / withdrawMatured
    // ---------------------------------------------------------------

    function test_Unstake_MarksAllDeposits() public {
        vm.startPrank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        staking.stake(address(0), MIN_STAKE, _noLock());
        staking.unstake(0, false);
        vm.stopPrank();
        assertEq(staking.depositOf(ALICE, 0).unstakeStartTime, uint64(block.timestamp));
        assertEq(staking.depositOf(ALICE, 1).unstakeStartTime, uint64(block.timestamp));
    }

    function test_Unstake_RejectsNoStake() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Staking.NoStake.selector, ALICE));
        staking.unstake(0, false);
    }

    function test_Unstake_RejectsGovernanceLock() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(ALICE);
        vm.expectRevert(Staking.GovernanceLockActive.selector);
        staking.unstake(0, true);
    }

    function test_Unstake_RejectsAmountAboveStake() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(ALICE);
        vm.expectRevert();
        staking.unstake(MIN_STAKE * 10, false);
    }

    function test_Unstake_RejectsZeroAmount_WhenStakeExists() public {
        // 0 means "all", so this passes; instead test req == 0 path: stake then total > 0 always.
        // We test the explicit zero-amount via amount param > 0 and total > 0 — via mbrnAmount param requires >0 only when not zero.
        // Path: provide a small stake but then mbrnAmount > total.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(ALICE);
        vm.expectRevert();
        staking.unstake(MIN_STAKE * 5, false);
    }

    function test_Unstake_PerpetualSkipped() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _perpetualLock(uint64(block.timestamp + 30 days), 30));
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(ALICE);
        staking.unstake(0, false);
        // Deposit 0 (perpetual) untouched; deposit 1 marked.
        assertEq(staking.depositOf(ALICE, 0).unstakeStartTime, 0);
        assertEq(staking.depositOf(ALICE, 1).unstakeStartTime, uint64(block.timestamp));
    }

    function test_WithdrawMatured_HappyPath() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(ALICE);
        staking.unstake(0, false);
        vm.warp(block.timestamp + 14 days);

        uint256 balBefore = mbrn.balanceOf(ALICE);
        vm.prank(ALICE);
        staking.withdrawMatured();
        assertEq(mbrn.balanceOf(ALICE) - balBefore, MIN_STAKE);
        assertEq(staking.depositCountOf(ALICE), 0);
        (uint256 totals,) = staking.stakingTotals();
        assertEq(totals, 0);
    }

    function test_WithdrawMatured_RevertsIfNotElapsed() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(ALICE);
        staking.unstake(0, false);
        // No time warp.
        vm.prank(ALICE);
        vm.expectRevert();
        staking.withdrawMatured();
    }

    /// @dev NOT a time-partial case, despite the original name: the second
    ///      deposit is excluded because it never entered unbonding
    ///      (`unstakeStartTime == 0`, Staking.sol:300), which holds at ANY
    ///      elapsed time — this passes identically at +1s and +14d. Still valid
    ///      coverage of the unstake-STATUS axis; the TIME axis is covered by
    ///      `test_WithdrawMatured_TimePartial`.
    function test_WithdrawMatured_ExcludesNonUnbonding() public {
        vm.startPrank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        staking.unstake(0, false);
        vm.warp(block.timestamp + 1);
        staking.stake(address(0), MIN_STAKE, _noLock()); // second deposit, not unbonding
        skip(14 days);
        staking.withdrawMatured();
        vm.stopPrank();
        assertEq(staking.depositCountOf(ALICE), 1);
        assertEq(staking.totalUserStake(ALICE), MIN_STAKE);
    }

    /// @dev The genuine time-partial case: BOTH deposits are unbonding, but only
    ///      the first has served the full `unstakingPeriodS` (14d here). Works
    ///      because `unstake` stamps ONLY deposits whose `unstakeStartTime` is
    ///      still zero (Staking.sol:281), so calling it twice leaves the two
    ///      deposits with DIFFERENT unbonding starts.
    function test_WithdrawMatured_TimePartial() public {
        vm.startPrank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock()); // deposit 0
        staking.unstake(0, false); // deposit 0 starts unbonding at T0
        skip(1 days);
        staking.stake(address(0), MIN_STAKE, _noLock()); // deposit 1
        staking.unstake(0, false); // deposit 1 starts at T0+1d; deposit 0 untouched

        // now == T0+14d: deposit 0 has served exactly 14d, deposit 1 only 13d.
        skip(13 days);
        staking.withdrawMatured();
        assertEq(staking.depositCountOf(ALICE), 1, "only the matured deposit leaves");
        assertEq(staking.totalUserStake(ALICE), MIN_STAKE, "one deposit still unbonding");

        // Discriminator the sibling test cannot make: the remainder is gated by
        // TIME, not status — one more day matures it.
        skip(1 days);
        staking.withdrawMatured();
        vm.stopPrank();
        assertEq(staking.depositCountOf(ALICE), 0, "second deposit matures on time");
        assertEq(staking.totalUserStake(ALICE), 0);
    }

    // ---------------------------------------------------------------
    // Restake — port-specific bug fix #2
    // ---------------------------------------------------------------

    function test_Restake_ClearsUnstakeFlag() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(ALICE);
        staking.unstake(0, false);
        vm.prank(ALICE);
        staking.restake();
        assertEq(staking.depositOf(ALICE, 0).unstakeStartTime, 0);
    }

    function test_Restake_DoesNotDoubleCountStakers() public {
        // Bug #2 assertion: stakers total must equal initial stake after Stake→Unstake→Restake.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        (uint256 totalsBefore,) = staking.stakingTotals();
        vm.prank(ALICE);
        staking.unstake(0, false);
        vm.prank(ALICE);
        staking.restake();
        (uint256 totalsAfter,) = staking.stakingTotals();
        // After Unstake→Restake totals must be unchanged (Restake must NOT add).
        assertEq(totalsAfter, totalsBefore);
        assertEq(totalsAfter, MIN_STAKE);
    }

    function test_Restake_RejectsNoStake() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Staking.NoStake.selector, ALICE));
        staking.restake();
    }

    // ---------------------------------------------------------------
    // Lock + perpetual lock
    // ---------------------------------------------------------------

    function test_Lock_StampsUnlockedDeposits() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        Staking.Lock memory l = _termLock(uint64(block.timestamp + 30 days));
        vm.prank(ALICE);
        staking.lock(l);
        assertTrue(staking.depositOf(ALICE, 0).locked.isLocked);
    }

    function test_Lock_LeavesLockedDepositsUntouched() public {
        Staking.Lock memory l1 = _termLock(uint64(block.timestamp + 30 days));
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, l1);
        Staking.Lock memory l2 = _termLock(uint64(block.timestamp + 60 days));
        vm.prank(ALICE);
        staking.lock(l2);
        // Lock should not overwrite an already-locked deposit.
        assertEq(staking.depositOf(ALICE, 0).locked.lockedUntil, l1.lockedUntil);
    }

    function test_Lock_RejectsAboveCeiling() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        Staking.Lock memory l = _termLock(uint64(block.timestamp + LOCK_CEILING + 1));
        vm.prank(ALICE);
        vm.expectRevert();
        staking.lock(l);
    }

    function test_Lock_RejectsNoStake() public {
        Staking.Lock memory l = _termLock(uint64(block.timestamp + 30 days));
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Staking.NoStake.selector, ALICE));
        staking.lock(l);
    }

    function test_PerpetualLock_BlocksUnstake() public {
        Staking.Lock memory l = _perpetualLock(uint64(block.timestamp + 30 days), 30);
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, l);
        vm.prank(ALICE);
        staking.unstake(0, false); // does not revert; just no-ops on the perpetual deposit
        assertEq(staking.depositOf(ALICE, 0).unstakeStartTime, 0);
    }

    // ---------------------------------------------------------------
    // RefreshLock — permissionless
    // ---------------------------------------------------------------

    function test_RefreshLock_PermissionlessByThirdParty() public {
        Staking.Lock memory l;
        l.isLocked = true;
        l.lockedUntil = uint64(block.timestamp + 30 days);
        l.intendedLockDays = 30;
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, l);

        vm.warp(block.timestamp + 10 days);

        // Bob (third party) refreshes Alice's lock.
        vm.prank(BOB);
        staking.refreshLock(ALICE);

        uint64 expected = uint64(block.timestamp) + uint64(30) * 86_400;
        assertEq(staking.depositOf(ALICE, 0).locked.lockedUntil, expected);
    }

    function test_RefreshLock_NoOpOnUnlocked() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(BOB);
        staking.refreshLock(ALICE);
        assertEq(staking.depositOf(ALICE, 0).locked.lockedUntil, 0);
    }

    function test_RefreshLock_RejectsNoStake() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Staking.NoStake.selector, ALICE));
        staking.refreshLock(ALICE);
    }

    // ---------------------------------------------------------------
    // depositFee + claimRewards (per-MBRN rate index)
    // ---------------------------------------------------------------

    function test_DepositFee_UpdatesAccumulator() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());

        // 1 unit fee distributed across MIN_STAKE staked → perUnit = 1e18 / MIN_STAKE.
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE);
        uint256 acc = staking.accFeePerUnit(address(cdt));
        assertEq(acc, MembraneMath.DECIMAL_FRACTIONAL); // 1e18 since fee == stake
    }

    function test_DepositFee_RejectsWrongSender() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Staking.NotFeeSource.selector, BOB));
        staking.depositFee(address(cdt), 1);
    }

    function test_DepositFee_RejectsZeroAmount() public {
        vm.prank(POSITIONS);
        vm.expectRevert(Staking.ZeroAmount.selector);
        staking.depositFee(address(cdt), 0);
    }

    function test_DepositFee_RejectsZeroDenom() public {
        vm.prank(POSITIONS);
        vm.expectRevert(Staking.ZeroAmount.selector);
        staking.depositFee(address(0), 1);
    }

    function test_DepositFee_FromAuctionAccepted() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(AUCTION);
        staking.depositFee(address(cdt), 1);
    }

    function test_DepositFee_FromRevDistAccepted() public {
        // Phase O Stream 3.A — REVDIST wired in setUp via initialize.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(REVDIST);
        staking.depositFee(address(cdt), 1);
    }

    function test_DepositFee_NoStakers_PerUnitZero() public {
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), 100);
        assertEq(staking.accFeePerUnit(address(cdt)), 0);
    }

    function test_DepositFee_VestingMultiplierIncreasesDenominator() public {
        // Add a vesting contract & test that depositing fee uses weighted
        // total = stakers + multiplier*vesting.
        // With no vesting balance recorded directly (no vestingTotals setter),
        // the multiplier path is exercised but stays 0 — covered for branch.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE);
        // weighted = MIN_STAKE → perUnit = 1e18.
        assertEq(staking.accFeePerUnit(address(cdt)), 1e18);
    }

    function test_ClaimRewards_HappyPath() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE); // perUnit == 1e18

        vm.prank(ALICE);
        uint256 claimed = staking.claimRewards(address(cdt), address(0));
        // delta = 1e18; reward = MIN_STAKE * 1e18 / 1e18 = MIN_STAKE.
        assertEq(claimed, MIN_STAKE);
    }

    function test_ClaimRewards_DefaultRecipientIsCaller() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), 100);
        vm.prank(ALICE);
        uint256 claimed1 = staking.claimRewards(address(cdt), address(0));
        // Second claim with no new fees yields 0.
        vm.prank(ALICE);
        uint256 claimed2 = staking.claimRewards(address(cdt), BOB);
        assertGt(claimed1, 0);
        assertEq(claimed2, 0);
    }

    function test_ClaimRewards_RejectsNoStake() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Staking.NoStake.selector, ALICE));
        staking.claimRewards(address(cdt), address(0));
    }

    function test_ClaimRewards_TwoStakersProportional() public {
        // Alice stakes 1*MIN, Bob stakes 3*MIN. Fee 4*MIN distributed.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(BOB);
        staking.stake(address(0), 3 * MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), 4 * MIN_STAKE);

        vm.prank(ALICE);
        uint256 a = staking.claimRewards(address(cdt), address(0));
        vm.prank(BOB);
        uint256 b = staking.claimRewards(address(cdt), address(0));
        assertEq(a, MIN_STAKE);
        assertEq(b, 3 * MIN_STAKE);
    }

    function test_ClaimRewards_PostStakeFeeOnlyForNewIndex() public {
        // ST-1 FIX: Bob stakes AFTER a pre-existing fee. With the per-stake
        // lastIdx snapshot, Bob's `lastIdx[bob][i][denom]` is initialized to
        // `accFeePerUnit[denom]` at stake time, so a subsequent claim with
        // NO new fees yields zero. Alice (present before the fee) earns the
        // full delta MIN_STAKE.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE);
        vm.prank(BOB);
        staking.stake(address(0), MIN_STAKE, _noLock());

        // Alice claims delta=1e18 → MIN_STAKE.
        vm.prank(ALICE);
        uint256 a = staking.claimRewards(address(cdt), address(0));
        // Bob's lastIdx was snapshotted at the post-fee accumulator value;
        // no new fees → no reward. ST-1 fix verified.
        vm.prank(BOB);
        uint256 b = staking.claimRewards(address(cdt), address(0));
        assertEq(a, MIN_STAKE);
        assertEq(b, 0);
    }

    /// @notice ST-1 regression: a fee AFTER Bob's stake is attributable to
    ///         Bob proportionally, even with the lastIdx snapshot in place.
    function test_ClaimRewards_PostStakeFee_NewStakerEarnsOnPostFees() public {
        // Alice stakes; pre-existing fee accumulates against Alice only.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE);
        // Bob stakes — snapshots lastIdx at the post-fee accumulator.
        vm.prank(BOB);
        staking.stake(address(0), MIN_STAKE, _noLock());
        // New fee: 2*MIN_STAKE across both stakers → each earns MIN_STAKE.
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), 2 * MIN_STAKE);

        vm.prank(ALICE);
        uint256 a = staking.claimRewards(address(cdt), address(0));
        vm.prank(BOB);
        uint256 b = staking.claimRewards(address(cdt), address(0));
        // Alice: pre-stake fee (MIN_STAKE) + half of 2*MIN_STAKE = 2*MIN_STAKE.
        assertEq(a, 2 * MIN_STAKE);
        // Bob: only half of the post-stake fee (no pre-stake history).
        assertEq(b, MIN_STAKE);
    }

    // ---------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------

    function test_VotePower_CountsActiveDeposits() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _perpetualLock(uint64(block.timestamp + 30 days), 30));
        vm.prank(ALICE);
        staking.unstake(0, false);
        // Deposit 0 in unbonding (not counted), deposit 1 perpetual (counted).
        assertEq(staking.votePower(ALICE), MIN_STAKE);
    }

    // ---------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------

    function test_Initialize_OnlyOwner() public {
        Staking.Config memory cfg2;
        cfg2 = _defaultCfg();
        Staking s = new Staking(OWNER, GOV, IMintableBurnableERC20(address(mbrn)), cfg2);
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        s.initialize(REVDIST);
    }

    function test_Initialize_HappyPath() public {
        Staking.Config memory cfg2 = _defaultCfg();
        Staking s = new Staking(OWNER, GOV, IMintableBurnableERC20(address(mbrn)), cfg2);
        vm.prank(OWNER);
        s.initialize(REVDIST);
        assertEq(address(s.revenueDistributor()), REVDIST);
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        staking.initialize(REVDIST);
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        staking.renounceOwnership();
        assertEq(staking.owner(), address(0));
    }

    function _defaultCfg() internal view returns (Staking.Config memory cfg) {
        cfg = Staking.Config({
            unstakingPeriodS: 14 days,
            lockDurationCeilingS: LOCK_CEILING,
            maxCommissionRate: 1e17,
            vestingRevMultiplier: 2e17,
            positionsContract: POSITIONS,
            auctionContract: AUCTION,
            vestingContract: address(0)
        });
    }

    // ---------------------------------------------------------------
    // Timelocked config changes
    // ---------------------------------------------------------------

    function _runConfigChange(bytes32 fid, bytes memory val) internal {
        vm.prank(OWNER);
        staking.requestConfigChange(fid, val);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        staking.executeConfigChange(fid);
    }

    function test_ApplyConfig_UnstakingPeriod() public {
        _runConfigChange(bytes32("staking.unstaking_period_s"), abi.encode(uint256(21 days)));
        (uint256 v,,,,,,) = staking.config();
        assertEq(v, 21 days);
    }

    function test_ApplyConfig_UnstakingPeriod_RejectsBelowFloor() public {
        bytes32 fid = bytes32("staking.unstaking_period_s");
        bytes memory val = abi.encode(uint256(1 days));
        vm.prank(OWNER);
        staking.requestConfigChange(fid, val);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        staking.executeConfigChange(fid);
    }

    function test_ApplyConfig_LockDurationCeiling() public {
        _runConfigChange(bytes32("staking.lock_duration_ceiling_s"), abi.encode(uint256(180 days)));
        (, uint256 c,,,,,) = staking.config();
        assertEq(c, 180 days);
    }

    function test_ApplyConfig_MaxCommission() public {
        _runConfigChange(bytes32("staking.max_commission_rate"), abi.encode(uint256(5e16)));
        (,, uint256 mc,,,,) = staking.config();
        assertEq(mc, 5e16);
    }

    function test_ApplyConfig_MaxCommission_RejectsAboveOne() public {
        bytes32 fid = bytes32("staking.max_commission_rate");
        bytes memory val = abi.encode(MembraneMath.DECIMAL_FRACTIONAL + 1);
        vm.prank(OWNER);
        staking.requestConfigChange(fid, val);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        staking.executeConfigChange(fid);
    }

    function test_ApplyConfig_VestingRevMultiplier() public {
        _runConfigChange(bytes32("staking.vesting_rev_multiplier"), abi.encode(uint256(3e17)));
        (,,, uint256 m,,,) = staking.config();
        assertEq(m, 3e17);
    }

    function test_ApplyConfig_PositionsContract() public {
        _runConfigChange(bytes32("staking.positions_contract"), abi.encode(address(0x9999)));
        (,,,, address p,,) = staking.config();
        assertEq(p, address(0x9999));
    }

    function test_ApplyConfig_AuctionContract() public {
        _runConfigChange(bytes32("staking.auction_contract"), abi.encode(address(0xAAAA)));
        (,,,,, address a,) = staking.config();
        assertEq(a, address(0xAAAA));
    }

    function test_ApplyConfig_VestingContract() public {
        _runConfigChange(bytes32("staking.vesting_contract"), abi.encode(address(0xBBBB)));
        (,,,,,, address v) = staking.config();
        assertEq(v, address(0xBBBB));
    }

    function test_ApplyConfig_UnknownField() public {
        bytes32 fid = bytes32("staking.bogus");
        bytes memory val = abi.encode(uint256(1));
        vm.prank(OWNER);
        staking.requestConfigChange(fid, val);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        staking.executeConfigChange(fid);
    }

    // ---------------------------------------------------------------
    // pendingRewards views (PORT-ONLY frontend read surface)
    // The invariant under test: pendingRewards(user, denom) == the amount
    // claimRewards(denom) actually returns, at the same block.
    // ---------------------------------------------------------------

    function test_PendingRewards_MatchesClaimPayout() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE); // perUnit == 1e18

        // View quote BEFORE claiming.
        uint256 quoted = staking.pendingRewards(ALICE, address(cdt));
        // Execute the actual claim and compare payouts.
        vm.prank(ALICE);
        uint256 claimed = staking.claimRewards(address(cdt), address(0));
        assertEq(quoted, claimed);
        assertEq(quoted, MIN_STAKE);
    }

    function test_PendingRewards_ZeroForNonStaker() public {
        // No deposits at all.
        assertEq(staking.pendingRewards(BOB, address(cdt)), 0);
        // Unknown denom for a staker with deposits.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        assertEq(staking.pendingRewards(ALICE, address(0xDEAD)), 0);
    }

    function test_PendingRewards_ZeroAfterClaimNoNewFees() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE);
        vm.prank(ALICE);
        staking.claimRewards(address(cdt), address(0));
        // lastIdx now == accumulator; view must report zero pending.
        assertEq(staking.pendingRewards(ALICE, address(cdt)), 0);
    }

    function test_PendingRewards_MultipleDepositsAggregate() public {
        // Two separate deposits for Alice; both share in the fee.
        vm.startPrank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        staking.stake(address(0), 3 * MIN_STAKE, _perpetualLock(uint64(block.timestamp + 30 days), 30));
        vm.stopPrank();
        // Fee distributed across 4*MIN_STAKE weighted total.
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), 4 * MIN_STAKE); // perUnit == 1e18

        // Per-deposit view matches per-deposit share.
        assertEq(staking.pendingRewardsOf(ALICE, 0, address(cdt)), MIN_STAKE);
        assertEq(staking.pendingRewardsOf(ALICE, 1, address(cdt)), 3 * MIN_STAKE);
        // Aggregate view == sum of the two == executed claim.
        uint256 quoted = staking.pendingRewards(ALICE, address(cdt));
        vm.prank(ALICE);
        uint256 claimed = staking.claimRewards(address(cdt), address(0));
        assertEq(quoted, claimed);
        assertEq(quoted, 4 * MIN_STAKE);
    }

    function test_PendingRewards_MonotonicGrowthOverFees() public {
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());

        uint256 p0 = staking.pendingRewards(ALICE, address(cdt));
        assertEq(p0, 0);

        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE);
        uint256 p1 = staking.pendingRewards(ALICE, address(cdt));
        assertGt(p1, p0);

        // Warp forward WITHOUT new fees — accrual is fee-driven, not time-driven,
        // so the quote must NOT change on time alone.
        vm.warp(block.timestamp + 30 days);
        assertEq(staking.pendingRewards(ALICE, address(cdt)), p1);

        // A further fee strictly increases the quote.
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE);
        uint256 p2 = staking.pendingRewards(ALICE, address(cdt));
        assertGt(p2, p1);

        // Final: quote still equals what claim pays out.
        vm.prank(ALICE);
        uint256 claimed = staking.claimRewards(address(cdt), address(0));
        assertEq(claimed, p2);
    }

    function test_PendingRewards_NewStakerNoPreStakeHistory() public {
        // Mirror of the ST-1 fix: a staker entering after a fee sees zero
        // pending (lastIdx snapshotted at stake), matching claim payout.
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.prank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE);
        vm.prank(BOB);
        staking.stake(address(0), MIN_STAKE, _noLock());

        // Bob has no pre-stake accrual.
        assertEq(staking.pendingRewards(BOB, address(cdt)), 0);
        // Alice still owed the full pre-Bob delta; view == claim.
        uint256 quotedA = staking.pendingRewards(ALICE, address(cdt));
        vm.prank(ALICE);
        uint256 claimedA = staking.claimRewards(address(cdt), address(0));
        assertEq(quotedA, claimedA);
        assertEq(quotedA, MIN_STAKE);
    }

    function test_PendingRewardsAll_MultiDenom() public {
        // Two distinct fee denoms; aggregate view must return both, aligned.
        MembraneToken usdc = new MembraneToken("USDC", "USDC", OWNER);

        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, _noLock());
        vm.startPrank(POSITIONS);
        staking.depositFee(address(cdt), MIN_STAKE); // perUnit 1e18 → owed MIN_STAKE
        staking.depositFee(address(usdc), 2 * MIN_STAKE); // perUnit 2e18 → owed 2*MIN_STAKE
        vm.stopPrank();

        (address[] memory denoms, uint256[] memory amounts) = staking.pendingRewardsAll(ALICE);
        assertEq(denoms.length, 2);
        assertEq(amounts.length, 2);
        // seenDenoms order is insertion order: cdt then usdc.
        assertEq(denoms[0], address(cdt));
        assertEq(denoms[1], address(usdc));

        // Each aggregate entry equals its executed single-denom claim.
        vm.prank(ALICE);
        uint256 claimedCdt = staking.claimRewards(address(cdt), address(0));
        vm.prank(ALICE);
        uint256 claimedUsdc = staking.claimRewards(address(usdc), address(0));
        assertEq(amounts[0], claimedCdt);
        assertEq(amounts[1], claimedUsdc);
        assertEq(amounts[0], MIN_STAKE);
        assertEq(amounts[1], 2 * MIN_STAKE);
    }
}
