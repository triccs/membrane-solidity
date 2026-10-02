# Spec: Auxiliary Economic Layer

> **Integration status (owner decision 2026-09-08):** historical VenueVault
> references in this spec describe the external-venue prototype at `5b24a291`.
> That template is not included. Shared AlignedVaultBase logic is retained in
> DiscoVault/TrancheVault; current CuratorVault integration is the non-blocking
> canonical-board follow-up. References to live pooled families remain current.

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
| `PointsSystem`    | epoch-budgeted MBRN emissions, split 3 ways, claimed pro-rata by value moved (§6) | yes    | none              |
| `VolatilityTracker` (new, §6bis) | per-asset volatility ring buffer feeding PointsSystem's borrower predicate only | no | none |

Together they implement: who can change protocol parameters, who earns the
revenue stream, who acquires MBRN, who gets a borrow discount, and who earns
loyalty rewards. The credit core CALLS INTO this layer (read-only for
`SystemDiscounts.getDiscountFor`, write-mostly for `Staking.depositFee`, the
CDP's `PointsSystem.onDebtAction` hook (`Cdp.sol._notifyPoints`), and
LtvDisco's `PointsSystem.awardLenderRevenue` / `awardAffiliateFee` hooks —
`awardManagerFee` DELETED per docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED
2026-08-23) but
the layer never calls back into the credit core's mutating paths. The
directional dependency is enforced at the type level by giving each
cross-organ peer a settable address (default `address(0)`) instead of a
constructor-bound coupling — except `PointsSystem` and `VolatilityTracker`,
whose peers are one-shot/immutable (§6.5) rather than settable, per the
owner's no-owner-no-governance ruling for these two contracts.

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

## 4. Acquisition — [deprecated 2026-10-02]

> **[deprecated 2026-10-02]** The Solidity Acquisition organ is DELETED (`contracts/Acquisition.sol`, `AcquisitionInvariants.sol`, the Transmuter/LtvDisco acquisition branches). Kept for history; see SPEC_MAP `TRP.port.acquisition_removed`. The demand-triggered replacement is specified in docs/CURATOR-POINTS-ACQUISITION-PLAN.md §4 and will get its own section when built.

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

### 4.3 Two explicit address params on submitDeposit → Disco

Port-decision #2 (`Acquisition.sol:25-37`): `submitDeposit` exposes two
`address` params — `recipient`, `affiliate`. Each is either a
non-zero address or `address(0)` ("None"). The former `manager` param is
DELETED (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — per-user
manager machinery removed from the base organs; all per-user management
consolidates into wrapper-vault families). The Quint spec used
`Option[(Addr, Addr)]` tuple-of-options; flattening to explicit params is more
EVM-natural and removes ambiguity at the call site.

The forward to Disco fires iff either of the two is non-zero:

```
if recipient != 0 || affiliate != 0:
    require pc.ltv_disco_contract != 0           else revert NoDiscoConfigured
    ILtvDiscoForAcquisition(pc.ltv_disco_contract).depositOnBehalf(
        pc.deposit_token, slot=0, amount, recipient, affiliate)
```
Cites `Acquisition.sol:395-404`. `DepositSubmitted` likewise dropped its
`manager` arg.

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
| `submitDeposit(amount, intents, recipient, affiliate)` | open | `amount ≥ minimum_deposit`; if intents nonempty: ratio sum ∈ `[999e15, 1001e15]`; if not first deposit: `now ≤ depEnd` | mutate window total, state, deposit record; optionally forward to Disco | `inv_intent_ratios_well_formed`, `inv_first_deposit_starts_timers` |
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

**REWORKED 2026-08-19 (owner rulings).** No longer a per-user points
ledger with multi-token redemption. `PointsSystem.sol` (full rewrite)
is now an epoch-budgeted MBRN emissions splitter: a fixed monthly
supply, split in thirds across three actor classes, distributed
pro-rata by CDT dollar value moved, lazily minted on `claim`. The
contract has **no owner and no governance** — immutables + constants
only, plus a deployer-gated one-shot `initialize`. Every owner-gated
surface from the prior design (§6.2–§6.4 below, in the pre-2026-08-19
version of this doc) is **DELETED**: the four per-action allowlists,
`setXxxSource`, the reward-token registry, `addRewardToken` /
`removeRewardToken`, the redemption ledger, and `redeem` are all gone.
There is nothing left to timelock or pause.

Source-of-truth ports: Rust `contracts/points-system/src/contracts.rs`
(award flows, now largely superseded) and Rust
`contracts/cdp/src/positions.rs:3895-3934` (the volatility-window
debt-delta state machine — moved into this contract per owner ruling:
"CDP doesn't have to take the snapshot, the points system will").

### 6.1 Constants

```solidity
uint256 public constant EMISSIONS_PER_EPOCH = 100_000e18;  // MBRN / month, owner ruling
uint256 public constant EPOCH_DURATION_S    = 30 days;
uint256 public constant CLASS_BUDGET        = EMISSIONS_PER_EPOCH / 3;
```
Cites `PointsSystem.sol:145-153`. `EMISSIONS_PER_EPOCH` is a named
constant deliberately, not yet governance-tunable. `CLASS_BUDGET` is
one third of the epoch emission; the 1-wei division dust
(`3 * CLASS_BUDGET < EMISSIONS_PER_EPOCH`) is never minted — it simply
never gets claimed by anyone.

Epoch 0 starts at `epochZero = block.timestamp` (deploy-time
immutable, `PointsSystem.sol:179,268`); `currentEpoch()` is
`(block.timestamp - epochZero) / EPOCH_DURATION_S` (`:292-294`).

The old `MANAGEMENT_POINTS_PER_ACTION = 5_000_000` flat-award constant
(Rust `contracts.rs:2073`) is **deleted** — see §6.3 divergence note.

### 6.2 Actor classes and weight sources

```solidity
enum Class { Borrower, Lender, RiskManager }
```
Cites `PointsSystem.sol:185-189`. All weight is CDT-dollar-value
units (1e18 ≈ $1), so the three classes are commensurable with zero
oracle calls — every feeder is already CDT-denominated at its source.

| Class | Weight source | Call site | Award hook | Sacrifice-multiplied? (§6.4bis) |
|---|---|---|---|---|
| `Borrower` | debt retired while a position is in a volatility window | `Cdp.sol` → `PointsSystem.onDebtAction` (see §6.3) | `_settle` → `_accrue(Borrower, owner, retired)` (`PointsSystem.sol:466-478`) | **No** — calls `_accrue` directly, not `_accrueFee`; no fee to give up |
| `Borrower` | Cdp interest-forward affiliate carve (owner ruling 2026-08-20) | `Cdp.sol.forwardInterestRevenue` (§6.2bis) | `awardAffiliateFee(affiliate, cut, Class.Borrower)` | Yes |
| `Lender` | LtvDisco depositor revenue residual | `LtvDisco.sol` `_claimRevenueInternal` STEP 3 (`LtvDisco.sol:1399-1426`) | `awardLenderRevenue(lender, dollarValue)` (`PointsSystem.sol:357-362`) | Yes |
| `Lender` | Transmuter realized tranche share-price appreciation at exit (owner ruling 2026-08-20, POINTS ONLY) | `Transmuter.sol._realizeAppreciation` (§6.2bis; full spec `specs/verbose/02-tranche-disco-revenue.md` §3.3bis) | `awardLenderRevenue(depositor, realized)` + `awardAffiliateFee(affiliate, realized × fee, Class.Lender)` per registered affiliate | Yes — plus the SEPARATE continuous sacrifice-settlement award at every touch point (`02-tranche-disco-revenue.md` §3.3ter) |
| ~~`RiskManager`~~ | ~~LtvDisco manager fee~~ | **DELETED** — `awardManagerFee` removed from PointsSystem AND `IPointsAwardable` (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — per-user manager machinery removed from the base organs) | ~~`awardManagerFee`~~ | — |
| `RiskManager` | curator fee settled by a listed `VenueVault`, shaped by the S2 alignment layer (§6.4ter) | `VenueVault.settleProtocolPayment` curator leg (§10.1 in `specs/verbose/00-protocol-architecture.md`) | `awardCuratorFee(curator, dollarValue, skinRatioWad, gainRatioWad)` — 4-arg since 2026-08-26 (S2) | Yes — applied AFTER the L1 skin multiplier and L3 loss discount |
| `RiskManager` | curator's OWN affiliate leg, a declared share of the curator's own fee (owner ruling 2026-08-20) | `VenueVault.settleProtocolPayment` affiliate leg (`VenueVault.sol:569-604`, §6.2bis) | `awardAffiliateFee(affiliate, affCut × scale, Class.RiskManager)` | Yes |

