// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {Tokenfactory, IMintableBurnableERC20} from "./lib/Tokenfactory.sol";
import {StakingInvariants} from "./invariants/StakingInvariants.sol";

/// @title  IRevenueDistributor
/// @notice Settable cross-organ hook. RevenueDistributor pushes fees to
///         Staking via `depositFee` (mirrors Quint `DepositFee`). Phase D
///         lands the concrete RevenueDistributor; until then this address
///         is `address(0)` and `depositFee` reverts unless called by an
///         allow-listed positions/auction contract.
interface IRevenueDistributor {
    function notifyStakingFee(address denom, uint256 amount) external;
}

/// @title  Staking
/// @notice Solidity port of `specs/quint/organs/staking.qnt`. MBRN staking,
///         per-MBRN-staked revenue rate index, opt-in lock + perpetual lock,
///         unbonding queue with `MIN_UNBONDING_PERIOD_S` floor, and a
///         passive vote-power read consumed by Governance.
/// @dev    Port-specific decisions (vs Rust):
///         (1) Per-MBRN-staked rate trick: revenue arrives via `depositFee`
///             and increments a global `accFeePerUnit[denom]` rather than
///             appending a `FeeEvent`. Each `StakeDeposit` snapshots
///             `lastIdx[denom]`; `claimRewards` accrues the delta but does
///             NOT pay it out (finding C1, de-scoped known-by-design — see
///             the note on `claimRewards`). O(1) on
///             deposit, O(deposits * fee_denoms_seen) on claim. Quint line
///             cite: organs/staking.qnt:351-385 (DepositFee) +
///             organs/staking.qnt:319-348 (ClaimRewards).
///         (2) Bug #2 (Restake double-count): the Rust spec
///             contracts/staking/src/contract.rs:1362-1446 increments
///             `staking_totals.stakers` on Restake even though Unstake
///             never decremented it — round-trip overcounts. Port fixes:
///             Restake clears `unstake_start_time` only; totals untouched.
///             Quint inherits the bug (see organs/staking.qnt:298 comment);
///             the regression scenario is encoded in
///             `test/regression/Bug02.t.sol`.
///         (3) Lock + perpetual lock: a perpetually-locked deposit cannot
///             enter unbonding (`_markUnstaking` no-ops on perpetual).
///         (4) `RefreshLock` is permissionless: anyone can pay gas to
///             keep a user's lock active per the lock-refresh policy.
///         (5) `MIN_UNBONDING_PERIOD_S = MembraneConstants.MIN_UNBONDING_PERIOD_S`
///             (7 days). Validated at config-write.
///         (6) Unstake is split into `unstake` (mark) + `withdrawMatured`
///             (finalize); the latter decrements `stakingTotals.stakers`
///             when actually returning MBRN. The Quint spec collapses
///             these into one action and treats `staking_totals` as
///             monotone, but the Rust handler decrements at finalize-time.
///             The port follows Rust semantics for on-chain correctness.
///         (7) Per-MBRN-rate trick has a known new-entrant overpay corner:
///             stakers entering after a `depositFee` see `lastIdx == 0`
///             and earn the full pre-stake delta on first claim. Snapshot-
///             on-stake-per-denom would fix it but requires iterating the
///             seen-denom set; deferred until denom set stabilizes.
contract Staking is MembraneAccessControl, ReentrancyGuard {
    // -----------------------------------------------------------------
    // Constants (mirrors organs/staking.qnt:23-32)
    // -----------------------------------------------------------------

    /// @notice Minimum stake size per deposit. Quint MIN_STAKE = 1_000_000.
    uint256 public constant MIN_STAKE = 1_000_000;

    /// @notice 365 days — default lock-duration ceiling.
    uint256 public constant DEFAULT_LOCK_DURATION_CEILING_S = 31_536_000;

    // -----------------------------------------------------------------
    // Types (mirrors organs/staking.qnt:36-100)
    // -----------------------------------------------------------------

    struct Lock {
        uint64 lockedUntil;
        uint64 perpetualLockDays; // 0 == not perpetual; >0 == perpetual
        uint64 intendedLockDays; // for RefreshLock
        bool isLocked; // true if Some(Locked) in Quint
    }

    struct StakeDeposit {
        uint256 amount;
        uint64 stakeTime;
        uint64 unstakeStartTime; // 0 == None
        Lock locked;
    }

    struct Totals {
        uint256 stakers; // sum of staker MBRN
        uint256 vestingContract; // vesting-contract balance (multiplier)
    }

    struct Config {
        uint256 unstakingPeriodS;
        uint256 lockDurationCeilingS;
        uint256 maxCommissionRate;
        uint256 vestingRevMultiplier;
        address positionsContract;
        address auctionContract;
        address vestingContract;
    }

    // -----------------------------------------------------------------
    // Storage
    // -----------------------------------------------------------------

    Config public config;
    Totals public stakingTotals;

    /// @notice Per-staker deposit list. Append-only; Unstake/Restake mark
    ///         flags rather than mutate sizes.
    mapping(address => StakeDeposit[]) internal _deposits;

    /// @notice Per-fee-denom rate accumulator (DECIMAL_FRACTIONAL units).
    ///         `accFeePerUnit[denom] += fee_amount * 1e18 / weighted_total`.
    mapping(address => uint256) public accFeePerUnit;

    /// @notice Per-deposit, per-denom snapshot of `accFeePerUnit` at last
    ///         claim (or at stake time, after ST-1 fix). The next claim
    ///         consumes the delta (no payout — see C1 note on `claimRewards`).
    /// @dev    H9: keyed by ARRAY INDEX, so `withdrawMatured`'s swap-and-pop
    ///         (:304-308) leaves entries attached to the wrong deposit.
    mapping(address => mapping(uint256 => mapping(address => uint256))) public lastIdx;

    /// @notice Ordered list of every denom ever observed by `depositFee`.
    /// @dev    Used by `stake()` to snapshot `lastIdx[user][depositIdx][denom]
    ///         = accFeePerUnit[denom]` so a new staker does NOT inherit the
    ///         pre-stake accumulator history (ST-1 fix). Append-only; an
    ///         O(K) walk where K is the seen-denom count is the unavoidable
    ///         cost of preventing the new-staker overpay corner.
    address[] public seenDenoms;

    /// @notice Membership flag for `seenDenoms`. Avoids quadratic dedupe scan
    ///         inside `depositFee`.
    mapping(address => bool) public denomSeen;

    /// @notice MBRN ERC20 with mint/burn permissions for this contract.
    IMintableBurnableERC20 public immutable mbrn;

    /// @notice RevenueDistributor (settable; default address(0)). Allowed
    ///         to call `depositFee` along with positions/auction contracts.
    IRevenueDistributor public revenueDistributor;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error StakeBelowMin(uint256 amount, uint256 min);
    error LockExceedsCeiling(uint256 lockedUntil, uint256 ceiling);
    error PerpetualExceedsCeiling(uint256 days_, uint256 ceiling);
    error NoStake(address user);
    error AmountExceedsStake(uint256 requested, uint256 total);
    error ZeroAmount();
    error GovernanceLockActive();
    error UnstakingPeriodTooShort(uint256 attempted, uint256 floor);
    error MaxCommissionAboveOne(uint256 attempted);
    error NotFeeSource(address sender);
    error UnknownConfigField(bytes32 fieldId);
    error PerpetuallyLocked();
    error UnbondingNotElapsed(uint64 unstakeStart, uint256 unstakingPeriodS);
    error NoPerpetualToRestake();

    // =================================================================
    // Runtime invariant violation errors (PHASE-N1).
    // =================================================================

    error InvariantViolation_inv_unstaking_period_floor();
    error InvariantViolation_inv_max_commission_capped();
    error InvariantViolation_inv_owner_governance_distinct();
    error InvariantViolation_inv_no_unilateral_capital_loss_path_ST();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event Staked(address indexed staker, uint256 amount, uint256 depositIndex, bool isLocked);
    event UnstakeStarted(address indexed staker, uint256 amount);
    event Withdrawn(address indexed staker, uint256 amount);
    event Restaked(address indexed staker);
    event RewardsClaimed(address indexed staker, address indexed denom, uint256 amount, address indexed recipient);
    event FeeDeposited(address indexed source, address indexed denom, uint256 amount, uint256 perUnit);
    event Locked(address indexed staker, uint64 lockedUntil, uint64 perpetualLockDays);
    event LockRefreshed(address indexed staker, address indexed by);
    event RevenueDistributorUpdated(address previous, address current);

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(address owner_, address governance_, IMintableBurnableERC20 mbrn_, Config memory cfg) {
        _initAccessControl(owner_, governance_);
        if (address(mbrn_) == address(0)) revert ZeroAmount();
        _validateConfig(cfg);
        mbrn = mbrn_;
        config = cfg;
    }

    // -----------------------------------------------------------------
    // Stake / Unstake / Restake (organs/staking.qnt:217-317)
    // -----------------------------------------------------------------

    /// @notice Stake `amount` MBRN for `target` (defaults to caller).
    /// @dev    Quint cite: organs/staking.qnt:217-256. The caller must hold
    ///         `amount` MBRN; we transfer it in via the ERC20 path.
    /// @dev    AUDIT ST-1 fix (new-staker overpay): for every denom ever seen
    ///         by `depositFee`, snapshot `lastIdx[user][depositIndex][denom] =
    ///         accFeePerUnit[denom]` so a future `claimRewards` mints only
    ///         the post-stake delta. Cost: O(K) per stake where K is the
    ///         seen-denom count (small in practice — CDT-only protocol).
    /// @dev    PORT NOTE: Rust uses an event-list `FEE_EVENTS` filtered by
    ///         `event.time > deposit.last_accrued`. The port's rate-index
    ///         trick is mathematically equivalent for the post-stake window
    ///         once `lastIdx` is initialized to the current accumulator —
    ///         this loop performs that initialization.
    /// @custom:cite contracts/staking/src/contract.rs:2716-2719
    function stake(address target, uint256 amount, Lock calldata lockOpt) external nonReentrant returns (uint256 depositIndex) {
        // [STEP S-1: input + lock validation]
        if (amount < MIN_STAKE) revert StakeBelowMin(amount, MIN_STAKE);
        address user = target == address(0) ? msg.sender : target;
        _validateLock(lockOpt, uint64(block.timestamp));
        // [/STEP S-1]

        // [STEP S-2: pull MBRN from caller]
        // The token's transferFrom enforces allowance. We always pull from
        // `msg.sender` regardless of `target` so a user can stake on behalf
        // of another without funding from that account.
        Tokenfactory.pull(mbrn, msg.sender, address(this), amount);
        // [/STEP S-2]

        // [STEP S-3: append deposit + update totals]
        StakeDeposit memory d;
        d.amount = amount;
        d.stakeTime = uint64(block.timestamp);
        d.unstakeStartTime = 0;
        d.locked = lockOpt;
        _deposits[user].push(d);
        depositIndex = _deposits[user].length - 1;
        stakingTotals.stakers += amount;
        // [/STEP S-3]

        // [STEP S-4: snapshot lastIdx per seen denom (ST-1 fix)]
        // Walk every denom previously observed by `depositFee`. Without this
        // snapshot, a new staker's first `claimRewards(denom)` would see
        // `lastIdx == 0` and pay out the entire history of fees from before
        // they staked — a flash-stake exploit that dilutes existing stakers.
        //
        // WHY a single mapping write per denom rather than tracking
        // post-stake `accFeePerUnit` separately: this preserves the
        // O(1) write path inside `depositFee` (the hot path) at the cost
        // of an O(K) stake. K is bounded by the protocol's fee-denom set
        // (typically just CDT).
        uint256 dnLen = seenDenoms.length;
        for (uint256 i = 0; i < dnLen; ++i) {
            address dn = seenDenoms[i];
            lastIdx[user][depositIndex][dn] = accFeePerUnit[dn];
        }
        // [/STEP S-4]

        emit Staked(user, amount, depositIndex, lockOpt.isLocked);
        _checkInvariants();
    }

    /// @notice Mark deposits for unbonding. Quint cite: organs/staking.qnt:259-291.
    /// @dev    `mbrnAmount == 0` means "all". Perpetually-locked deposits
    ///         are skipped (cannot enter unbonding).
    function unstake(uint256 mbrnAmount, bool hasActiveGovernanceLock) external nonReentrant {
        if (hasActiveGovernanceLock) revert GovernanceLockActive();
        StakeDeposit[] storage list = _deposits[msg.sender];
        if (list.length == 0) revert NoStake(msg.sender);

        uint256 total = _totalUserStake(msg.sender);
        uint256 reqAmount = mbrnAmount == 0 ? total : mbrnAmount;
        if (reqAmount == 0) revert ZeroAmount();
        if (reqAmount > total) revert AmountExceedsStake(reqAmount, total);

        uint64 nowTs = uint64(block.timestamp);
        for (uint256 i = 0; i < list.length; ++i) {
            StakeDeposit storage d = list[i];
            if (d.locked.isLocked && d.locked.perpetualLockDays > 0) {
                continue; // perpetual lock: cannot enter unbonding
            }
            if (d.unstakeStartTime == 0) {
                d.unstakeStartTime = nowTs;
            }
        }
        emit UnstakeStarted(msg.sender, reqAmount);
        _checkInvariants();
    }

    /// @notice Withdraw deposits whose unbonding period has elapsed. Burns
    ///         the released MBRN custody and re-mints to the staker (mirrors
    ///         the `Msg_Tokenfactory_Mint` Quint queue entry — net effect
    ///         on balances is identity, so we use a direct transfer here).
    /// @dev    Aggregates per-deposit maturity, prunes mature deposits.
    function withdrawMatured() external nonReentrant returns (uint256 withdrawn) {
        StakeDeposit[] storage list = _deposits[msg.sender];
        uint256 unstakingPeriodS = config.unstakingPeriodS;

        uint256 i = 0;
        while (i < list.length) {
            StakeDeposit storage d = list[i];
            if (d.unstakeStartTime != 0 && uint256(d.unstakeStartTime) + unstakingPeriodS <= block.timestamp) {
                withdrawn += d.amount;
                // Move-last-and-pop. The deposit at index i is removed; do
                // not advance i since the swapped-in element is unprocessed.
                uint256 last = list.length - 1;
                if (i != last) {
                    list[i] = list[last];
                }
                list.pop();
            } else {
                ++i;
            }
        }
        if (withdrawn == 0) revert UnbondingNotElapsed(0, unstakingPeriodS);
        stakingTotals.stakers -= withdrawn;
        Tokenfactory.send(mbrn, msg.sender, withdrawn);
        emit Withdrawn(msg.sender, withdrawn);
        _checkInvariants();
    }

    /// @notice Clear `unstake_start_time` on all the caller's deposits.
    ///         Quint cite: organs/staking.qnt:298-317. PORT-FIX: does NOT
    ///         re-add to `staking_totals.stakers` — see Bug02.t.sol.
    function restake() external nonReentrant {
        StakeDeposit[] storage list = _deposits[msg.sender];
        if (list.length == 0) revert NoStake(msg.sender);
        for (uint256 i = 0; i < list.length; ++i) {
            if (list[i].unstakeStartTime != 0) {
                list[i].unstakeStartTime = 0;
            }
        }
        emit Restaked(msg.sender);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Rewards (organs/staking.qnt:319-385) — per-MBRN rate index
    // -----------------------------------------------------------------

    /// @notice Push fee revenue to staking. Caller must be the
    ///         RevenueDistributor, the positions contract, or the auction
    ///         contract. Increments `accFeePerUnit[denom]` by
    ///         `amount * 1e18 / weighted_total`.
    /// @param  denom  ERC20 fee asset (zero address rejected)
    /// @param  amount fee amount in `denom`
    // REENTRANCY: intra-protocol callback gated by NotFeeSource allowlist; nonReentrant would deadlock the cascade
    function depositFee(address denom, uint256 amount) external {
        // [STEP DF-1: auth gate]
        // Three allow-listed sources: the RevenueDistributor (when wired)
        // plus the positions + auction contracts from config. Anyone else
        // reverts NotFeeSource.
        if (
            msg.sender != address(revenueDistributor) && msg.sender != config.positionsContract
                && msg.sender != config.auctionContract
        ) {
            revert NotFeeSource(msg.sender);
        }
        // [/STEP DF-1]

        // [STEP DF-2: zero-input guards]
        if (amount == 0) revert ZeroAmount();
        if (denom == address(0)) revert ZeroAmount();
        // [/STEP DF-2]

        // [STEP DF-3: register denom in seenDenoms on first observation]
        // ST-1 fix: `stake()` walks `seenDenoms` and snapshots `lastIdx`.
        // We add the denom on its first appearance so the per-stake snapshot
        // is exhaustive against the live denom set.
        if (!denomSeen[denom]) {
            denomSeen[denom] = true;
            seenDenoms.push(denom);
        }
        // [/STEP DF-3]

        // [STEP DF-4: compute per-MBRN rate increment]
        // PORT NOTE: Rust stored a list of `FeeEvent { time, amount_per_staked_mbrn }`
        // and replayed it on claim. The port uses a Compound/MasterChef-style
        // accumulator: `accFeePerUnit[denom] += amount * 1e18 / weighted`.
        // Mathematically equivalent under the ST-1 fix (delta from stake-time
        // snapshot rather than zero).
        //
        // WHY `weighted_total` includes a vesting-contract multiplier:
        // vesting allocations earn pro-rata staking fees (per the Rust spec
        // multiplier). When `weighted == 0` we skip the increment to avoid
        // div-by-zero — the fee is logged but no staker accrues it (matches
        // Rust which sets `total = max(total, 1)`).
        uint256 weighted = stakingTotals.stakers
            + MembraneMath.mulRatio(stakingTotals.vestingContract, config.vestingRevMultiplier, MembraneMath.DECIMAL_FRACTIONAL);
        uint256 perUnit = weighted == 0 ? 0 : MembraneMath.mulRatio(amount, MembraneMath.DECIMAL_FRACTIONAL, weighted);
        accFeePerUnit[denom] += perUnit;
        // [/STEP DF-4]

        emit FeeDeposited(msg.sender, denom, amount, perUnit);
        _checkInvariants();
    }

    /// @notice Accrual-only. Computes and consumes the caller's `denom`
    ///         entitlement WITHOUT paying it out. Mirrors Quint
    ///         `ClaimRewards` (organs/staking.qnt:319-348) under the
    ///         per-MBRN-rate trick: `reward = amount * (cur - last) / 1e18`.
    /// @dev    KNOWN-BY-DESIGN (owner resolution 2026-07-06, see
    ///         docs/STAKING-REWARDS-PAYOUT-GAP.md): this function performs NO
    ///         transfer and NO mint, and `recipient` is used only in the event.
    ///         Staking earns nothing in the port — no fee source is wired
    ///         (`depositFee` has no production caller and RevenueDistributor
    ///         has no staker leg), so `accFeePerUnit[denom]` never advances,
    ///         `claimed` is always 0, and no entitlement is actually lost.
    ///         Logged as audit finding C1; de-scoped, not a live bug.
    /// @dev    DO NOT add a payout here in isolation. Two blockers:
    ///         (1) the contract holds no `denom` balance — `depositFee`
    ///         (:346) pulls no tokens, so a transfer would revert; and
    ///         (2) finding H9 (`withdrawMatured` swap-and-pop leaves
    ///         `lastIdx` keyed to a stale array index, :304-308) is currently
    ///         MASKED by the missing transfer and becomes a live overpayment
    ///         the moment a payout is added. H9 must be fixed first.
    ///         Reviving this path also requires a `denom != address(mbrn)`
    ///         guard, or rewards would be paid out of staked MBRN principal.
    /// @param  denom    fee-asset address; must match a denom seen by depositFee
    /// @param  sendTo   recipient (defaults to caller); may equal caller
    /// @return claimed  entitlement consumed for `denom`. NOT transferred.
    function claimRewards(address denom, address sendTo) external nonReentrant returns (uint256 claimed) {
        StakeDeposit[] storage list = _deposits[msg.sender];
        if (list.length == 0) revert NoStake(msg.sender);
        address recipient = sendTo == address(0) ? msg.sender : sendTo;
        uint256 cur = accFeePerUnit[denom];
        for (uint256 i = 0; i < list.length; ++i) {
            uint256 last = lastIdx[msg.sender][i][denom];
            if (cur > last) {
                claimed += MembraneMath.mulRatio(list[i].amount, cur - last, MembraneMath.DECIMAL_FRACTIONAL);
                lastIdx[msg.sender][i][denom] = cur;
            }
        }
        emit RewardsClaimed(msg.sender, denom, claimed, recipient);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Lock / RefreshLock (organs/staking.qnt:471-556)
    // -----------------------------------------------------------------

    /// @notice Stamp `lockOpt` onto every currently-unlocked deposit of
    ///         the caller. Quint cite: organs/staking.qnt:477-509.
    function lock(Lock calldata lockOpt) external nonReentrant {
        StakeDeposit[] storage list = _deposits[msg.sender];
        if (list.length == 0) revert NoStake(msg.sender);
        _validateLock(lockOpt, uint64(block.timestamp));
        for (uint256 i = 0; i < list.length; ++i) {
            if (!list[i].locked.isLocked) {
                list[i].locked = lockOpt;
            }
        }
        emit Locked(msg.sender, lockOpt.lockedUntil, lockOpt.perpetualLockDays);
        _checkInvariants();
    }

    /// @notice Permissionless lock refresh. Quint cite: organs/staking.qnt:518-556.
    /// @param  user the staker whose locks are refreshed
    function refreshLock(address user) external nonReentrant {
        StakeDeposit[] storage list = _deposits[user];
        if (list.length == 0) revert NoStake(user);
        uint64 nowTs = uint64(block.timestamp);
        for (uint256 i = 0; i < list.length; ++i) {
            Lock storage l = list[i].locked;
            if (l.isLocked && l.intendedLockDays > 0) {
                l.lockedUntil = nowTs + uint64(l.intendedLockDays) * 86_400;
            }
        }
        emit LockRefreshed(user, msg.sender);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice Total staked MBRN for `user` across all deposits, including
    ///         in-flight unbonding deposits. Read by Governance for
    ///         `castVote`'s passive vote-power lookup.
    function totalUserStake(address user) external view returns (uint256) {
        return _totalUserStake(user);
    }

    /// @notice Vote-weight for governance — only deposits not yet entering
    ///         unbonding count. Perpetual locks always count.
    function votePower(address user) external view returns (uint256 power) {
        StakeDeposit[] storage list = _deposits[user];
        for (uint256 i = 0; i < list.length; ++i) {
            StakeDeposit storage d = list[i];
            if (d.unstakeStartTime == 0 || (d.locked.isLocked && d.locked.perpetualLockDays > 0)) {
                power += d.amount;
            }
        }
    }

    function depositOf(address user, uint256 i) external view returns (StakeDeposit memory) {
        return _deposits[user][i];
    }

    function depositCountOf(address user) external view returns (uint256) {
        return _deposits[user].length;
    }

    // -----------------------------------------------------------------
    // Pending-rewards read surface (PORT-ONLY)
    // -----------------------------------------------------------------

    /// @notice Claimable `denom` rewards for `user` across all deposits, as
    ///         of the current accumulator. Byte-for-byte mirror of the
    ///         `claimRewards(denom, ...)` payout math (accrual cite:
    ///         Staking.sol:402-416) with the `lastIdx` write elided — a
    ///         subsequent `claimRewards(denom)` in the same block returns
    ///         exactly this value. No storage writes, no block.timestamp
    ///         dependence (accrual advances only on `depositFee`).
    /// @param  user  staker to quote
    /// @param  denom fee-asset address to quote (as passed to claimRewards)
    /// @return pending total claimable in `denom`
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded from parity audits.
    function pendingRewards(address user, address denom) external view returns (uint256 pending) {
        StakeDeposit[] storage list = _deposits[user];
        uint256 cur = accFeePerUnit[denom];
        for (uint256 i = 0; i < list.length; ++i) {
            uint256 last = lastIdx[user][i][denom];
            if (cur > last) {
                // Same per-deposit floor + summation order as claimRewards, so
                // integer rounding is identical (mulRatio floors — Math.sol:53).
                pending += MembraneMath.mulRatio(list[i].amount, cur - last, MembraneMath.DECIMAL_FRACTIONAL);
            }
        }
    }

    /// @notice Claimable `denom` rewards for a single deposit of `user`.
    ///         Per-deposit variant of `pendingRewards`; mirrors one iteration
    ///         of the `claimRewards` loop (Staking.sol:407-412).
    /// @param  user         staker to quote
    /// @param  depositIndex index into the staker's deposit list
    /// @param  denom        fee-asset address to quote
    /// @return pending      claimable in `denom` for that deposit
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded from parity audits.
    function pendingRewardsOf(address user, uint256 depositIndex, address denom)
        external
        view
        returns (uint256 pending)
    {
        uint256 cur = accFeePerUnit[denom];
        uint256 last = lastIdx[user][depositIndex][denom];
        if (cur > last) {
            pending =
                MembraneMath.mulRatio(_deposits[user][depositIndex].amount, cur - last, MembraneMath.DECIMAL_FRACTIONAL);
        }
    }

    /// @notice Multi-asset claimable snapshot for `user`: parallel arrays of
    ///         every fee denom ever observed by `depositFee` (`seenDenoms`)
    ///         and the total `user` could claim in each. Lets the frontend
    ///         claims aggregator show/gate amounts without knowing the fee
    ///         denom set a priori. Entries may be zero (no accrual for that
    ///         denom); the frontend filters those.
    /// @param  user    staker to quote
    /// @return denoms  fee-asset addresses (== `seenDenoms`)
    /// @return amounts claimable per `denoms[i]`, aligned by index
    /// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded from parity audits.
    function pendingRewardsAll(address user)
        external
        view
        returns (address[] memory denoms, uint256[] memory amounts)
    {
        uint256 n = seenDenoms.length;
        denoms = new address[](n);
        amounts = new uint256[](n);
        StakeDeposit[] storage list = _deposits[user];
        uint256 dLen = list.length;
        for (uint256 j = 0; j < n; ++j) {
            address dn = seenDenoms[j];
            denoms[j] = dn;
            uint256 cur = accFeePerUnit[dn];
            uint256 sum;
            for (uint256 i = 0; i < dLen; ++i) {
                uint256 last = lastIdx[user][i][dn];
                if (cur > last) {
                    sum += MembraneMath.mulRatio(list[i].amount, cur - last, MembraneMath.DECIMAL_FRACTIONAL);
                }
            }
            amounts[j] = sum;
        }
    }

    // -----------------------------------------------------------------
    // Admin
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. Replaces the legacy `setRevenueDistributor`.
    /// @dev    REQUIRED: `revenueDistributor_` (Staking pulls reward
    ///         distributions from it).
    function initialize(address revenueDistributor_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        if (revenueDistributor_ == address(0)) revert ZeroAddress();

        address prev = address(revenueDistributor);
        revenueDistributor = IRevenueDistributor(revenueDistributor_);
        emit RevenueDistributorUpdated(prev, revenueDistributor_);

        _initialized = true;
        emit Initialized(msg.sender);
        _checkInvariants();
    }

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("staking.unstaking_period_s")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < MembraneConstants.MIN_UNBONDING_PERIOD_S) {
                revert UnstakingPeriodTooShort(v, MembraneConstants.MIN_UNBONDING_PERIOD_S);
            }
            config.unstakingPeriodS = v;
        } else if (fieldId == bytes32("staking.lock_duration_ceiling_s")) {
            uint256 v = abi.decode(newValue, (uint256));
            config.lockDurationCeilingS = v;
        } else if (fieldId == bytes32("staking.max_commission_rate")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MembraneMath.DECIMAL_FRACTIONAL) revert MaxCommissionAboveOne(v);
            config.maxCommissionRate = v;
        } else if (fieldId == bytes32("staking.vesting_rev_multiplier")) {
            uint256 v = abi.decode(newValue, (uint256));
            config.vestingRevMultiplier = v;
        } else if (fieldId == bytes32("staking.positions_contract")) {
            config.positionsContract = abi.decode(newValue, (address));
        } else if (fieldId == bytes32("staking.auction_contract")) {
            config.auctionContract = abi.decode(newValue, (address));
        } else if (fieldId == bytes32("staking.vesting_contract")) {
            config.vestingContract = abi.decode(newValue, (address));
        } else {
            revert UnknownConfigField(fieldId);
        }
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------

    /// @dev Post-op runtime invariant guard. Cheap predicates only — no
    ///      iteration over deposits or seenDenoms. Called as the LAST
    ///      line of every state-changing external function per the
    ///      PHASE-N1 directive.
    function _checkInvariants() private view {
        StakingInvariants.Config memory c = StakingInvariants.Config({
            owner: owner,
            governance: governance,
            unstaking_period_seconds: config.unstakingPeriodS,
            unstaking_period_floor: MembraneConstants.MIN_UNBONDING_PERIOD_S,
            max_commission: config.maxCommissionRate,
            lock_duration_ceiling_s: config.lockDurationCeilingS
        });

        if (!StakingInvariants.inv_unstaking_period_floor(c)) {
            revert InvariantViolation_inv_unstaking_period_floor();
        }
        if (!StakingInvariants.inv_max_commission_capped(c)) {
            revert InvariantViolation_inv_max_commission_capped();
        }
        if (!StakingInvariants.inv_owner_governance_distinct(c)) {
            revert InvariantViolation_inv_owner_governance_distinct();
        }
        if (!StakingInvariants.inv_no_unilateral_capital_loss_path_ST(c)) {
            revert InvariantViolation_inv_no_unilateral_capital_loss_path_ST();
        }
        // NOTE: inv_totals_match_staked, inv_min_stake_per_deposit,
        // inv_lock_within_ceiling_inv, inv_delegations_bidirectional are
        // tagged `ghost` (iterate deposits / locks / delegations) — skipped
        // per PHASE-N1 cheap-only budget.
        // NOTE: inv_fee_event_rates_nonneg is a uint256 tautology — the
        // library returns true unconditionally; skipped to save a call.
    }

    function _totalUserStake(address user) internal view returns (uint256 total) {
        StakeDeposit[] storage list = _deposits[user];
        for (uint256 i = 0; i < list.length; ++i) {
            total += list[i].amount;
        }
    }

    function _validateLock(Lock memory l, uint64 nowTs) internal view {
        if (!l.isLocked) return;
        uint256 ceiling = config.lockDurationCeilingS;
        if (uint256(l.lockedUntil) > uint256(nowTs) + ceiling) {
            revert LockExceedsCeiling(l.lockedUntil, ceiling);
        }
        if (l.perpetualLockDays > 0) {
            if (uint256(l.perpetualLockDays) * 86_400 > ceiling) {
                revert PerpetualExceedsCeiling(l.perpetualLockDays, ceiling);
            }
        }
    }

    function _validateConfig(Config memory cfg) internal pure {
        if (cfg.unstakingPeriodS < MembraneConstants.MIN_UNBONDING_PERIOD_S) {
            revert UnstakingPeriodTooShort(cfg.unstakingPeriodS, MembraneConstants.MIN_UNBONDING_PERIOD_S);
        }
        if (cfg.maxCommissionRate > MembraneMath.DECIMAL_FRACTIONAL) {
            revert MaxCommissionAboveOne(cfg.maxCommissionRate);
        }
    }
}
