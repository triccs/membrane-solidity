// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Staking} from "../../contracts/Staking.sol";
import {MembraneToken, IMintableBurnableERC20} from "../../contracts/lib/Tokenfactory.sol";

/// @title  Bug02_RestakeDoubleCount
/// @notice Regression for the Restake double-count bug:
///         Rust contracts/staking/src/contract.rs:1362-1446 increments
///         `staking_totals.stakers` on Restake even though Unstake never
///         decrements it. A Stake → Unstake → Restake round-trip would
///         leave `staking_totals.stakers == 2 * amount` instead of `amount`.
///         The Solidity port fixes this by making Restake mutate only
///         per-deposit `unstakeStartTime` flags. This test asserts the
///         fix holds.
contract Bug02_RestakeDoubleCount is Test {
    Staking internal staking;
    MembraneToken internal mbrn;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);

    uint256 internal constant MIN_STAKE = 1_000_000;

    function setUp() public {
        mbrn = new MembraneToken("Membrane MBRN", "MBRN", OWNER);
        Staking.Config memory cfg = Staking.Config({
            unstakingPeriodS: 14 days,
            lockDurationCeilingS: 31_536_000,
            maxCommissionRate: 1e17,
            vestingRevMultiplier: 2e17,
            positionsContract: address(0xC0DE),
            auctionContract: address(0xC0DF),
            vestingContract: address(0)
        });
        staking = new Staking(OWNER, GOV, IMintableBurnableERC20(address(mbrn)), cfg);

        bytes32 minter = mbrn.MINTER_ROLE();
        vm.prank(OWNER);
        mbrn.grantRole(minter, OWNER);
        vm.prank(OWNER);
        mbrn.mint(ALICE, 10 * MIN_STAKE);

        vm.prank(ALICE);
        mbrn.approve(address(staking), type(uint256).max);
    }

    /// @notice Stake → Unstake → Restake: `staking_totals.stakers` must equal
    ///         the originally staked amount. The Rust spec's bug would yield
    ///         `2 * MIN_STAKE`; the port asserts `MIN_STAKE`.
    function test_RestakeDoesNotDoubleCountStakers() public {
        Staking.Lock memory unlocked;
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, unlocked);

        (uint256 totalsAfterStake,) = staking.stakingTotals();
        assertEq(totalsAfterStake, MIN_STAKE, "post-Stake totals");

        vm.prank(ALICE);
        staking.unstake(0, false);

        (uint256 totalsAfterUnstake,) = staking.stakingTotals();
        // Per organs/staking.qnt:259-291, Unstake does NOT decrement totals.
        assertEq(totalsAfterUnstake, MIN_STAKE, "post-Unstake totals (not decremented)");

        vm.prank(ALICE);
        staking.restake();

        (uint256 totalsAfterRestake,) = staking.stakingTotals();
        // PORT-FIX: Restake must NOT add. The Rust bug makes this 2*MIN_STAKE.
        assertEq(totalsAfterRestake, MIN_STAKE, "post-Restake totals (must equal pre-trip)");
    }

    /// @notice Stress version — multiple round-trips converge to MIN_STAKE.
    function test_MultipleRoundTrips_NoDrift() public {
        Staking.Lock memory unlocked;
        vm.prank(ALICE);
        staking.stake(address(0), MIN_STAKE, unlocked);

        for (uint256 i = 0; i < 5; ++i) {
            vm.prank(ALICE);
            staking.unstake(0, false);
            vm.prank(ALICE);
            staking.restake();
        }

        (uint256 totals,) = staking.stakingTotals();
        assertEq(totals, MIN_STAKE);
    }
}
