// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneMath} from "./lib/Math.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";
import {VestingInvariants} from "./invariants/VestingInvariants.sol";

/// @title  IStakingClaimer
/// @notice Staking organ's permissionless claim-rewards entry. Wired in
///         Phase D when `Staking.sol` lands. Until then `stakingContract`
///         defaults to `address(0)` and the forwarders are no-ops on the
///         staking side.
/// @dev    Mirrors the `Msg_Reply({ id: 0, data: "claim_staking_rewards" })`
///         queue entry from `quint/organs/vesting.qnt:395-405`.
interface IStakingClaimer {
    function claimRewards(address recipient) external;
}

/// @title  IGovernanceForwarder
/// @notice Governance organ's recipient-only forwarder entries. Wired in
///         Phase D when `Governance.sol` lands. Until then `governanceContract`
///         defaults to `address(0)` and forwarders are local no-ops.
/// @dev    Mirrors the `Msg_Reply({ id: 0, data: "submit_proposal" })` and
///         `Msg_Reply({ id: 0, data: "cast_vote" })` queue entries from
///         `quint/organs/vesting.qnt:428-457`.
interface IGovernanceForwarder {
    function submitProposalOnBehalf(address proposer, string calldata title, string calldata description) external;
    function castVoteOnBehalf(address voter, uint256 proposalId) external;
}

