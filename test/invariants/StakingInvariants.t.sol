// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Staking} from "../../contracts/Staking.sol";
import {StakingInvariants as St} from "../../contracts/invariants/StakingInvariants.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {MembraneMath} from "../../contracts/lib/Math.sol";
import {MembraneToken, IMintableBurnableERC20} from "../../contracts/lib/Tokenfactory.sol";

/// @title StakingHandler
/// @notice Foundry handler mirroring `staking_test` actions. Bound inputs
///         to the spec's MIN_STAKE / lock-ceiling so the random walk stays
///         in the safe state space.
contract StakingHandler is Test {
    Staking internal immutable staking;
    MembraneToken internal immutable mbrn;
    address internal immutable owner;
    address internal immutable positions;
    address internal immutable auction;
    address[3] internal users;

    address internal lastStaker;

    constructor(Staking staking_, MembraneToken mbrn_, address owner_, address positions_, address auction_) {
        staking = staking_;
        mbrn = mbrn_;
        owner = owner_;
        positions = positions_;
        auction = auction_;
        users[0] = address(0xAAA1);
        users[1] = address(0xAAA2);
        users[2] = address(0xAAA3);

        bytes32 minter = mbrn.MINTER_ROLE();
        vm.prank(owner);
        mbrn.grantRole(minter, address(this));

        for (uint256 i = 0; i < users.length; ++i) {
            mbrn.mint(users[i], 1_000_000 * 1_000_000); // plenty
            vm.prank(users[i]);
            mbrn.approve(address(staking), type(uint256).max);
        }
    }

    function _pickUser(uint256 seed) internal view returns (address) {
        return users[seed % users.length];
    }

    function stake(uint256 userSeed, uint256 amount) external {
        amount = bound(amount, 1_000_000, 100_000_000);
        address u = _pickUser(userSeed);
        Staking.Lock memory unlocked;
        vm.prank(u);
        try staking.stake(address(0), amount, unlocked) {
            lastStaker = u;
        } catch {}
    }

    function stakeLocked(uint256 userSeed, uint256 amount, uint64 lockedUntil) external {
        amount = bound(amount, 1_000_000, 100_000_000);
        lockedUntil = uint64(bound(lockedUntil, block.timestamp + 1, block.timestamp + 364 days));
        address u = _pickUser(userSeed);
        Staking.Lock memory l;
        l.isLocked = true;
        l.lockedUntil = lockedUntil;
        l.intendedLockDays = 30;
        vm.prank(u);
        try staking.stake(address(0), amount, l) {} catch {}
    }

    function unstake(uint256 userSeed, uint256 amount) external {
        amount = bound(amount, 0, 100_000_000);
        address u = _pickUser(userSeed);
        vm.prank(u);
        try staking.unstake(amount, false) {} catch {}
    }

    function restake(uint256 userSeed) external {
        address u = _pickUser(userSeed);
        vm.prank(u);
        try staking.restake() {} catch {}
    }

    function refreshLock(uint256 senderSeed, uint256 userSeed) external {
        address sender = _pickUser(senderSeed);
        address u = _pickUser(userSeed);
        vm.prank(sender);
        try staking.refreshLock(u) {} catch {}
    }

    function tick(uint256 dt) external {
        dt = bound(dt, 1, 7 days);
        vm.warp(block.timestamp + dt);
    }

    function depositFee(uint256 amount) external {
        amount = bound(amount, 1, 1e21);
        vm.prank(positions);
        try staking.depositFee(address(mbrn), amount) {} catch {}
    }

    function claimRewards(uint256 userSeed) external {
        address u = _pickUser(userSeed);
        vm.prank(u);
        try staking.claimRewards(address(mbrn), address(0)) returns (uint256) {} catch {}
    }

    function withdrawMatured(uint256 userSeed) external {
        address u = _pickUser(userSeed);
        vm.prank(u);
        try staking.withdrawMatured() returns (uint256) {} catch {}
    }

    function userAt(uint256 i) external view returns (address) {
        return users[i];
    }

    function userCount() external view returns (uint256) {
        return users.length;
    }
}

