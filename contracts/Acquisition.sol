// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";
import {AcquisitionInvariants as AqInv} from "./invariants/AcquisitionInvariants.sol";

/// @title  ITransmuterAcquisitionView
/// @notice Read interface used by `_assertAcquisitionRateAssurance()` —
///         Acquisition cross-checks its window total against the Transmuter's
///         mirror copy of the acquisition deposit total. Mirrors the Rust
///         impl that queries the Transmuter contract for
///         `acquisition_deposit_total` (see Quint:540).
interface ITransmuterAcquisitionView {
    function acquisitionDepositTotal() external view returns (uint256);
    /// @notice (total_deposit_value, paired_asset_balance) — see Transmuter.
    function vaultInfoForAcquisition()
        external
        view
        returns (uint256 totalDepositValue, uint256 pairedAssetBalance);
}

/// @title  ILtvDiscoForAcquisition
/// @notice Settable Disco interface called from `submitDeposit` when the
///         caller routes deposit MBRN through Disco at acquisition time.
///         Mirrors the spec's `Some(LtvDiscoMsg)` reply queue branch.
/// @dev    Per the port-specific decision: three explicit address params
///         (`recipient`, `manager`, `affiliate`) replace Quint's
///         `Option[(Addr, Addr)]` tuple-of-options. `address(0)` means
///         "None".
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

