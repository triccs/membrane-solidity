# Spec: Auxiliary Economic Layer

**Status**: verbose / formal-spec artifact. Companion to the Solidity port at
`contracts/{Governance,Staking,Vesting,Acquisition,SystemDiscounts,PointsSystem}.sol`
and the runtime predicates at `contracts/invariants/*Invariants.sol`. This is
artifact (2) in the Tama/Verity trio: code → **spec** → proof.

Notation:
- `S` denotes contract storage; `S' = δ(S, e)` is the post-state after entry `e`.
- `1e18 ≡ DECIMAL_FRACTIONAL` (the protocol's fixed-point base).
- `now ≡ block.timestamp`. All `uint64` time literals are seconds.
- `[L]` cites `<file>:<line>` in `contracts/`.
- `⟦P⟧` is a proof obligation. Each obligation is tagged
  `(cost-class, fail-mode)` where cost-class ∈ {cheap, ghost, structural} and
  fail-mode ∈ {revert, log, structural}.

---

## 0. Scope

The six contracts in this layer surround the credit core
(`Cdp`/`Transmuter`/`LtvDisco`). They do not custody collateral and do not
participate in the bad-debt waterfall, but they bound every actor's economic
authority over the core:

| Contract          | Role                                                    | Mints? | Custody?          |
|-------------------|---------------------------------------------------------|--------|-------------------|
| `Governance`      | proposal lifecycle, quadratic vote weighting            | no     | none              |
| `Staking`         | MBRN stake registry, fee dividends, vote-power source   | no     | MBRN (transferIn) |
| `Vesting`         | per-recipient + per-week vesting, transmutation mint    | yes    | none              |
| `Acquisition`     | adaptive MBRN-sale window with Disco-routing            | yes    | none              |
| `SystemDiscounts` | global timed-discount oracle (no per-user paths)        | no     | none              |
| `PointsSystem`    | action-based points ledger + multi-token redemption     | no     | reward tokens     |

Together they implement: who can change protocol parameters, who earns the
revenue stream, who acquires MBRN, who gets a borrow discount, and who earns
loyalty rewards. The credit core CALLS INTO this layer (read-only for
`SystemDiscounts.getDiscountFor`, write-mostly for `Staking.depositFee` and
the `PointsSystem.award*` allowlist hooks) but the layer never calls back into
the credit core's mutating paths. The directional dependency is enforced at
the type level by giving each cross-organ peer a settable address (default
`address(0)`) instead of a constructor-bound coupling.

---

## 1. Governance

Solidity port of `specs/quint/organs/governance.qnt` (~436 lines), preserving
the Quint state machine while encoding Bug #1's fix (time-ordering after
expedited-extension).

### 1.1 Types

```solidity
enum ProposalStatus { Active, Pending, Passed, AmendmentDesired, Rejected, Executed, Expired }
enum VoteOption     { For, Against, Amend, Remove, Align }

struct ProposalMessage { address target; bytes data; }
struct Proposal {
    uint256 proposal_id; address submitter; ProposalStatus status;
    uint256 aligned_power; uint256 for_power; uint256 against_power;
    uint256 amendment_power; uint256 removal_power;
    uint64 start_time; uint64 end_time; uint64 delayed_end_time; uint64 expiration_time;
    bool expedited; bool expedited_extended;
    string title; string description; string link;
    ProposalMessage[] messages;
}
struct Config {
    uint256 minimum_total_stake;
    uint256 vesting_voting_power_multiplier;
    uint64  proposal_voting_period;
    uint64  expedited_proposal_voting_period;
    uint64  proposal_effective_delay;
    uint64  proposal_expiration_period;
    uint256 proposal_required_stake;
    uint256 proposal_required_quorum;     // DECIMAL_FRACTIONAL
    uint256 proposal_required_threshold;  // DECIMAL_FRACTIONAL
    bool    quadratic_voting;
}
```
Cites `Governance.sol:44-107`.

### 1.2 Quadratic-vote weighting

The per-vote weight applied at storage write time is
`q_power = quadratic_voting ? isqrt(voting_power) : voting_power` where
`isqrt` is the integer square root implemented in `MembraneMath.isqrt`. The
Lean theorem `IsqrtMonotone.isqrt_bounds` guarantees
`isqrt(x)² ≤ x < (isqrt(x)+1)²`; that bound is the only property the spec
relies on for the quadratic transform (`Governance.sol:521-525`).

**Time-weighting**: the capital-at-risk vote-weight framing
(`voteWeight = sqrt(usdValueAtRisk × timeStaked)` with
`usdValueAtRisk = transmuterTvlUSD + ltvDiscoTvlUSD`; see
`00-protocol-architecture.md` §3.8) is implemented externally —
`Governance` receives a pre-multiplied `voting_power` from each
caller; the contract neither knows nor enforces the time component
nor the oracle USD valuation beyond passive deference to
`Staking.votePower(user)` when `stakingVotingPower` is wired.
See §9.1.

### 1.3 State transitions

The proposal life-cycle:

```
                       Pending ──────aligned≥required_stake──────► Active
                          │                                           │
                          │ removeCompletedProposal                   │ endProposal
                          ▼                                           ▼
                       (deleted)                              {Passed, AmendmentDesired, Rejected}
                                                                    │
                                                                    │ executeProposal
                                                                    ▼
                                                                  Executed
                                                                    │
                                                                    │ removeCompletedProposal
                                                                    ▼
                                                                 (deleted)
```

Port-decision #1 (`Governance.sol:25-31`): `Pending → Active` is **atomic**
inside `castVote`. The EVM has no two-step "promotion" tick. When
`p.aligned_power >= config.proposal_required_stake` after a successful Align
vote on a Pending proposal, `_promotePending` flips `p.status = Active`,
moves the slot from `_pending → _proposals`, and emits `ProposalPromoted`
inside the same transaction (`Governance.sol:346-382`).

Port-decision #2 (Bug #1 fix, `Governance.sol:411-426`): when an expedited
proposal fails quorum and is being extended for the first time, both
`delayed_end_time` AND `expiration_time` are recomputed in lockstep with
`end_time`:

```
nowTs            := block.timestamp
newEnd           := nowTs + proposal_voting_period
newDelayedEnd    := newEnd + proposal_effective_delay
newExpiration    := newDelayedEnd + proposal_expiration_period
```

This preserves the time-ordering invariant
`start_time ≤ end_time ≤ delayed_end_time ≤ expiration_time` after the
extension. The Rust spec at `contracts/governance/src/contract.rs` only
updated `end_time`, which breaks the ordering and was the root of Bug #1.

### 1.4 Quorum and threshold (Quint:33% / 51%)

`MIN_QUORUM_PCT      = 33e16   ` (33%, `Governance.sol:113`)
`MIN_THRESHOLD_PCT   = 51e16   ` (51%, `Governance.sol:114`)
`MIN_VOTING_PERIOD_S = 1 days  ` (`Governance.sol:115`)
`MAX_VOTING_PERIOD_S = 14 days ` (`Governance.sol:116`)
`MAX_DELAY_S         = 1 days  ` (`Governance.sol:117`)
`MIN_EXPIRATION_S    = 1 days  ` (`Governance.sol:118`)
`MAX_EXPIRATION_S    = 14 days ` (`Governance.sol:119`)
`MIN_STAKE           = 1e9     ` (`Governance.sol:120`)
`MAX_STAKE           = 5e9     ` (`Governance.sol:121`)

`_validateConfig` (`Governance.sol:527-541`) clamps every field at the
constructor and at every `_applyConfigChange("governance.config")` call.
Any out-of-bounds field reverts `ConfigOutOfBounds`.

**Quorum math** at `endProposal`:

```
tv          = for_power + against_power + amendment_power + removal_power
quorum_num  = tv + aligned_power
ratio       = mulRatio(quorum_num, 1e18, total_voting_power)        // total_voting_power passed in
quorum_met  = (total_voting_power > 0) && ratio ≥ proposal_required_quorum
```

When quorum is met:
- if `tv == 0` (only aligned power present): `Rejected` (no decisive vote).
- else compute `forShare`, `amendShare`, `removeShare`:
  - `forShare    = mulRatio(for_power,                 1e18, tv)`
  - `amendShare  = mulRatio(for_power+amendment_power, 1e18, tv)`
  - `removeShare = mulRatio(removal_power,             1e18, tv)`
- decision tree (`Governance.sol:445-453`):
  - `passed`        if `forShare    ≥ required_threshold` → `Passed`
  - else `amendDes` if `amendShare  ≥ required_threshold` → `AmendmentDesired`
  - else `removed`  if `removeShare ≥ required_threshold` → `Rejected`
  - else                                                  → `Rejected`

### 1.5 Execution payload

`Proposal.messages = (address target, bytes data)[]`. At `executeProposal`,
the contract iterates the list, performing `target.call(data)` for each
entry and reverting `ExecutionFailed(i)` on the first failed dispatch
(`Governance.sol:467-483`). Partial execution is impossible: a single
revert rolls the entire transaction back.

The status mutation `p.status = Executed` happens BEFORE the calls
(`Governance.sol:474`) so re-entry through any callee cannot trigger a
second execution. Reentrancy is also gated by the contract-wide
`nonReentrant` modifier.

### 1.6 State variables (Governance)

| Slot | Type | Semantic | Initial | Mutators | Invariants |
|------|------|----------|---------|----------|------------|
| `config` | `Config` | Voting-period + quorum config | constructor arg | `_applyConfigChange("governance.config")` | `inv_quorum_threshold_bounded`, `inv_voting_period_bounded`, `inv_required_stake_bounded` |
| `proposal_count` | `uint256` | Monotone id counter | `0` | `submitProposal: pid = proposal_count + 1` | `inv_proposal_count_monotone` |
| `_proposals` | `mapping(uint256 => Proposal)` | Active+later-status proposals | `{}` | `submitProposal`, `_promotePending`, `castVote`, `endProposal`, `executeProposal`, `removeCompletedProposal` | `inv_active_above_threshold`, `inv_time_ordering`, `inv_executed_no_expired` |
| `isActive` | `mapping(uint256 => bool)` | Active membership flag | `{}` | mirrors `_proposals` keys | tracks `_proposals` |
| `_pending` | `mapping(uint256 => Proposal)` | Below-stake proposals | `{}` | `submitProposal`, `_promotePending` (delete), `removeCompletedProposal` | `inv_pending_below_threshold` |
| `isPending` | `mapping(uint256 => bool)` | Pending membership flag | `{}` | mirrors `_pending` keys | tracks `_pending` |
| `hasVoted` | `mapping(uint256 => mapping(address => bool))` | per-proposal voter registry | `{}` | `submitProposal` (records submitter), `castVote` | enforces no-double-vote |
| `stakingVotingPower` | `IStakingVotingPower` | Cross-organ live-power lookup | `address(0)` | `setStakingContract` (owner-only) | none on slot itself |

