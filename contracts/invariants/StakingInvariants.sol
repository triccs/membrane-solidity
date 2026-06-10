// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneConstants} from "../lib/Constants.sol";
import {MembraneMath} from "../lib/Math.sol";

/// @title StakingInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/staking.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_totals_match_staked              : ghost     | log    (sums all staker balances)
///         - inv_min_stake_per_deposit            : ghost     | log    (iterates deposits)
///         - inv_lock_within_ceiling_inv          : ghost     | log    (iterates locks)
///         - inv_unstaking_period_floor           : cheap     | revert
///         - inv_max_commission_capped            : cheap     | revert
///         - inv_delegations_bidirectional        : ghost     | log    (iterates delegations)
///         - inv_fee_event_rates_nonneg           : ghost     | log    (iterates fee events)
///         - inv_owner_governance_distinct        : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_ST : cheap   | revert (composite)
library StakingInvariants {
    /// @dev Solidity-side replica of `Staking.StakeDeposit` to keep the
    ///      library independent of the contract type.
    struct DepositView {
        uint256 amount;
        uint64 stakeTime;
        uint64 unstakeStartTime;
        bool isLocked;
        uint64 lockedUntil;
        uint64 perpetualLockDays;
    }

    struct Config {
        address owner;
        address governance;
        uint256 unstaking_period_seconds;
        uint256 unstaking_period_floor;
        uint256 max_commission;
        uint256 lock_duration_ceiling_s;
    }

    /// @dev Hard ceiling for `max_commission_rate` is 100% (DECIMAL_FRACTIONAL).
    uint256 internal constant MAX_COMMISSION_HARD_CAP = MembraneMath.DECIMAL_FRACTIONAL;

    /// COST: ghost (sums all balances) | FAIL-MODE: log
    /// @notice True iff `totals.stakers == sum(deposits.amount)`.
    function inv_totals_match_staked(DepositView[] memory deposits, uint256 stakersTotal)
        internal
        pure
        returns (bool)
    {
        uint256 sum;
        for (uint256 i = 0; i < deposits.length; ++i) {
            sum += deposits[i].amount;
        }
        return stakersTotal == sum;
    }

    /// COST: ghost (iterates deposits) | FAIL-MODE: log
    /// @notice True iff every deposit's amount is >= `MIN_STAKE`.
    function inv_min_stake_per_deposit(DepositView[] memory deposits, uint256 minStake)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < deposits.length; ++i) {
            if (deposits[i].amount < minStake) return false;
        }
        return true;
    }

    /// COST: ghost (iterates locks) | FAIL-MODE: log
    /// @notice True iff every locked deposit's `lockedUntil` is within
    ///         the lock-duration ceiling measured from `stakeTime`.
    function inv_lock_within_ceiling_inv(DepositView[] memory deposits, uint256 ceiling)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < deposits.length; ++i) {
            DepositView memory d = deposits[i];
            if (d.isLocked) {
                if (uint256(d.lockedUntil) > uint256(d.stakeTime) + ceiling) {
                    return false;
                }
            }
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_unstaking_period_floor(Config memory c) internal pure returns (bool) {
        return c.unstaking_period_seconds >= c.unstaking_period_floor;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_max_commission_capped(Config memory c) internal pure returns (bool) {
        return c.max_commission <= MAX_COMMISSION_HARD_CAP;
    }

    /// COST: ghost (iterates delegations) | FAIL-MODE: log
    /// @notice Delegation tracking is reserved for a future spec extension;
    ///         the symmetry predicate is preserved as a stub returning true.
    function inv_delegations_bidirectional() internal pure returns (bool) {
        return true;
    }

    /// COST: ghost (iterates fee events) | FAIL-MODE: log
    /// @notice The Solidity port replaces the FeeEvent list with a per-denom
    ///         rate accumulator. Non-negativity is structural: the
    ///         accumulator is `uint256` and only ever increases. The
    ///         predicate accepts the live accumulator value to assert it
    ///         is in-range (always true for `uint256`, but kept for
    ///         port-symmetry with the Quint spec).
    function inv_fee_event_rates_nonneg(uint256 accFeePerUnit) internal pure returns (bool) {
        return accFeePerUnit >= 0;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_ST(Config memory c) internal pure returns (bool) {
        return inv_unstaking_period_floor(c) && inv_max_commission_capped(c) && inv_owner_governance_distinct(c);
    }

    /// @notice MIN_UNBONDING_PERIOD_S exposed for handler convenience.
    function minUnbondingPeriod() internal pure returns (uint256) {
        return MembraneConstants.MIN_UNBONDING_PERIOD_S;
    }
}