`RiskManager` now accrues ONLY via `awardCuratorFee` (bonded curators)
plus RiskManager-class affiliate legs (owner ruling 2026-08-19: "curator
is risk management class") — the prior "TBD, separate workstream" note for
curators is resolved. The former LtvDisco per-user manager-fee leg is
DELETED (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 —
per-user manager machinery removed from the base organs).

**Affiliates earn weight by fee value, in the CLASS of the actor whose
activity generated the fee** (owner ruling 2026-08-19: "affiliates
should earn fees in the same vein that managers do, by fee, but in the
class that their affiliate is earning said fee in"). This REVERSES the
earlier "affiliates keep their CDT fee but earn no emission weight"
position.
```solidity
function awardAffiliateFee(address affiliate, uint256 dollarValue, Class class_) external;
```
`awardAffiliateFee` takes an explicit `class_` parameter
(`PointsSystem.sol:37-38, 390-400`) because only the CALLER knows
whose activity generated the fee — the contract cannot infer it.
**Auth widened 2026-08-20** ("no dormant flows: affiliates paid &
pointed for borrowing, lending and risk management"): `NotAffiliateSource`
now gates on `msg.sender ∈ {ltvDisco, cdp, transmuter}` (three immutable
one-shot-wired peers) **OR** `curatorRegistry.isListed(msg.sender)` — the
same audited-template trust root `awardCuratorFee` uses, since the
curator-affiliate caller set (listed vaults) is open-ended by design
(`PointsSystem.sol:390-396`). `LtvDisco.sol`'s affiliate-split STEP
(`:1360-1397`) pays the affiliate split in CDT exactly as before and passes
`PointsSystem.Class.Lender` (`LtvDisco.sol:1382-1389`): the fee comes
out of a depositor's revenue claim, so the affiliate earns Lender-class
weight, same class as the depositor it is skimming from. The two
formerly-hypothetical call sites are now LIVE (§6.2bis):
`Cdp.forwardInterestRevenue`'s affiliate carve pays out of a borrower's
interest slice and passes `Class.Borrower`; `Transmuter._realizeAppreciation`
pays no funds at all (POINTS ONLY) but passes `Class.Lender` for a
depositor's realized tranche appreciation. `curatorRegistry.isListed`
covers a third, non-immutable case: a listed `VenueVault` reporting
its own affiliate's cut of the curator's fee, `Class.RiskManager`.

**`awardCuratorFee(curator, dollarValue, skinRatioWad, gainRatioWad)`**
(**4-arg since 2026-08-26**, the S2 curator-alignment layer) accrues
`RiskManager` weight for a curator's settled protocol fee, shaped by
the L1 skin multiplier and the L3 realized-loss discount before the
sacrifice multiplier — full mechanics in §6.4ter. Auth is
`curatorRegistry.isListed(msg.sender)` — any `VenueVault` the
`CuratorRegistry` lists may report its own curator's fee, the same
owner-audited-template trust root the redemption walk already relies
on. Reverts `NotListedVault` if the registry is unwired
(`address(0)`) or the caller is not listed. **`reportCuratorLoss(curator,
lossRatioWad)`** (L2 forfeiture + L3 loss accrual, §6.4ter) is gated by
the same listed-vault trust root PLUS the `curatorRegistry` itself
(so the redemption-incident `slash()` path can forfeit points). See
§10.1 in `specs/verbose/00-protocol-architecture.md` for the vault-side
call site (`VenueVault.settleProtocolPayment`, HP-2 three-way fee
split) — which as of S3 (2026-08-27) passes the HONEST
`(skinRatioWad, gainRatioWad)` (time-weighted own-share + bond over
managed TVL; realized gain over managed TVL), the `TODO(S3)`
placeholder deleted.

Every award hook is best-effort from the caller's side: LtvDisco hooks,
`Cdp.forwardInterestRevenue`'s per-row affiliate award, EVERY
`Transmuter._realizeAppreciation` award (depositor and each affiliate
row, individually), and `VenueVault`'s `awardCuratorFee` /
`awardAffiliateFee` calls are all wrapped in `try/catch` and never
revert the underlying revenue/payment flow. LtvDisco emits
`PointsCreditFailed(user, amount, isManager)` on failure
(`LtvDisco.sol:1352-1354, 1389-1391`) — the event is retained but
`isManager` is now ALWAYS `false` (the manager leg is DELETED per
docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23); `VenueVault`
silently swallows the failure since the affiliate leg has already paid
and the curator leg has already been buffered (G) regardless of whether
points credit succeeds; Cdp swallows
per-row failures inside `forwardInterestRevenue`'s own outer
`try/catch` (a failure there burns the WHOLE slice, §2.A.4 in
`01-credit-core.md`, not just the affiliate cut); Transmuter swallows
per-award failures directly in `_realizeAppreciation` (basis is already
decremented unconditionally before either award is attempted, so a
points failure never desyncs `costBasis`).

### 6.2bis Live affiliate call sites added 2026-08-20 ("no dormant flows")

Owner ruling: "affiliates paid & pointed for borrowing, lending and
risk management" — the three classes now each have a real affiliate
payment (or points-only equivalent) mechanism, closing every affiliate
surface that previously registered but never paid:

| Organ | Mechanism | Funds? | Class | Spec |
|---|---|---|---|---|
| `Cdp` | `forwardInterestRevenue` affiliate carve: each `_affiliations[pid]` row takes its own fee rate of the interest slice, registration-order clamped to `affiliateFeeMax` | YES — direct CDT `Tokenfactory.send` | `Borrower` | `01-credit-core.md` §2.A.4/§2.A.8 |
| `Transmuter` | `_realizeAppreciation`: realized tranche share-price appreciation at exit, prorated by cost basis | **NO — points only**, by design (funding it from principal was rejected, see `Transmuter.sol:1430-1474`) | `Lender` | `02-tranche-disco-revenue.md` §3.3bis |
| `VenueVault` | curator-declared `curatorAffiliate` takes `curatorAffiliateShareWad` OF THE CURATOR'S OWN fee leg, set via `setCuratorAffiliate` (immediate, no gate — §A4 curator splits are not limitable) | YES — deposit-asset `safeTransfer`, out of the curator's own cut, never the protocol or user cuts | `RiskManager` | `00-protocol-architecture.md` §10.1 |

LtvDisco's affiliate mechanism (`_claimRevenueInternal` STEP 3, §6.2
above) predates this ruling and is unchanged — it was already live,
already paid, already pointed. The `Cdp`/`Transmuter`/`VenueVault`
rows are what the ruling closed. Also closed the same day:
`LtvDisco.depositOnBehalf` now registers its passed `affiliate` for the
recipient instead of silently dropping it (see
`02-tranche-disco-revenue.md` §2.2).

### 6.3 Borrower class — the volatility-window state machine

PARITY target: Rust `check_volatile_window_and_update`
(`positions.rs:3895-3934`). State moved from CDP into `PointsSystem`
per owner ruling (§6 intro).

**Snapshot state** (`PointsSystem.sol:218-227`):
```solidity
struct WindowSnap { uint128 initialDebt; bool active; }
mapping(uint256 positionId => WindowSnap) public windowSnap;
```
`active` is the `Option` discriminant from Rust
`Position.vol_window_initial_debt: Option<Uint128>` — debt can
legitimately be 0, so a bare `initialDebt == 0` check cannot stand in
for "no snapshot".

**Cdp.sol call sites** — `onDebtAction` runs AFTER interest accrual
and BEFORE the transaction's own debt mutation, matching the Rust
insertion points (`positions.rs:701`, `:1483`):

| Call site | Cdp.sol lines |
|---|---|
| `repay` | `_accruePosition(p)` at :1948, hook at :1950-1953, LIFO debt drain begins after |
| `increaseDebt` (3-arg) | accrue at :1474, hook at :1475-1477, segment push after |
| `increaseDebt` (peg overload) | accrue at :1650-1651, hook at :1652-1653, segment compose after |

`_notifyPoints` (`Cdp.sol:4218-4232`) is the shared forwarder: it
builds the position's `denoms` array (bounded by
`MAX_COLLATERAL_ASSETS = 9`, `Cdp.sol:143`) and calls
`IPointsDebtSource(pointsSystem).onDebtAction(...)` inside a
`try/catch`, emitting `PointsHookFailed(positionId)` on failure — the
same best-effort pattern as the LtvDisco hooks (§6.2), so a
points/tracker failure can never brick a repay or a borrow.

**State machine** (`PointsSystem.sol:337-410`):
- **Entry**: if `tracker.anyVolatile(denoms)` is true and no snapshot
  is active, snapshot the pre-action `totalDebt` once
  (`s.active = true; s.initialDebt = totalDebt`,
  `positions.rs:3906-3908`). Never overwritten while the streak
  continues.
- **Exit**: when no asset is volatile, clear the snapshot
  unconditionally and award weight iff `initialDebt > currentDebt` — a
  strict two-point comparison (`positions.rs:3917-3918`,
  `contracts.rs:480-486`). Owner ruling: **no high-water-mark, no
  repay-timing requirement** — "as long as the debt ends lower."
- **DIVERGENCE from Rust**: the award is not the flat 5-point
  `MANAGEMENT_POINTS_REWARD` (`contracts.rs:2073`) but the debt
  actually retired, `initialDebt - currentDebt` (owner: "all the
  points should be weighted on the value moved"). Under a fixed pie
  (§6.4) the flat award was multi-position sybil bait — split one
  position into ten and collect ten flat awards; value-moved weighting
  is split-neutral because the sum of debt retired across N sibling
  positions equals the debt retired by one.
- The award lands **retroactively at window exit**: either on the
  next CDP debt action that runs the hook, or via the permissionless
  `settleWindow(positionId)` poke.

**`onDebtAction` also cranks the tracker opportunistically**
(`tracker.observeMany(denoms)`, `PointsSystem.sol:349`), giving the
Rust "update on price fetch" cadence without a keeper — almost always
a no-op per §6bis's cadence/floor gates.

**`settleWindow(positionId)`** (`PointsSystem.sol:379-393`) mirrors
Rust `CheckManagementPoints` (`contracts.rs:2115-2187`): permissionless,
reverts `StillInVolatileWindow` while any collateral asset is still
volatile after a fresh crank. Two notes:
- **Stale-interest overstatement**: debt is read from the CDP's
  `positionDebt` view, which does not fold in interest accrued since
  the position's last touch. This can only OVERSTATE `currentDebt`
  (never understate it), so it can only UNDERSTATE `retired` — a
  bias against the claimant, never a value-inflation vector.
  (`PointsSystem.sol:373-375`.)
- **Deleted-position behavior**: a fully-closed position reads
  `owner == address(0)` and `debt == 0` from the CDP reader. `_settle`
  clears the snapshot without awarding (`positionOwner != address(0)`
  guard, `:406`), matching Rust — the poke had no position to check
  either.

### 6.4 Claim — the pie IS the cap

```solidity
function claim(uint256 epoch, Class class_) external nonReentrant returns (uint256 amount) {
    if (epoch >= currentEpoch()) revert EpochStillOpen(epoch);
    if (class_ == Class.RiskManager) {                       // S2: L2 vesting gate
        uint256 vestedAt = epoch + OWNER_TBD_VESTING_EPOCHS;
        if (currentEpoch() < vestedAt) revert RewardStillVesting(epoch, vestedAt);
        ForfeitMarker memory m = forfeitMarker[msg.sender];
        if (m.set && m.epoch >= epoch && m.epoch <= vestedAt) {
            revert RewardForfeited(epoch, m.epoch);
        }
    }
    uint256 w = userWeight[epoch][class_][msg.sender];
    if (w == 0) revert NothingToClaim();
    uint256 total = classWeight[epoch][class_];
    userWeight[epoch][class_][msg.sender] = 0;               // effects before mint
    amount = MembraneMath.mulRatio(CLASS_BUDGET, w, total);  // floor(B * w / W)
    if (amount == 0) revert NothingToClaim();
    classClaimed[epoch][class_] += amount;
    Tokenfactory.mint(mbrn, msg.sender, amount);
}
```
Only **closed** epochs are claimable (`epoch < currentEpoch()`) — an
open epoch's class weight is still moving, so a share computed against
it is not final. **RiskManager claims additionally VEST** (S2,
2026-08-26): `currentEpoch >= epoch + K` and no forfeiture marker in
`[epoch, epoch + K]` — mechanics and rationale in §6.4ter. Borrower
and Lender claims are unchanged.

**The pie-is-the-cap argument.** `MembraneMath.mulRatio` is
`OZMath.mulDiv(n, num, den)` (`lib/Math.sol:53-55`), which floors.
`_accrue` (`PointsSystem.sol:461-466`) increments `userWeight[e][c][u]`
and `classWeight[e][c]` by the same amount in the same call, so for
any closed `(epoch, class)`, `Σ_u userWeight[e][c][u] == classWeight[e][c]
== W` exactly. Then:
```
Σ_u claim_u = Σ_u floor(CLASS_BUDGET * w_u / W) ≤ Σ_u (CLASS_BUDGET * w_u / W)
            = CLASS_BUDGET * (Σ_u w_u) / W = CLASS_BUDGET
```
so the per-`(epoch, class)` sum of all claims can never exceed
`CLASS_BUDGET`, structurally — no separate supply-cap check is needed.
This is why the Rust `total_mbrn_distribution <= max` check
(`contracts.rs:744-805`, `ClaimMBRN`) is **not reinstated**: it is
superseded by the claim formula itself. Unclaimed rounding dust and
zero-activity epochs simply never mint (`classClaimed` bookkeeping is
informational, not enforcement — the formula is the enforcement).

Emissions are **lazily minted**: `PointsSystem` holds MBRN's
`MINTER_ROLE` (granted at deploy) and never pre-funds a balance;
`Tokenfactory.mint` is only ever called from inside `claim`.

`pendingReward(epoch, class_, user)` (`PointsSystem.sol:445-453`) is
the read-only preview of what `claim` would pay; for the still-open
epoch this is an estimate that shrinks as other actors accrue weight
in the same class.

### 6.4bis Fee-sacrifice election (owner design 2026-08-20)

Per-(user, class) election: give up a ratio `r` of your future fees in
that class for `(1 + r)x` points on them (`r = 1e18` ⇒ 2x, `r = 5e17`
⇒ 1.5x). Unlike every other award path in this section, sacrifice is
**self-service and ungated** — no allowlist, no owner switch, no
timelock — because the mechanism is atomically self-consistent by
construction (below).

**State + setter** (`PointsSystem.sol:295-405`):
```solidity
mapping(address user => mapping(Class => uint256)) public sacrificeRatioWad;
uint256 public constant SACRIFICE_WAD = 1e18;

function setSacrifice(Class class_, uint256 ratioWad) external {
    if (ratioWad > SACRIFICE_WAD) revert SacrificeRatioTooHigh(ratioWad);
    sacrificeRatioWad[msg.sender][class_] = ratioWad;
    emit SacrificeSet(msg.sender, class_, ratioWad);
}
```
Immediate, reversible, per class — a curator can sacrifice
`RiskManager` fees while keeping `Lender` revenue whole.
`sacrificeRatioWad` is also exposed as a `view` on `IPointsAwardable`
(`PointsSystem.sol:54-57`) — the interface every payer contract reads
against.

**Multiplier scope — fee-backed awards ONLY.** `_accrueFee`
(`PointsSystem.sol:615-621`) applies `(1 + r)` and is the ONLY
internal path that reads `sacrificeRatioWad`:
```solidity
function _accrueFee(Class class_, address user, uint256 dollarValue) private {
    uint256 r = sacrificeRatioWad[user][class_];
    uint256 weighted = r == 0
        ? dollarValue
        : MembraneMath.mulRatio(dollarValue, SACRIFICE_WAD + r, SACRIFICE_WAD);
    _accrue(class_, user, weighted);
}
```
`awardLenderRevenue`, `awardAffiliateFee`, and
`awardCuratorFee` all route through `_accrueFee` — every fee-backed
hook in §6.2's table is in scope (`awardManagerFee` DELETED per
docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23) (see the table's new "Sacrifice-
multiplied?" column). `onDebtAction`'s Borrower-class
volatility-window award (§6.3) calls `_accrue` directly, bypassing
`_accrueFee` entirely — **the borrower-exemption rationale**: that
award is not backed by any fee the borrower paid (it is weighted on
debt retired, a pure risk-reduction signal), so there is nothing to
give up. Multiplying it on a sacrifice election would hand out a free
boost with no matching sacrifice, breaking the atomic-consistency
argument below for the one award path that has no fee leg to donate.

**The atomic-consistency argument — why no gate is needed.** Every
fee-backed award hook is called by a payer contract (LtvDisco, Cdp,
Transmuter, or a listed VenueVault) in the SAME transaction — often
the SAME internal call — that both (a) moves the fee, paying the
payee `(1 − r)` of it and redirecting the `r` share into the payee's
own yield pool (§6.2bis above; mechanics in `02-tranche-disco-
revenue.md` §4.2bis for LtvDisco and §3.3ter for Transmuter,
`01-credit-core.md` §2.A.4 for Cdp, `00-protocol-architecture.md`
§10.1 for VenueVault), and (b) awards the FULL pre-sacrifice
`dollarValue` to `PointsSystem`, which applies the SAME `r`
internally via `_accrueFee`. Both reads of
`sacrificeRatioWad[user][class_]` happen inside one transaction
against the same storage slot, so the fee actually forgone and the
points multiplier actually applied can never diverge: a user cannot
collect the boost without the fee having been given up in that exact
call, and cannot change `r` mid-flight to double-dip — each payer's
own call reads whatever value is current at its own execution time,
same as any other storage read. This is why `setSacrifice` needs no
timelock, no cooldown, and no owner gate: the worst a user can do is
elect a bad `r` for themselves.

**Forgone fees boost others at the payer's OWN pool**, never a shared
protocol account — see each organ's own spec for the mechanics:
LtvDisco folds sacrificed CDT back into `revenuePoolOf[asset]` (STEP
3.5); Cdp lets the sacrificed share ride the `residual` sent to the
`RevenueDistributor`; VenueVault simply does not debit `idleLedger`
for the sacrificed share, so it stays in `totalAssets()` and backs the
share price; Transmuter burns VT worth the sacrificed value without
touching `total_staked`, raising the per-share rate for every other
staker immediately (a CONTINUOUS settlement, not exit-only — see
§3.3ter in `02-tranche-disco-revenue.md`). In every case the
sacrificer is diluting non-sacrificers within a FIXED class pie (§6.4
still caps the total per-epoch emission) — this is the intended
trade, not a side effect. Two further, deliberate edge cases:
sacrificers dilute even other sacrificers (there is no separate
sub-pool per election); and a sole staker's own sacrifice
"self-reflects" — the pro-rata boost it funds includes that staker's
own remaining shares — which is inherent to donation-into-a-shared-
pool semantics, not a bug.

### 6.4ter Curator alignment — L1 skin, L2 vesting+forfeiture, L3 loss discount (S2, 2026-08-26)

Implements the PointsSystem stage (S2) of
`docs/CURATOR-INCENTIVE-ALIGNMENT.md` (owner rulings 2026-08-23) for
the **RiskManager class only** — Borrower and Lender are untouched.
**Every parameter is an `OWNER_TBD_*` placeholder constant** (doc §5:
"build with clearly marked placeholder constants and ask before
launch"): `VESTING_EPOCHS = 3`, `SKIN_FLOOR_WAD = 1e16`,
`SKIN_TARGET_WAD = 1e17`, `SKIN_MULT_CAP_WAD = 2e18`,
`DISCOUNT_CAP_WAD = 75e16`, `LOSS_DECAY_WAD = 5e17`,
`LOSS_SLOPE_WAD = 5e18`, plus the non-tunable numerical bound
`LOSS_DECAY_MAX_ITER = 32`.

**L1 — skin multiplier (`_skinMultiplier`).** `awardCuratorFee` takes
`skinRatioWad` = curator skin ÷ managed TVL, where **skin = registry
bond + time-weighted value of the curator's own vault shares** (OWNER
RULING 2026-08-26, recorded at doc §4 P1: bond and own-shares are
interchangeable capital; NO separate bond-eligibility gate — bond==0
&& shares==0 falls below the floor by itself; condition: the S3 wiring
must also slash the registry bond pro-rata on `reportCuratorLoss`,
since bond counts as skin only because it is at risk). Measured by the
calling audited template — the same trust root as the award itself.
Below `SKIN_FLOOR_WAD` the multiplier is **0**: the fee
still pays at the vault, the points are zero (floor-to-earn). At or
above the floor, `f = 1e18 + sqrtWad(min(skin, TARGET)/TARGET)` capped
at `SKIN_MULT_CAP_WAD`, with `sqrtWad(x) = MembraneMath.isqrt(x * 1e18)`
— exactly 2x at the target, concave so marginal skin always helps but
cannot be farmed. NOTE: at the floor exactly, f ≈ 1.316x — the doc's
prose "1x at the floor" is approximate; its own formula (implemented
verbatim) gives sqrt(FLOOR/TARGET) above 1x. Flagged for the owner's
parameter ruling.

**L2 — vesting + forfeiture.** RiskManager claims vest `K` epochs
(§6.4's gate). `reportCuratorLoss(curator, lossRatioWad)` (auth:
`curatorRegistry.isListed(msg.sender)`, same as `awardCuratorFee`)
forfeits the curator's unvested RiskManager weight for every epoch
still inside the vesting window at report time — `[e − K, e]` clamped
at 0. Implementation is marker + eager zeroing: the report zeroes
`userWeight` for the killed window (bounded K+1 loop) and stores a
per-curator `ForfeitMarker{epoch, set}`; `claim` reverts
`RewardForfeited` while the live marker falls in `[epoch, epoch + K]`
(this covers weight accrued to the report epoch AFTER the report; a
later report re-zeroes the old marker epoch before overwriting, so old
kills stay permanent). Coarse and CURATOR-KEYED by design (doc §L2).
Forfeited weight is never claimable and never mints; `classWeight` is
NOT reduced — pro-rata denominators stay fixed and the forfeited share
behaves like rounding dust, so ⟦PS-inv2⟧ still holds structurally.
`lossRatioWad` may be 0: a pure forfeiture signal (e.g. a registry
slash with no measured principal loss). Sacrificed RiskManager fees
ride the same `userWeight` entries, so they vest and forfeit
identically (the sacrifice toggle is a survival signal, doc §L2);
RiskManager-class AFFILIATE weight also vests (the gate is class-wide)
but only forfeits on a report against the affiliate's own address.

**L3 — decaying loss score.** Per-curator `lossScoreWad` +
`lastLossEpoch`, lazily decayed by `(1e18 − LOSS_DECAY_WAD)/1e18` per
epoch elapsed (loop capped at `LOSS_DECAY_MAX_ITER = 32`; the residual
past 32 halvings is sub-wei-economic). `reportCuratorLoss` adds
`lossRatioWad` after decay; `awardCuratorFee`'s `gainRatioWad` (epoch
realized gain ÷ TVL) is the earn-back — subtracted after decay,
floored at 0, applied UNCONDITIONALLY (even when the fee is 0 or skin
is below the floor: the gain is real either way). Discount at award
time: `g = min(DISCOUNT_CAP_WAD, LOSS_SLOPE_WAD × score / 1e18)` —
capped at 75% so a discounted curator always keeps marginal upside
(the anti-underwater-gambling guard; the big-loss deterrent is L2).
Live value view: `currentLossScore(curator)`.

**Shaping order** (award path): base fee → L1 `× f(skin)/1e18` → L3
`× (1e18 − g)/1e18` → sacrifice `× (1 + r)` inside `_accrueFee`. The
pre-sacrifice shaped weight never exceeds `dollarValue × 2` (⟦PS-inv7⟧).

**Call-site status (S3, 2026-08-27):** `VenueVault.settleProtocolPayment`
now passes the HONEST measurements — `(curatorNet × scale,
skinRatioWad, gainRatioWad)`. `skinRatioWad =
(CuratorRegistry.bondOf(vault) + time-weighted own-share value) ÷
managed TVL`, normalized to 1e18 (owner ruling 2026-08-26: bond and
own-shares are interchangeable capital); the own-share value comes from
an O(1) sliding-window (`SKIN_WINDOW_S = 90d`) time-weighted-average
accumulator checkpointed on every mint/burn touching the curator, so a
wash deposit just before settle counts for ~nothing. `gainRatioWad =
realized gain ÷ managed TVL` (the L3 earn-back). The `TODO_S3` floor
placeholder is DELETED. L2 vesting still applies in full. The loss
side is wired too: a realized settle-loss (`totalAssets <
lastSettledAssets`) calls `PointsSystem.reportCuratorLoss(curator,
lossRatio)` and `CuratorRegistry.slashOnLoss(vault, lossRatio)` (bond
bleeds pro-rata), after the fee-first-loss buffer (G) absorbs the loss
ahead of user principal. Both cross-organ calls are best-effort
(try/catch) so a permissionless settle never bricks. DiscoVault and
TrancheVault inherit this call-site next.

### 6.4quater AlignedVaultBase — the family-generic alignment base (S4, 2026-08-27)

Stage 4 of the wrapped-family consolidation (`docs/CURATOR-INCENTIVE-ALIGNMENT.md`
§6) lifts the alignment machinery out of `VenueVault` (the S3 template) into an
abstract `contracts/vaults/AlignedVaultBase.sol` (`is ERC4626,
ReentrancyGuardTransient`) so the two remaining family templates — DiscoVault
(S5) and TrancheVault (S6) — inherit a single audited L1-3+G surface instead of
re-implementing it. The extraction is **behaviour-identical**: the 60-test
`VenueVault` suite is unmodified and green, and every contract SHRINKS
(`VenueVault` runtime 20,224→20,128 B, `VenueVaultFactory` 23,459→23,328 B,
`RuleVaultFactory` 24,567→24,436 B — the last matters because both factories
embed `type(VenueVault).creationCode`, and `RuleVaultFactory` sat 9 B under
EIP-170; it now has 140 B of head-room).

**State variables (base).** `owner`, `curator`; `registry` (immutable),
`feeEpochZero` (immutable); the profit tracker `lastSettledAssets` +
`lossFloorAssets`; the curator-fee split `curatorFeeWad`/`pendingCuratorFee` +
affiliate `curatorAffiliate`/`curatorAffiliateShareWad`; the L1 skin accumulator
`curatorSkinTwShares`/`curatorSkinLastTs`; the G buffer `feeBufferLedger` /
`feeBufferByEpoch` / `feeBufferHeadEpoch`; and the `PendingUint192` shape (reused
by the template's own caps). Constants `WAD`, `EPOCH_DURATION_S`,
`VESTING_EPOCHS`, `SKIN_WINDOW_S`, `CURATOR_FEE_GATE_S`, `DECIMALS_OFFSET`.

**Entry points / internals (base).** `setCurator`/`transferOwnership`;
`declareCuratorFee`/`applyCuratorFee`/`setCuratorAffiliate`; `currentFeeEpoch`;
`withdrawBufferedFees`; the non-transferable `_update` (skin checkpoint) +
`_decimalsOffset`; and the internals `_ageCuratorSkin`, `_curatorSkinRatioWad`,
`_baselineAdd`/`_baselineSub`/`_zeroFloorSub`, `_bufferCuratorFee`,
`_absorbLossFromBuffer`, `_handleRealizedLoss`, `_settleCuratorLeg` (the 4-arg
`awardCuratorFee` with honest skin+gain), and `_afterSacrifice`.

**Template seam (virtual hooks the concrete vault supplies).** `_managedTVL()`
(the skin/gain-ratio denominator — VenueVault: `totalAssets()`);
`_creditBacking`/`_debitBacking` (move value into / out of user backing —
VenueVault: `idleLedger`); `_checkBacking()` (state-vs-balance tripwire);
`_guardTransfer` (non-transferability) and `_requireFeeWithinCap` (the WAD
fee-cap); and the abstract `onlyOwner`/`onlyCurator` modifiers. The role/transfer/
fee errors (`NotOwner`, `NotCurator`, `SharesNotTransferable`,
`CuratorFeeTooHigh`) are declared in the **concrete template** — Solidity
resolves a custom error by name+params, so the template owning the declaration
keeps `VenueVault.<Error>.selector` resolving (member lookup does not see
inherited errors) while the base still drives the revert through the seam.

**Invariants (unchanged from S3, now enforced in the base).** Realized-gains-only
accrual (implicit HWM: `lastSettledAssets` never lowered on loss); the
recognized-loss floor prevents a permissionless settle from re-reporting the same
loss depth twice (`test_LossBridge_BufferFirst_NoDoubleReport`); buffered curator
fees are excluded from `totalAssets()` until they vest or absorb a loss;
first-loss absorption precedes user principal; the skin ratio time-weights
own-shares over `SKIN_WINDOW_S` so a wash deposit in the settle block counts for
~0. A `MockAlignedVault` fixture (`test/AlignedVaultBase.t.sol`, 11 tests)
exercises the base in isolation — the proven root DiscoVault/TrancheVault inherit.

### 6.4quinquies DiscoVault — the pooled-disco family template (S5, 2026-08-27)

Stage 5 of the wrapped-family consolidation (`docs/CURATOR-INCENTIVE-ALIGNMENT.md`
§6): `contracts/vaults/DiscoVault.sol` (`is AlignedVaultBase`) pools user MBRN
into an ERC-4626 vault whose CURATOR manages a single LtvDisco backing-deposit
book — the replacement for the per-user LtvDisco manager machinery deleted in
Stage 1 (commit a215615). PORT-ONLY. Factory: `contracts/DiscoVaultFactory.sol`
(the `VenueVaultFactory` CREATE2 shape, `isFactoryVault` alias); tests:
`test/DiscoVault.t.sol` (31 template + 4 factory/registry tests).

**Two-token economics (load-bearing).** LtvDisco principal is MBRN (the vault
asset) and NEVER gains — it only bleeds via `depositLossIndex` haircuts; revenue
arrives as CDT. The base therefore carries the LOSS side over MBRN while the
template adds a parallel CDT revenue leg; the base's MBRN-denominated
`_settleCuratorLeg`/fee-buffer machinery is intentionally unused (the MBRN
buffer is empty by construction, so `_absorbLossFromBuffer` draws 0).

**MBRN backing book.** `totalAssets = idleLedger + Σ_denom
disco.userBalanceOf(vault, denom) + Σ pending-unstake value`. `openBacking`
moves idle MBRN into `disco.submitDeposit(denom, slot, amount, 0, vault)`
(1:1 entry mint ⇒ TVL-neutral; ≤ `MAX_BACKED_DENOMS = 10` denoms). Exit is
LtvDisco's two-step unstake: `requestBackingWithdraw` (one pending request per
deposit key, ≤ `MAX_PENDING_UNSTAKES = 10`) → cooldown → `syncBackingWithdraw`
(permissionless). Because `completeUnstake` is PERMISSIONLESS on LtvDisco, a
third party can complete the vault's request and land MBRN untracked; the
pending record keeps valuing those proceeds (at the CURRENT loss index —
conservative, the index is monotone) so a griefer cannot manufacture a phantom
loss → bond slash. Disambiguation for a dead request row: LtvDisco's
`pruneExpiredUnstakes` deletes expired rows WITHOUT payout, so `sync`
discriminates completed-vs-pruned by the deposit's VT delta (only completion
burns VT; every `submitDeposit` mints a fresh key) and credits idle only for a
real completion, clamped to the measurable untracked surplus.
`cancelBackingWithdraw` rides `restake` (works past the window). Slot placement
(`moveBackingSlot`, `requestBackingSlotLower`/`cancelBackingSlotLower`) wraps
LtvDisco's event-only slot moves with curator auth.