### 1.7 Entry points (Governance)

#### 1.7.1 `submitProposal(SubmitInput)`

- **Auth**: open (any caller).
- **Preconditions**:
  - `input.total_system_stake ≥ config.minimum_total_stake`
  - `input.submitter_voting_power > 0`
- **State writes**: `proposal_count += 1`; `_writeProposalSlot(pid, …)` populates either `_proposals[pid]` or `_pending[pid]` and the matching `isActive`/`isPending` flag; `hasVoted[pid][msg.sender] = true`.
- **External calls**: none.
- **Events**: `ProposalSubmitted`.
- **Failure modes**: `InsufficientTotalStake`, `ZeroVotingPower`.
- **Postcondition** (Bug #1 invariant): `start ≤ end ≤ delayed_end ≤ expiration` by construction (`Governance.sol:284-288`).

#### 1.7.2 `castVote(proposalId, vote, voting_power)`

- **Auth**: open.
- **Preconditions**:
  - `voting_power > 0`
  - `proposalId ∈ isActive ∪ isPending`
  - `msg.sender ≠ p.submitter`
  - `!hasVoted[proposalId][msg.sender]`
  - `now ≤ p.end_time`
  - `p.status ∈ {Active, Pending}`
  - if `p.status == Pending`, then `vote == Align`
- **State writes**: increments one of `p.{for,against,amendment,removal,aligned}_power` by `q_power`; sets `hasVoted = true`. If post-increment a Pending proposal's `aligned_power ≥ required_stake`, calls `_promotePending`.
- **External calls**: none.
- **Events**: `VoteCast`, possibly `ProposalPromoted`.
- **Failure modes**: `ZeroVotingPower`, `ProposalNotFound`, `SubmitterCannotVote`, `AlreadyVoted`, `VotingClosed`, `ProposalNotActiveOrPending`, `AlignOnlyForPending`.

#### 1.7.3 `endProposal(proposalId, total_voting_power)`

- **Auth**: open (anyone may close).
- **Preconditions**: `isActive[proposalId] && p.status == Active && now > p.end_time`.
- **State writes**: either extends (`p.expedited && !p.expedited_extended && !quorum_met` → recompute end/delayed_end/expiration, set `expedited_extended = true`) OR sets `p.status ∈ {Passed, AmendmentDesired, Rejected}`.
- **External calls**: none.
- **Events**: `ProposalExtended` or `ProposalEnded`.
- **Failure modes**: `ProposalNotFound`, `ProposalNotActiveOrPending`, `VotingNotEnded`.

#### 1.7.4 `executeProposal(proposalId)`

- **Auth**: open.
- **Preconditions**: `isActive[proposalId] && p.status == Passed && now ∈ [delayed_end_time, expiration_time]`.
- **State writes**: `p.status = Executed`.
- **External calls**: for each `m ∈ p.messages`: `m.target.call(m.data)`.
- **Events**: `ProposalExecuted`.
- **Failure modes**: `ProposalNotFound`, `ProposalNotPassed`, `TooEarlyToExecute`, `ExpiredProposal`, `ExecutionFailed(i)`.

#### 1.7.5 `removeCompletedProposal(proposalId)`

- **Auth**: open, conditioned on `expired ∨ rejected ∨ by_submitter ∨ isExpiredStatus`.
- **State writes**: deletes the slot in either `_proposals`/`_pending` plus the membership flag.

#### 1.7.6 `setStakingContract(address)` — owner only.

#### 1.7.7 `_applyConfigChange("governance.config", abi.encode(Config))` — timelock path via `MembraneAccessControl.executeConfigChange`.

### 1.8 Invariants (Governance)

⟦G1⟧ **inv_proposal_count_monotone** `(cheap, revert)` — `proposal_count` never decreases. Witnessed by `submitProposal` being the sole writer with `pid = proposal_count + 1`.

⟦G2⟧ **inv_pending_below_threshold** `(ghost, log)` — every key in `_pending` has `p.status == Pending ∧ p.aligned_power < required_stake`. Enforced at write site: `_promotePending` removes the key as soon as the threshold is met.

⟦G3⟧ **inv_active_above_threshold** `(ghost, log)` — every Active key has `p.aligned_power ≥ required_stake`. Holds by construction in `submitProposal` (sets Active iff threshold met) and `_promotePending`.

⟦G4⟧ **inv_no_self_voting** `(ghost, log)` — for any vote `v` with `v.option ≠ Align`, the submitter of `v.proposalId` is not `v.voter`. Enforced by `castVote`'s `SubmitterCannotVote` precondition.

⟦G5⟧ **inv_executed_no_expired** `(ghost, log)` — every Executed proposal has `expiration_time ≥ delayed_end_time`. Library-level lifting accepts the weakened well-formedness consequence (`GovernanceInvariants.sol:133-142`); the strict `now ≤ expiration_time` is enforced at `executeProposal`.

⟦G6⟧ **inv_time_ordering** `(ghost, log)` — `∀ p. start ≤ end ≤ delayed_end ≤ expiration`. Bug #1 fix encodes this for extended proposals.

⟦G7⟧ **inv_quorum_threshold_bounded** `(cheap, revert)` — `33e16 ≤ quorum ≤ 1e18 ∧ 51e16 ≤ threshold ≤ 1e18`. Enforced at `_validateConfig`.

⟦G8⟧ **inv_voting_period_bounded** `(cheap, revert)` — both periods in `[1 days, 14 days]`.

⟦G9⟧ **inv_required_stake_bounded** `(cheap, revert)` — `required_stake ∈ [1e9, 5e9]`.

⟦G10⟧ **inv_owner_governance_distinct** `(cheap, revert)` — `owner ≠ governance` (`MembraneAccessControl` invariant).

⟦G11⟧ **inv_no_unilateral_capital_loss_path_GOV** — composite of G7+G8+G9+G10.

**Runtime status**: Governance has NO `_checkInvariants()` defensive call (`Governance.sol:36-38`); the library predicates run only from the Foundry handler. Function-local revert paths (`_validateConfig`, the precondition battery in each entry) maintain the cheap invariants without a tail call.

---

## 2. Staking

Solidity port of `specs/quint/organs/staking.qnt` plus the audit ST-1 fix
(new-staker overpay) and Bug #2 fix (Restake double-count).

### 2.1 State variables (Staking)

| Slot | Type | Semantic | Initial | Mutators |
|------|------|----------|---------|----------|
| `config` | `Config` | Unbonding period, lock ceiling, max commission, vesting-rev multiplier, peer addresses | constructor arg | `_applyConfigChange("staking.*")` |
| `stakingTotals.stakers` | `uint256` | Sum of stake amounts | `0` | `stake` (+amount), `withdrawMatured` (-amount) |
| `stakingTotals.vestingContract` | `uint256` | Vesting-contract weighted balance | `0` | (set externally by config or future calls) |
| `_deposits[user]` | `StakeDeposit[]` | Append-only deposit list | `[]` | `stake` (push), `unstake` (mark), `restake` (unmark), `withdrawMatured` (swap-and-pop), `lock`, `refreshLock` |
| `accFeePerUnit[denom]` | `uint256` | Per-MBRN rate accumulator | `0` | `depositFee` (+= perUnit) |
| `lastIdx[user][i][denom]` | `uint256` | Per-deposit snapshot for delta accrual | `0` (or `accFeePerUnit[denom]` after ST-1 fix at stake time) | `stake` (initialize), `claimRewards` (advance) |
| `seenDenoms` | `address[]` | First-observation ordered registry | `[]` | `depositFee` (push on first sight) |
| `denomSeen[denom]` | `bool` | Membership flag | `false` | `depositFee` |
| `mbrn` | `IMintableBurnableERC20` (immutable) | MBRN token | constructor arg | — |
| `revenueDistributor` | `IRevenueDistributor` | Settable hook | `address(0)` | `setRevenueDistributor` (owner) |

Cites `Staking.sol:64-141`.

### 2.2 StakeDeposit + Lock

```solidity
struct Lock {
    uint64 lockedUntil;        // absolute timestamp
    uint64 perpetualLockDays;  // 0 == not perpetual
    uint64 intendedLockDays;   // RefreshLock target
    bool   isLocked;
}
struct StakeDeposit {
    uint256 amount;
    uint64  stakeTime;
    uint64  unstakeStartTime;  // 0 == not unbonding
    Lock    locked;
}
```
Cites `Staking.sol:74-86`.

### 2.3 Per-MBRN-staked rate trick

Replaces Quint's append-only `FEE_EVENTS` list with a Compound/MasterChef-
style accumulator:

```
weighted_total  = stakingTotals.stakers
                + mulRatio(stakingTotals.vestingContract,
                           config.vestingRevMultiplier,
                           1e18)
perUnit         = (weighted_total == 0) ? 0
                                        : mulRatio(amount, 1e18, weighted_total)
accFeePerUnit[denom] += perUnit
```
Cites `Staking.sol:374-389`.

A staker's per-deposit reward for `denom`:

```
reward_i  = mulRatio(deposits[user][i].amount,
                     accFeePerUnit[denom] - lastIdx[user][i][denom],
                     1e18)
claimed   = Σᵢ reward_i
lastIdx[user][i][denom] := accFeePerUnit[denom]   ∀i with reward_i > 0
```
Cites `Staking.sol:402-416`.

**ST-1 fix** (`Staking.sol:239-255`): in `stake`, after pushing the deposit
the contract walks `seenDenoms` and snapshots
`lastIdx[user][depositIdx][denom] = accFeePerUnit[denom]` for every denom
ever observed. Without this snapshot a fresh staker would see `lastIdx == 0`
and earn the entire pre-stake fee history on first claim — a flash-stake
exploit. The cost is `O(K)` per stake where `K = |seenDenoms|` (bounded by
the protocol fee-denom set; typically just CDT).

**Note** (remaining new-entrant corner, `Staking.sol:55-58`): a staker who
enters between two `depositFee` calls on a denom they had not previously
seen still earns the pre-stake delta for that denom. Closing this corner
requires `O(K_total)` work on stake; deferred until the denom set
stabilizes.

### 2.4 Bug #2 fix (Restake double-count)

Rust `contracts/staking/src/contract.rs:1362-1446` increments
`staking_totals.stakers` on Restake even though Unstake never decremented
it. A round-trip (`stake → unstake → restake → unstake → restake`) inflates
totals.

Port fix (`Staking.sol:323-333`): `Restake` clears `unstakeStartTime` on
every deposit; **totals untouched**. The Quint spec inherits the bug
(`organs/staking.qnt:298` comment); the regression scenario is encoded in
`test/regression/Bug02.t.sol`.

### 2.5 votePower view (Governance)

`votePower(user)` (`Staking.sol:466-474`) sums each deposit's `amount` if
`unstakeStartTime == 0 ∨ perpetualLockDays > 0`. A deposit that has entered
unbonding loses its vote weight UNLESS it is perpetually locked
(perpetually-locked deposits cannot enter unbonding in the first place, but
the predicate is written symmetrically).

`totalUserStake(user)` (`Staking.sol:460-462`) sums every deposit's amount,
in-flight unbonding included. The peer interface:

- `IStakingVotingPower.votingPowerOf(voter)` — Governance pulls this when wired (`Governance.sol:14-17`).

(Phase O Stream 7: SystemDiscounts no longer reads from Staking. The
`userMbrnStake` / `totalMbrnSupply` cross-organ views are no longer
consumed on-chain; the Rust contract's consolidated "user MBRN
holdings" semantic is now moot from a discount-oracle standpoint.)

### 2.6 Entry points (Staking)

#### 2.6.1 `stake(target, amount, lockOpt)`

- **Auth**: open.
- **Preconditions**: `amount ≥ MIN_STAKE (1e6)`; `_validateLock(lockOpt, now)` (`Staking.sol:570-581`).
- **State writes**: pulls `amount` MBRN from `msg.sender` via `Tokenfactory.pull`; pushes a `StakeDeposit{amount, now, 0, lockOpt}` onto `_deposits[user]` where `user = target == address(0) ? msg.sender : target`; `stakingTotals.stakers += amount`; for each `dn ∈ seenDenoms` initializes `lastIdx[user][depositIndex][dn] = accFeePerUnit[dn]`.
- **External calls**: `mbrn.transferFrom(msg.sender, this, amount)`.
- **Events**: `Staked`.
- **Failure modes**: `StakeBelowMin`, `LockExceedsCeiling`, `PerpetualExceedsCeiling`.
- **Postcondition (rate-trick invariant)**: ∀ post-stake `claimRewards`, the user's claim for any `denom` ∈ seenDenoms reflects ONLY the post-stake delta.

#### 2.6.2 `unstake(mbrnAmount, hasActiveGovernanceLock)`

- **Auth**: open (caller's own deposits only).
- **Preconditions**: `!hasActiveGovernanceLock`; `_deposits[msg.sender].length > 0`; `reqAmount > 0`; `reqAmount ≤ totalUserStake(msg.sender)`.
- **State writes**: for every deposit not perpetually locked, set `unstakeStartTime = now` if currently zero. Note: `mbrnAmount` selects how much *intent* the user expresses; the actual unbonding is marked across all eligible deposits in order (the Quint spec's amount-limit clause is preserved in the Foundry handler check).
- **Events**: `UnstakeStarted`.
- **Failure modes**: `GovernanceLockActive`, `NoStake`, `ZeroAmount`, `AmountExceedsStake`.

#### 2.6.3 `withdrawMatured()`

- **Auth**: open (caller only).
- **Preconditions**: at least one deposit has `unstakeStartTime ≠ 0 ∧ unstakeStartTime + unstakingPeriodS ≤ now`.
- **State writes**: for every matured deposit, accumulate `withdrawn += d.amount` then swap-and-pop from `_deposits[msg.sender]`; `stakingTotals.stakers -= withdrawn`; transfer `withdrawn` MBRN to caller.
- **External calls**: `mbrn.transfer(msg.sender, withdrawn)` via `Tokenfactory.send`.
- **Events**: `Withdrawn`.
- **Failure modes**: `UnbondingNotElapsed`.
- **Postcondition**: the Quint spec collapses unstake+withdraw into one action with monotone totals; the port follows Rust semantics and decrements at finalize-time. The two-step is necessary for on-chain correctness (deposits keep their MBRN custody until unbonding elapses).

#### 2.6.4 `restake()`

- **Auth**: open.
- **State writes**: for every deposit with `unstakeStartTime ≠ 0`, set `unstakeStartTime = 0`. Totals untouched (Bug #2 fix).
- **Events**: `Restaked`.

#### 2.6.5 `depositFee(denom, amount)`

- **Auth**: allowlist — `msg.sender ∈ {revenueDistributor, positionsContract, auctionContract}` (`Staking.sol:351-356`).
- **Preconditions**: `amount > 0`; `denom ≠ address(0)`.
- **State writes**:
  - If `!denomSeen[denom]`: `denomSeen[denom] = true; seenDenoms.push(denom)`.
  - `accFeePerUnit[denom] += perUnit` (formula in §2.3).
- **Events**: `FeeDeposited`.
- **Reentrancy**: deliberately NOT `nonReentrant` — intra-protocol callback gated by allowlist. Marking it `nonReentrant` would deadlock the fee cascade from RevenueDistributor.

#### 2.6.6 `claimRewards(denom, sendTo)`

- **Auth**: open (caller's own).
- **Preconditions**: `_deposits[msg.sender].length > 0`.
- **State writes**: per-deposit `lastIdx` advanced; `claimed` accumulated.
- **External calls**: implicitly through `Tokenfactory` if rewards are minted/transferred (current implementation accumulates the value but does not transfer — the spec leaves the transfer step to the calling pipeline / future wiring; see PR-checklist item).
- **Events**: `RewardsClaimed`.

#### 2.6.7 `lock(lockOpt)`

- **State writes**: for every deposit with `!locked.isLocked`, set `locked = lockOpt`.
- **Failure modes**: `NoStake`, `LockExceedsCeiling`, `PerpetualExceedsCeiling`.

#### 2.6.8 `refreshLock(user)` — permissionless

- **Auth**: open — anyone may pay gas to refresh.
- **State writes**: for every deposit with `locked.isLocked ∧ intendedLockDays > 0`: `lockedUntil = now + intendedLockDays * 86400`.

#### 2.6.9 `setRevenueDistributor(addr)` — owner only.

#### 2.6.10 `_applyConfigChange(fieldId, abi)` — timelock path covering `staking.{unstaking_period_s, lock_duration_ceiling_s, max_commission_rate, vesting_rev_multiplier, positions_contract, auction_contract, vesting_contract}` (`Staking.sol:496-523`).

### 2.7 Invariants (Staking)

⟦S1⟧ **inv_totals_match_staked** `(ghost, log)` — `stakingTotals.stakers == Σ_user Σ_i _deposits[user][i].amount`. Held by `stake +=`, `withdrawMatured -=`, never written elsewhere.

⟦S2⟧ **inv_min_stake_per_deposit** `(ghost, log)` — every deposit `d.amount ≥ MIN_STAKE`. Held by `stake`'s `StakeBelowMin` check.

⟦S3⟧ **inv_lock_within_ceiling_inv** `(ghost, log)` — every locked deposit has `lockedUntil ≤ stakeTime + lockDurationCeilingS`. Held by `_validateLock`.

⟦S4⟧ **inv_unstaking_period_floor** `(cheap, revert, wired)` — `unstakingPeriodS ≥ MIN_UNBONDING_PERIOD_S (7 days)`. Wired into every state-changing external (`Staking.sol:543-545`).

⟦S5⟧ **inv_max_commission_capped** `(cheap, revert, wired)` — `maxCommissionRate ≤ 1e18`.

⟦S6⟧ **inv_delegations_bidirectional** — reserved (delegation not yet ported).

⟦S7⟧ **inv_fee_event_rates_nonneg** — uint256 tautology; library returns `true` unconditionally.

⟦S8⟧ **inv_owner_governance_distinct** `(cheap, revert, wired)`.

⟦S9⟧ **inv_no_unilateral_capital_loss_path_ST** — composite of S4+S5+S8.

**Runtime status**: wired via `_checkInvariants()` (`Staking.sol:533-561`). Tail-called after `stake`, `unstake`, `withdrawMatured`, `restake`, `depositFee`, `claimRewards`, `lock`, `refreshLock`, `setRevenueDistributor`, `_applyConfigChange`.

---

## 3. Vesting

Solidity port of `specs/quint/organs/vesting.qnt`. Three MINT paths are kept
separate for auditability — a recipient could conceivably have both an
`Allocation` (legacy cliff+linear) and one or more `VestingSchedule`s
(transmutation, per-week bucketed) attached; the founder path (§3.7,
PORT-ONLY) is a supply-proportional third mechanism with its own state.

### 3.1 Three parallel mint paths

| Path | Source | Trigger | Mint target |
|------|--------|---------|-------------|
| Legacy `Allocation` | Owner / top-up caller via `addAllocation` | Recipient calls `withdrawUnlocked` | Recipient |
| Transmutation `VestingSchedule[week]` | `neutronProxy` via `addVestedTransmutation` | Recipient calls `withdrawVestedUnlocked` | Recipient |
| Founder proportional vest (§3.7, PORT-ONLY) | Constructor (`founder_` arg) | Founder calls `withdrawFounderUnlocked` | Founder |

Both paths share the unlock curve `_unlockedAmount`:

```
elapsed   = now - start
cliff_s   = vp.cliff_days * 86400
linear_s  = vp.linear_days * 86400
if elapsed < cliff_s:                        return 0
sinceCliff = elapsed - cliff_s
if linear_s == 0 || sinceCliff ≥ linear_s:   return max(total - withdrawn, 0)
unlocked = mulRatio(total, sinceCliff, linear_s)
return max(unlocked - withdrawn, 0)
```
Cites `Vesting.sol:582-602`.

### 3.2 Transmutation invariant

```
inv_transmutation_balance := oldMbrnReceived ≥ mintedMbrn
                             ∧ oldMbrnReceived - mintedMbrn == totalOldMbrn
```

Maintained by:
- `addVestedTransmutation`: `oldMbrnReceived += a; totalOldMbrn += a` (`Vesting.sol:345-346`)
- `withdrawVestedUnlocked`: `mintedMbrn += u; totalOldMbrn -= u` (`Vesting.sol:387-388`)

Both transmutation-path entries are guarded by the `verifyTransmutationBalance` modifier (`Vesting.sol:182-190`) which evaluates the invariant on entry — function-local precondition per master plan.

### 3.3 State variables (Vesting)

| Slot | Type | Semantic | Initial | Mutators |
|------|------|----------|---------|----------|
| `total_allocation_cap` | `uint256` | Cap on `Σ Allocation.amount` | constructor arg | `_applyConfigChange("vesting.total_allocation_cap")` |
| `mbrn` | `IERC20` (immutable) | MBRN token | constructor arg | — |
| `neutronProxy` | `address` | Transmutation gate | `address(0)` | `setNeutronProxy` |
| `stakingContract` | `IStakingClaimer` | Staking forwarder | `address(0)` | `setStakingContract` |
| `governanceContract` | `IGovernanceForwarder` | Governance forwarder | `address(0)` | `setGovernanceContract` |
| `recipients` | `address[]` | Ordered recipient list | `[]` | `addRecipient`, `removeRecipient` |
| `isRecipient[r]` | `bool` | Membership flag | `false` | mirrors `recipients` |
| `_allocations[r]` | `Allocation` | Per-recipient legacy alloc | `{exists: false}` | `addAllocation`, `withdrawUnlocked` |
| `totalAllocated` | `uint256` | Σ `Allocation.amount` | `0` | `addAllocation` |
| `_schedules[r][weekId]` | `VestingSchedule` | Per-week transmutation schedule | `{exists: false}` | `addVestedTransmutation`, `withdrawVestedUnlocked` |
| `_scheduleWeeks[r]` | `uint64[]` | Per-recipient week registry | `[]` | append on first schedule for week |
| `oldMbrnReceived` | `uint256` | Σ all `amountToMint` | `0` | `addVestedTransmutation` |
| `mintedMbrn` | `uint256` | Σ minted via transmutation path | `0` | `withdrawVestedUnlocked` |
| `totalOldMbrn` | `uint256` | `oldMbrnReceived - mintedMbrn` | `0` | both transmutation paths |
| `founder` | `address` | Founder-path claimant (§3.7); zero ⇒ disabled | constructor arg | 2-step `proposeFounderTransfer`/`acceptFounderTransfer` |
| `pendingFounder` | `address` | Pending founder rotation | `address(0)` | founder transfer pair |
| `founderVestStart` | `uint64` | Vest-curve origin, stamped at construction | `block.timestamp` (when founder ≠ 0) | — |
| `founderMinted` | `uint256` | Σ minted via founder path | `0` | `withdrawFounderUnlocked` |
| `founderVestFinalized` | `bool` | Entitlement frozen at the 4-year end | `false` | `finalizeFounderVest` (once) |
| `founderFinalEntitlement` | `uint256` | Frozen cumulative mint ceiling | `0` | `finalizeFounderVest` (once) |

### 3.4 Entry points (Vesting)

| Entry | Auth | State writes | Failure modes |
|-------|------|--------------|---------------|
| `addRecipient(r)` | owner | `isRecipient[r] = true; recipients.push(r)` | `ZeroAddress`, `RecipientAlreadyExists` |
| `removeRecipient(r)` | owner | swap-and-pop `recipients`; clear flag | `RecipientNotFound`, `RecipientHasAllocation` |
| `addAllocation(r, amount, vp_provided, vp)` | owner (if vp_provided) / any (top-up) | mutate `_allocations[r]`; `totalAllocated += amount` | `ZeroAmount`, `RecipientNotFound`, `NotOwner`, `AllocationCapExceeded` |
| `withdrawUnlocked()` | recipient | `_allocations[msg.sender].amount_withdrawn += unlocked`; `Tokenfactory.mint(mbrn, msg.sender, unlocked)` | `RecipientNotFound`, `NoAllocation`, `NothingUnlocked` |
| `addVestedTransmutation(r, amountToMint, vp)` | `neutronProxy` only | mutate `_schedules[r][weekId]`; bump transmutation counters | `NeutronProxyNotSet`, `NotNeutronProxy`, `ZeroAddress`, `ZeroAmount`, transmutation invariant |
| `withdrawVestedUnlocked()` | recipient | fold across `_scheduleWeeks[msg.sender]`, mint `totalUnlocked`; `mintedMbrn += totalUnlocked`, `totalOldMbrn -= totalUnlocked` | `NeutronProxyNotSet`, `NothingUnlocked`, transmutation invariant |
| `withdrawFounderUnlocked()` | `msg.sender == founder` | auto-finalize at/after end; `founderMinted += unlocked`; `Tokenfactory.mint(mbrn, founder, unlocked)` | `FounderNotSet`, `NotFounder`, `NothingUnlocked`, `InvariantViolation_inv_founder_minted_under_ratio` (pre-finalize) |
| `finalizeFounderVest()` | anyone (permissionless crank) | `founderFinalEntitlement = max(⌊9%·basis⌋, founderMinted)`; `founderVestFinalized = true` | `FounderNotSet`, `FounderVestAlreadyFinalized`, `FounderVestNotEnded` |
| `proposeFounderTransfer(a)` | founder | `pendingFounder = a` | `FounderNotSet`, `NotFounder`, `ZeroAddress` |
| `acceptFounderTransfer()` | pending founder | `founder = pendingFounder; pendingFounder = 0` | `NotPendingFounder` |
| `claimFeesForContract()` | open | none locally | `StakingNotSet` |
| `claimFeesForRecipient()` | recipient | none locally | `RecipientNotFound`, `StakingNotSet` |
| `submitProposal(title, desc)` | recipient | none locally | `RecipientNotFound`, `GovernanceForwarderNotSet` |
| `castVote(proposalId)` | recipient | none locally | `RecipientNotFound`, `GovernanceForwarderNotSet` |
| `setNeutronProxy(addr)` | owner | `neutronProxy = addr` | — |
| `setStakingContract(addr)` | owner | `stakingContract = IStakingClaimer(addr)` | — |
| `setGovernanceContract(addr)` | owner | `governanceContract = IGovernanceForwarder(addr)` | — |
| `_applyConfigChange("vesting.total_allocation_cap")` | timelock | clamp + assign | `AllocationCapExceeded` if `newCap < totalAllocated` |

### 3.5 Cross-organ forwarders

- `claimFeesForContract` → `stakingContract.claimRewards(address(this))` — accrues staking rewards for the vesting contract itself.
- `claimFeesForRecipient` → `stakingContract.claimRewards(msg.sender)` — accrues rewards on behalf of the recipient.
- `submitProposal` → `governanceContract.submitProposalOnBehalf(msg.sender, title, description)`.
- `castVote` → `governanceContract.castVoteOnBehalf(msg.sender, proposalId)`.

Until each peer is wired (Phase D), the forwarders revert (`StakingNotSet`,
`GovernanceForwarderNotSet`).

### 3.6 Invariants (Vesting)

⟦V1⟧ **inv_total_allocation_under_cap** `(cheap, revert, wired)` — `totalAllocated ≤ total_allocation_cap`.

⟦V2⟧ **inv_amount_withdrawn_under_amount** `(ghost, log)` — every `Allocation` satisfies `amount_withdrawn ≤ amount`. Enforced at write site by `_unlockedAmount`'s floor + saturating subtract (`Vesting.sol:583-602`).

⟦V3⟧ **inv_schedule_withdrawn_under_total** `(ghost, log)` — identical predicate over `VestingSchedule`.

⟦V4⟧ **inv_transmutation_balance** `(cheap, revert, wired)` — see §3.2.

⟦V5⟧ **inv_owner_governance_distinct** `(cheap, revert, wired)`.

⟦V6⟧ **inv_no_unilateral_capital_loss_path_VS** — composite of V1+V5.

⟦V7⟧ **inv_founder_minted_under_ratio** `(cheap, revert, CLAIM-SITE ONLY, pre-finalize)` — `founderMinted ≤ ⌊9% · (totalSupply − founderMinted)⌋`, checked only at the tail of `withdrawFounderUnlocked` while the vest is un-finalized (`Vesting.sol:479-518`, predicate `VestingInvariants.sol:104`). NOT in the global `_checkInvariants()` tail: an external `BURNER_ROLE` burn can shrink the basis and transiently break the bound with no founder action. The burn-robust ghost form (`founderMinted ≤ max over claims of the floored entitlement`) lives in the L5 handler suite (`invariant_founder_minted_under_max_basis`) and in `quint/organs/vesting.qnt` (`inv_founder_minted_under_max_basis`).

⟦V8⟧ **inv_founder_start_set** `(cheap, revert, wired)` — `founder ≠ 0 ⇒ founderVestStart ≠ 0` (`VestingInvariants.sol:114`); joins the global `_checkInvariants()` tail.

⟦V9⟧ **inv_founder_minted_under_final** `(cheap, revert, wired post-finalize)` — `founderVestFinalized ⇒ founderMinted ≤ founderFinalEntitlement` (`VestingInvariants.sol:128`). Burn-robust (the ceiling is a fixed IOU), so unlike ⟦V7⟧ it lives in the global `_checkInvariants()` tail, guarded by the finalized flag. Quint: `inv_founder_final_frozen`.

**Runtime status**: wired via `_checkInvariants()` (`Vesting.sol:547-580`); transmutation invariant also fires on entry via the `verifyTransmutationBalance` modifier.

### 3.7 Founder proportional vest (PORT-ONLY)

No Rust analogue. MBRN has no hard max supply (the debt auction may mint past
the soft cap), so the founder allocation is supply-PROPORTIONAL rather than a
fixed amount: over 4 years the founder vests linearly toward at most **9% of
the non-founder supply basis**.

**Unlock formula** (`unlockedFounderFor`, `Vesting.sol:728-746`):

```
if founderVestFinalized:
    claimable = sat_sub(founderFinalEntitlement, founderMinted)   # FROZEN
else:
    elapsed  = min(now - founderVestStart, FOUNDER_VEST_DURATION_S)   # INCLUSIVE clamp
    basis    = sat_sub(totalSupply, founderMinted)                    # excludes founder mints
    entitled = mulRatio(basis, FOUNDER_VEST_RATIO · elapsed,
                        DECIMAL_FRACTIONAL · FOUNDER_VEST_DURATION_S)  # ONE floor, 512-bit mulDiv
    claimable = sat_sub(entitled, founderMinted)
```

Constants (`Constants.sol`, pinned in `test/Constants.t.sol`):
`FOUNDER_VEST_RATIO = 9e16`, `FOUNDER_VEST_DURATION_S = 1460 days = 126_144_000 s`,
`FOUNDER_REVENUE_RATIO = 1e16` (used by RevenueDistributor STEP D-2.5, see
`02-tranche-disco-revenue.md`).

**Key properties** (proved in unit/fuzz + L5; mirrored in
`quint/organs/vesting.qnt` `WithdrawFounderUnlocked` / `ExternalSupplyChange`):

- **Basis invariance under own claims.** A claim of `c` grows `totalSupply`
  and `founderMinted` by the same `c`, so `basis` is unchanged and an
  immediate re-claim yields 0 (`NothingUnlocked`). Claim frequency gains
  nothing while the basis is non-decreasing; floor dust (≤ 1 wei per claim)
  is deferred to the next claim, never lost.
- **9% is of the BASIS, not total supply.** At the fixed point the founder
  holds `0.09/1.09 ≈ 8.26%` of total supply. Intentional — do not "fix".
- **Burns clamp, never claw back.** If the basis shrinks below the level
  backing prior claims, `claimable = 0` until external growth catches up.
  Consequence: with a non-monotone basis the founder can ratchet at basis
  peaks — bounded by the ghost invariant `founderMinted ≤ 9% · max over
  claims of (v·basis)` (burns are governance-gated `BURNER_ROLE`).
- **Frozen at the 4-year end.** The vest total does NOT grow past the end:
  the PERMISSIONLESS `finalizeFounderVest()` crank
  (`Vesting.sol:520-541`), callable at/after `founderVestStart + 4y`,
  freezes `founderFinalEntitlement = max(⌊9% · basis⌋, founderMinted)` at
  the crank moment. Post-finalize: `claimable = founderFinalEntitlement −
  founderMinted` — a fixed IOU, immune to later supply growth AND burns.
  Claims at/after the end AUTO-finalize first, so the founder can never
  claim from a rebased basis past the end. Between the end and the crank
  the entitlement still rebases — cranking promptly is in the protocol's
  interest and anyone may do it (same permissionless-crank pattern as
  `flushHeld` / `ExecuteRevenueDistribution`). The REVENUE skim (1%,
  RevenueDistributor) independently auto-expires at the same instant
  (strict `<` at `founderVestStart + 4y`).
- **Cap exclusion.** The founder path does NOT consume
  `total_allocation_cap`: that cap bounds the fixed-amount `totalAllocated`
  ledger, while the founder entitlement is supply-relative (folding it in
  would brick claims once supply outgrows cap headroom or force perpetual
  governance cap raises). Precedent: the transmutation path also mints
  outside the cap. Bounded instead by ⟦V7⟧ + the ghost max-basis invariant.

**Key rotation**: 2-step `proposeFounderTransfer` / `acceptFounderTransfer`
(`Vesting.sol:544-560`), mirroring `MembraneAccessControl`'s owner transfer —
compromised-key recovery without governance involvement.

**Verification obligations**:

- VO-V-7 `(arithmetic)` — unlock formula floor/clamp correctness: unit
  boundary tests (`test_FounderUnlock_*`) + `testFuzz_FounderClaim_NeverExceedsRatioAtClaim` (10k runs via CI fuzz profile).
- VO-V-8 `(arithmetic)` — claim-schedule independence WITHIN the vest
  window: `testFuzz_FounderClaim_ScheduleIndependent` (dual-instance
  differential; past the end the freeze intentionally breaks the property).
- VO-V-9 `(state-machine)` — L5 ghosts: monotone `founderMinted`, max-basis
  bound, post-claim-zero, founder-balance == founderMinted, frozen-ceiling
  bound (`test/invariants/VestingInvariants.t.sol`).
- VO-V-10 `(state-machine)` — finalize freeze semantics: one-shot, gated at
  the end, permissionless, auto-finalize on claim, growth/burn immunity
  post-freeze, min-clamp to `founderMinted`
  (`test_FinalizeFounderVest_*`, `test_FounderVest_Frozen*`,
  `test_WithdrawFounder_AutoFinalizesAtEnd`).

---

## 4. Acquisition

Solidity port of `specs/quint/organs/acquisition.qnt` — the adaptive MBRN
emission window with efficiency clamping, bump-rate feedback into CDP, and
the Disco-routing path that preserves clawback semantics until the cliff.

### 4.1 State variables (Acquisition)

| Slot | Type | Semantic |
|------|------|----------|
| `_protocolConfig` | `ProtocolConfig` | transmuter/disco/neutron/cdp/staking/discounts/mbrn-denom addresses + window periods + cliff |
| `currentWindowId` | `uint256` | monotone window counter |
| `_currentAcquisitionWindow` | `AcquisitionWindow` | `{window_id, start_time, deposit_end, withdrawal_end, deposit_period_days, total_deposit_amount, acquisition_budget}` |
| `_acquisitionConfig` | `AcquisitionConfigParams` | rate ceilings, bump increments, efficiency thresholds |
| `_acquisitionState` | `AcquisitionModelState` | `{current_acquisition_rate, accrued_pool, last_accrual_time, pool_maxed, bump_rate, last_bump_time, window_timers_started, first_deposit_time_set, first_deposit_time, deposit_event_count, total_new_deposits, last_mutation_efficiency_set, last_mutation_efficiency, last_mutation_time_set, last_mutation_time, efficiency_clamped}` |
| `acquisitionHistoryLen` | `uint256` | capped at 365 (Quint `ACQUISITION_HISTORY_CAP`) |
| `_userDeposits[key]` | `AcquisitionDeposit` | `key = keccak256(abi.encode(user, windowId))` |
| `_userDepositExists[key]` | `bool` | membership flag |
| `_userIntents[user]` | `MbrnIntentOption[]` | per-user intent split list |
| `mbrn` | `IERC20` (immutable) | MBRN token |

Cites `Acquisition.sol:155-201`.

### 4.2 Lazy-timer flag

Port-decision #1 (`Acquisition.sol:43-48`): the `window_timers_started` flag
is a plain `bool` (default `false`) set by the **first deposit**. This
replaces the Rust MAX-sentinel pattern (initialize `deposit_end` to
`u64::MAX`, then overwrite on first deposit). On entry to `submitDeposit`:

```
first := !_acquisitionState.window_timers_started
if first:
    depEnd := now + pc.deposit_period_days * 86_400
    wdEnd  := depEnd + pc.withdrawal_period_days * 86_400
    s.first_deposit_time_set := true
    s.first_deposit_time     := now
else:
    depEnd := _currentAcquisitionWindow.deposit_end
    wdEnd  := _currentAcquisitionWindow.withdrawal_end
    require now ≤ depEnd
s.window_timers_started := true
```
Cites `Acquisition.sol:343-370`.

This guarantees `inv_first_deposit_starts_timers`: `window_timers_started ⇒ first_deposit_time_set`.

### 4.3 Three explicit address params on submitDeposit → Disco

Port-decision #2 (`Acquisition.sol:25-37`): `submitDeposit` exposes three
`address` params — `recipient`, `manager`, `affiliate`. Each is either a
non-zero address or `address(0)` ("None"). The Quint spec used
`Option[(Addr, Addr)]` tuple-of-options; flattening to three params is more
EVM-natural and removes ambiguity at the call site.

The forward to Disco fires iff any of the three is non-zero:

```
if recipient != 0 || manager != 0 || affiliate != 0:
    require pc.ltv_disco_contract != 0           else revert NoDiscoConfigured
    ILtvDiscoForAcquisition(pc.ltv_disco_contract).depositOnBehalf(
        pc.deposit_token, slot=0, amount, recipient, manager, affiliate)
```
Cites `Acquisition.sol:395-404`.

### 4.4 Clawback semantics

From `Quint:Withdraw` (lines 352-399), preserved verbatim
(`Acquisition.sol:413-446`):

```
isAfterWithdrawalPeriod := now > _currentAcquisitionWindow.withdrawal_end
beforeCliff             := now < d.vested_at
hasDisco                := d.disco_deposit_id_set
clawback                := hasDisco ∧ isAfterWithdrawalPeriod ∧ beforeCliff
```

When `clawback` is true, the implied MBRN claim is burned. The Quint spec
emits `Msg_Tokenfactory_Burn({amount: 0, …})`, which the Tokenfactory
library rejects; the Solidity port mirrors by skipping the call when the
implied burn amount is zero.

### 4.5 Entry points (Acquisition)

| Entry | Auth | Preconditions | State writes | Postconditions |
|-------|------|---------------|--------------|----------------|
| `startAcquisitionWindow()` | owner | — | `currentWindowId += 1`; reset window struct + per-window state; lazy timers off | `inv_window_id_monotone`, `inv_first_deposit_starts_timers` |
| `submitDeposit(amount, intents, recipient, manager, affiliate)` | open | `amount ≥ minimum_deposit`; if intents nonempty: ratio sum ∈ `[999e15, 1001e15]`; if not first deposit: `now ≤ depEnd` | mutate window total, state, deposit record; optionally forward to Disco | `inv_intent_ratios_well_formed`, `inv_first_deposit_starts_timers` |
| `withdraw(amount)` | owner of deposit | deposit exists; `amount ≤ d.amount` | shrink window total; shrink or delete deposit; emit clawback flag | `inv_total_deposits_nonneg` |
| `accruePool(newAccrued, newRate, newBumpRate, poolMaxed)` | open (keeper) | `newRate ≤ max_bump_rate ∨ newRate ≤ current_acquisition_rate`; `newBumpRate ≤ max_bump_rate` | update model state; `acquisitionHistoryLen += 1` (capped at 365) | wired tail: `_assertCheapInvariants()` + `_assertAcquisitionRateAssurance()` |
| `claim(windowId, userOverride)` | open (or user) | deposit exists; `now ≥ d.vested_at` | delete deposit; `Tokenfactory.mint(mbrn, user, claimAmount)` if > 0 | wired tail |
| `sendAcquisitionRewardsToDisco(windowId, asset, slot, boostedAmount)` | deposit owner | deposit exists; `now > withdrawal_end` | mark `sent_to_disco`, `claimed_mbrn_amount`, `disco_asset/slot/id`; mint MBRN to self | wired tail |
| `setTransmuter(addr)` | owner | — | mutate config | — |
| `setLtvDisco(addr)` | owner | — | mutate config | — |
| `setMbrnClaimAmount(user, windowId, amount)` | owner | deposit exists | manual claim credit (temporary; replaces the reply-chain port that is deferred) | — |
| `_applyConfigChange(fieldId, abi)` | timelock | — | mutate `_protocolConfig.{minimum_deposit, cliff_period_seconds, deposit_period_days, withdrawal_period_days}` | — |

Cites `Acquisition.sol:286-588`.

### 4.6 AcquisitionInvariants (per `contracts/invariants/AcquisitionInvariants.sol`)

⟦A1⟧ **inv_history_capped** `(cheap, revert)` — `acquisitionHistoryLen ≤ 365`. Held at write site (`accruePool` ceiling).

⟦A2⟧ **inv_window_id_monotone** `(cheap, revert)` — `current.window_id ≤ currentWindowId`. Held by `startAcquisitionWindow`'s atomic increment.

⟦A3⟧ **inv_total_deposits_nonneg** `(cheap, revert)` — tautological (uint256). Kept for Quint-parity.

⟦A4⟧ **inv_pool_under_max** `(cheap, revert, wired)` — `accrued_pool ≤ max_mbrn_emission`. Wired via `_assertCheapInvariants` in `accruePool`/`claim`/`sendAcquisitionRewardsToDisco`.

⟦A5⟧ **inv_bump_rate_capped** `(cheap, revert)` — `bump_rate ≤ max_bump_rate`. Enforced at every `accruePool` callsite.

⟦A6⟧ **inv_intent_ratios_well_formed** `(ghost, log)` — for each user, `Σ ratio ∈ [999e15, 1001e15]` (Quint tolerance ±0.1%). Enforced at write site by `submitDeposit`'s `IntentRatiosNotOne` revert.

⟦A7⟧ **inv_clawback_window_consistency** `(ghost, log)` — `vested_at == deposit_time + cliff_seconds`. Held by construction in `submitDeposit`.

⟦A8⟧ **inv_first_deposit_starts_timers** `(cheap, revert)` — `window_timers_started ⇒ first_deposit_time_set`. Held by lazy-timer activation.

⟦A9⟧ **inv_owner_governance_distinct** `(cheap, revert)`.

⟦A10⟧ **inv_no_unilateral_capital_loss_path_AQ** — composite of A4+A5+A9.

⟦A11⟧ **inv_rate_assurance** `(cheap, revert, wired)` — production runtime: `|transmuter.acquisitionDepositTotal() - window.total_deposit_amount| ≤ 1`. Wired into the same three entries as A4 (`accruePool`, `claim`, `sendAcquisitionRewardsToDisco`).

**Runtime status**: per Phase F.2, `_assertAcquisitionRateAssurance` is the ONLY production runtime invariant. `_assertCheapInvariants` wires `inv_pool_under_max` only — the rest of the cheap predicates are either enforced at write-site or are structural (uint256-tautological).

---

## 5. SystemDiscounts

Per-user discount oracle consumed by `CDP.borrowRate(positionOwner)` to
reduce per-position interest. One-tier lookup:

```
getDiscountFor(user):
    if timedPeriod.endTime != 0 ∧ now ∈ [startTime, endTime]:
        return timedPeriod.discount                       // global timed window
    return 0
```
Cites `SystemDiscounts.sol:getDiscountFor`.

**Policy** (Phase O Stream 7): MBRN holding/staking no longer entitles a
user to a borrow-rate discount. The prior linear MBRN-supply curve
(OQ#4 resolution) is removed entirely, along with its supporting state
(`maxDiscount`, `ratioOfMbrnSupplyAtMaxDiscount`) and the `IStaking`
cross-organ pointer. The per-user static-discount override was removed
earlier in Phase O Stream 3.D. The single surviving discount surface
is a global timed window opened by the owner.

### 5.1 (removed) OQ#4 resolution: linear MBRN-supply discount curve

Superseded. The linear MBRN-supply curve and the OQ#4 reference are
removed from the on-chain surface. See §11.4 below for the historical
note.

### 5.2 OQ#6 resolution: setDiscountPeriod uses `* 3600` (HOURS, not Rust's `* 60`)

Per `specs/OPEN_QUESTIONS.md:148-158`, the Solidity port multiplies
`durationHours * 3600` (the docstring's intent) NOT `* 60` (the Rust bug at
`contracts.rs:330`). The parameter name `durationHours` makes the unit
unambiguous (`SystemDiscounts.sol:182-201`):

```
setDiscountPeriod(startTime, durationHours, discount):
    require durationHours > 0
    require discount ≤ 1e18
    effectiveStart := startTime == 0 ? now : startTime
    endTime        := effectiveStart + durationHours * 3600
    timedPeriod    := { startTime: effectiveStart, endTime, discount }
```

### 5.3 State variables (SystemDiscounts)

| Slot | Type | Semantic | Initial | Mutators |
|------|------|----------|---------|----------|
| `timedPeriod` | `TimedDiscountPeriod` | Global timed-discount window | `{0,0,0}` | `setDiscountPeriod`, `clearDiscountPeriod` |

`maxDiscount`, `ratioOfMbrnSupplyAtMaxDiscount`, the `staking: IStaking`
pointer, and the prior `staticDiscounts[user]` map are all deleted.

### 5.4 Entry points (SystemDiscounts)

| Entry | Auth | Preconditions | State writes |
|-------|------|---------------|--------------|
| `setDiscountPeriod(startTime, durationHours, discount)` | owner | `durationHours > 0`; `discount ≤ 1e18` | `timedPeriod := {start, start + duration*3600, discount}` |
| `clearDiscountPeriod()` | open (permissionless gas-payer) | `endTime ≠ 0`; `now > endTime` | `delete timedPeriod` |
| `getDiscountFor(user)` | view | — | none |
| `_applyConfigChange(fieldId, abi)` | timelock | — | no fields remain; every call reverts `UnknownConfigField` |

### 5.5 Invariants (SystemDiscounts)

⟦D4⟧ **timedPeriod.discount ≤ 1e18** — clamped at `setDiscountPeriod`.
⟦D5⟧ **`getDiscountFor(u) ≤ 1e18`** — by D4 (the only possible nonzero return).
⟦D7⟧ **inv_owner_governance_distinct** — from `MembraneAccessControl`.

(D1, D2, D3, D6 are retired with the MBRN curve and the static map.)

**Runtime status**: no `_checkInvariants()` defensive call. The single
remaining write-site (`setDiscountPeriod`) caps `discount ≤ 1e18`.

### 5.6 Consumption by `CDP.borrowRate(positionOwner)`

The CDP applies the discount as a reduction to the per-position interest rate. The interface is read-only and the call surface is one external view per `borrowRate` evaluation; no callbacks into `SystemDiscounts` mutate state.

---

## 6. PointsSystem

Per-user points ledger + multi-token redemption. Ports
`specs/quint/shared/points_system.qnt` with the master-plan Phase E
simplification (flat redemption ledger, multi-token rates).

### 6.1 Management points constant

```solidity
uint256 public constant MANAGEMENT_POINTS_PER_ACTION = 5_000_000;  // = 5 points * 1e6 decimals
```
Cites `PointsSystem.sol:117-120`. Mirrors Quint `MANAGEMENT_POINTS_PER_ACTION` (`points_system.qnt:104`) and Rust `contracts.rs:2073`. Exposed via the runtime invariant `inv_management_points_constant` (`PointsSystem.sol:578-580`) which guards against any future shadowing.

### 6.2 Per-action allowlists (auth)

Replaces the Rust singleton `Config { positions_contract, transmuter_contract, … }` registry with four per-action allowlists implemented as `mapping(address => bool)`:

| Allowlist | Action | Quint registry equivalent |
|-----------|--------|---------------------------|
| `managementSources` | `awardManagementPoints` | `positions_contract` only |
| `affiliateSources`  | `awardAffiliateFee`     | `RevenueDistributor ∪ Transmuter ∪ LtvDisco` |
| `managerSources`    | `awardManagerFee`       | `LtvDisco` only |
| `actionSources`     | `awardActionPoints`     | `LiquidationEngine ∪ Governance ∪ …` |

Each toggle is owner-only via `setXxxSource(addr, allowed)` (`PointsSystem.sol:236-271`). This preserves the Rust auth semantic (specific contract addresses only) but lets the port wire multiple peers per role without baking a fixed registry into Config.

### 6.3 Reward token registry

`rewardTokens` is a SET (owner-add-only via `addRewardToken`, owner-remove via `removeRewardToken`). Each registered token has:
- `rewardTokenRegistered[token]: bool`
- `redemptionRates[token]: uint256` (DECIMAL_FRACTIONAL; "token units per point")

Adding a token is immediate (owner). Setting/changing its rate goes through the 14-day timelock via `_applyConfigChange("points.redemption_rate", abi.encode(token, newRate))`. Pausing redemptions is either timelocked (`points.paused`) OR governance-direct via `pauseRedemptions(bool)` for an immediate freeze.

Audit Finding #4 fix: `removeRewardToken` provides an off-ramp from the registry — previously append-only. Removing clears the rate AND swap-and-pops the iterable array.

### 6.4 Redemption ledger

```solidity
mapping(address user => uint256 points) public balances;
uint256 public totalPointsOutstanding;  // == Σ balances[u]
```

Earning paths (each gated by its allowlist):

```
_addPoints(user, amount, source):
    balances[user]          += amount
    totalPointsOutstanding  += amount
    emit PointsAwarded(user, amount, source)
```
Cites `PointsSystem.sol:402-407`.

Redemption (`PointsSystem.sol:431-486`):

```
redeem(token, points):
    require !redemptionsPaused                          else RedemptionsArePaused
    require rewardTokenRegistered[token]                else TokenNotRegistered
    require points > 0                                  else ZeroPoints
    require balances[msg.sender] ≥ points               else InsufficientPoints
    rate := redemptionRates[token]
    require rate > 0                                    else ZeroRate
    tokenAmount := mulRatio(points, rate, 1e18)
    require tokenAmount > 0                             else ZeroRedemption       (Finding #3)
    unchecked {
        balances[msg.sender]   -= points
        totalPointsOutstanding -= points
    }
    preBal  := erc20.balanceOf(msg.sender)
    ok      := safeTransfer(token, msg.sender, tokenAmount)
    require ok                                          else TokenTransferFailed
    postBal := erc20.balanceOf(msg.sender)
    received := postBal - preBal
    require received ≥ tokenAmount                      else FeeOnTransferDetected (Finding #2)
    emit PointsRedeemed
```

**Audit remediations**:
- Finding #1: `nonReentrant` modifier — the external call to the reward token can re-enter.
- Finding #2: pre/post `balanceOf` snapshot rejects fee-on-transfer tokens.
- Finding #3: `tokenAmount == 0` reverts `ZeroRedemption` instead of silently burning points.

### 6.5 Entry points (PointsSystem)

| Entry | Auth | State writes | Reentrancy |
|-------|------|--------------|------------|
| `setManagementSource(c, b)` | owner | flip allowlist entry | non-reentrant (no token interaction) |
| `setAffiliateSource(c, b)` | owner | flip | — |
| `setManagerSource(c, b)` | owner | flip | — |
| `setActionSource(c, b)` | owner | flip | — |
| `addRewardToken(t)` | owner | register | — |
| `removeRewardToken(t)` | owner | unregister + swap-and-pop array | — |
| `awardManagementPoints(user)` | `managementSources[caller]` | `_addPoints(user, 5_000_000, "management")` | NOT `nonReentrant` (intra-protocol callback) |
| `awardAffiliateFee(aff, $)` | `affiliateSources[caller]` | `_addPoints(aff, $, "affiliate")` if $>0 | NOT `nonReentrant` |
| `awardManagerFee(mgr, $)` | `managerSources[caller]` | `_addPoints(mgr, $, "manager")` if $>0 | NOT `nonReentrant` |
| `awardActionPoints(u, p)` | `actionSources[caller]` | `_addPoints(u, p, "action")` if p>0 | NOT `nonReentrant` |
| `redeem(token, points)` | open | burn points + transfer token | `nonReentrant` |
| `pauseRedemptions(bool)` | governance (immediate) | `redemptionsPaused := b` | — |
| `_applyConfigChange(fieldId, abi)` | timelock | `points.redemption_rate` OR `points.paused` | — |

Cites `PointsSystem.sol:236-558`.

### 6.6 Invariants (PointsSystem)

⟦P1⟧ **inv_balance_total_eq_sum** `(ghost, log)` — `totalPointsOutstanding == Σ balances[u]`. Held by `_addPoints` writing both fields in one SSTORE pair, and by `redeem` decrementing both atomically inside the `unchecked` block. Library entry at `PointsSystemInvariants.sol:31-41`.

⟦P2⟧ **inv_management_points_constant** `(cheap, revert, wired)` — `MANAGEMENT_POINTS_PER_ACTION == 5_000_000`. Guards against constant shadowing.

⟦P3⟧ **inv_owner_governance_distinct** `(cheap, revert, wired)` — `owner ≠ governance ∧ owner ≠ 0 ∧ governance ≠ 0`.

⟦P4⟧ **inv_authority_registry_enforced** `(structural)` — witnessed by `NotManagementSource`, `NotAffiliateSource`, `NotManagerSource`, `NotActionSource` reverts in each award path.

⟦P5⟧ **inv_no_unilateral_capital_loss_path_PS** — composite (degenerates to P3 because the Rust `total_mbrn_distribution / max` cap is dropped per port-spec).

**Runtime status**: wired via `_checkInvariants()` (`PointsSystem.sol:572-592`). Tail-called after every state-changing external.

---

## 7. State variables (consolidated table)

Already enumerated per-contract in §1.6, §2.1, §3.3, §4.1, §5.3, §6.4.
This section serves as a cross-cutting index.

| Contract | Slot | Type | Hot path |
|----------|------|------|----------|
| Governance | `_proposals`, `_pending`, `hasVoted` | mapping | `castVote`, `endProposal` |
| Staking | `_deposits`, `accFeePerUnit`, `lastIdx` | mapping | `stake`, `depositFee`, `claimRewards` |
| Vesting | `_allocations`, `_schedules`, `oldMbrnReceived`, `mintedMbrn`, `totalOldMbrn` | mapping + scalars | `addVestedTransmutation`, `withdrawVestedUnlocked` |
| Acquisition | `_userDeposits`, `_currentAcquisitionWindow`, `_acquisitionState` | mapping + structs | `submitDeposit`, `accruePool`, `claim` |
| SystemDiscounts | `timedPeriod` | struct | `getDiscountFor` (read) |
| PointsSystem | `balances`, `redemptionRates`, allowlists | mapping | `_addPoints`, `redeem` |

---

## 8. Entry points (consolidated table)

Already enumerated per-contract in §1.7, §2.6, §3.4, §4.5, §5.4, §6.5.
Cross-cutting predicates of interest:

- **No entry mints capital it does not own**: Vesting mints MBRN under its `MINTER_ROLE`; Acquisition mints under `Tokenfactory.mint`. PointsSystem TRANSFERS reward tokens — never mints.
- **No entry transfers user funds without unwinding precondition checks first**: the CEI ordering (`balances` decrement before `transfer`) in `PointsSystem.redeem` is the canonical example.
- **All timelocked config goes through `_applyConfigChange`**: a single override hook per contract; the inherited `MembraneAccessControl.executeConfigChange` enforces the 14-day timelock.

---

## 9. Cross-organ interactions

### 9.1 Staking → Governance (vote weight)

Governance defines `IStakingVotingPower` (`Governance.sol:14-17`):

```solidity
interface IStakingVotingPower {
    function votingPowerOf(address voter) external view returns (uint256);
}
```

Staking provides `votePower(address)` (`Staking.sol:466-474`) — symmetrically named but functionally equivalent. Once wired (via `Governance.setStakingContract`), Governance can pull live voting power from Staking; until then callers pass their own `voting_power` to `submitProposal` and `castVote`. The contract is permissive about the source — quadratic transform is applied uniformly regardless of provenance.

### 9.2 (removed) Staking → SystemDiscounts (discount tier)

Removed in Phase O Stream 7. SystemDiscounts no longer reads from
Staking; the `IStaking` interface and the cross-organ pointer
(`SystemDiscounts.staking`) are deleted. MBRN holding/staking no longer
participates in CDP fee-discount calculation. The previous interface
was:

```solidity
interface IStaking {
    function userMbrnStake(address user) external view returns (uint256);
    function totalMbrnSupply() external view returns (uint256);
}
```

It now has no consumers in the protocol's discount surface.

### 9.3 Acquisition → Transmuter (rate-assurance)

```solidity
interface ITransmuterAcquisitionView {
    function acquisitionDepositTotal() external view returns (uint256);
}
```

`_assertAcquisitionRateAssurance` (`Acquisition.sol:666-674`) queries the Transmuter's mirror of the acquisition deposit total and asserts agreement within ±1 with the live window total. Quint cite: `organs/acquisition.qnt:535-550`. Production runtime; wired into `accruePool`, `claim`, `sendAcquisitionRewardsToDisco`.

### 9.4 Acquisition → LtvDisco (deposit forwarding)

```solidity
interface ILtvDiscoForAcquisition {
    function depositOnBehalf(
        bytes32 asset,
        uint256 slot,
        uint256 amount,
        address recipient,
        address manager,
        address affiliate
    ) external returns (uint256 depositId);
}
```

`submitDeposit` forwards into Disco synchronously when any of the three address params is non-zero. The deposit's `disco_deposit_id_set` flag is the linchpin of the clawback predicate (§4.4).

### 9.5 PointsSystem ← {CDP, Transmuter, LtvDisco, RevenueDistributor, LiquidationEngine, Governance}

These organs CALL INTO PointsSystem via the `IPointsAwardable` interface (`PointsSystem.sol:22-47`). The authorization is by allowlist — each role has its own mapping. The Quint spec's `claim_check` SubMsg/reply pattern is dropped (`PointsSystem.sol:102-104`): EVM contracts call `awardXxx` synchronously from within their own action; there is no two-phase block-time check.

### 9.6 Vesting → MBRN token (mint authority)

Vesting holds `MINTER_ROLE` on the MBRN ERC20 (`Vesting.sol:42`). It mints via `Tokenfactory.mint(mbrn, recipient, amount)` in:
- `withdrawUnlocked` (legacy path)
- `withdrawVestedUnlocked` (transmutation path)

Vesting does not BURN MBRN.

### 9.7 Acquisition → MBRN token

Acquisition also holds mint authority (`Acquisition.sol:499, 534`). Mints in:
- `claim(windowId, user)` → user receives their cliff-vested MBRN.
- `sendAcquisitionRewardsToDisco` → contract itself receives MBRN earmarked for Disco routing.

### 9.8 Vesting → {Staking, Governance} (forwarders)

Vesting wires forwarders for recipients to claim staking rewards on the vesting contract's behalf, submit governance proposals under recipient identity, and cast votes under recipient identity. Each forwarder is gated by `isRecipient[msg.sender]` and a non-zero peer address.

---

## 10. Invariants (per contract, consolidated)

| ID | Statement | Cost class | Fail-mode | Runtime status |
|----|-----------|-----------|-----------|----------------|
| G1 | `proposal_count` non-decreasing | cheap | revert | structural |
| G2 | Pending proposals have `aligned_power < required_stake` | ghost | log | write-site |
| G3 | Active proposals have `aligned_power ≥ required_stake` | ghost | log | write-site |
| G4 | Submitters never appear in non-Align voter sets of their own proposal | ghost | log | write-site |
| G5 | Executed proposals had valid execution windows | ghost | log | write-site |
| G6 | `start ≤ end ≤ delayed_end ≤ expiration` for every proposal | ghost | log | Bug-#1 fix |
| G7 | Quorum + threshold within `[MIN_*, 1e18]` | cheap | revert | constructor + `_validateConfig` |
| G8 | Voting periods within `[1d, 14d]` | cheap | revert | constructor + `_validateConfig` |
| G9 | `required_stake ∈ [1e9, 5e9]` | cheap | revert | constructor + `_validateConfig` |
| G10 | `owner ≠ governance` | cheap | revert | constructor |
| G11 | Composite G7+G8+G9+G10 | cheap | revert | constructor |
| S1 | `stakingTotals.stakers == Σ deposits.amount` | ghost | log | write-site |
| S2 | `∀ d. d.amount ≥ MIN_STAKE` | ghost | log | write-site |
| S3 | Locks within ceiling | ghost | log | write-site |
| S4 | `unstakingPeriodS ≥ 7 days` | cheap | revert | **wired** |
| S5 | `maxCommissionRate ≤ 1e18` | cheap | revert | **wired** |
| S6 | Delegations symmetric (reserved) | ghost | log | stub |
| S7 | Fee-event rates non-negative (tautology) | structural | log | tautology |
| S8 | `owner ≠ governance` | cheap | revert | **wired** |
| S9 | Composite S4+S5+S8 | cheap | revert | **wired** |
| V1 | `totalAllocated ≤ total_allocation_cap` | cheap | revert | **wired** |
| V2 | `∀ a. amount_withdrawn ≤ amount` | ghost | log | write-site |
| V3 | `∀ s. amount_withdrawn ≤ mbrn_to_mint` | ghost | log | write-site |
| V4 | `oldMbrnReceived ≥ mintedMbrn ∧ oldMbrnReceived - mintedMbrn == totalOldMbrn` | cheap | revert | **wired** (modifier + tail) |
| V5 | `owner ≠ governance` | cheap | revert | **wired** |
| V6 | Composite V1+V5 | cheap | revert | **wired** |
| A1 | `acquisitionHistoryLen ≤ 365` | cheap | revert | write-site cap |
| A2 | `current.window_id ≤ currentWindowId` | cheap | revert | write-site |
| A3 | `total_deposit_amount ≥ 0` (tautology) | structural | revert | uint256 |
| A4 | `accrued_pool ≤ max_mbrn_emission` | cheap | revert | **wired** (`_assertCheapInvariants`) |
| A5 | `bump_rate ≤ max_bump_rate` | cheap | revert | write-site (`accruePool`) |
| A6 | `Σ intent.ratio ∈ [999e15, 1001e15]` per user | ghost | log | write-site |
| A7 | `vested_at == deposit_time + cliff_seconds` | ghost | log | write-site |
| A8 | `window_timers_started ⇒ first_deposit_time_set` | cheap | revert | construction |
| A9 | `owner ≠ governance` | cheap | revert | construction |
| A10 | Composite A4+A5+A9 | cheap | revert | wired |
| A11 | `|trTotal - wTotal| ≤ 1` rate-assurance | cheap | revert | **wired** (production runtime) |
| D4-D5 | SystemDiscounts timed-window cap (≤ 1e18) | cheap | revert | `setDiscountPeriod` |
| D7 | `owner ≠ governance` | cheap | revert | construction |
| P1 | `totalPointsOutstanding == Σ balances[u]` | ghost | log | atomic-pair writes |
| P2 | `MANAGEMENT_POINTS_PER_ACTION == 5_000_000` | cheap | revert | **wired** |
| P3 | `owner ≠ governance ≠ 0` | cheap | revert | **wired** |
| P4 | Per-action auth gates | structural | revert | per-entry |
| P5 | Composite (= P3 in the port) | cheap | revert | **wired** |

---

## 11. Critical bug-fixes — REMEDIATION reference

### 11.1 Bug #1 — Governance time-ordering on expedited extension

**Defect** (Rust): `endProposal` on an expedited proposal that misses
quorum updates only `end_time`, leaving stale `delayed_end_time` and
`expiration_time` from the original (shorter) expedited cycle. The
ordering `end ≤ delayed_end ≤ expiration` then flips false because the new
`end > stale delayed_end`.

**Fix** (`Governance.sol:411-426`): recompute all three timestamps in
lockstep on extension. See §1.3 for the formula. Encoded in
`test/regression/Bug01.t.sol`.

### 11.2 Bug #2 — Staking Restake double-count

**Defect** (Rust `contracts/staking/src/contract.rs:1362-1446`): `Restake`
increments `staking_totals.stakers` even though `Unstake` never decremented
it. A `stake → unstake → restake → unstake → restake` round-trip inflates
totals on every cycle.

**Fix** (`Staking.sol:323-333`): `restake()` clears `unstakeStartTime` only;
totals untouched. The Quint spec inherits the bug
(`organs/staking.qnt:298`); regression test at
`test/regression/Bug02.t.sol`.

### 11.3 ST-1 — New-staker overpay corner

**Defect** (audit finding): a fresh staker's first `claimRewards(denom)`
sees `lastIdx == 0` and earns the entire pre-stake fee history — a
flash-stake exploit that dilutes existing stakers.

**Fix** (`Staking.sol:239-255`): in `stake`, walk `seenDenoms` and
snapshot `lastIdx[user][depositIdx][denom] = accFeePerUnit[denom]` so the
delta is anchored at stake-time. Cost: `O(|seenDenoms|)` per stake;
bounded by the protocol's fee-denom set (typically just CDT). The
remaining new-entrant corner for denoms introduced between two
`depositFee` events on the same denom is documented in `Staking.sol:55-58`
as deferred.

### 11.4 (superseded) OQ#4 — SystemDiscounts canonical formula

Phase O Stream 7 supersedes the OQ#4 resolution. The on-chain discount
surface no longer includes any MBRN-driven curve; the Rust code path is
no longer mirrored. The OQ#4 historical note is preserved in
`specs/OPEN_QUESTIONS.md:104-136`, but the Solidity port deliberately
diverges: MBRN holding/staking does not entitle a user to a CDP fee
discount. The only remaining discount is the owner-set timed window
(see §5).

### 11.5 OQ#6 — setDiscountPeriod time unit

**Defect** (Rust `contracts.rs:330`): function takes "duration hours" per
the docstring but multiplies `* 60`, producing a duration in **minutes**.
Resolution per `specs/OPEN_QUESTIONS.md:148-158`: Solidity port uses
`* 3600` (the docstring's intent). Parameter name `durationHours` makes
the unit unambiguous (`SystemDiscounts.sol:186-201`).

### 11.6 PointsSystem Findings #1, #2, #3, #4

- **#1**: `redeem` made an external token call. Fix: `nonReentrant`.
- **#2**: fee-on-transfer tokens shorted users. Fix: pre/post `balanceOf` snapshot rejects deliveries `< tokenAmount`.
- **#3**: `mulRatio(points, rate, 1e18)` could floor to zero (low rate + small `points`), burning points for nothing. Fix: `ZeroRedemption` revert.
- **#4**: `rewardTokens` was append-only. Fix: `removeRewardToken` clears the rate + swap-and-pops the iterable array.

Each finding is referenced in `PointsSystem.sol:185-194, 424-481, 290-334`.

---

## 12. Verification obligations

Flat list. Each obligation cites the affected functions and a difficulty
class: **trivial** (uint-range / structural), **routine** (precondition +
straight-line arithmetic), **moderate** (cross-organ read + inductive),
**hard** (cross-call reentrancy interaction or non-linear arithmetic).

| ID | Statement | Functions | Difficulty |
|----|-----------|-----------|------------|
| VO-G1 | `proposal_count` monotone | `submitProposal` | trivial |
| VO-G2 | Pending → Active is monotone (no demotion) | `castVote`, `_promotePending`, `endProposal`, `executeProposal` | routine |
| VO-G3 | `start ≤ end ≤ delayed_end ≤ expiration` invariant preserved under extension | `submitProposal`, `endProposal` | routine (Bug-#1) |
| VO-G4 | `executeProposal` never runs outside `[delayed_end, expiration]` | `executeProposal` | trivial |
| VO-G5 | Reentry into Governance from `executeProposal`'s call payload cannot trigger second execution | `executeProposal` | hard (status flip-before-call + nonReentrant) |
| VO-G6 | `castVote` always rejects voters who already voted on the same proposal | `castVote` | trivial |
| VO-G7 | Quadratic transform respects `isqrt(x)² ≤ x < (isqrt(x)+1)²` (cite Lean `IsqrtMonotone.isqrt_bounds`) | `_quadraticApply` | routine |
| VO-S1 | `stakingTotals.stakers == Σ deposits.amount` after every entry | `stake`, `withdrawMatured` | moderate |
| VO-S2 | `claimRewards(denom)` for user `u` ≤ `Σ deposits[u].amount × (accFeePerUnit[denom] - lastIdx_at_stake) / 1e18` (post ST-1 fix) | `stake`, `claimRewards`, `depositFee` | moderate |
| VO-S3 | `restake` does not change totals (Bug #2) | `restake` | trivial |
| VO-S4 | Perpetually-locked deposit cannot enter unbonding | `unstake` | trivial |
| VO-S5 | `refreshLock` permissionless safety: cannot reduce existing lock duration | `refreshLock` | routine |
| VO-S6 | `depositFee` accumulator strictly non-decreasing per denom | `depositFee` | trivial |
| VO-V1 | `totalAllocated ≤ total_allocation_cap` | `addAllocation`, `_applyConfigChange` | trivial |
| VO-V2 | Transmutation balance invariant preserved (`oldMbrnReceived - mintedMbrn == totalOldMbrn`) | `addVestedTransmutation`, `withdrawVestedUnlocked` | routine |
| VO-V3 | Recipient's mint never exceeds `_unlockedAmount` | `withdrawUnlocked`, `withdrawVestedUnlocked` | routine |
| VO-V4 | `_unlockedAmount` saturating-subtract never overflows | `_unlockedAmount` | trivial |
| VO-A1 | `currentWindowId` strictly increases on `startAcquisitionWindow` | `startAcquisitionWindow` | trivial |
| VO-A2 | `window_timers_started ⇒ first_deposit_time_set` | `submitDeposit`, `startAcquisitionWindow` | routine |
| VO-A3 | `accrued_pool ≤ max_mbrn_emission` after every `accruePool` | `accruePool` | trivial |
| VO-A4 | `bump_rate ≤ max_bump_rate` after every `accruePool` | `accruePool` | trivial |
| VO-A5 | Rate-assurance: `|transmuter.acquisitionDepositTotal - window.total_deposit_amount| ≤ 1` | `accruePool`, `claim`, `sendAcquisitionRewardsToDisco` | moderate |
| VO-A6 | Clawback consistency: deposit's `vested_at == deposit_time + cliff_seconds` | `submitDeposit` | trivial |
| VO-A7 | Intent ratios sum within Quint tolerance `[999e15, 1001e15]` | `submitDeposit` | routine |
| VO-D1 | `getDiscountFor(u) ≤ 1e18` (timed-window discount is the only nonzero path) | `getDiscountFor` | trivial |
| VO-D3 | `setDiscountPeriod` produces `endTime = start + hours * 3600` (OQ#6) | `setDiscountPeriod` | trivial |
| VO-D4 | `clearDiscountPeriod` requires past expiry | `clearDiscountPeriod` | trivial |
| VO-P1 | `totalPointsOutstanding == Σ balances[u]` after every entry | `_addPoints`, `redeem` | moderate |
| VO-P2 | `redeem` never delivers fewer than `tokenAmount` (Finding #2) | `redeem` | routine |
| VO-P3 | `redeem` never burns points without commensurate payout (Finding #3) | `redeem` | trivial |
| VO-P4 | `redeem` is reentry-safe (Finding #1) | `redeem` | hard |
| VO-P5 | Each award path requires its specific allowlist | `awardManagementPoints`, `awardAffiliateFee`, `awardManagerFee`, `awardActionPoints` | trivial |
| VO-P6 | `removeRewardToken` makes future `redeem(token)` revert `TokenNotRegistered` (Finding #4) | `removeRewardToken`, `redeem` | trivial |
| VO-X1 | Cross-organ: Governance pulling `votingPowerOf` from Staking returns a stake-weighted value | `IStakingVotingPower.votingPowerOf`, `Staking.votePower` | moderate |
| VO-X2 | (retired Phase O Stream 7) SystemDiscounts no longer pulls from Staking; the cross-organ obligation is moot. | — | — |
| VO-X3 | Cross-organ: Acquisition's Disco-forward in `submitDeposit` cannot re-enter Acquisition's state-mutating paths | `submitDeposit`, `ILtvDiscoForAcquisition.depositOnBehalf` | hard |
| VO-X4 | Cross-organ: Vesting forwarders cannot bypass `isRecipient` gate by reentry | `claimFeesForRecipient`, `submitProposal`, `castVote` | hard |
| VO-X5 | Cross-organ: PointsSystem award paths do not require `nonReentrant` because the allowlist guarantees the caller is a known protocol contract — formalize that the allowlist is the proof obligation, not reentry | `awardManagementPoints`, `awardAffiliateFee`, `awardManagerFee`, `awardActionPoints` | hard |
| VO-X6 | Cross-organ: Acquisition rate-assurance with the Transmuter is a one-step bisimulation: every Acquisition `submitDeposit/withdraw` is mirrored by a Transmuter `acquisitionDepositTotal` write within the same transaction | `submitDeposit`, `withdraw`, `_assertAcquisitionRateAssurance` | hard |

---

## Appendix A — File index

- `contracts/Governance.sol` (601 LOC)
- `contracts/Staking.sol` (591 LOC)
- `contracts/Vesting.sol` (603 LOC)
- `contracts/Acquisition.sol` (707 LOC)
- `contracts/SystemDiscounts.sol` (Phase O Stream 7 — MBRN-curve deletion)
- `contracts/PointsSystem.sol` (603 LOC)
- `contracts/invariants/GovernanceInvariants.sol` (185 LOC)
- `contracts/invariants/StakingInvariants.sol` (131 LOC)
- `contracts/invariants/VestingInvariants.sol` (90 LOC)
- `contracts/invariants/AcquisitionInvariants.sol` (149 LOC)
- `contracts/invariants/PointsSystemInvariants.sol` (68 LOC)
- `audit/PHASE-N1-INVARIANTS.md` — runtime-invariant wiring catalogue
- `specs/AUTONOMOUS_COLLATERAL.md` — autonomous-collateral spec (interacts with §3 borrow cap)
- `specs/OPEN_QUESTIONS.md` — OQ#4 (SystemDiscounts curve), OQ#6 (setDiscountPeriod unit)
- `specs/BAD_DEBT_WATERFALL.md` — bad-debt cascade (does not flow through this layer)