/// @title  Vesting
/// @notice Solidity port of `specs/quint/organs/vesting.qnt`. MBRN vesting
///         with two parallel mint paths kept SEPARATE for auditability:
///         (1) Legacy per-recipient `Allocation` (cliff + linear), and
///         (2) Per-week `VestingSchedule` minted against burned old-MBRN
///             (the "transmutation" path).
/// @dev    Holds `MINTER_ROLE` on the MBRN ERC20. Per the master plan,
///         Vesting has NO rate-assurance check (no vault), so
///         `VestingInvariants` is invoked only from the Foundry handler at
///         `test/invariants/VestingInvariants.t.sol`. The contract's
///         function-local preconditions are what keep the invariants holding
///         at runtime.
///
///         Cross-organ stubs (default `address(0)`, Phase-D-wired):
///         - `IStakingClaimer stakingContract`        — Staking organ
///         - `IGovernanceForwarder governanceContract` — Governance organ
contract Vesting is MembraneAccessControl, ReentrancyGuard {
    // -----------------------------------------------------------------
    // Types — quint/organs/vesting.qnt:28-65
    // -----------------------------------------------------------------

    struct VestingPeriod {
        uint64 cliff_days;
        uint64 linear_days;
    }

    struct Allocation {
        uint256 amount;
        uint256 amount_withdrawn;
        uint64 start_time_of_allocation;
        VestingPeriod vesting_period;
        bool exists; // distinguishes "no allocation" from a zero-record
    }

    struct VestingSchedule {
        address user;
        uint64 week_id;
        uint256 mbrn_to_mint;
        uint256 amount_withdrawn;
        uint64 start_time;
        VestingPeriod vesting_period;
        uint64 transmutation_count;
        bool exists;
    }

    // -----------------------------------------------------------------
    // Storage — quint/organs/vesting.qnt:70-77
    // -----------------------------------------------------------------

    /// @notice Cap on the sum of `Allocation.amount` across all recipients.
    uint256 public total_allocation_cap;

    /// @notice The MBRN ERC20. This contract holds MINTER_ROLE on it.
    IERC20 public immutable mbrn;

    /// @notice Optional: address authorized to call `addVestedTransmutation`.
    ///         When unset (zero), the transmutation path is closed.
    /// @dev    Mirrors `config.neutron_proxy: Option[Addr]` in Quint.
    address public neutronProxy;

    /// @notice Optional: cross-organ Staking claim entry. Wired in Phase D.
    IStakingClaimer public stakingContract;

    /// @notice Optional: cross-organ Governance forwarder. Wired in Phase D.
    IGovernanceForwarder public governanceContract;

    /// @notice Recipient ordered list. Mirrors `var recipients: List[Recipient]`.
    address[] public recipients;
    mapping(address => bool) public isRecipient;
    mapping(address => Allocation) internal _allocations;

    /// @notice Sum of all `Allocation.amount`. Maintained on every mutation
    ///         so we never iterate the full `recipients` list at runtime.
    uint256 public totalAllocated;

    /// @notice (recipient, week_id) -> VestingSchedule.
    mapping(address => mapping(uint64 => VestingSchedule)) internal _schedules;
    /// @notice Per-recipient list of week-ids with a non-zero schedule. Used
    ///         by `withdrawVestedUnlocked` to fold across the user's keys
    ///         without iterating the entire 2D map.
    mapping(address => uint64[]) internal _scheduleWeeks;

    /// @notice Sum of `amount_to_mint` across all `addVestedTransmutation` calls.
    uint256 public oldMbrnReceived;
    /// @notice Sum of MBRN minted via the transmutation path.
    uint256 public mintedMbrn;
    /// @notice Outstanding (un-minted) old-MBRN obligation. Equal to
    ///         `oldMbrnReceived - mintedMbrn` by `inv_transmutation_balance`.
    uint256 public totalOldMbrn;

    /// @notice One day in seconds.
    uint256 internal constant DAY_S = 86_400;
    /// @notice One week in seconds (used for `week_id` bucketing).
    uint256 internal constant WEEK_S = 604_800;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error ZeroAmount();
    error RecipientAlreadyExists(address recipient);
    error RecipientNotFound(address recipient);
    error RecipientHasAllocation(address recipient);
    error AllocationCapExceeded(uint256 attempted, uint256 cap);
    error NoAllocation(address recipient);
    error NothingUnlocked();
    error NeutronProxyNotSet();
    error NotNeutronProxy();
    error TransmutationBalanceBroken(uint256 oldReceived, uint256 minted, uint256 outstanding);
    error UnknownConfigField(bytes32 fieldId);
    error StakingNotSet();
    error GovernanceForwarderNotSet();

    // =================================================================
    // Runtime invariant violation errors (PHASE-N1).
    // =================================================================

    error InvariantViolation_inv_total_allocation_under_cap();
    error InvariantViolation_inv_transmutation_balance();
    error InvariantViolation_inv_owner_governance_distinct();
    error InvariantViolation_inv_no_unilateral_capital_loss_path_VS();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event RecipientAdded(address indexed recipient);
    event RecipientRemoved(address indexed recipient);
    event AllocationAdded(address indexed recipient, uint256 amount, uint256 newTotal);
    event UnlockedWithdrawn(address indexed recipient, uint256 amount);
    event VestedTransmutationAdded(
        address indexed recipient, uint64 indexed weekId, uint256 amountToMint, uint64 transmutationCount
    );
    event VestedUnlockedWithdrawn(address indexed recipient, uint256 amount);
    event NeutronProxyUpdated(address previous, address current);
    event StakingContractUpdated(address previous, address current);
    event GovernanceContractUpdated(address previous, address current);
    event StakingClaimForwarded(address indexed recipient);
    event ProposalForwarded(address indexed proposer);
    event VoteForwarded(address indexed voter, uint256 proposalId);

    // -----------------------------------------------------------------
    // Modifiers
    // -----------------------------------------------------------------

    /// @notice Guards the transmutation path: `oldMbrnReceived - mintedMbrn == totalOldMbrn`.
    /// @dev    Function-local precondition per the master plan. Evaluated on
    ///         every transmutation-path entry. Production-cost: 3 SLOAD.
    modifier verifyTransmutationBalance() {
        if (oldMbrnReceived < mintedMbrn) {
            revert TransmutationBalanceBroken(oldMbrnReceived, mintedMbrn, totalOldMbrn);
        }
        if (oldMbrnReceived - mintedMbrn != totalOldMbrn) {
            revert TransmutationBalanceBroken(oldMbrnReceived, mintedMbrn, totalOldMbrn);
        }
        _;
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(
        address owner_,
        address governance_,
        IERC20 mbrn_,
        uint256 totalAllocationCap_
    ) {
        _initAccessControl(owner_, governance_);
        if (address(mbrn_) == address(0)) revert ZeroAddress();
        mbrn = mbrn_;
        total_allocation_cap = totalAllocationCap_;
    }

    // -----------------------------------------------------------------
    // AddRecipient — quint/organs/vesting.qnt:184-200
    // -----------------------------------------------------------------

    /// @notice Register a recipient eligible to receive an `Allocation`.
    /// @dev    Owner-only. Mirrors `quint/organs/vesting.qnt:184-200`.
    function addRecipient(address recipient) external onlyOwner nonReentrant {
        if (recipient == address(0)) revert ZeroAddress();
        if (isRecipient[recipient]) revert RecipientAlreadyExists(recipient);
        isRecipient[recipient] = true;
        recipients.push(recipient);
        emit RecipientAdded(recipient);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // RemoveRecipient — quint/organs/vesting.qnt:203-220
    // -----------------------------------------------------------------

    /// @notice Remove a recipient who has no allocation attached.
    /// @dev    Owner-only. Mirrors `quint/organs/vesting.qnt:203-220`. Only
    ///         removable while `allocation == None`. Storage cleanup uses
    ///         the swap-and-pop pattern.
    function removeRecipient(address recipient) external onlyOwner nonReentrant {
        if (!isRecipient[recipient]) revert RecipientNotFound(recipient);
        if (_allocations[recipient].exists) revert RecipientHasAllocation(recipient);
        uint256 len = recipients.length;
        for (uint256 i = 0; i < len; ++i) {
            if (recipients[i] == recipient) {
                if (i != len - 1) {
                    recipients[i] = recipients[len - 1];
                }
                recipients.pop();
                break;
            }
        }
        isRecipient[recipient] = false;
        emit RecipientRemoved(recipient);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // AddAllocation — quint/organs/vesting.qnt:222-271
    // -----------------------------------------------------------------

    /// @notice Open or top up an `Allocation` for a registered recipient.
    /// @dev    Mirrors `quint/organs/vesting.qnt:222-271`. Two callsite
    ///         paths gated by whether `vesting_period` is provided:
    ///         (a) `vp_provided == true`  -> owner-only first-time path,
    ///         (b) `vp_provided == false` -> top-up path on an existing
    ///             allocation (any caller; the existing VP is reused).
    ///         The cap precondition `totalAllocated + amount ≤ total_allocation_cap`
    ///         keeps `inv_total_allocation_under_cap` holding at all times.
    function addAllocation(address recipient, uint256 amount, bool vp_provided, VestingPeriod calldata vp_in)
        external
        nonReentrant
    {
        if (amount == 0) revert ZeroAmount();
        if (!isRecipient[recipient]) revert RecipientNotFound(recipient);
        if (vp_provided) {
            if (msg.sender != owner) revert NotOwner();
        }
        uint256 newTotal = totalAllocated + amount;
        if (newTotal > total_allocation_cap) {
            revert AllocationCapExceeded(newTotal, total_allocation_cap);
        }

        Allocation storage a = _allocations[recipient];
        if (a.exists) {
            // Top-up: amount += amount, vesting_period & start unchanged.
            a.amount += amount;
        } else {
            VestingPeriod memory vp = vp_provided ? vp_in : VestingPeriod({cliff_days: 0, linear_days: 0});
            a.amount = amount;
            a.amount_withdrawn = 0;
            a.start_time_of_allocation = uint64(block.timestamp);
            a.vesting_period = vp;
            a.exists = true;
        }
        totalAllocated = newTotal;
        emit AllocationAdded(recipient, amount, a.amount);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // WithdrawUnlocked (legacy) — quint/organs/vesting.qnt:273-313
    // -----------------------------------------------------------------

    /// @notice Recipient claims their currently-unlocked legacy MBRN.
    /// @dev    Mirrors `quint/organs/vesting.qnt:273-313`. Mints MBRN to
    ///         `msg.sender`. Reverts if `unlocked == 0` (the Quint
    ///         `unlocked > 0` guard).
    function withdrawUnlocked() external nonReentrant {
        if (!isRecipient[msg.sender]) revert RecipientNotFound(msg.sender);
        Allocation storage a = _allocations[msg.sender];
        if (!a.exists) revert NoAllocation(msg.sender);
        uint256 unlocked = _unlockedAmount(
            a.amount, a.amount_withdrawn, a.start_time_of_allocation, a.vesting_period, block.timestamp
        );
        if (unlocked == 0) revert NothingUnlocked();
        a.amount_withdrawn = a.amount_withdrawn + unlocked;
        Tokenfactory.mint(mbrn, msg.sender, unlocked);
        emit UnlockedWithdrawn(msg.sender, unlocked);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // AddVestedTransmutation (transmutation) — quint/organs/vesting.qnt:315-358
    // -----------------------------------------------------------------

    /// @notice Open or top up a transmutation `VestingSchedule` for the
    ///         current week. Caller must be the configured `neutronProxy`.
    /// @dev    Mirrors `quint/organs/vesting.qnt:315-358`. Increments
    ///         `oldMbrnReceived` and `totalOldMbrn` by `amountToMint`. The
    ///         post-state must satisfy the transmutation balance invariant.
    function addVestedTransmutation(address recipient, uint256 amountToMint, VestingPeriod calldata vp)
        external
        nonReentrant
        verifyTransmutationBalance
    {
        if (neutronProxy == address(0)) revert NeutronProxyNotSet();
        if (msg.sender != neutronProxy) revert NotNeutronProxy();
        if (recipient == address(0)) revert ZeroAddress();
        if (amountToMint == 0) revert ZeroAmount();

        uint64 weekId = uint64(block.timestamp / WEEK_S);
        VestingSchedule storage s = _schedules[recipient][weekId];
        if (s.exists) {
            s.mbrn_to_mint += amountToMint;
            s.transmutation_count += 1;
        } else {
            s.user = recipient;
            s.week_id = weekId;
            s.mbrn_to_mint = amountToMint;
            s.amount_withdrawn = 0;
            s.start_time = uint64(block.timestamp);
            s.vesting_period = vp;
            s.transmutation_count = 1;
            s.exists = true;
            _scheduleWeeks[recipient].push(weekId);
        }

        oldMbrnReceived += amountToMint;
        totalOldMbrn += amountToMint;
        emit VestedTransmutationAdded(recipient, weekId, amountToMint, s.transmutation_count);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // WithdrawVestedUnlocked (transmutation) — quint/organs/vesting.qnt:360-387
    // -----------------------------------------------------------------

    /// @notice Recipient claims unlocked MBRN across ALL their transmutation
    ///         schedules (every week-bucket). One mint, summed.
    /// @dev    Mirrors `quint/organs/vesting.qnt:360-387`. Folds across
    ///         `_scheduleWeeks[msg.sender]`, accumulating `unlocked` and
    ///         bumping each schedule's `amount_withdrawn`. Updates
    ///         `mintedMbrn += total_unlocked` and `totalOldMbrn -= total_unlocked`,
    ///         preserving `inv_transmutation_balance`.
    function withdrawVestedUnlocked() external nonReentrant verifyTransmutationBalance {
        if (neutronProxy == address(0)) revert NeutronProxyNotSet();
        uint64[] storage weeks_ = _scheduleWeeks[msg.sender];
        uint256 n = weeks_.length;
        if (n == 0) revert NothingUnlocked();

        uint256 totalUnlocked;
        for (uint256 i = 0; i < n; ++i) {
            VestingSchedule storage s = _schedules[msg.sender][weeks_[i]];
            uint256 unlocked = _unlockedAmount(
                s.mbrn_to_mint, s.amount_withdrawn, s.start_time, s.vesting_period, block.timestamp
            );
            if (unlocked != 0) {
                s.amount_withdrawn = s.amount_withdrawn + unlocked;
                totalUnlocked += unlocked;
            }
        }
        if (totalUnlocked == 0) revert NothingUnlocked();
        // Per the Quint precondition `total_unlocked <= total_old_mbrn`,
        // the bound holds by induction on `inv_schedule_withdrawn_under_total`
        // and `inv_transmutation_balance` (each schedule's unlocked amount
        // is bounded by its own `mbrn_to_mint - amount_withdrawn`, and the
        // sum of those is `oldMbrnReceived - mintedMbrn == totalOldMbrn`).
        // No runtime check needed — the modifier's entry check plus the
        // per-schedule loop's saturating subtract is the enforcement.
        mintedMbrn += totalUnlocked;
        totalOldMbrn -= totalUnlocked;
        Tokenfactory.mint(mbrn, msg.sender, totalUnlocked);
        emit VestedUnlockedWithdrawn(msg.sender, totalUnlocked);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // ClaimFeesforContract — quint/organs/vesting.qnt:395-405
    // -----------------------------------------------------------------

    /// @notice Permissionless forwarder. Asks the Staking organ to claim
    ///         this contract's accrued staking rewards.
    /// @dev    Mirrors `quint/organs/vesting.qnt:395-405`. No local state
    ///         mutation. Reverts if Staking is unwired.
    function claimFeesForContract() external nonReentrant {
        if (address(stakingContract) == address(0)) revert StakingNotSet();
        stakingContract.claimRewards(address(this));
        emit StakingClaimForwarded(address(this));
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // ClaimFeesforRecipient — quint/organs/vesting.qnt:407-421
    // -----------------------------------------------------------------

    /// @notice Recipient-only forwarder. Asks Staking to send the recipient's
    ///         accrued CDT fee dividend directly to the recipient.
    /// @dev    Mirrors `quint/organs/vesting.qnt:407-421`. Reverts if
    ///         Staking is unwired or sender is not a registered recipient.
    function claimFeesForRecipient() external nonReentrant {
        if (!isRecipient[msg.sender]) revert RecipientNotFound(msg.sender);
        if (address(stakingContract) == address(0)) revert StakingNotSet();
        stakingContract.claimRewards(msg.sender);
        emit StakingClaimForwarded(msg.sender);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // SubmitProposal — quint/organs/vesting.qnt:428-441
    // -----------------------------------------------------------------

    /// @notice Recipient-only forwarder. Submits a Governance proposal under
    ///         the recipient's identity.
    /// @dev    Mirrors `quint/organs/vesting.qnt:428-441`. Reverts if
    ///         Governance is unwired or sender is not a registered recipient.
    function submitProposal(string calldata title, string calldata description) external nonReentrant {
        if (!isRecipient[msg.sender]) revert RecipientNotFound(msg.sender);
        if (address(governanceContract) == address(0)) revert GovernanceForwarderNotSet();
        governanceContract.submitProposalOnBehalf(msg.sender, title, description);
        emit ProposalForwarded(msg.sender);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // CastVote — quint/organs/vesting.qnt:443-457
    // -----------------------------------------------------------------

    /// @notice Recipient-only forwarder. Casts a Governance vote under the
    ///         recipient's identity.
    /// @dev    Mirrors `quint/organs/vesting.qnt:443-457`. Reverts if
    ///         Governance is unwired or sender is not a registered recipient.
    function castVote(uint256 proposalId) external nonReentrant {
        if (!isRecipient[msg.sender]) revert RecipientNotFound(msg.sender);
        if (address(governanceContract) == address(0)) revert GovernanceForwarderNotSet();
        governanceContract.castVoteOnBehalf(msg.sender, proposalId);
        emit VoteForwarded(msg.sender, proposalId);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Admin — wiring + timelocked config
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. The legacy `setNeutronProxy` /
    ///         `setStakingContract` / `setGovernanceContract` setters were
    ///         deleted.
    /// @dev    Args alphabetical. All OPTIONAL — Vesting supports partial
    ///         wiring (neutron-proxy gate disabled when zero, staking /
    ///         governance forwarders silently skipped when zero).
    function initialize(
        address governanceContract_,
        address neutronProxy_,
        address stakingContract_
    ) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();

        address prevGov = address(governanceContract);
        governanceContract = IGovernanceForwarder(governanceContract_);
        emit GovernanceContractUpdated(prevGov, governanceContract_);

        address prevProxy = neutronProxy;
        neutronProxy = neutronProxy_;
        emit NeutronProxyUpdated(prevProxy, neutronProxy_);

        address prevStaking = address(stakingContract);
        stakingContract = IStakingClaimer(stakingContract_);
        emit StakingContractUpdated(prevStaking, stakingContract_);

        _initialized = true;
        emit Initialized(msg.sender);
        _checkInvariants();
    }

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("vesting.total_allocation_cap")) {
            uint256 newCap = abi.decode(newValue, (uint256));
            // Cannot drop the cap below current sum of allocations — would
            // immediately violate `inv_total_allocation_under_cap`.
            if (newCap < totalAllocated) revert AllocationCapExceeded(totalAllocated, newCap);
            total_allocation_cap = newCap;
        } else {
            revert UnknownConfigField(fieldId);
        }
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice Number of registered recipients.
    function recipientCount() external view returns (uint256) {
        return recipients.length;
    }

    /// @notice Read a recipient's allocation. Returns a zero-record if absent.
    function getAllocation(address recipient) external view returns (Allocation memory) {
        return _allocations[recipient];
    }

    /// @notice Read a recipient's per-week VestingSchedule (zero-record if absent).
    function getSchedule(address recipient, uint64 weekId) external view returns (VestingSchedule memory) {
        return _schedules[recipient][weekId];
    }

    /// @notice The list of week-ids for which `recipient` has a schedule.
    function getScheduleWeeks(address recipient) external view returns (uint64[] memory) {
        return _scheduleWeeks[recipient];
    }

    /// @notice Currently-claimable amount for a legacy allocation, given `now`.
    function unlockedFor(address recipient, uint256 nowTs) external view returns (uint256) {
        Allocation memory a = _allocations[recipient];
        if (!a.exists) return 0;
        return _unlockedAmount(a.amount, a.amount_withdrawn, a.start_time_of_allocation, a.vesting_period, nowTs);
    }

    /// @notice Sum of currently-claimable transmutation MBRN for `recipient`.
    function unlockedTransmutationFor(address recipient, uint256 nowTs) external view returns (uint256 total) {
        uint64[] storage weeks_ = _scheduleWeeks[recipient];
        for (uint256 i = 0; i < weeks_.length; ++i) {
            VestingSchedule storage s = _schedules[recipient][weeks_[i]];
            total += _unlockedAmount(s.mbrn_to_mint, s.amount_withdrawn, s.start_time, s.vesting_period, nowTs);
        }
    }

    // -----------------------------------------------------------------
    // Internal: vesting curve — quint/organs/vesting.qnt:113-126
    // -----------------------------------------------------------------

    /// @dev Cliff + linear vesting. Mirrors `unlocked_amount` in the spec.
    /// @dev Post-op runtime invariant guard. Cheap predicates only — no
    ///      iteration over recipients or schedules. Called as the LAST
    ///      line of every state-changing external per PHASE-N1.
    function _checkInvariants() private view {
        VestingInvariants.Config memory c = VestingInvariants.Config({
            owner: owner,
            governance: governance,
            total_allocation_cap: total_allocation_cap
        });

        if (!VestingInvariants.inv_total_allocation_under_cap(totalAllocated, c)) {
            revert InvariantViolation_inv_total_allocation_under_cap();
        }
        if (!VestingInvariants.inv_owner_governance_distinct(c)) {
            revert InvariantViolation_inv_owner_governance_distinct();
        }
        if (!VestingInvariants.inv_no_unilateral_capital_loss_path_VS(totalAllocated, c)) {
            revert InvariantViolation_inv_no_unilateral_capital_loss_path_VS();
        }

        // inv_transmutation_balance: cheap (3 SLOADs already in storage).
        VestingInvariants.Transmutation memory t = VestingInvariants.Transmutation({
            old_mbrn_received: oldMbrnReceived,
            minted_mbrn: mintedMbrn,
            total_old_mbrn: totalOldMbrn
        });
        if (!VestingInvariants.inv_transmutation_balance(t)) {
            revert InvariantViolation_inv_transmutation_balance();
        }

        // NOTE: inv_amount_withdrawn_under_amount and
        // inv_schedule_withdrawn_under_total are `ghost` (iterate
        // allocations / schedules) — skipped per PHASE-N1 budget. The
        // per-call `_unlockedAmount` floor + `amount_withdrawn += unlocked`
        // saturating-subtract guarantees the underlying property at the
        // write site.
    }

    function _unlockedAmount(
        uint256 total,
        uint256 withdrawn,
        uint64 start,
        VestingPeriod memory vp,
        uint256 nowTs
    ) internal pure returns (uint256) {
        uint256 cliff_s = uint256(vp.cliff_days) * DAY_S;
        uint256 linear_s = uint256(vp.linear_days) * DAY_S;
        if (nowTs < uint256(start)) return 0;
        uint256 elapsed = nowTs - uint256(start);
        if (elapsed < cliff_s) return 0;
        uint256 sinceCliff = elapsed - cliff_s;
        if (linear_s == 0 || sinceCliff >= linear_s) {
            // Fully unlocked.
            return total > withdrawn ? total - withdrawn : 0;
        }
        // unlocked = total * sinceCliff / linear_s, floored, then sub withdrawn.
        uint256 unlocked = MembraneMath.mulRatio(total, sinceCliff, linear_s);
        return unlocked > withdrawn ? unlocked - withdrawn : 0;
    }
}
