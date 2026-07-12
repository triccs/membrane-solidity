// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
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
///         with three parallel mint paths kept SEPARATE for auditability:
///         (1) Legacy per-recipient `Allocation` (cliff + linear),
///         (2) Per-week `VestingSchedule` minted against burned old-MBRN
///             (the "transmutation" path), and
///         (3) PORT-ONLY founder proportional vest (no Rust analogue):
///             MBRN has no hard max supply, so the founder allocation is
///             supply-PROPORTIONAL — over 4 years linearly up to 9% of the
///             non-founder supply basis (totalSupply − founderMinted).
///             At the fixed point the founder holds 0.09/1.09 ≈ 8.26% of
///             TOTAL supply — the 9% is of the basis, by design; do not
///             "fix" this. The vest total does NOT grow past the 4-year
///             end: the permissionless `finalizeFounderVest` crank freezes
///             the entitlement at `⌊9% · basis⌋` the moment it is called at
///             or after the end (claims at/after the end auto-finalize
///             first). Until the crank runs, the entitlement keeps tracking
///             the basis — cranking promptly at the end is in the
///             protocol's interest and anyone may do it. The founder path
///             does NOT consume `total_allocation_cap`: that cap bounds
///             the fixed-amount `totalAllocated` ledger, while the founder
///             entitlement is supply-relative (folding it into the cap
///             would brick claims once supply outgrows the cap headroom).
///             Precedent: the transmutation path also mints outside the
///             cap. It is bounded by its own claim-site invariant
///             `inv_founder_minted_under_ratio` (pre-finalize) and by
///             `inv_founder_minted_under_final` (post-finalize) instead.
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

    // --- PORT-ONLY founder proportional vest (no Rust analogue) ---
    // quint/organs/vesting.qnt WithdrawFounderUnlocked.

    /// @notice The founder address. Zero ⇒ founder path disabled.
    address public founder;
    /// @notice Pending founder for the 2-step key rotation.
    address public pendingFounder;
    /// @notice Vest-curve start, stamped at construction when `founder != 0`.
    uint64 public founderVestStart;
    /// @notice Cumulative MBRN minted via `withdrawFounderUnlocked`.
    uint256 public founderMinted;
    /// @notice True once `finalizeFounderVest` has frozen the entitlement.
    bool public founderVestFinalized;
    /// @notice Frozen cumulative mint ceiling, snapshotted at finalize:
    ///         `max(⌊9% · basis⌋, founderMinted)` at the crank moment. After
    ///         finalize the vest total NEVER grows with supply again.
    uint256 public founderFinalEntitlement;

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
    error FounderNotSet();
    error NotFounder();
    error NotPendingFounder();
    error FounderVestNotEnded(uint256 endsAt);
    error FounderVestAlreadyFinalized();

    // =================================================================
    // Runtime invariant violation errors (PHASE-N1).
    // =================================================================

    error InvariantViolation_inv_total_allocation_under_cap();
    error InvariantViolation_inv_transmutation_balance();
    error InvariantViolation_inv_owner_governance_distinct();
    error InvariantViolation_inv_no_unilateral_capital_loss_path_VS();
    error InvariantViolation_inv_founder_minted_under_ratio();
    error InvariantViolation_inv_founder_start_set();
    error InvariantViolation_inv_founder_minted_under_final();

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
    event FounderUnlockedWithdrawn(address indexed founder, uint256 amount, uint256 newFounderMinted);
    event FounderTransferProposed(address indexed current, address indexed proposed);
    event FounderTransferAccepted(address indexed previous, address indexed current);
    event FounderVestFinalized(uint256 basisAtFinalize, uint256 finalEntitlement);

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

    /// @param founder_ Founder for the PORT-ONLY proportional vest path.
    ///        Zero disables the path. Set at construction (not `initialize`,
    ///        which is reserved for one-shot cross-organ wiring) so the
    ///        4-year vest clock starts at deploy time.
    constructor(
        address owner_,
        address governance_,
        IERC20 mbrn_,
        uint256 totalAllocationCap_,
        address founder_
    ) {
        _initAccessControl(owner_, governance_);
        if (address(mbrn_) == address(0)) revert ZeroAddress();
        mbrn = mbrn_;
        total_allocation_cap = totalAllocationCap_;
        if (founder_ != address(0)) {
            founder = founder_;
            founderVestStart = uint64(block.timestamp);
        }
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
            // This is the intentional permissionless top-up path (reuses the
            // existing VP); see test_AddAllocation_TopUp_PermissionlessPath.
            a.amount += amount;
        } else {
            // C4: CREATING a new allocation is owner-only, regardless of
            // `vp_provided`. The prior code only gated the `vp_provided` branch,
            // so a non-owner calling with `vp_provided == false` could create a
            // brand-new allocation with a {0,0} (instantly-vested) schedule and
            // mint cap-headroom MBRN via withdrawUnlocked(). The non-owner path
            // is a TOP-UP of an existing allocation only.
            if (msg.sender != owner) revert NotOwner();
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
    // WithdrawFounderUnlocked (founder) — PORT-ONLY,
    // quint/organs/vesting.qnt WithdrawFounderUnlocked
    // -----------------------------------------------------------------

    /// @notice Founder claims the currently-unlocked proportional MBRN.
    /// @dev    Pre-finalize: claimable = min(elapsed/4y, 1) · 9% ·
    ///         (totalSupply − founderMinted) − founderMinted, clamped ≥ 0
    ///         (see `unlockedFounderFor`). The basis excludes founder mints,
    ///         so it is INVARIANT under this call (supply and founderMinted
    ///         both grow by `unlocked`) — an immediate re-claim yields 0 and
    ///         claim frequency gains nothing while the basis is
    ///         non-decreasing. Post-finalize: claimable =
    ///         founderFinalEntitlement − founderMinted (frozen — the vest
    ///         total never grows past the 4-year end). A claim at/after the
    ///         end auto-finalizes FIRST so it is paid from the frozen
    ///         ceiling, never a rebased basis. Does NOT touch
    ///         `totalAllocated` / `total_allocation_cap` (supply-relative
    ///         path; see the contract header).
    function withdrawFounderUnlocked() external nonReentrant {
        if (founder == address(0)) revert FounderNotSet();
        if (msg.sender != founder) revert NotFounder();
        if (
            !founderVestFinalized
                && block.timestamp >= uint256(founderVestStart) + MembraneConstants.FOUNDER_VEST_DURATION_S
        ) {
            _finalizeFounderVest();
        }
        uint256 unlocked = unlockedFounderFor(block.timestamp);
        if (unlocked == 0) revert NothingUnlocked();
        founderMinted += unlocked;
        Tokenfactory.mint(mbrn, founder, unlocked);
        emit FounderUnlockedWithdrawn(founder, unlocked, founderMinted);
        if (!founderVestFinalized) {
            // CLAIM-SITE-ONLY bound: founderMinted ≤ 9% · post-mint basis. An
            // external BURNER_ROLE burn can shrink the basis and transiently
            // break this with no founder action, so it must NOT join the global
            // `_checkInvariants()` tail. The burn-robust ghost form
            // (`inv_founder_minted_under_max_basis`) is checked in the L5 suite.
            // Post-finalize the frozen-ceiling bound
            // (`inv_founder_minted_under_final`) applies instead — that one IS
            // burn-robust and lives in the global tail.
            uint256 supply = mbrn.totalSupply();
            uint256 basis = supply > founderMinted ? supply - founderMinted : 0;
            if (!VestingInvariants.inv_founder_minted_under_ratio(founderMinted, basis)) {
                revert InvariantViolation_inv_founder_minted_under_ratio();
            }
        }
        _checkInvariants();
    }

    /// @notice Freeze the founder entitlement at the 4-year vest end.
    ///         PERMISSIONLESS — cranking promptly at the end stops the
    ///         entitlement from tracking further supply growth, so anyone
    ///         (keepers, governance, community) is expected to call it the
    ///         moment the vest completes. Claims at/after the end
    ///         auto-finalize, so the founder cannot claim past the freeze.
    /// @dev    `founderFinalEntitlement = max(⌊9% · basis⌋, founderMinted)`
    ///         (the max handles a basis burned below the level backing
    ///         prior claims — no clawback, claimable is simply 0).
    function finalizeFounderVest() external nonReentrant {
        _finalizeFounderVest();
        _checkInvariants();
    }

    function _finalizeFounderVest() private {
        if (founder == address(0)) revert FounderNotSet();
        if (founderVestFinalized) revert FounderVestAlreadyFinalized();
        uint256 endsAt = uint256(founderVestStart) + MembraneConstants.FOUNDER_VEST_DURATION_S;
        if (block.timestamp < endsAt) revert FounderVestNotEnded(endsAt);
        uint256 supply = mbrn.totalSupply();
        uint256 basis = supply > founderMinted ? supply - founderMinted : 0;
        uint256 entitled = MembraneMath.mulRatio(
            basis, MembraneConstants.FOUNDER_VEST_RATIO, MembraneMath.DECIMAL_FRACTIONAL
        );
        if (entitled < founderMinted) entitled = founderMinted;
        founderFinalEntitlement = entitled;
        founderVestFinalized = true;
        emit FounderVestFinalized(basis, entitled);
    }

    /// @notice Propose a new founder address (2-step, founder-only).
    /// @dev    Mirrors `MembraneAccessControl.proposeOwnerTransfer`. Keeps a
    ///         compromised-key rotation story without governance involvement.
    function proposeFounderTransfer(address proposed) external {
        if (founder == address(0)) revert FounderNotSet();
        if (msg.sender != founder) revert NotFounder();
        if (proposed == address(0)) revert ZeroAddress();
        pendingFounder = proposed;
        emit FounderTransferProposed(founder, proposed);
    }

    /// @notice Accept a pending founder transfer. Pending-founder only.
    function acceptFounderTransfer() external {
        if (msg.sender != pendingFounder) revert NotPendingFounder();
        address previous = founder;
        founder = pendingFounder;
        pendingFounder = address(0);
        emit FounderTransferAccepted(previous, founder);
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

    /// @notice Currently-claimable founder MBRN at `nowTs` (PORT-ONLY path).
    /// @dev    Post-finalize: `founderFinalEntitlement − founderMinted`,
    ///         clamped ≥ 0 — frozen, never tracks supply again.
    ///         Pre-finalize: entitled = ⌊basis · 9e16 · elapsed / (1e18 · 4y)⌋
    ///         with basis = totalSupply − founderMinted (saturating:
    ///         BURNER_ROLE burns can shrink supply below founderMinted) and
    ///         `elapsed` clamped INCLUSIVELY at the duration (elapsed ==
    ///         duration is fully vested). Between the vest end and the
    ///         `finalizeFounderVest` crank the entitlement still rebases —
    ///         crank promptly. One combined `mulRatio` keeps a single floor;
    ///         512-bit-safe via OZ mulDiv (Lean anchor:
    ///         DecimalMulRatio.multiplyRatio_le). Returns entitled −
    ///         founderMinted clamped ≥ 0 — the clamp covers basis shrink
    ///         after prior claims (no clawback; claimable resumes once
    ///         external supply growth catches back up).
    function unlockedFounderFor(uint256 nowTs) public view returns (uint256) {
        if (founder == address(0)) return 0;
        if (founderVestFinalized) {
            return founderFinalEntitlement > founderMinted ? founderFinalEntitlement - founderMinted : 0;
        }
        uint256 elapsed = nowTs > uint256(founderVestStart) ? nowTs - uint256(founderVestStart) : 0;
        if (elapsed > uint256(MembraneConstants.FOUNDER_VEST_DURATION_S)) {
            elapsed = uint256(MembraneConstants.FOUNDER_VEST_DURATION_S);
        }
        uint256 supply = mbrn.totalSupply();
        uint256 basis = supply > founderMinted ? supply - founderMinted : 0;
        uint256 entitled = MembraneMath.mulRatio(
            basis,
            MembraneConstants.FOUNDER_VEST_RATIO * elapsed,
            MembraneMath.DECIMAL_FRACTIONAL * uint256(MembraneConstants.FOUNDER_VEST_DURATION_S)
        );
        return entitled > founderMinted ? entitled - founderMinted : 0;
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

        // PORT-ONLY founder path: founder configured ⇒ vest start recorded.
        if (!VestingInvariants.inv_founder_start_set(founder, founderVestStart)) {
            revert InvariantViolation_inv_founder_start_set();
        }
        // PORT-ONLY founder path: post-finalize the frozen ceiling is
        // burn-robust (finalEntitlement is a fixed IOU), so unlike the
        // ratio bound it CAN live in the global tail.
        if (
            founderVestFinalized
                && !VestingInvariants.inv_founder_minted_under_final(founderMinted, founderFinalEntitlement)
        ) {
            revert InvariantViolation_inv_founder_minted_under_final();
        }

        // NOTE: inv_amount_withdrawn_under_amount and
        // inv_schedule_withdrawn_under_total are `ghost` (iterate
        // allocations / schedules) — skipped per PHASE-N1 budget. The
        // per-call `_unlockedAmount` floor + `amount_withdrawn += unlocked`
        // saturating-subtract guarantees the underlying property at the
        // write site.
        // NOTE: inv_founder_minted_under_ratio is CLAIM-SITE ONLY (end of
        // `withdrawFounderUnlocked`) — an external burn can transiently
        // break it with no founder action, so it must not live here.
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