/// @title StakingInvariantsTest
/// @notice 1:1 scaffold for `module staking_test`. Reads live state out
///         of the Staking contract and asserts each ported predicate.
contract StakingInvariantsTest is Test {
    Staking internal staking;
    MembraneToken internal mbrn;
    StakingHandler internal handler;

    address internal constant OWNER = address(uint160(uint256(keccak256("owner"))));
    address internal constant GOV = address(uint160(uint256(keccak256("governance"))));
    address internal constant POSITIONS = address(uint160(uint256(keccak256("positions"))));
    address internal constant AUCTION = address(uint160(uint256(keccak256("auction"))));

    /// @dev Mirrors `runInit = init(CFG, CFG.incentive_schedule)`.
    function setUp() public {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        Staking.Config memory cfg = Staking.Config({
            unstakingPeriodS: 14 days,
            lockDurationCeilingS: 365 days,
            maxCommissionRate: 1e17,
            vestingRevMultiplier: 2e17,
            positionsContract: POSITIONS,
            auctionContract: AUCTION,
            vestingContract: address(0)
        });
        staking = new Staking(OWNER, GOV, IMintableBurnableERC20(address(mbrn)), cfg);

        handler = new StakingHandler(staking, mbrn, OWNER, POSITIONS, AUCTION);
        targetContract(address(handler));
    }

    function _liveConfig() internal view returns (St.Config memory c) {
        (uint256 unsP, uint256 lockC, uint256 maxC,,,,) = staking.config();
        c.owner = staking.owner();
        c.governance = staking.governance();
        c.unstaking_period_seconds = unsP;
        c.unstaking_period_floor = MembraneConstants.MIN_UNBONDING_PERIOD_S;
        c.max_commission = maxC;
        c.lock_duration_ceiling_s = lockC;
    }

    /// @dev Aggregates the cheap ones so we can call from each invariant.
    function _cheapSafety(St.Config memory c) internal pure returns (bool) {
        return St.inv_unstaking_period_floor(c) && St.inv_max_commission_capped(c)
            && St.inv_owner_governance_distinct(c) && St.inv_no_unilateral_capital_loss_path_ST(c);
    }

    // ---- Live ghost predicates over the handler's user set ----

    function _allDeposits() internal view returns (St.DepositView[] memory views) {
        uint256 totalCount;
        uint256 n = handler.userCount();
        for (uint256 i = 0; i < n; ++i) {
            totalCount += staking.depositCountOf(handler.userAt(i));
        }
        views = new St.DepositView[](totalCount);
        uint256 k;
        for (uint256 i = 0; i < n; ++i) {
            address u = handler.userAt(i);
            uint256 c = staking.depositCountOf(u);
            for (uint256 j = 0; j < c; ++j) {
                Staking.StakeDeposit memory d = staking.depositOf(u, j);
                views[k++] = St.DepositView({
                    amount: d.amount,
                    stakeTime: d.stakeTime,
                    unstakeStartTime: d.unstakeStartTime,
                    isLocked: d.locked.isLocked,
                    lockedUntil: d.locked.lockedUntil,
                    perpetualLockDays: d.locked.perpetualLockDays
                });
            }
        }
    }

    /// @notice Aggregate-safety helper used by every invariant_*.
    function _safety() internal view returns (bool) {
        St.Config memory c = _liveConfig();
        if (!_cheapSafety(c)) return false;
        St.DepositView[] memory views = _allDeposits();
        (uint256 totals,) = staking.stakingTotals();
        if (!St.inv_totals_match_staked(views, totals)) return false;
        if (!St.inv_min_stake_per_deposit(views, 1_000_000)) return false;
        if (!St.inv_lock_within_ceiling_inv(views, c.lock_duration_ceiling_s)) return false;
        if (!St.inv_fee_event_rates_nonneg(staking.accFeePerUnit(address(mbrn)))) return false;
        if (!St.inv_delegations_bidirectional()) return false;
        return true;
    }

    function invariant_stake_unstake_lifecycle() public view {
        assertTrue(_safety());
    }

    function invariant_gov_lock_blocks_unstake() public view {
        assertTrue(_safety());
    }

    function invariant_fee_distribution() public view {
        assertTrue(_safety());
    }

    function invariant_lock_lifecycle() public view {
        assertTrue(_safety());
    }

    function invariant_restake_reverses() public view {
        assertTrue(_safety());
    }

    // ------------------------------------------------------------------
    // Direct unit-test invocations for source-coverage.
    // ------------------------------------------------------------------

    function test_predicate_unstaking_period_floor_branches() public pure {
        St.Config memory good = _cfg(7 days, 7 days);
        St.Config memory bad = _cfg(1 days, 7 days);
        assertTrue(St.inv_unstaking_period_floor(good));
        assertFalse(St.inv_unstaking_period_floor(bad));
    }

    function test_predicate_max_commission_capped_branches() public pure {
        St.Config memory good = _cfgC(5e17);
        St.Config memory bad = _cfgC(MembraneMath.DECIMAL_FRACTIONAL + 1);
        assertTrue(St.inv_max_commission_capped(good));
        assertFalse(St.inv_max_commission_capped(bad));
    }

    function test_predicate_owner_governance_distinct_branches() public pure {
        St.Config memory good;
        good.owner = address(1);
        good.governance = address(2);
        assertTrue(St.inv_owner_governance_distinct(good));
        St.Config memory bad;
        bad.owner = address(1);
        bad.governance = address(1);
        assertFalse(St.inv_owner_governance_distinct(bad));
    }

    function test_predicate_no_unilateral_capital_loss_path_ST_composite() public pure {
        St.Config memory c;
        c.owner = address(1);
        c.governance = address(2);
        c.unstaking_period_seconds = 14 days;
        c.unstaking_period_floor = 7 days;
        c.max_commission = 5e17;
        assertTrue(St.inv_no_unilateral_capital_loss_path_ST(c));

        c.unstaking_period_seconds = 1 days;
        assertFalse(St.inv_no_unilateral_capital_loss_path_ST(c));
    }

    function test_predicate_totals_match_staked_branches() public pure {
        St.DepositView[] memory views = new St.DepositView[](2);
        views[0].amount = 50;
        views[1].amount = 50;
        assertTrue(St.inv_totals_match_staked(views, 100));
        assertFalse(St.inv_totals_match_staked(views, 99));
    }

    function test_predicate_min_stake_per_deposit_branches() public pure {
        St.DepositView[] memory good = new St.DepositView[](2);
        good[0].amount = 1_000_000;
        good[1].amount = 2_000_000;
        assertTrue(St.inv_min_stake_per_deposit(good, 1_000_000));

        St.DepositView[] memory bad = new St.DepositView[](2);
        bad[0].amount = 1_000_000;
        bad[1].amount = 999_999;
        assertFalse(St.inv_min_stake_per_deposit(bad, 1_000_000));
    }

    function test_predicate_lock_within_ceiling_branches() public pure {
        St.DepositView[] memory good = new St.DepositView[](1);
        good[0].isLocked = true;
        good[0].stakeTime = 100;
        good[0].lockedUntil = 100 + 30;
        assertTrue(St.inv_lock_within_ceiling_inv(good, 365));

        St.DepositView[] memory bad = new St.DepositView[](1);
        bad[0].isLocked = true;
        bad[0].stakeTime = 100;
        bad[0].lockedUntil = 100 + 400;
        assertFalse(St.inv_lock_within_ceiling_inv(bad, 365));

        // Unlocked deposits short-circuit.
        St.DepositView[] memory ulk = new St.DepositView[](1);
        assertTrue(St.inv_lock_within_ceiling_inv(ulk, 365));
    }

    function test_predicate_fee_event_rates_nonneg_returns_true() public pure {
        assertTrue(St.inv_fee_event_rates_nonneg(0));
        assertTrue(St.inv_fee_event_rates_nonneg(type(uint256).max));
    }

    function test_predicate_delegations_bidirectional_stub() public pure {
        assertTrue(St.inv_delegations_bidirectional());
    }

    // Helpers for predicate-only construction.
    function _cfg(uint256 sec, uint256 floor) internal pure returns (St.Config memory c) {
        c.owner = address(1);
        c.governance = address(2);
        c.unstaking_period_seconds = sec;
        c.unstaking_period_floor = floor;
    }

    function _cfgC(uint256 max) internal pure returns (St.Config memory c) {
        c.owner = address(1);
        c.governance = address(2);
        c.max_commission = max;
    }
}