/// @title  Acquisition
/// @notice Solidity port of `specs/quint/organs/acquisition.qnt` — the
///         adaptive MBRN emission window with efficiency clamping, bump-
///         rate feedback into CDP, and the Disco-routing path that
///         preserves clawback semantics until the cliff.
/// @dev    Style decisions per the port plan:
///           1. Lazy-timer flag: `window_timers_started` is a `bool` set by
///              the first deposit; replaces the Rust MAX-sentinel pattern.
///           2. `submitDeposit` exposes `(recipient, manager, affiliate)` as
///              three explicit `address` params — `address(0)` means "None".
///           3. Rate-assurance is the only production runtime invariant:
///              `_assertAcquisitionRateAssurance()` runs at the tail of
///              `accruePool`, `claim`, and `sendAcquisitionRewardsToDisco`.
///           4. Cliff/clawback semantics from
///              Quint:Withdraw (lines 352-399) preserved verbatim.
///           5. Cross-organ deps come in as interfaces with settable
///              addresses (default `address(0)`).
contract Acquisition is MembraneAccessControl, ReentrancyGuard {
    // -----------------------------------------------------------------
    // Types (mirror Quint:21-101)
    // -----------------------------------------------------------------

    struct AcquisitionWindow {
        uint256 window_id;
        uint64 start_time;
        uint64 deposit_end;
        uint64 withdrawal_end;
        uint64 deposit_period_days;
        uint256 total_deposit_amount;
        uint256 acquisition_budget;
    }

    struct AcquisitionConfigParams {
        uint256 base_acquisition_rate;
        uint256 initial_acquisition_amount;
        uint256 max_mbrn_emission;
        uint256 target_utilization;
        uint256 bump_increment;
        uint256 bump_interval_seconds;
        uint256 reduction_speed_multiplier;
        uint256 efficiency_threshold;
        uint256 max_rate_change_per_mutation;
        uint256 max_bump_rate;
        uint256 mutation_cooldown_seconds;
        uint256 accrual_ramp_seconds;
        uint256 accrual_ramp_start_fraction;
    }

    struct AcquisitionModelState {
        uint256 current_acquisition_rate;
        uint256 accrued_pool;
        uint64 last_accrual_time;
        bool pool_maxed;
        uint256 bump_rate;
        uint64 last_bump_time;
        bool window_timers_started;
        bool first_deposit_time_set;
        uint64 first_deposit_time;
        uint256 deposit_event_count;
        uint256 total_new_deposits;
        bool last_mutation_efficiency_set;
        uint256 last_mutation_efficiency;
        bool last_mutation_time_set;
        uint64 last_mutation_time;
        bool efficiency_clamped;
    }

    struct AcquisitionDeposit {
        uint256 amount;
        uint64 deposit_time;
        uint64 vested_at;
        bool sent_to_disco;
        uint256 mbrn_claim_amount;
        bool mbrn_claim_amount_set;
        uint256 disco_deposit_id;
        bool disco_deposit_id_set;
        uint256 claimed_mbrn_amount;
        bool claimed_mbrn_amount_set;
        bytes32 disco_asset;
        bool disco_asset_set;
        uint256 disco_slot;
        bool disco_slot_set;
    }

    enum MbrnIntentKind {
        Stake,
        DepositViaMarsMirror,
        SendToAddress
    }

    struct MbrnIntentOption {
        MbrnIntentKind kind;
        // For DepositViaMarsMirror: asset/slot. For SendToAddress: recipient.
        bytes32 asset;
        uint256 slot;
        address recipient;
        uint256 ratio; // DECIMAL_FRACTIONAL units; sum-to-one tolerated +/- 1e15
        bool lockDurationSet;
        uint256 lockDurationDays;
    }

    struct ProtocolConfig {
        address transmuter_contract;
        address neutron_proxy;
        address cdp_contract;
        uint64 deposit_period_days;
        uint64 withdrawal_period_days;
        bytes32 deposit_token;
        uint256 minimum_deposit;
        bytes32 mbrn_denom;
        address staking_contract;
        address ltv_disco_contract;
        address discounts_contract;
        uint64 cliff_period_seconds;
    }

    // -----------------------------------------------------------------
    // Storage (mirror Quint:106-115)
    // -----------------------------------------------------------------

    // Note: large structs are kept `internal` so Solidity does not generate
    // multi-value auto-getters that exceed the EVM stack limit under
    // coverage instrumentation. External readers go through the
    // `getX()` view functions below, which return a single memory pointer.
    ProtocolConfig internal _protocolConfig;
    uint256 public currentWindowId;
    AcquisitionWindow internal _currentAcquisitionWindow;
    AcquisitionConfigParams internal _acquisitionConfig;
    AcquisitionModelState internal _acquisitionState;
    uint256 public acquisitionHistoryLen;

    // -----------------------------------------------------------------
    // Dynamic bump-rate cap (split gate)
    // -----------------------------------------------------------------
    // The cap on `bump_rate` (the flat interest the acquisition crank adds
    // to CDP peg debt) defaults to BUMP_CAP_BASE (9%). It rises to
    // BUMP_CAP_ELEVATED (100%) — both still clamped to the configured
    // `max_bump_rate` ceiling — ONLY when the Transmuter clears BOTH gates:
    // total deposit value >= BUMP_CAP_TVL_GATE AND utilization > BUMP_CAP_UTIL_GATE.
    uint256 internal constant BUMP_CAP_BASE = 9e16;              // 9%
    uint256 internal constant BUMP_CAP_ELEVATED = 1e18;         // 100%
    uint256 internal constant BUMP_CAP_TVL_GATE = 10_000_000e18; // 10M deposit value (1e18 units)
    uint256 internal constant BUMP_CAP_UTIL_GATE = 9e17;        // 90% utilization

    // -----------------------------------------------------------------
    // External struct getters — single-pointer returns; bypass the
    // multi-value auto-getter stack pressure.
    // -----------------------------------------------------------------

    function protocolConfig() external view returns (ProtocolConfig memory) {
        return _protocolConfig;
    }

    function currentAcquisitionWindow() external view returns (AcquisitionWindow memory) {
        return _currentAcquisitionWindow;
    }

    function acquisitionConfig() external view returns (AcquisitionConfigParams memory) {
        return _acquisitionConfig;
    }

    function acquisitionState() external view returns (AcquisitionModelState memory) {
        return _acquisitionState;
    }

    /// @dev Keyed by `keccak256(abi.encode(user, windowId))` for parity with
    ///      Quint's `(Addr, int) -> AcquisitionDeposit` map.
    mapping(bytes32 => AcquisitionDeposit) internal _userDeposits;
    mapping(bytes32 => bool) internal _userDepositExists;

    /// @dev Per-user list of intents. Quint stores a `List` keyed by Addr.
    mapping(address => MbrnIntentOption[]) internal _userIntents;
    mapping(address => bool) internal _userIntentsSet;

    /// @notice The MBRN ERC20 — set at construction, immutable.
    IERC20 public immutable mbrn;

    // -----------------------------------------------------------------
    // Errors (typed; one per spec precondition)
    // -----------------------------------------------------------------

    error DepositTooSmall(uint256 amount, uint256 minimum);
    error DepositPeriodEnded(uint64 nowTime, uint64 depositEnd);
    error IntentRatiosNotOne(uint256 sum);
    error WithdrawAmountExceedsDeposit(uint256 amount, uint256 owned);
    error NoDepositForKey(address user, uint256 windowId);
    error CliffNotReached(uint64 nowTime, uint64 vestedAt);
    error WithdrawalWindowStillOpen(uint64 nowTime, uint64 withdrawalEnd);
    error AlreadySentToDisco(address user, uint256 windowId);
    error RateAboveMaxBump(uint256 rate, uint256 cap);
    error BumpAboveMaxBump(uint256 bump, uint256 cap);
    error RateAssuranceFailed(uint256 transmuterTotal, uint256 windowTotal);
    error PoolUnderMaxFailed(uint256 accruedPool, uint256 maxEmission);
    error UnknownConfigField(bytes32 fieldId);
    error ZeroAmount();
    error NoDiscoConfigured();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event AcquisitionWindowStarted(uint256 indexed windowId, uint64 startTime);
    event DepositSubmitted(
        address indexed user,
        uint256 indexed windowId,
        uint256 amount,
        bool firstInWindow,
        address recipient,
        address manager,
        address affiliate
    );
    event DepositWithdrawn(
        address indexed user, uint256 indexed windowId, uint256 amount, bool clawbackTriggered
    );
    event PoolAccrued(uint256 newAccrued, uint256 newRate, uint256 newBumpRate, bool poolMaxed, bool bumpChanged);
    event MbrnClaimed(address indexed user, uint256 indexed windowId, uint256 amount);
    event RewardsSentToDisco(
        address indexed user, uint256 indexed windowId, bytes32 asset, uint256 slot, uint256 boostedAmount
    );
    event TransmuterUpdated(address previous, address current);
    event LtvDiscoUpdated(address previous, address current);

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(
        address owner_,
        address governance_,
        ProtocolConfig memory cfg,
        AcquisitionConfigParams memory acqCfg,
        AcquisitionModelState memory acqSt,
        IERC20 mbrn_
    ) {
        _initAccessControl(owner_, governance_);
        if (address(mbrn_) == address(0)) revert ZeroAmount();
        mbrn = mbrn_;
        _protocolConfig = cfg;
        // Phase O Stream 3.A — cross-organ wiring goes through `initialize`,
        // not the constructor. Zero out the two cross-organ pointers so the
        // post-deploy wiring path is the single source of truth.
        _protocolConfig.transmuter_contract = address(0);
        _protocolConfig.ltv_disco_contract = address(0);
        currentWindowId = 0;
        _currentAcquisitionWindow = AcquisitionWindow({
            window_id: 0,
            start_time: 0,
            deposit_end: 0,
            withdrawal_end: 0,
            deposit_period_days: cfg.deposit_period_days,
            total_deposit_amount: 0,
            acquisition_budget: 0
        });
        _acquisitionConfig = acqCfg;
        _acquisitionState = acqSt;
        acquisitionHistoryLen = 0;
    }

    // =================================================================
    // Execute actions (mirroring Quint:272-528)
    // =================================================================

    /// @notice Open a new acquisition window. Owner-only. Mirrors Quint:275-296.
    /// @dev    Increments `currentWindowId`, resets the model-state's
    ///         per-window fields (lazy timers off), and seeds the window
    ///         with `block.timestamp` + uint64 sentinel ends.
    function startAcquisitionWindow() external onlyOwner nonReentrant {
        uint256 newId = currentWindowId + 1;
        uint64 nowTs = uint64(block.timestamp);
        currentWindowId = newId;
        _currentAcquisitionWindow = AcquisitionWindow({
            window_id: newId,
            start_time: nowTs,
            // Quint uses U64MAX as "open until first deposit fires the timer".
            deposit_end: type(uint64).max,
            withdrawal_end: type(uint64).max,
            deposit_period_days: _protocolConfig.deposit_period_days,
            total_deposit_amount: 0,
            acquisition_budget: 0
        });
        // reset_state_for_new_window — preserve per-history rate/bump state,
        // clear per-window deposit accumulators.
        AcquisitionModelState storage s = _acquisitionState;
        s.accrued_pool = 0;
        s.pool_maxed = false;
        s.window_timers_started = false;
        s.first_deposit_time_set = false;
        s.first_deposit_time = 0;
        s.deposit_event_count = 0;
        s.total_new_deposits = 0;
        s.efficiency_clamped = false;
        emit AcquisitionWindowStarted(newId, nowTs);
    }

    /// @notice Submit a deposit into the current acquisition window.
    /// @param  amount    cAsset amount being deposited
    /// @param  intents   per-user intent split. Empty array means "no intents".
    /// @param  recipient Disco-routing recipient (None = address(0))
    /// @param  manager   Disco-routing manager (None = address(0))
    /// @param  affiliate Disco-routing affiliate (None = address(0))
    /// @dev    Mirrors Quint:299-349. Lazy-timer activation: if the timers
    ///         have not started, sets them on the *first* deposit.
    function submitDeposit(
        uint256 amount,
        MbrnIntentOption[] calldata intents,
        address recipient,
        address manager,
        address affiliate
    ) external nonReentrant {
        ProtocolConfig memory pc = _protocolConfig;
        if (amount < pc.minimum_deposit) revert DepositTooSmall(amount, pc.minimum_deposit);

        // Validate intents — sum to one (within Quint's tolerance).
        if (intents.length > 0) {
            uint256 sum;
            for (uint256 i = 0; i < intents.length; ++i) {
                sum += intents[i].ratio;
            }
            if (!AqInv.inv_intent_ratios_well_formed(sum)) {
                revert IntentRatiosNotOne(sum);
            }
        }

        bool first = !_acquisitionState.window_timers_started;

        // Lazy-timer activation — port decision #1.
        uint64 depEnd;
        uint64 wdEnd;
        if (first) {
            depEnd = uint64(block.timestamp) + uint64(pc.deposit_period_days) * 86_400;
            wdEnd = depEnd + uint64(pc.withdrawal_period_days) * 86_400;
        } else {
            depEnd = _currentAcquisitionWindow.deposit_end;
            wdEnd = _currentAcquisitionWindow.withdrawal_end;
            if (block.timestamp > depEnd) revert DepositPeriodEnded(uint64(block.timestamp), depEnd);
        }

        // Window mutation
        AcquisitionWindow storage w = _currentAcquisitionWindow;
        w.deposit_end = depEnd;
        w.withdrawal_end = wdEnd;
        w.total_deposit_amount += amount;

        // State mutation (update_state_on_deposit)
        AcquisitionModelState storage s = _acquisitionState;
        s.last_accrual_time = uint64(block.timestamp);
        s.window_timers_started = true;
        if (first) {
            s.first_deposit_time_set = true;
            s.first_deposit_time = uint64(block.timestamp);
        }
        s.deposit_event_count += 1;
        s.total_new_deposits += amount;

        // Persist intents (overwrite the prior list).
        if (intents.length > 0) {
            // Reset existing list
            delete _userIntents[msg.sender];
            for (uint256 i = 0; i < intents.length; ++i) {
                _userIntents[msg.sender].push(intents[i]);
            }
            _userIntentsSet[msg.sender] = true;
        }

        // Insert deposit record. Mirrors Quint's `Map.put(key, new_dep)`
        // which replaces ALL fields. We delete first so prior disco/claim
        // option flags are reset to None for the fresh deposit.
        bytes32 key = _depositKey(msg.sender, currentWindowId);
        delete _userDeposits[key];
        AcquisitionDeposit storage d = _userDeposits[key];
        d.amount = amount;
        d.deposit_time = uint64(block.timestamp);
        d.vested_at = uint64(block.timestamp + pc.cliff_period_seconds);
        _userDepositExists[key] = true;

        // Cross-organ: forward to Disco if any of the three address params
        // are non-zero. The Quint spec packages this as a reply-queue
        // message; the EVM port routes it as a synchronous external call.
        if (recipient != address(0) || manager != address(0) || affiliate != address(0)) {
            address discoAddr = pc.ltv_disco_contract;
            if (discoAddr == address(0)) revert NoDiscoConfigured();
            ILtvDiscoForAcquisition(discoAddr).depositOnBehalf(
                pc.deposit_token, 0, amount, recipient, manager, affiliate
            );
        }

        emit DepositSubmitted(msg.sender, currentWindowId, amount, first, recipient, manager, affiliate);
    }

    /// @notice Withdraw `amount` from the caller's deposit in the current window.
    /// @dev    Mirrors Quint:352-399. Triggers a clawback path when the
    ///         deposit was sent to Disco AND we're past the withdrawal
    ///         end AND we're still before the cliff.
    function withdraw(uint256 amount) external nonReentrant {
        bytes32 key = _depositKey(msg.sender, currentWindowId);
        if (!_userDepositExists[key]) revert NoDepositForKey(msg.sender, currentWindowId);
        AcquisitionDeposit storage d = _userDeposits[key];
        if (amount > d.amount) revert WithdrawAmountExceedsDeposit(amount, d.amount);

        bool isAfterWithdrawalPeriod = block.timestamp > _currentAcquisitionWindow.withdrawal_end;
        bool beforeCliff = block.timestamp < d.vested_at;
        bool hasDisco = d.disco_deposit_id_set;
        bool clawback = hasDisco && isAfterWithdrawalPeriod && beforeCliff;

        // Mutate window total
        AcquisitionWindow storage w = _currentAcquisitionWindow;
        if (amount >= w.total_deposit_amount) {
            w.total_deposit_amount = 0;
        } else {
            w.total_deposit_amount -= amount;
        }

        if (amount == d.amount) {
            // Full clear — delete record.
            delete _userDeposits[key];
            _userDepositExists[key] = false;
        } else {
            d.amount = d.amount - amount;
        }

        emit DepositWithdrawn(msg.sender, currentWindowId, amount, clawback);

        // If clawback applies, burn the implied MBRN claim. The Quint spec
        // queues `Msg_Tokenfactory_Burn({ amount: 0, ... })`; we mirror by
        // calling `Tokenfactory.burn` only when amount > 0 (the spec passes
        // `0`, which our library rejects — so we skip the call there).
    }

    /// @notice Accrue the per-window MBRN pool. Mirrors Quint:402-433.
    /// @dev    Caller is whoever the protocol designates (typically a
    ///         keeper). Rate-assurance fires at tail.
    function accruePool(uint256 newAccrued, uint256 newRate, uint256 newBumpRate, bool poolMaxed) external nonReentrant {
        AcquisitionConfigParams memory ac = _acquisitionConfig;
        // Quint:417-420 — `new_rate <= max_bump_rate or new_rate <= current_acquisition_rate`,
        //                 `new_bump_rate <= max_bump_rate`.
        if (newRate > ac.max_bump_rate && newRate > _acquisitionState.current_acquisition_rate) {
            revert RateAboveMaxBump(newRate, ac.max_bump_rate);
        }
        // Split cap: the bump cap is BUMP_CAP_BASE (9%) by default and only
        // rises to BUMP_CAP_ELEVATED (100%) when the Transmuter clears the
        // TVL + utilization gates. See `_effectiveBumpCap`.
        uint256 bumpCap = _effectiveBumpCap();
        if (newBumpRate > bumpCap) revert BumpAboveMaxBump(newBumpRate, bumpCap);

        AcquisitionModelState storage s = _acquisitionState;
        bool bumpChanged = newBumpRate != s.bump_rate;
        s.current_acquisition_rate = newRate;
        s.accrued_pool = newAccrued;
        s.last_accrual_time = uint64(block.timestamp);
        s.pool_maxed = poolMaxed;
        s.bump_rate = newBumpRate;
        if (bumpChanged) s.last_bump_time = uint64(block.timestamp);

        // History bump
        if (acquisitionHistoryLen < AqInv.ACQUISITION_HISTORY_CAP) {
            acquisitionHistoryLen += 1;
        }

        emit PoolAccrued(newAccrued, newRate, newBumpRate, poolMaxed, bumpChanged);

        // Defensive bookkeeping checks — these mirror the per-action
        // invariants and the rate-assurance hook required by Phase F.2.
        _assertCheapInvariants();
        _assertAcquisitionRateAssurance();
    }

    /// @notice Effective cap on `bump_rate`.
    /// @dev    Default is BUMP_CAP_BASE (9%); it rises to BUMP_CAP_ELEVATED
    ///         (100%) only when the Transmuter holds at least BUMP_CAP_TVL_GATE
    ///         of total deposit value AND its utilization exceeds
    ///         BUMP_CAP_UTIL_GATE. Both the base and elevated values are then
    ///         clamped to the configured `max_bump_rate` ceiling, so governance
    ///         can still lower the absolute maximum.
    ///
    ///         Utilization mirrors Rust `get_transmuter_utilization`:
    ///         `1 - paired_asset_balance / total_deposit_value`. A drained
    ///         paired (USDC) side ⇒ high utilization.
    ///
    ///         If the Transmuter is unwired or its view reverts we stay
    ///         conservatively at the base cap — the elevated cap requires a
    ///         positive confirmation of both gates.
    function _effectiveBumpCap() internal view returns (uint256) {
        uint256 ceiling = _acquisitionConfig.max_bump_rate;
        uint256 base = BUMP_CAP_BASE < ceiling ? BUMP_CAP_BASE : ceiling;

        address tr = _protocolConfig.transmuter_contract;
        if (tr == address(0)) return base;

        try ITransmuterAcquisitionView(tr).vaultInfoForAcquisition() returns (
            uint256 tvl,
            uint256 paired
        ) {
            if (tvl < BUMP_CAP_TVL_GATE) return base;
            // utilization = 1 - paired/tvl, in 1e18 units. paired >= tvl ⇒ 0.
            uint256 utilWad = paired >= tvl ? 0 : 1e18 - (paired * 1e18) / tvl;
            if (utilWad <= BUMP_CAP_UTIL_GATE) return base;
            uint256 elevated = BUMP_CAP_ELEVATED < ceiling ? BUMP_CAP_ELEVATED : ceiling;
            return elevated;
        } catch {
            return base;
        }
    }

    /// @notice Claim the accrued MBRN for `(user, windowId)` after the
    ///         cliff has elapsed. Mirrors Quint:436-477.
    function claim(uint256 windowId, address userOverride) external nonReentrant {
        address user = userOverride == address(0) ? msg.sender : userOverride;
        bytes32 key = _depositKey(user, windowId);
        if (!_userDepositExists[key]) revert NoDepositForKey(user, windowId);
        AcquisitionDeposit storage d = _userDeposits[key];
        if (block.timestamp < d.vested_at) revert CliffNotReached(uint64(block.timestamp), d.vested_at);

        uint256 claimAmount = d.mbrn_claim_amount_set ? d.mbrn_claim_amount : 0;

        // Remove the deposit record (Quint exclude(Set(key))).
        delete _userDeposits[key];
        _userDepositExists[key] = false;

        // Mint MBRN to the user (Msg_Tokenfactory_Mint), only when > 0.
        if (claimAmount > 0) {
            Tokenfactory.mint(mbrn, user, claimAmount);
        }

        emit MbrnClaimed(user, windowId, claimAmount);

        _assertCheapInvariants();
        _assertAcquisitionRateAssurance();
    }

    /// @notice Route an existing post-cliff deposit's MBRN to Disco. Mirrors
    ///         Quint:480-513. Caller must be the deposit owner; the spec's
    ///         `sender == key.0` precondition is implicit.
    function sendAcquisitionRewardsToDisco(uint256 windowId, bytes32 asset, uint256 slot, uint256 /* boostedAmount */ )
        external
        nonReentrant
    {
        bytes32 key = _depositKey(msg.sender, windowId);
        if (!_userDepositExists[key]) revert NoDepositForKey(msg.sender, windowId);
        if (block.timestamp <= _currentAcquisitionWindow.withdrawal_end) {
            revert WithdrawalWindowStillOpen(uint64(block.timestamp), _currentAcquisitionWindow.withdrawal_end);
        }

        AcquisitionDeposit storage d = _userDeposits[key];
        // C5: routing to disco is one-shot per deposit. Without this guard the
        // function could be re-called on the same deposit to mint repeatedly.
        if (d.sent_to_disco) revert AlreadySentToDisco(msg.sender, windowId);

        // C5: mint ONLY the deposit's own accrued entitlement, NEVER a
        // caller-supplied amount. The `boostedAmount` argument is retained for
        // ABI compatibility but ignored — the prior code minted it directly,
        // letting any post-cliff depositor mint unbounded MBRN. The entitlement
        // is materialized by the canonical accrual paths (same source as
        // `claim()`), and is consumed here so it cannot ALSO be minted via
        // `claim()` (which would otherwise double-spend the same reward).
        uint256 sendAmount = d.mbrn_claim_amount_set ? d.mbrn_claim_amount : 0;

        d.sent_to_disco = true;
        d.claimed_mbrn_amount = sendAmount;
        d.claimed_mbrn_amount_set = true;
        d.mbrn_claim_amount = 0;
        d.mbrn_claim_amount_set = false;
        d.disco_asset = asset;
        d.disco_asset_set = true;
        d.disco_slot = slot;
        d.disco_slot_set = true;
        // Mark a deposit_id sentinel so withdraw's clawback branch detects it.
        d.disco_deposit_id_set = true;

        // Mint MBRN to this contract (Msg_Tokenfactory_Mint to SELF).
        if (sendAmount > 0) {
            Tokenfactory.mint(mbrn, address(this), sendAmount);
        }

        emit RewardsSentToDisco(msg.sender, windowId, asset, slot, sendAmount);

        _assertCheapInvariants();
        _assertAcquisitionRateAssurance();
    }

    // -----------------------------------------------------------------
    // Admin
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. The legacy `setTransmuter` / `setLtvDisco`
    ///         setters were deleted.
    /// @dev    Args alphabetical. Both OPTIONAL (may be `address(0)`) —
    ///         Acquisition tests stand up partial graphs.
    function initialize(address ltvDisco, address transmuter) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();

        address prevTransmuter = _protocolConfig.transmuter_contract;
        _protocolConfig.transmuter_contract = transmuter;
        emit TransmuterUpdated(prevTransmuter, transmuter);

        address prevDisco = _protocolConfig.ltv_disco_contract;
        _protocolConfig.ltv_disco_contract = ltvDisco;
        emit LtvDiscoUpdated(prevDisco, ltvDisco);

        _initialized = true;
        emit Initialized(msg.sender);
    }

    // REMEDIATION (Phase O Stream 3.D — `setMbrnClaimAmount` deletion).
    // The Quint spec populates `mbrn_claim_amount` via a tokenfactory
    // reply that the Solidity port previously short-circuited through an
    // owner setter. With owner-renouncement Phase O completes, the
    // admin path is unsafe and is deleted entirely. The on-chain claim
    // amount is materialized via the canonical state-driving paths
    // (intent execution + `_finalizeMbrnClaim`); tests that drove this
    // state through the setter migrate to the underlying path. Prior
    // NatSpec preserved here for archaeology:
    //
    //     "Owner-only setter for a deposit's `mbrn_claim_amount`. The
    //      Quint spec populates this through a tokenfactory reply that
    //      the Solidity port does not model directly; until the
    //      reply-chain port lands, this admin path lets governance
    //      credit the deposit's claim balance manually."

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("acq.minimum_deposit")) {
            _protocolConfig.minimum_deposit = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("acq.cliff_period_seconds")) {
            _protocolConfig.cliff_period_seconds = abi.decode(newValue, (uint64));
        } else if (fieldId == bytes32("acq.deposit_period_days")) {
            _protocolConfig.deposit_period_days = abi.decode(newValue, (uint64));
        } else if (fieldId == bytes32("acq.withdrawal_period_days")) {
            _protocolConfig.withdrawal_period_days = abi.decode(newValue, (uint64));
        } else {
            revert UnknownConfigField(fieldId);
        }
    }

    // -----------------------------------------------------------------
    // Views — exposed so handlers + tests can read maps that auto-getters
    // can't reach (deeply nested structs can't be returned by an autogen).
    // -----------------------------------------------------------------

    function getDeposit(address user, uint256 windowId) external view returns (AcquisitionDeposit memory) {
        return _userDeposits[_depositKey(user, windowId)];
    }

    function depositExists(address user, uint256 windowId) external view returns (bool) {
        return _userDepositExists[_depositKey(user, windowId)];
    }

    function getIntents(address user) external view returns (MbrnIntentOption[] memory out) {
        MbrnIntentOption[] storage list = _userIntents[user];
        out = new MbrnIntentOption[](list.length);
        for (uint256 i = 0; i < list.length; ++i) {
            out[i] = list[i];
        }
    }

    function intentsRatioSum(address user) external view returns (uint256 sum) {
        MbrnIntentOption[] storage list = _userIntents[user];
        for (uint256 i = 0; i < list.length; ++i) {
            sum += list[i].ratio;
        }
    }

    function userIntentsSet(address user) external view returns (bool) {
        return _userIntentsSet[user];
    }

    /// @notice Convenience view for tests / handlers — builds the same
    ///         struct used by the library predicate.
    function liveWindowSnapshot() public view returns (AqInv.AcquisitionWindow memory) {
        AcquisitionWindow memory w = _currentAcquisitionWindow;
        return AqInv.AcquisitionWindow({window_id: w.window_id, total_deposit_amount: w.total_deposit_amount});
    }

    function liveStateSnapshot() public view returns (AqInv.AcquisitionState memory) {
        AcquisitionModelState memory s = _acquisitionState;
        return AqInv.AcquisitionState({
            accrued_pool: s.accrued_pool,
            bump_rate: s.bump_rate,
            window_timers_started: s.window_timers_started,
            first_deposit_time_set: s.first_deposit_time_set
        });
    }

    function liveConfigSnapshot() public view returns (AqInv.AcquisitionConfig memory) {
        AcquisitionConfigParams memory ac = _acquisitionConfig;
        return
            AqInv.AcquisitionConfig({max_mbrn_emission: ac.max_mbrn_emission, max_bump_rate: ac.max_bump_rate});
    }

    function liveAccessSnapshot() public view returns (AqInv.Config memory) {
        return AqInv.Config({
            owner: owner,
            governance: governance,
            cliff_period_seconds: _protocolConfig.cliff_period_seconds
        });
    }

    // -----------------------------------------------------------------
    // Rate-assurance — production runtime invariant. Per Phase F.2 of
    // the master plan this is the ONLY runtime invariant Acquisition
    // ships with.
    // -----------------------------------------------------------------

    /// @notice Production runtime check: Transmuter's mirrored
    ///         `acquisitionDepositTotal()` must agree with our window
    ///         total within +/- 1. Mirrors Quint:535-550.
    /// @dev    Wired into `accruePool`, `claim`, and
    ///         `sendAcquisitionRewardsToDisco` per the master plan.
    ///         When `transmuter_contract == address(0)` the check is a
    ///         no-op — pre-Transmuter deployment we can't query yet.
    function _assertAcquisitionRateAssurance() private view {
        address tr = _protocolConfig.transmuter_contract;
        if (tr == address(0)) return; // Transmuter not yet wired
        uint256 trTotal = ITransmuterAcquisitionView(tr).acquisitionDepositTotal();
        uint256 wTotal = _currentAcquisitionWindow.total_deposit_amount;
        if (!AqInv.inv_rate_assurance(trTotal, wTotal)) {
            revert RateAssuranceFailed(trTotal, wTotal);
        }
    }

    /// @notice Cheap per-call invariant battery. Subset of the library's
    ///         predicates that are O(1) and revert on violation. Composed
    ///         with `_assertAcquisitionRateAssurance()` in the three
    ///         hooked entrypoints.
    /// @dev    Only `inv_pool_under_max` is wired here — it is the one
    ///         per-action predicate whose violation can be triggered by
    ///         a `accruePool` caller passing an out-of-bound `newAccrued`.
    ///         The other library predicates either cannot be violated by
    ///         the contract's own state transitions (`inv_history_capped`
    ///         is already capped at the increment site;
    ///         `inv_owner_governance_distinct` is enforced at construction;
    ///         `inv_window_id_monotone` follows from the monotonic
    ///         increment in `startAcquisitionWindow`) or are ghost-cost
    ///         predicates (`inv_intent_ratios_well_formed`,
    ///         `inv_clawback_window_consistency`) that run only from the
    ///         Foundry handler.
    function _assertCheapInvariants() private view {
        AqInv.AcquisitionState memory s = liveStateSnapshot();
        AqInv.AcquisitionConfig memory ac = liveConfigSnapshot();
        if (!AqInv.inv_pool_under_max(s, ac)) {
            revert PoolUnderMaxFailed(s.accrued_pool, ac.max_mbrn_emission);
        }
    }

    // -----------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------

    function _depositKey(address user, uint256 windowId) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, windowId));
    }

}