**Loss surfacing (P2's L3 signal).** `settleLoss()` (permissionless) compares
`totalAssets` to the base baseline/floor and routes any NEW shortfall —
`depositLossIndex` haircuts on the pooled book — through the inherited bridge:
`reportCuratorLoss` (L2 forfeiture + L3 score) + `slashOnLoss` (pro-rata bond
slash), no-double-report via `lossFloorAssets`; principal moves shift baseline
and floor in lockstep.

**CDT revenue leg.** `claimRevenue(denoms)` pulls
`disco.claimRevenueForUser(vault, denom)`; `processRevenue()` (permissionless)
treats every CDT held beyond the two tracked CDT pots as newly arrived (robust
to third-party disco claims and `requestUnstake`'s auto-claim). Split:
`curatorFeeWad` × arrived → curator leg (affiliate cut paid immediately;
curator net BUFFERED in CDT FIFO epoch buckets, `withdrawBufferedCdtFees`
after `VESTING_EPOCHS` — the G twin, **VEST-ONLY**: losses are MBRN so the CDT
buffer never first-loss draws); sacrifice (`_afterSacrifice`, RiskManager
class) folds back to depositors; remainder streams via the `accCdtPerShare`
MasterChef accumulator. Points ride the gross legs: 4-arg `awardCuratorFee`
with dollarValue = CDT fee (CDT ≈ $1 ambient convention), honest
`skinRatioWad` from the base accumulator, `gainRatioWad` = arrived CDT ÷
managed MBRN TVL (RATIO-shaping convention — 1 MBRN ≈ 1 CDT — flagged in the
contract NatSpec; no funds move on it). No protocol/`settlePayment` leg: disco
revenue was already protocol-split upstream, and the vault does not rank for
redemption protection.

**Lender-points pass-through (template obligation, doc §6).** LtvDisco's
`awardLenderRevenue` credits the DEPOSITOR — the vault address. PointsSystem is
UNCHANGED (delta 0): the vault calls `PointsSystem.claim(epoch, Class.Lender)`
itself via `claimLenderPoints(epochs[])` (permissionless, best-effort per
epoch, `NoShares`-guarded) and folds the minted MBRN into `accMbrnPerShare`;
users `collect()` both accumulators. Accruals settle in `_update` BEFORE any
balance change → wash-proof (a post-claim depositor collects 0 of it) and
exit-safe (a full redeem settles into `pending` first). SAME-TOKEN DISCIPLINE:
the pass-through pot (`undistributedLenderMbrn`) is excluded from
`totalAssets`, `idleLedger`, and the share price; `_checkBacking` tripwires
both tokens (`mbrn ≥ idle + pot + base buffer`, `cdt ≥ cdtBuffer + dividends`).

**Listing (multi-factory registry).** `CuratorRegistry.addFactory(factory)` —
launch-window `onlyOwner`, add-only, ≤ `MAX_EXTRA_FACTORIES = 8`, renounce
freezes (house semantics) — approves `DiscoVaultFactory` beside the primary
`vaultFactory`; `list()` recognizes a vault from ANY approved factory
(`_factoryRecognized` bounded walk). New optional probe
`IVaultRedemptionCapable.redemptionCapable()`: DiscoVault answers `false`
(MBRN-denominated — no USDC to serve), so `_isRedemptionExposed` classifies it
un-exposed and the RedemptionEngine's bucket walk skips it instead of slashing
it; vaults without the probe keep the `asset() != cdt` rule (behaviour
unchanged). Deploy sim (`script/DeployFullSystem.s.sol`) creates + lists a
flagship and asserts approval, listing, non-exposure, and wiring.

### 6.4sexies TrancheVault — the tranche family template (S6, FINAL, 2026-08-27)

Stage 6 — the FINAL stage of the wrapped-family consolidation
(`docs/CURATOR-INCENTIVE-ALIGNMENT.md` §6): `contracts/vaults/TrancheVault.sol`
(`is AlignedVaultBase`) pools user CDT into an ERC-4626 vault whose CURATOR
manages the vault's junior/senior allocation in a single Transmuter tranche —
the aligned replacement for the native `transmuterManagerFee` that was
DECLARED-BUT-DEAD and DELETED in Stage 1 (doc §3 row 4 / §4 P4). It GENERALIZES
`LqBidderVault` ("the wrapper IS the depositing tranche user") by adding the
L1-3+G alignment stack the zero-discretion LqBidderVault deliberately omits;
LqBidderVault is untouched (its 31-test suite stays green — S6 is a NEW template
alongside, not a refactor). PORT-ONLY. Factory:
`contracts/TrancheVaultFactory.sol` (the `DiscoVaultFactory` CREATE2 shape,
`isFactoryVault` alias); tests: `test/TrancheVault.t.sol` (26 template + 2
factory/registry tests). Sizes: TrancheVault 16,536 B, TrancheVaultFactory
19,769 B; Transmuter + SacrificeLedger UNCHANGED (delta 0).

**Single-token economics (why the BASE gain flow is reused, not forked).**
Unlike DiscoVault's two tokens, the Transmuter tranche is single-token:
`asset() == CDT ==` deposit asset AND appreciation currency. A position is a
rebasing share `stakeValue = vt × total_staked / vault_token_supply`, read
ρ-quoted through the tithe ledger by `Transmuter.previewSettledBalance`
(net of any sacrifice tithe). `total_staked` rises on `addRevenue` /
`distributeSwapFees` (gain) and is haircut in place by the CDP waterfall
(`absorbFromJunior`/`absorbFromSenior`) (loss). So realized appreciation IS a
CDT gain that lands in the vault on exit — the base's `_settleCuratorLeg` GAIN
path is used DIRECTLY (the VenueVault shape), and the base CDT fee-first-loss
buffer (G) genuinely first-loss absorbs because loss denom == buffer denom ==
CDT (contrast DiscoVault's vest-only CDT twin, §6.4quinquies).

**Managed TVL + position book.** `totalAssets = idleLedger +
_sidePosition(senior) + _sidePosition(junior)`, each side = the ρ/tithe-quoted
`previewSettledBalance(vault, trancheAsset, junior).stakeValue`. Deposits enter
SENIOR (`_enterTranche(false, assets)` → `enterVault(vault, assets, 0, …)`) —
post-onboarding senior is freely exitable, the instant-liquidity leg — and are
principal-neutral (baseline lifts). Withdrawals GATHER by exiting senior
(`_gatherCdt`: `vt = ceil(want × vtBal / stakeValue)`, `exitVault(…, WithdrawAs.CDT)`,
credit the measured CDT delta), which also realizes the vault's Lender points.
`maxWithdraw` bounds to `idle + senior stakeValue` ONLY (junior rides the
switching-intent cooldown and is not instant). A CDT-thin pool may settle part
of an exit in the paired leg, landing as an untracked balance (donation-inert;
a future composition-redeem forwards it — the LqBidderVault `redeemAsComposition`
shape is the extractable candidate flagged for a later stage, NOT built here).

**Curator management lever.** `moveToJunior(vt)` / `moveToSenior(vt)` reshuffle
between the two sides via a net-zero `requestTrancheUpdate(vault, add, remove)`
(auth `msg.sender == user == vault`, Transmuter.sol:3112) — no realization, no
principal moved, TVL-neutral. The Transmuter reverts the REMOVE side on any
outstanding sacrifice tithe debt (`d > 0`); the curator settles it (exit +
re-enter) first — a rare, documented constraint. `setVaultSacrifice(r)` elects
the vault-as-depositor's continuous Class.Lender ratio via
`PointsSystem.setSacrifice` (the tithe knob `SacrificeLedger._liveRatio` reads):
the vault gives up r× of its tranche yield (it stays in the pool, boosting
co-depositors) for (1+r)× Lender points that flow through the pass-through.
This is DISTINCT from the curator's OWN Class.RiskManager fee-sacrifice toggle
the base reads at settle — different actor, different class, no interaction.

**Realized-appreciation settle (`settle()`, permissionless).** Loss branch
(`ta < refAssets`): the inherited bridge (buffer first-loss → `reportCuratorLoss`
L2/L3 → pro-rata `slashOnLoss`), gated by `lossFloorAssets` so the same depth
never re-reports. Gain branch: `curatorPay = curatorFeeWad × (ta −
lastSettledAssets)`; the fee is gathered into idle by exiting senior shares
(best-effort — the leg never bricks the permissionless settle) and paid through
the base `_settleCuratorLeg` (affiliate leg immediate, curator net into the CDT
G buffer with `_afterSacrifice` fold-back, honest-skin+gain `awardCuratorFee`).
The depositor remainder simply stays in backing (share price). Recovery above
the HWM retires the floor.

**Lender-points pass-through (template obligation, doc §6).** The Transmuter's
`awardLenderRevenue` credits the DEPOSITOR — the vault — on exit-realized
appreciation and via the sacrifice-ledger flush. PointsSystem is UNCHANGED
(delta 0): the vault calls `PointsSystem.claim(epoch, Class.Lender)` itself in
`claimLenderPoints(epochs[])` (permissionless, best-effort per epoch,
`NoShares`-guarded) and folds the minted MBRN into `accMbrnPerShare`; users
`collect()`. Accruals settle in `_update` BEFORE any balance change → wash-proof
+ exit-safe. SAME-TOKEN DISCIPLINE is CLEANER here than DiscoVault: emissions
(MBRN) and the asset (CDT) are DIFFERENT tokens, so the pass-through pot
(`undistributedLenderMbrn`, MBRN) is structurally separate from the CDT share
price; `_checkBacking` tripwires both (`cdt ≥ idle + feeBuffer`, `mbrn ≥ pot`).

**Listing (multi-factory registry).** `TrancheVaultFactory` is a THIRD approved
extra factory (`CuratorRegistry.addFactory`, same launch-window semantics as
§6.4quinquies). `redemptionCapable()` answers `false` (CDT-denominated — the
`asset() == cdt` fallback reaches the same verdict, this makes intent explicit),
so the RedemptionEngine bucket walk skips it. Deploy sim
(`script/DeployFullSystem.s.sol`) creates + lists a flagship over the WETH
senior tranche and asserts approval, listing, non-exposure, and wiring.

### 6.5 Auth model — immutables, one-shot, no owner

No `owner`, no `governance`, no timelock. Five privileged relationships,
all fixed once:

| Field | Set | Guard |
|---|---|---|
| `mbrn` (immutable) | constructor | — |
| `epochZero` (immutable) | constructor, `= block.timestamp` | — |
| `deployer` (immutable) | constructor, `= msg.sender` | only ever used to gate `initialize` |
| `cdp` | `initialize` | `NotDeployer` / `AlreadyInitialized` / `ZeroAddress` |
| `ltvDisco` | `initialize` | same |
| `transmuter` | `initialize` | same |
| `volTracker` | `initialize` | same |
| `curatorRegistry` | `initialize` | same |

`initialize(cdp_, ltvDisco_, transmuter_, volTracker_, curatorRegistry_)`
(`PointsSystem.sol:316-337`, now **5-arg** — `transmuter_` added
2026-08-20 alongside the Lender-class appreciation-points hooks,
§6.2bis; `curatorRegistry_` was the prior addition, alongside the
curator-fee award hook) is deployer-gated and callable exactly once
(`cdp != address(0)` guards re-entry into wiring). After it runs, the
contract has **no privileged surface at all** — `onDebtAction` is
`NotCdp`-gated (`awardManagerFee` DELETED per docs/CURATOR-INCENTIVE-ALIGNMENT.md
§6, RULED 2026-08-23),
`awardLenderRevenue` is gated on `msg.sender ∈ {ltvDisco, transmuter}`
(§6.2), `awardAffiliateFee` is `NotAffiliateSource`-gated on
`{ltvDisco, cdp, transmuter}` **or** `curatorRegistry.isListed(msg.sender)`
(§6.2/§6.2bis), `awardCuratorFee` **and `reportCuratorLoss`** are gated
on `curatorRegistry.isListed(msg.sender)` (§6.2/§6.4ter), and every
other external (`claim`, `settleWindow`, the views) is open.

**Removed rails, explicitly, per owner ruling 2026-08-19**: the
four per-action allowlists (`managementSources`, `affiliateSources`,
`managerSources`, `actionSources`) and their `setXxxSource` toggles;
the reward-token registry (`addRewardToken` / `removeRewardToken`,
`redemptionRates`); the redemption ledger (`balances`,
`totalPointsOutstanding`, `redeem`); `pauseRedemptions`; and the
`_applyConfigChange("points.redemption_rate" | "points.paused", …)`
timelock branches. None of these exist in the rewritten contract.
`Cdp.setPointsSystem` (`Cdp.sol:929-934`) is the CDP-side mirror of
the same one-shot-wiring shape: owner-gated, reverts
`AlreadyInitialized` once set.

### 6.6 Invariants (PointsSystem) — replaces the old §6.6

The old ledger invariants (P1 balance-total-eq-sum, P4
authority-registry-enforced over four allowlists, P5's dependence on
a dropped MBRN cap) do not carry over — there is no balance ledger
and no allowlist registry left to protect. New library predicates:

⟦PS-inv1⟧ **inv_class_weight_eq_sum** `(ghost, log)` —
`classWeight[e][c] == Σ_u userWeight[e][c][u]` for every `(epoch,
class)`. Held structurally by `_accrue` writing both in one call
(`PointsSystem.sol:461-466`) and by `claim` zeroing only the caller's
`userWeight` entry without touching `classWeight` (the total is a
running sum, not a live re-derivation). This is the load-bearing fact
behind §6.4's pie-is-the-cap argument.

⟦PS-inv2⟧ **inv_claimed_le_budget** `(cheap, structural)` —
`classClaimed[e][c] ≤ CLASS_BUDGET` for every `(epoch, class)`.
Follows from PS-inv1 plus the floor-division argument in §6.4; not
separately enforced by a revert (there is nothing to enforce — the
formula cannot produce a violation).

⟦PS-inv3⟧ **inv_claim_le_pro_rata** `(cheap, structural)` — a single
`claim` never pays more than `mulRatio(CLASS_BUDGET, w, total)` for
the caller's own `w` at call time; `w` is zeroed before the mint
(`PointsSystem.sol:429-430`), so re-entrant or repeated claims in the
same epoch cannot double-pay. Witnessed by `nonReentrant` +
effects-before-interaction ordering.

⟦PS-inv4⟧ **inv_no_owner_no_privileged_surface** `(structural)` —
grep-clean: no `onlyOwner`, no `Ownable`, no governance address, no
`_applyConfigChange` call in `PointsSystem.sol`. Supersedes the old
P3 (`inv_owner_governance_distinct`) — there is no owner/governance
pair to keep distinct because neither role exists.

⟦PS-inv5⟧ **inv_rm_claim_vested** `(cheap, revert)` — S2, 2026-08-26:
a RiskManager-class claim for `epoch` only succeeds once
`currentEpoch >= epoch + OWNER_TBD_VESTING_EPOCHS`. Enforced by the
`RewardStillVesting` revert in `claim` (§6.4/§6.4ter). Borrower and
Lender claims are exempt by construction (the gate is class-scoped).

⟦PS-inv6⟧ **inv_forfeit_window_blocks** `(cheap, revert)` — a
RiskManager claim must revert (`RewardForfeited`) exactly when the
caller's live `ForfeitMarker` falls in `[epoch, epoch + K]`; historic
kills are enforced permanently by the eager `userWeight` zeroing at
report time (which lands the claim in `NothingToClaim` instead).
Forfeiture never reduces `classWeight`, so PS-inv1's equality becomes
`>=` for (epoch, class) cells touched by a forfeiture — same direction
as post-claim state, and PS-inv2 is unaffected (the pie only ever
under-mints).

⟦PS-inv7⟧ **inv_shaped_weight_bounded** `(cheap, log)` — the
pre-sacrifice shaped RiskManager weight for one fee never exceeds
`dollarValue * OWNER_TBD_SKIN_MULT_CAP_WAD / 1e18` (the skin
multiplier is capped at 2x and the L3 discount only lowers).

**What died and why**: P1 (balance-ledger sum) — no balance ledger.
P2 (`MANAGEMENT_POINTS_PER_ACTION` constant) — constant deleted, the
award is now value-moved (§6.3). P3 (owner≠governance) — no owner or
governance. P4 (allowlist-enforced auth) — replaced by PS-inv4's
stronger claim (no privileged surface to gate). P5 (composite
capital-loss witness tied to the dropped MBRN cap) — replaced by
PS-inv2, which is a real structural bound rather than a runtime check
of a since-deleted field.

**Runtime status**: no `_checkInvariants()` defensive call in the
new contract — the bounds are structural (PS-inv1/2/3 hold by
construction of `_accrue`/`claim`, not by a post-condition revert).

---

## 6bis. VolatilityTracker (new)

`contracts/VolatilityTracker.sol` — per-asset realized-volatility ring
buffer and the "volatile window" predicate consumed by `PointsSystem`
(§6.3). Un-suspended 2026-08-19 with narrow scope; see
`specs/OPEN_QUESTIONS.md` §3 for the suspension/un-suspension history.
It is a **separate contract**, not CDP state, for two reasons
(`VolatilityTracker.sol:29-36`): `Cdp.sol` is already ~50,177 B against
EIP-170's 24,576 B ceiling and cannot absorb new bytecode; and every
CDP price-fetch helper (`_resolvePrices`, `Cdp.sol:4170`;
`_resolvePricesView`, `Cdp.sol:4531`) is `internal view`, so it
literally cannot host a storage write — Rust's
"update inside the price-fetch path" cadence is unrepresentable at the
fetch site in Solidity.

PORT OF the CosmWasm tracker living inside the CDP contract: Rust
`CollateralVolatility { index, volatility_list, raw_volatility_list }`
(`membrane-core/contracts/cdp/src/state.rs:91-98`), `VOLATILITY` /
`STORED_PRICES` maps (`state.rs:147-148`), update path
(`query.rs:402-434`), `VOLATILITY_LIST_LIMIT = 48` (`query.rs:25`),
predicate `is_in_volatile_window` (`positions.rs:3871-3889`).

### 6bis.1 Storage layout

```solidity
struct VolState {
    uint8  count;          // live samples, saturating at 48
    uint8  head;            // next write index, mod VOLATILITY_LIST_LIMIT
    uint48 lastSampledAt;   // timestamp of most recent sample
    uint64 sum;              // running sum of live samples
    uint128 storedPrice;    // last observed price (Rust STORED_PRICES)
}
mapping(bytes32 asset => VolState) public volStateOf;              // 1 slot/asset
mapping(bytes32 asset => uint256[6]) private _samples;             // 6 slots/asset, 8×uint32 packed each

struct EwmaState { uint128 ewShort; uint128 ewLong; }
mapping(bytes32 asset => EwmaState) public ewmaOf;                  // 1 slot/asset — relative-arm state (§6bis.3)
```
Cites `VolatilityTracker.sol:158-190`. An observation costs exactly 2
SSTOREs (one header slot + one packed sample slot) regardless of ring
depth — the O(1) replacement for Rust's `remove(0)` shift, which would
cost up to 48 SSTOREs per observation in Solidity
(`VolatilityTracker.sol:40-47`) — plus one more SSTORE for the EWMA
pair on every SAVED sample (`:326-336`). `sum` is bounded by
`48 * type(uint32).max ≈ 2.06e11`, so `uint64` cannot overflow.

### 6bis.2 The 1% floor + 1-hour cadence

Two independent gates on `_observe` (`VolatilityTracker.sol:268-350`):

- **`MIN_SAMPLE_MOVE = 10_000`** (1e6-scaled, i.e. 1%): a sample is
  only SAVED when `|new - stored| / stored ≥ 1%`. Sub-1% drift
  accumulates against the anchored `storedPrice` until it crosses the
  floor, then records as one sample — the stored price is only
  advanced on a save, not on every observation. Owner ruling: "if the
  price isn't more than 1% different we don't save the sample." This
  is the primary anti-manipulation property: every live sample is
  ≥ 1%, so a flood-the-buffer-with-dust-moves attack (cf. the Inverse
  Finance sampling exploit, 2022-04-02) is structurally dead — no
  sample, and therefore no predicate arm, can ever fire on a sub-1%
  move.
- **`MIN_SAMPLE_INTERVAL_S = 1 hours`**: at most one sample per asset
  per hour, so the 48 slots span ≥ 48h of real history and the CDP
  hot path almost never pays the sample-write gas — only the first
  qualifying touch in an hour writes.

Both are `constant`; there is no owner path to change either.

### 6bis.3 Predicate (REPLACED — owner re-ruling 2026-08-20)

```solidity
uint32 public constant SPIKE_ABS_MOVE   = 20_000;  // 2% — absolute arm
uint64 public constant STALENESS_GATE_S = 48 hours; // whole-predicate staleness gate
uint8  public constant MIN_SAMPLES_LIVE = 8;        // relative-arm warm-up floor

function isVolatile(bytes32 asset) public view returns (bool) {
    VolState memory s = volStateOf[asset];
    if (s.count == 0) return false;
    if (block.timestamp - uint256(s.lastSampledAt) > STALENESS_GATE_S) return false;

    // Absolute arm — depeg / outsized single move.
    uint32 latest = _sampleAt(asset, _lastIndex(s.head));
    if (latest >= SPIKE_ABS_MOVE) return true;

    // Relative arm — self-calibrating short-vs-long vol ratio.
    if (s.count < MIN_SAMPLES_LIVE) return false;
    EwmaState memory e = ewmaOf[asset];
    return uint256(e.ewShort) * 4 > uint256(e.ewLong) * 5;   // ewShort/ewLong > 1.25, division-free
}
function anyVolatile(bytes32[] calldata assets) external view returns (bool);  // ANY qualifies
```
Cites `VolatilityTracker.sol:112-134` (constants), `:381-394`
(predicate). **DELIBERATE DIVERGENCE from Rust** `is_in_volatile_window`
(`positions.rs:3871-3889`, `latest > buffer mean`) — the mean rule was
a straight parity port through 2026-08-19, then RETIRED after the
cross-asset study in §6bis.5 showed it is scale-free noise (~30% of
hours flagged at 13-15% precision on every asset regardless of how
volatile that asset actually is). The shipped predicate is a
**staleness gate + two independent arms**, evaluated in order:

1. **Staleness gate** — `block.timestamp - lastSampledAt > 48h` closes
   the window unconditionally before either arm runs. Bounds every
   window's tail to 48h past the last qualifying move; kills the
   "frozen-open" pathology where a starved buffer holds a stale flag
   indefinitely (§6bis.5).
2. **Absolute arm** — the most recently SAVED move is `≥ 2%`
   (`SPIKE_ABS_MOVE`). The depeg alarm: a slow-moving collapse (DAI's
   real 5.6% depeg, §6bis.5) does not generate enough saved samples
   fast enough to move the relative arm, but a single `≥2%` saved move
   is volatile for ANY asset regardless of sample history depth.
3. **Relative arm** — `ewShort * 4 > ewLong * 5` (division-free
   `ewShort/ewLong > 1.25`), gated on `count ≥ MIN_SAMPLES_LIVE = 8` so
   a young buffer's short EWMA has a meaningful baseline before it can
   fire. The self-calibrating detector: an asset's OWN short-run vol
   elevated against its OWN long-run vol, rather than one fixed
   cross-asset threshold.

**EWMA maintenance** (`_ewmaStep`, `VolatilityTracker.sol:464-471`):
`ew += (x - ew) >> gainShift`, signed, applied once per SAVED sample.
`ewShort` uses `gainShift = 3` (~6-save half-life); `ewLong` uses
`gainShift = 6` (~44-save half-life). **Seeding**: on an asset's first
saved sample (`s.count == 0` at write time), BOTH `ewShort` and
`ewLong` are seeded directly to that sample rather than starting from
zero (`VolatilityTracker.sol:328-330`) — seeding from zero would let
the short EWMA converge faster than the long one and fire the ratio
arm spuriously through a young buffer's entire warm-up (the ratio
would read `>1` on the way up from two different zeros, not because
the asset is actually more volatile short-term).

Sample-value semantics (raw fractional move, 1e6-scaled, saved only on
`≥1%`, at most one per hour) are UNCHANGED from §6bis.2 — only the
boolean predicate reading the derived ring/EWMA state changed. The
arithmetic mean (`s.sum / s.count`) is still maintained and exposed via
`meanVolatility` for views, but `isVolatile` no longer reads it at all.
A position is in-window if ANY collateral asset qualifies
(`positions.rs:3875`, `PointsSystem.sol` consumer at `:419`).

### 6bis.4 Divergences from Rust (all deliberate, all documented at `VolatilityTracker.sol:38-80`)

1. **O(1) ring, not shifting FIFO** — §6bis.1.
2. **`MIN_SAMPLE_MOVE` save-floor** (owner ruling) — §6bis.2. Not
   present in the Rust reference at all; a genuinely new safety
   property, not a behavioral gap.
3. **`index` / `volatility_list` (the "speed" list) not ported.** In
   Rust these feed ONLY the supply-cap damping in `rates.rs:737-748`,
   never the window predicate — the predicate reads
   `raw_volatility_list` exclusively (`positions.rs:3876`,
   `query.rs:1068`). Porting them into a points contract that has no
   supply-cap concept would be dead weight.
4. **Predicate replaced wholesale** (owner re-ruling 2026-08-20,
   cross-asset study — §6bis.5). Not a Rust-parity divergence in the
   usual sense: the earlier port (`latest > buffer mean`) WAS a
   faithful parity port of `is_in_volatile_window`, and is now
   understood to be structurally noisy rather than a parity target
   worth preserving. The ring buffer, its running `sum`, and
   `meanVolatility` all SURVIVE unchanged for views and the sample
   pipeline (§6bis.1) — only the boolean predicate that reads them
   changed.

### 6bis.5 Empirical note — window openness and the cross-asset predicate study

**2026-08-19 (BTC/ETH, motivated the re-examination).** Internal
simulation replaying Coinbase hourly OHLC 2022-2025 for BTC and ETH
through the then-current mean-rule predicate: the volatile window was
open roughly **30% of hours** for both assets, and roughly **80% of
open-time was "frozen carry"** — open with no new sample saved since
the window opened (price drifting within the 1% floor of the last
anchor). A scale-free rule behaving near-identically on two
differently-volatile assets is what prompted the larger study below.

**2026-08-20 (cross-asset study, owner re-ruling).** Replaying
Coinbase hourly data 2023→2026-08 through candidate predicates across
DOGE, SOL, ETH, BTC, LINK, CBETH-ETH, USDT, and DAI — a ~3x range of
realized volatility from majors down to a wrapped-ETH pair and two
stablecoins:
- The **mean rule** (`latest > buffer mean`) fires on **~30% of
  hours** at **13-15% precision** on EVERY asset in the set — scale-free
  noise, not a volatility signal: precision does not improve on calmer
  assets the way a useful detector's should.
- A **flat absolute threshold alone** swings from **0% to 16%**
  flagged-hours depending on the asset — no single cutoff works across
  a DOGE-to-USDT vol range.
- The **gated EWMA ratio** (`ewShort/ewLong > 1.25`,
  `MIN_SAMPLES_LIVE`-gated) flags **~2% of hours** at **89-98%
  precision** across the full 3x vol range — self-calibrating per
  asset, unlike either rule above.
- **DAI's real 5.6% depeg was invisible to the pure ratio arm** — a
  slow-moving stablecoin collapse does not produce enough saved
  samples fast enough to move the EWMA pair. This is why the
  **absolute arm** (`SPIKE_ABS_MOVE = 2%`) exists alongside the ratio:
  it catches the depeg the ratio structurally cannot.
- A **starved ratio-pair buffer froze the naive flag ON for months**
  in the backtest — an asset whose sampling starves keeps whatever
  `isVolatile` value it last computed, indefinitely. Measured
  **80-99% of the mean rule's "open" time was stale carry**. This is
  why the **staleness gate** (`STALENESS_GATE_S = 48h`) sits in front
  of both arms in §6bis.3.

Net: `isVolatile` moved from a noisy, always-flagging-somewhere mean
comparison to a ~2%-of-hours, high-precision detector with an explicit
depeg backstop and an explicit staleness bound. 48 ring slots still
span **roughly two weeks** of *sample* memory rather than 48 hours of
*wall-clock* memory in a slow market (most hours produce no sample at
all) — that framing from the 2026-08-19 note is unaffected by the
predicate swap, since it describes the sample pipeline (§6bis.1-2),
not the predicate that reads it.

---

## 7. State variables (consolidated table)

Already enumerated per-contract in §1.6, §2.1, §3.3, §4.1, §5.3, §6.1/§6.3/§6bis.1.
This section serves as a cross-cutting index.

| Contract | Slot | Type | Hot path |
|----------|------|------|----------|
| Governance | `_proposals`, `_pending`, `hasVoted` | mapping | `castVote`, `endProposal` |
| Staking | `_deposits`, `accFeePerUnit`, `lastIdx` | mapping | `stake`, `depositFee`, `claimRewards` |
| Vesting | `_allocations`, `_schedules`, `oldMbrnReceived`, `mintedMbrn`, `totalOldMbrn` | mapping + scalars | `addVestedTransmutation`, `withdrawVestedUnlocked` |
| Acquisition | `_userDeposits`, `_currentAcquisitionWindow`, `_acquisitionState` | mapping + structs | `submitDeposit`, `accruePool`, `claim` |
| SystemDiscounts | `timedPeriod` | struct | `getDiscountFor` (read) |
| PointsSystem | `classWeight`, `userWeight`, `classClaimed`, `windowSnap` | mapping | `_accrue`, `onDebtAction`, `claim` |
| VolatilityTracker | `volStateOf`, `_samples` | mapping | `_observe` (via `observe`/`observeMany`) |

---

## 8. Entry points (consolidated table)

Already enumerated per-contract in §1.7, §2.6, §3.4, §4.5, §5.4, §6.4/§6.5.
Cross-cutting predicates of interest:

- **No entry mints capital it does not own**: Vesting mints MBRN under its `MINTER_ROLE`; Acquisition mints under `Tokenfactory.mint`. PointsSystem also mints MBRN under `MINTER_ROLE`, but only ever lazily inside `claim`, bounded per `(epoch, class)` by `CLASS_BUDGET` (§6.4's pie-is-the-cap argument) — it never pre-funds a balance and never transfers a reward token (the old multi-token `redeem` path is deleted).
- **No entry transfers user funds without unwinding precondition checks first**: CEI ordering (`userWeight[msg.sender]` zeroed before the mint) in `PointsSystem.claim` is the current canonical example, replacing the deleted `PointsSystem.redeem`.
- **All timelocked config goes through `_applyConfigChange`**: a single override hook per contract; the inherited `MembraneAccessControl.executeConfigChange` enforces the 14-day timelock. `PointsSystem` and `VolatilityTracker` are exceptions — neither has a timelock, an owner, or governance; both are immutables/constants plus (for PointsSystem) a deployer-gated one-shot `initialize` (§6.5).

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

### 9.3 Acquisition → Transmuter (rate-assurance) — [deprecated 2026-10-02, organ deleted]

```solidity
interface ITransmuterAcquisitionView {
    function acquisitionDepositTotal() external view returns (uint256);
}
```

`_assertAcquisitionRateAssurance` (`Acquisition.sol:666-674`) queries the Transmuter's mirror of the acquisition deposit total and asserts agreement within ±1 with the live window total. Quint cite: `organs/acquisition.qnt:535-550`. Production runtime; wired into `accruePool`, `claim`, `sendAcquisitionRewardsToDisco`.

### 9.4 Acquisition → LtvDisco (deposit forwarding) — [deprecated 2026-10-02, organ deleted]

```solidity
interface ILtvDiscoForAcquisition {
    function depositOnBehalf(
        bytes32 asset,
        uint256 slot,
        uint256 amount,
        address recipient,
        address affiliate
    ) external returns (uint256 depositId);
}
```
The `manager` param is DELETED (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED
2026-08-23 — per-user manager machinery removed from the base organs).

`submitDeposit` forwards into Disco synchronously when either of the two address params is non-zero. The deposit's `disco_deposit_id_set` flag is the linchpin of the clawback predicate (§4.4).

### 9.5 PointsSystem ← {CDP, LtvDisco, Transmuter, listed VenueVaults}, PointsSystem → VolatilityTracker

**REWORKED 2026-08-19, widened 2026-08-20 ("no dormant flows").** Three
immutable one-shot peers plus one open-ended trust-rooted set call into
`PointsSystem` now (§6.2/§6.2bis): `Cdp.sol` calls `onDebtAction`
(`IPointsDebtSource`, `PointsSystem.sol:54-61`), `NotCdp`-gated, AND
(new) `awardAffiliateFee` from `forwardInterestRevenue`'s affiliate
carve, `Class.Borrower`; `LtvDisco.sol` calls
`awardLenderRevenue` / `awardAffiliateFee` (`IPointsAwardable`,
`PointsSystem.sol:21-47`), all gated on the immutable `ltvDisco` peer
(`awardManagerFee` DELETED from the contract AND `IPointsAwardable` per
docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23);
`Transmuter.sol` (new) calls `awardLenderRevenue` / `awardAffiliateFee`
from `_realizeAppreciation` on every share-burning exit
(`exitVault`/`drawForLiquidation`/`repayUserDebt`), `Class.Lender`,
POINTS ONLY (no funds move on this call site — §6.2bis); any
`CuratorRegistry`-listed `VenueVault` calls `awardCuratorFee` AND
(new) `awardAffiliateFee` with `Class.RiskManager` from
`settleProtocolPayment`'s two fee legs. Every call site is
`try/catch`-wrapped by the caller (§6.2/§6.2bis, §6.3) so a
PointsSystem revert can never brick a repay, a borrow, a revenue claim,
a tranche exit, or a vault settlement. The Quint spec's `claim_check`
SubMsg/reply pattern remains dropped: calls are synchronous, no
two-phase block-time check.

`PointsSystem` in turn calls OUT to `VolatilityTracker`
(`IVolWindowSource.anyVolatile` / `observeMany`,
`PointsSystem.sol:65-68,437,442,444,479-481`) — the only consumer of
the new tracker contract (§6bis).

### 9.6 Vesting → MBRN token (mint authority)

Vesting holds `MINTER_ROLE` on the MBRN ERC20 (`Vesting.sol:42`). It mints via `Tokenfactory.mint(mbrn, recipient, amount)` in:
- `withdrawUnlocked` (legacy path)
- `withdrawVestedUnlocked` (transmutation path)

Vesting does not BURN MBRN.

### 9.7 Acquisition → MBRN token — [deprecated 2026-10-02, organ deleted]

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
| PS-inv1 | `classWeight[e][c] == Σ_u userWeight[e][c][u]` | ghost | log | atomic-pair writes (`_accrue`) |
| PS-inv2 | `classClaimed[e][c] ≤ CLASS_BUDGET` | cheap | structural | follows from PS-inv1 + floor-division |
| PS-inv3 | Single `claim` pays ≤ pro-rata share; no double-pay | cheap | structural | `nonReentrant` + zero-before-mint |
| PS-inv4 | No owner/governance address exists on `PointsSystem` or `VolatilityTracker` | structural | grep-clean | constants/immutables only |
| (P1–P5 retired 2026-08-19 — see §6.6 "What died and why") | | | | |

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

### 11.6 (superseded 2026-08-19) PointsSystem Findings #1, #2, #3, #4

**SUPERSEDED.** These findings applied to the multi-token `redeem` /
reward-token-registry design, which is deleted in the 2026-08-19
rewrite (§6). There is no external reward-token transfer left in
`PointsSystem` to re-enter, no fee-on-transfer surface, and no
reward-token registry to go stale. Kept here for history only:

- **#1** (was): `redeem` made an external token call. Fix was `nonReentrant`. `claim` (the successor entry) keeps `nonReentrant` regardless — it mints MBRN via `Tokenfactory.mint`, still an external call worth guarding.
- **#2** (was): fee-on-transfer tokens shorted users on `redeem`. Moot — `claim` mints MBRN directly, no ERC20 `transfer` involved.
- **#3** (was): `mulRatio(points, rate, 1e18)` could floor to zero, burning points for nothing. The successor formula (`mulRatio(CLASS_BUDGET, w, total)` in `claim`) has the analogous zero-floor case still guarded by `NothingToClaim` (`PointsSystem.sol:431`).
- **#4** (was): `rewardTokens` was append-only. Moot — no reward-token registry exists.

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
| VO-A1 | **[deprecated 2026-10-02 — organ deleted]** `currentWindowId` strictly increases on `startAcquisitionWindow` | `startAcquisitionWindow` | trivial |
| VO-A2 | **[deprecated 2026-10-02 — organ deleted]** `window_timers_started ⇒ first_deposit_time_set` | `submitDeposit`, `startAcquisitionWindow` | routine |
| VO-A3 | **[deprecated 2026-10-02 — organ deleted]** `accrued_pool ≤ max_mbrn_emission` after every `accruePool` | `accruePool` | trivial |
| VO-A4 | **[deprecated 2026-10-02 — organ deleted]** `bump_rate ≤ max_bump_rate` after every `accruePool` | `accruePool` | trivial |
| VO-A5 | **[deprecated 2026-10-02 — organ deleted]** Rate-assurance: `|transmuter.acquisitionDepositTotal - window.total_deposit_amount| ≤ 1` | `accruePool`, `claim`, `sendAcquisitionRewardsToDisco` | moderate |
| VO-A6 | **[deprecated 2026-10-02 — organ deleted]** Clawback consistency: deposit's `vested_at == deposit_time + cliff_seconds` | `submitDeposit` | trivial |
| VO-A7 | **[deprecated 2026-10-02 — organ deleted]** Intent ratios sum within Quint tolerance `[999e15, 1001e15]` | `submitDeposit` | routine |
| VO-D1 | `getDiscountFor(u) ≤ 1e18` (timed-window discount is the only nonzero path) | `getDiscountFor` | trivial |
| VO-D3 | `setDiscountPeriod` produces `endTime = start + hours * 3600` (OQ#6) | `setDiscountPeriod` | trivial |
| VO-D4 | `clearDiscountPeriod` requires past expiry | `clearDiscountPeriod` | trivial |
| VO-P1 | `classWeight[e][c] == Σ_u userWeight[e][c][u]` after every `_accrue` | `onDebtAction`/`_settle`, `awardLenderRevenue` (`awardManagerFee` DELETED — §6, RULED 2026-08-23) | moderate |
| VO-P2 | `claim` never pays more than `mulRatio(CLASS_BUDGET, w, total)`; per-`(epoch,class)` sum over all claimants ≤ `CLASS_BUDGET` | `claim` | routine |
| VO-P3 | `claim` zeroes `userWeight` before minting (no double-claim / no reentrant double-pay) | `claim` | trivial |
| VO-P4 | `onDebtAction` restricted to `cdp`; `awardLenderRevenue` restricted to `ltvDisco` (`awardManagerFee` DELETED — §6, RULED 2026-08-23) | `onDebtAction`, `awardLenderRevenue` | trivial |
| VO-P5 | Window entry snapshots pre-action debt exactly once per continuous in-window streak; exit clears unconditionally and awards iff `initialDebt > currentDebt` | `onDebtAction`, `settleWindow`, `_settle` | moderate |
| VO-P6 | `initialize` is deployer-gated and callable exactly once; no privileged surface exists afterward | `initialize` | trivial |
| VO-X1 | Cross-organ: Governance pulling `votingPowerOf` from Staking returns a stake-weighted value | `IStakingVotingPower.votingPowerOf`, `Staking.votePower` | moderate |
| VO-X2 | (retired Phase O Stream 7) SystemDiscounts no longer pulls from Staking; the cross-organ obligation is moot. | — | — |
| VO-X3 | Cross-organ: Acquisition's Disco-forward in `submitDeposit` cannot re-enter Acquisition's state-mutating paths | `submitDeposit`, `ILtvDiscoForAcquisition.depositOnBehalf` | hard |
| VO-X4 | Cross-organ: Vesting forwarders cannot bypass `isRecipient` gate by reentry | `claimFeesForRecipient`, `submitProposal`, `castVote` | hard |
| VO-X5 | Cross-organ: PointsSystem award/hook paths do not require `nonReentrant` because the `NotCdp`/`NotLtvDisco` gate guarantees the caller is the one wired protocol contract — formalize that the gate is the proof obligation, not reentry. The caller (`Cdp.sol._notifyPoints`, `LtvDisco.sol` STEP 2/STEP 3) wraps the call in `try/catch` regardless, so a PointsSystem-side revert cannot propagate. (`awardManagerFee` DELETED — §6, RULED 2026-08-23.) | `onDebtAction`, `awardLenderRevenue` | hard |
| VO-X6 | **[deprecated 2026-10-02 — organ deleted]** Cross-organ: Acquisition rate-assurance with the Transmuter is a one-step bisimulation: every Acquisition `submitDeposit/withdraw` is mirrored by a Transmuter `acquisitionDepositTotal` write within the same transaction | `submitDeposit`, `withdraw`, `_assertAcquisitionRateAssurance` | hard |
| VO-X7 | Cross-organ: `PointsSystem.onDebtAction` reads `totalDebt` as the CDP's pre-mutation debt (accrue-then-hook-then-mutate ordering in `repay`/`increaseDebt`×2), so a single tx cannot inflate its own window snapshot | `Cdp.sol` repay/increaseDebt call sites, `PointsSystem.onDebtAction` | moderate |
| VO-X8 | Cross-organ: `PointsSystem.onDebtAction`/`settleWindow` crank `VolatilityTracker.observeMany` before reading the predicate, so a stale (never-sampled) asset cannot silently gate a window closed | `onDebtAction`, `settleWindow`, `VolatilityTracker.observeMany` | routine |

---

## Appendix A — File index

- `contracts/Governance.sol` (601 LOC)
- `contracts/Staking.sol` (591 LOC)
- `contracts/Vesting.sol` (603 LOC)
- `contracts/Acquisition.sol` (707 LOC)
- `contracts/SystemDiscounts.sol` (Phase O Stream 7 — MBRN-curve deletion)
- `contracts/PointsSystem.sol` (473 LOC — full rewrite, 2026-08-19)
- `contracts/VolatilityTracker.sol` (383 LOC — new, 2026-08-19)
- `contracts/invariants/GovernanceInvariants.sol` (185 LOC)
- `contracts/invariants/StakingInvariants.sol` (131 LOC)
- `contracts/invariants/VestingInvariants.sol` (90 LOC)
- `contracts/invariants/AcquisitionInvariants.sol` (149 LOC)
- `contracts/invariants/PointsSystemInvariants.sol` (68 LOC — ORPHANED: not referenced by the rewritten `PointsSystem.sol`, which has no `_checkInvariants()` call; PS-inv1-4 (§6.6) hold structurally instead. Candidate for deletion in a follow-up cleanup.)
- `audit/PHASE-N1-INVARIANTS.md` — runtime-invariant wiring catalogue
- `specs/AUTONOMOUS_COLLATERAL.md` — autonomous-collateral spec (interacts with §3 borrow cap)
- `specs/OPEN_QUESTIONS.md` — OQ#4 (SystemDiscounts curve), OQ#6 (setDiscountPeriod unit), §3 (VolatilityTracker un-suspension)
- `specs/BAD_DEBT_WATERFALL.md` — bad-debt cascade (does not flow through this layer)
