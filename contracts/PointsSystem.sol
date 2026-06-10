// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {PointsSystemInvariants} from "./invariants/PointsSystemInvariants.sol";

/// @title  IPointsAwardable
/// @notice Cross-organ minting hooks consumed by PointsSystem. Other organs
///         (CDP, Transmuter, LtvDisco, RevenueDistributor, LiquidationEngine,
///         Governance) call into the PointsSystem to award points on user
///         actions; the PointsSystem authorizes by checking the calling
///         contract's address against per-action whitelists.
/// @dev    Mirrors the Quint `Give*` actions in
///         `specs/quint/shared/points_system.qnt:386-498`. The Solidity
///         port flattens the Rust SubMsg/reply pattern (which the Quint
///         spec models with `claim_check` snapshots) into direct external
///         calls, since EVM contracts can call back synchronously without
///         a CosmWasm-style reply chain.
interface IPointsAwardable {
    /// @notice Per-action management-points award (CDP only).
    /// @dev    Mirrors Quint `CDPGivesUserManagementPoints`
    ///         (`points_system.qnt:466-480`). Awards a flat
    ///         `MANAGEMENT_POINTS_PER_ACTION = 5_000_000` to `user`.
    function awardManagementPoints(address user) external;

    /// @notice Per-affiliate fee award. Caller computes the dollar value of
    ///         the action; PointsSystem multiplies by configured rate.
    /// @dev    Mirrors Quint `GivePointsForAffiliateFee`
    ///         (`points_system.qnt:386-418`). Auth allowlist:
    ///         RevenueDistributor OR Transmuter OR LtvDisco.
    function awardAffiliateFee(address affiliate, uint256 dollarValue) external;

    /// @notice Per-manager fee award (LtvDisco only).
    /// @dev    Mirrors Quint `GivePointsForManagerFee`
    ///         (`points_system.qnt:422-444`). Auth: LtvDisco only.
    function awardManagerFee(address manager, uint256 dollarValue) external;

    /// @notice Generic per-action award used by allowlisted action sources
    ///         (e.g. LiquidationEngine, Governance) that compute their own
    ///         points value at the callsite.
    /// @dev    Mirrors the generic `add_points` helper in the Quint spec
    ///         (`points_system.qnt:146-153`).
    function awardActionPoints(address user, uint256 points) external;
}

/// @title  PointsSystem
/// @notice User points ledger + multi-token redemption.
///
///         Source-of-truth ports:
///         - Quint:  `specs/quint/shared/points_system.qnt`
///         - Rust:   `contracts/points-system/src/contracts.rs`
///         - Docs:   `docs/shared/points-system.md`
///
///         Solidity-port-specific design (per master-plan Phase E row):
///         - Per-user points are tracked in a single `balances` mapping
///           (the Quint `user_stats` UserStats split is collapsed; the
///           plan calls for a flat redemption ledger).
///         - Earn paths come in via three flavors:
///             1. `awardActionPoints(user, points)`            generic
///             2. `awardAffiliateFee(affiliate, $value)`       affiliate
///             3. `awardManagerFee(manager, $value)`           manager
///             4. `awardManagementPoints(user)`                CDP-only flat
///           Each is gated by a per-action allowlist (see "Authorization").
///         - Redemption: `redeem(token, points)` burns user points and
///           transfers `points * rate / 1e18` units of `token`. Rate is
///           per-token, governance-tunable via timelock. Tokens must be
///           registered (owner-add-only).
///         - `paused` global flag halts redemption only (earning paths
///           remain open so other organs do not break under a freeze).
///
///         Authorization model
///         -------------------
///         The Solidity port replaces the Rust `Config { positions_contract,
///         transmuter_contract, ... }` registry of singleton contract
///         addresses with per-action allowlists implemented as
///         `mapping(address => bool)`:
///
///           ManagementPoints  : `managementSources[caller]`   (CDP-class)
///           AffiliateFee      : `affiliateSources[caller]`    (RevDist|Tm|Disco)
///           ManagerFee        : `managerSources[caller]`      (Disco)
///           ActionPoints      : `actionSources[caller]`       (LE|Gov|Disco|...)
///
///         Owner-only `setXxxSource(addr, allowed)` toggles each. This
///         preserves the Rust auth semantic (specific contract addresses
///         only) but lets the Solidity port wire multiple peers per role
///         without baking a fixed registry into Config.
///
///         Spec deviations
///         ---------------
///         1. Per master plan: the Rust `total_points / claimable_points`
///            split is collapsed to a single `balances[user]`. The Quint
///            `inv_claimable_le_total` invariant becomes vacuous (single
///            ledger).
///         2. Per master plan: redemption rates are per-token rather than
///            the Rust `mbrn_per_point` singleton. Adding a reward token is
///            owner-only (immediate); changing its rate or pausing
///            redemptions is timelocked.
///         3. The Rust `claim_check` SubMsg/reply pattern is dropped — EVM
///            contracts call `awardXxx` synchronously from within their
///            own action. The `block_time == claim_check.block_time` check
///            in `points_system.qnt:242` is no longer needed.
///         4. `MANAGEMENT_POINTS_PER_ACTION = 5_000_000` is a code-level
///            constant (per master plan; mirrors Rust `contracts.rs:2073`).
///         5. No `_checkInvariants` runtime call — function-local revert
///            paths plus the access-control distinct-roles invariant are
///            the only enforced safeties (per Phase E house style).
///         6. No rate-assurance (Phase E plan).
contract PointsSystem is MembraneAccessControl, ReentrancyGuard, IPointsAwardable {
    // -----------------------------------------------------------------
    // Constants
    // -----------------------------------------------------------------

    /// @notice Flat per-management-action points award.
    /// @dev    Mirrors Quint `MANAGEMENT_POINTS_PER_ACTION`
    ///         (`points_system.qnt:104`) and Rust
    ///         `contracts.rs:2073`: 5_000_000 == 5 points (6 decimals).
    uint256 public constant MANAGEMENT_POINTS_PER_ACTION = 5_000_000;

    // -----------------------------------------------------------------
    // State — per-user ledger
    // -----------------------------------------------------------------

    /// @notice User points balance. Earn paths add; redemption subtracts.
    /// @dev    Quint `user_stats: Addr -> UserStats` collapsed to a single
    ///         scalar per the master-plan "redemption ledger" simplification.
    mapping(address user => uint256 points) public balances;

    /// @notice Aggregate of all outstanding points. Maintained as the
    ///         exact sum of `balances`. Used by the optional invariant
    ///         library (`PointsSystemInvariants.inv_total_eq_sum`).
    uint256 public totalPointsOutstanding;

    // -----------------------------------------------------------------
    // State — redemption tokens
    // -----------------------------------------------------------------

    /// @notice Per-token redemption rate, in DECIMAL_FRACTIONAL units.
    ///         Means "token units per point". 0 == "registered but not
    ///         redeemable yet" (rate must be set via timelock).
    /// @dev    Mirrors Rust `Config.mbrn_per_point` (`points_system.qnt:98`)
    ///         but generalized to multiple reward tokens.
    mapping(address token => uint256 rate) public redemptionRates;

    /// @notice Whether `token` is a registered reward token. Owner-add only.
    mapping(address token => bool) public rewardTokenRegistered;

    /// @notice Iterable list of registered reward tokens, for off-chain views
    ///         and the invariant scaffolding. Append-only.
    address[] public rewardTokens;

    /// @notice Global pause on the redemption path. Earning paths continue
    ///         to function while paused (so other organs do not break).
    /// @dev    Set via `pauseRedemptions(bool)` (governance/timelock-gated).
    bool public redemptionsPaused;

    // -----------------------------------------------------------------
    // State — per-action allowlists (auth)
    // -----------------------------------------------------------------

    mapping(address caller => bool) public managementSources;
    mapping(address caller => bool) public affiliateSources;
    mapping(address caller => bool) public managerSources;
    mapping(address caller => bool) public actionSources;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error NotManagementSource(address caller);
    error NotAffiliateSource(address caller);
    error NotManagerSource(address caller);
    error NotActionSource(address caller);
    error TokenAlreadyRegistered(address token);
    error TokenNotRegistered(address token);
    error RedemptionsArePaused();
    error InsufficientPoints(uint256 available, uint256 requested);
    error ZeroPoints();
    error ZeroRate();
    error TokenTransferFailed(address token, address to, uint256 amount);
    error UnknownConfigField(bytes32 fieldId);

    /// @notice The redemption math `points * rate / 1e18` floored to zero —
    ///         burning points without a commensurate payout. Reverts to
    ///         protect the user (Finding #3, ZeroRedemption fix).
    error ZeroRedemption();

    /// @notice Reward-token-transfer pre/post balance check failed — the
    ///         token took a fee on transfer, so the user received less than
    ///         the expected amount. Protects against fee-on-transfer
    ///         registrations (Finding #2 mitigation).
    error FeeOnTransferDetected(address token, uint256 expected, uint256 received);

    // =================================================================
    // Runtime invariant violation errors (PHASE-N1).
    // =================================================================

    error InvariantViolation_inv_management_points_constant();
    error InvariantViolation_inv_owner_governance_distinct();
    error InvariantViolation_inv_no_unilateral_capital_loss_path_PS();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event ManagementSourceSet(address indexed caller, bool allowed);
    event AffiliateSourceSet(address indexed caller, bool allowed);
    event ManagerSourceSet(address indexed caller, bool allowed);
    event ActionSourceSet(address indexed caller, bool allowed);

    event RewardTokenAdded(address indexed token);
    event RewardTokenRemoved(address indexed token);
    event RedemptionRateUpdated(address indexed token, uint256 previous, uint256 current);
    event RedemptionsPausedSet(bool paused);

    event PointsAwarded(address indexed user, uint256 amount, bytes32 source);
    event PointsRedeemed(address indexed user, address indexed token, uint256 points, uint256 tokenAmount);

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    /// @param owner_      organ owner (timelock proposer)
    /// @param governance_ organ governance (immediate-action multisig)
    constructor(address owner_, address governance_) {
        _initAccessControl(owner_, governance_);
    }

    // -----------------------------------------------------------------
    // Owner — per-action allowlist setters
    // -----------------------------------------------------------------

    /// @notice Toggle `caller`'s allowlist entry for `awardManagementPoints`.
    function setManagementSource(address caller_, bool allowed) external onlyOwner {
        if (caller_ == address(0)) revert ZeroAddress();
        managementSources[caller_] = allowed;
        emit ManagementSourceSet(caller_, allowed);
        _checkInvariants();
    }

    /// @notice Toggle `caller`'s allowlist entry for `awardAffiliateFee`.
    /// @dev    Quint auth registry: RevenueDistributor | Transmuter | LtvDisco
    ///         (`points_system.qnt:390-403`). Solidity replaces the fixed
    ///         registry with a flexible per-address allowlist.
    function setAffiliateSource(address caller_, bool allowed) external onlyOwner {
        if (caller_ == address(0)) revert ZeroAddress();
        affiliateSources[caller_] = allowed;
        emit AffiliateSourceSet(caller_, allowed);
        _checkInvariants();
    }

    /// @notice Toggle `caller`'s allowlist entry for `awardManagerFee`.
    /// @dev    Quint auth registry: LtvDisco only
    ///         (`points_system.qnt:426-429`).
    function setManagerSource(address caller_, bool allowed) external onlyOwner {
        if (caller_ == address(0)) revert ZeroAddress();
        managerSources[caller_] = allowed;
        emit ManagerSourceSet(caller_, allowed);
        _checkInvariants();
    }

    /// @notice Toggle `caller`'s allowlist entry for the generic
    ///         `awardActionPoints` path.
    function setActionSource(address caller_, bool allowed) external onlyOwner {
        if (caller_ == address(0)) revert ZeroAddress();
        actionSources[caller_] = allowed;
        emit ActionSourceSet(caller_, allowed);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Owner — reward-token registration
    // -----------------------------------------------------------------

    /// @notice Register a new reward token. Owner-only, immediate.
    /// @dev    Per master-plan decision #5: `addRewardToken(address)` —
    ///         owner. Setting the redemption rate after registration is
    ///         timelock-gated via `_applyConfigChange`.
    function addRewardToken(address token) external onlyOwner nonReentrant {
        if (token == address(0)) revert ZeroAddress();
        if (rewardTokenRegistered[token]) revert TokenAlreadyRegistered(token);
        rewardTokenRegistered[token] = true;
        rewardTokens.push(token);
        emit RewardTokenAdded(token);
        _checkInvariants();
    }

    /// @notice Remove a reward token from the registry. Owner-only.
    /// @dev    AUDIT Finding #4 fix: previously the registry was append-only,
    ///         leaving a stale entry forever if a token was compromised /
    ///         migrated / sanctioned. This path:
    ///           - removes `token` from the iterable `rewardTokens` array
    ///             using swap-and-pop (O(n) walk, O(1) write);
    ///           - clears `rewardTokenRegistered[token]` so future `redeem`
    ///             calls revert `TokenNotRegistered`;
    ///           - clears `redemptionRates[token]` to avoid a stale rate
    ///             reappearing on re-registration.
    ///
    ///         WHY owner-only (not timelock): removal is purely defensive —
    ///         the user-visible effect is "redemption against this token
    ///         starts reverting". Adding a new token at the same address
    ///         later still requires `addRewardToken` (owner) plus a fresh
    ///         timelocked rate update, so escape from this path back into
    ///         the active redemption set retains the slow-fuse property.
    function removeRewardToken(address token) external onlyOwner nonReentrant {
        // [STEP RT-1: registration check]
        if (!rewardTokenRegistered[token]) revert TokenNotRegistered(token);
        // [/STEP RT-1]

        // [STEP RT-2: clear flags + rate]
        rewardTokenRegistered[token] = false;
        delete redemptionRates[token];
        // [/STEP RT-2]

        // [STEP RT-3: swap-and-pop the iterable array]
        // Find the index of `token`. The registry is small (governance-bounded),
        // so O(n) is acceptable for an admin path.
        uint256 len = rewardTokens.length;
        for (uint256 i = 0; i < len; ++i) {
            if (rewardTokens[i] == token) {
                if (i != len - 1) {
                    rewardTokens[i] = rewardTokens[len - 1];
                }
                rewardTokens.pop();
                break;
            }
        }
        // [/STEP RT-3]

        emit RewardTokenRemoved(token);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Earn paths (allowlist-gated)
    // -----------------------------------------------------------------

    /// @inheritdoc IPointsAwardable
    /// @dev    Quint `CDPGivesUserManagementPoints` (`points_system.qnt:466-480`).
    ///         Solidity uses a per-caller allowlist instead of the Rust
    ///         hardcoded `config.positions_contract` check.
    // REENTRANCY: intra-protocol callback gated by managementSources allowlist; nonReentrant would deadlock the cascade
    function awardManagementPoints(address user) external override {
        if (!managementSources[msg.sender]) revert NotManagementSource(msg.sender);
        if (user == address(0)) revert ZeroAddress();
        _addPoints(user, MANAGEMENT_POINTS_PER_ACTION, bytes32("management"));
        _checkInvariants();
    }

    /// @inheritdoc IPointsAwardable
    /// @dev    Quint `GivePointsForAffiliateFee` (`points_system.qnt:386-418`).
    ///         The dollar-value scaling lives at the callsite — the Quint
    ///         `cdt_points` helper (`points_system.qnt:156-163`) bundles
    ///         (cdt_amount * cdt_price * multiplier * points_per_dollar);
    ///         the Solidity port has the calling organ pre-multiply and
    ///         pass `dollarValue` directly.
    // REENTRANCY: intra-protocol callback gated by affiliateSources allowlist; nonReentrant would deadlock the cascade
    function awardAffiliateFee(address affiliate, uint256 dollarValue) external override {
        if (!affiliateSources[msg.sender]) revert NotAffiliateSource(msg.sender);
        if (affiliate == address(0)) revert ZeroAddress();
        if (dollarValue == 0) {
            _checkInvariants();
            return;
        }
        _addPoints(affiliate, dollarValue, bytes32("affiliate"));
        _checkInvariants();
    }

    /// @inheritdoc IPointsAwardable
    /// @dev    Quint `GivePointsForManagerFee` (`points_system.qnt:422-444`).
    // REENTRANCY: intra-protocol callback gated by managerSources allowlist; nonReentrant would deadlock the cascade
    function awardManagerFee(address manager, uint256 dollarValue) external override {
        if (!managerSources[msg.sender]) revert NotManagerSource(msg.sender);
        if (manager == address(0)) revert ZeroAddress();
        if (dollarValue == 0) {
            _checkInvariants();
            return;
        }
        _addPoints(manager, dollarValue, bytes32("manager"));
        _checkInvariants();
    }

    /// @inheritdoc IPointsAwardable
    /// @dev    Generic per-action award. Used by LiquidationEngine,
    ///         Governance, etc. — each pre-computes its own point amount
    ///         based on its multiplier (`points_multipliers.*` in the Quint
    ///         spec, `points_system.qnt:37-45`).
    // REENTRANCY: intra-protocol callback gated by actionSources allowlist; nonReentrant would deadlock the cascade
    function awardActionPoints(address user, uint256 points) external override {
        if (!actionSources[msg.sender]) revert NotActionSource(msg.sender);
        if (user == address(0)) revert ZeroAddress();
        if (points == 0) {
            _checkInvariants();
            return;
        }
        _addPoints(user, points, bytes32("action"));
        _checkInvariants();
    }

    /// @dev Internal mint. Single point of update for `balances` + total.
    function _addPoints(address user, uint256 amount, bytes32 source) internal {
        balances[user] += amount;
        totalPointsOutstanding += amount;
        emit PointsAwarded(user, amount, source);
    }

    // -----------------------------------------------------------------
    // Redemption
    // -----------------------------------------------------------------

    /// @notice Burn `points` from caller's balance and transfer
    ///         `points * rate / 1e18` units of `token`. Reverts when
    ///         redemptions are paused, the token is unregistered, the
    ///         caller's balance is insufficient, the rate is zero, or the
    ///         resulting `tokenAmount` floors to zero.
    /// @dev    Mirrors Quint `ClaimMBRN` (`points_system.qnt:335-360`)
    ///         but generalized over `token` rather than the Rust
    ///         `config.mbrn_denom` singleton, and without the
    ///         `total_mbrn_distribution <= max` cap (the Rust impl already
    ///         comments out that check; per port-spec the cap is dropped).
    ///
    ///         AUDIT REMEDIATIONS:
    ///         - Finding #1: `nonReentrant` modifier — the external call
    ///           to the reward token can re-enter, so we lock for the call.
    ///         - Finding #2: pre/post `balanceOf(user)` check rejects
    ///           fee-on-transfer tokens that short the user.
    ///         - Finding #3: `tokenAmount == 0` reverts ZeroRedemption
    ///           instead of silently burning the points.
    function redeem(address token, uint256 points) external nonReentrant {
        // [STEP R-1: gating checks]
        if (redemptionsPaused) revert RedemptionsArePaused();
        if (!rewardTokenRegistered[token]) revert TokenNotRegistered(token);
        if (points == 0) revert ZeroPoints();
        // [/STEP R-1]

        // [STEP R-2: balance + rate]
        uint256 bal = balances[msg.sender];
        if (bal < points) revert InsufficientPoints(bal, points);
        uint256 rate = redemptionRates[token];
        if (rate == 0) revert ZeroRate();
        // [/STEP R-2]

        // [STEP R-3: compute token amount + zero-redemption guard]
        // Finding #3 fix: if `mulRatio(points, rate, 1e18)` floors to zero
        // (e.g., a low rate + small `points` amount), we MUST NOT burn the
        // user's points for nothing. Revert ZeroRedemption to bubble the
        // failure up to the user.
        uint256 tokenAmount = MembraneMath.mulRatio(points, rate, MembraneConstants.DECIMAL_FRACTIONAL);
        if (tokenAmount == 0) revert ZeroRedemption();
        // [/STEP R-3]

        // [STEP R-4: CEI — burn before external call]
        // Both balance entries decrement in `unchecked` because the prior
        // `bal < points` revert guarantees `bal >= points`; the global
        // total invariant guarantees `totalPointsOutstanding >= points`.
        unchecked {
            balances[msg.sender] = bal - points;
            totalPointsOutstanding -= points;
        }
        // [/STEP R-4]

        // [STEP R-5: pre/post balance check + safe transfer (Finding #2)]
        // We snapshot the user's balanceOf BEFORE the transfer and compare
        // AFTER. Fee-on-transfer tokens (e.g., USDT-like burn-on-send)
        // would deliver `tokenAmount * (1 - fee)`; we revert in that case
        // so the user keeps their points (the CEI revert restores them).
        //
        // PORT NOTE: we use a low-level call here (no SafeERC20) to keep
        // tolerance for non-standard return types (USDT-style no-return).
        // The pre/post snapshot is the canonical defense against fee-on-
        // transfer per SOL-Token-FE-6.
        uint256 preBal = _erc20BalanceOf(token, msg.sender);
        bool ok = _safeTransfer(token, msg.sender, tokenAmount);
        if (!ok) revert TokenTransferFailed(token, msg.sender, tokenAmount);
        uint256 postBal = _erc20BalanceOf(token, msg.sender);
        uint256 received = postBal - preBal;
        if (received < tokenAmount) {
            revert FeeOnTransferDetected(token, tokenAmount, received);
        }
        // [/STEP R-5]

        emit PointsRedeemed(msg.sender, token, points, tokenAmount);
        _checkInvariants();
    }

    /// @dev    Minimal `balanceOf(address)` reader that tolerates a non-
    ///         standard return. Returns 0 if the call fails or the response
    ///         decode fails — making the FeeOnTransfer check conservative
    ///         (treats a misbehaving token as "no balance read possible").
    function _erc20BalanceOf(address token, address account) internal view returns (uint256) {
        (bool success, bytes memory data) =
            token.staticcall(abi.encodeWithSelector(0x70a08231, account));
        if (!success || data.length < 32) return 0;
        return abi.decode(data, (uint256));
    }

    /// @dev Minimal ERC-20 transfer wrapper that tolerates non-standard
    ///      tokens (USDT-style: returns no data). Internal so unit tests
    ///      can route through `redeem`.
    function _safeTransfer(address token, address to, uint256 amount) internal returns (bool) {
        if (amount == 0) return true;
        (bool success, bytes memory data) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (!success) return false;
        // Accept "no return data" (USDT) and "return true" (standard ERC-20).
        return data.length == 0 || abi.decode(data, (bool));
    }

    // -----------------------------------------------------------------
    // Timelocked config — `_applyConfigChange`
    // -----------------------------------------------------------------

    /// @inheritdoc MembraneAccessControl
    /// @dev    Two timelocked field families:
    ///         - `points.redemption_rate:<token>`  per-token rate (uint256)
    ///         - `points.paused`                   boolean
    ///
    ///         Field id encoding: the per-token redemption-rate field id
    ///         is `keccak256("points.redemption_rate", token)` so each
    ///         token gets its own pending-change slot.
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        // Per-token redemption rate. The owner pre-computes the field id
        // off-chain via `redemptionRateFieldId(token)` and passes it to
        // `requestConfigChange`. We re-derive at execute time by checking
        // the stored token list — but that's O(n); instead the encoded
        // newValue is `(address token, uint256 rate)` so the field id is
        // the symbolic constant `bytes32("points.redemption_rate")` and
        // the actual token comes from the payload. This keeps a single
        // pending slot per "redemption rate" change, which is the same
        // semantic as the Rust `update_config` (one rate at a time).
        if (fieldId == bytes32("points.redemption_rate")) {
            (address token, uint256 newRate) = abi.decode(newValue, (address, uint256));
            if (!rewardTokenRegistered[token]) revert TokenNotRegistered(token);
            uint256 prev = redemptionRates[token];
            redemptionRates[token] = newRate;
            emit RedemptionRateUpdated(token, prev, newRate);
        } else if (fieldId == bytes32("points.paused")) {
            bool v = abi.decode(newValue, (bool));
            redemptionsPaused = v;
            emit RedemptionsPausedSet(v);
        } else {
            revert UnknownConfigField(fieldId);
        }
        _checkInvariants();
    }

    /// @notice Governance-direct pause toggle. Bypasses the 14-day timelock
    ///         (governance multisig is the immediate-action role per
    ///         `MembraneAccessControl`).
    /// @dev    Master-plan decision #5(c): `pauseRedemptions(bool)` —
    ///         governance. Owner uses the timelock path
    ///         (`points.paused` field id).
    function pauseRedemptions(bool paused) external onlyGovernance {
        redemptionsPaused = paused;
        emit RedemptionsPausedSet(paused);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice Number of registered reward tokens. For off-chain iteration.
    function rewardTokenCount() external view returns (uint256) {
        return rewardTokens.length;
    }

    /// @dev Post-op runtime invariant guard. Cheap predicates only —
    ///      no iteration. Called as the LAST line of every state-changing
    ///      external per the PHASE-N1 directive.
    function _checkInvariants() private view {
        PointsSystemInvariants.Config memory c = PointsSystemInvariants.Config({
            owner: owner,
            governance: governance
        });

        if (!PointsSystemInvariants.inv_management_points_constant(MANAGEMENT_POINTS_PER_ACTION)) {
            revert InvariantViolation_inv_management_points_constant();
        }
        if (!PointsSystemInvariants.inv_owner_governance_distinct(c)) {
            revert InvariantViolation_inv_owner_governance_distinct();
        }
        if (!PointsSystemInvariants.inv_no_unilateral_capital_loss_path_PS(c)) {
            revert InvariantViolation_inv_no_unilateral_capital_loss_path_PS();
        }
        // NOTE: inv_balance_total_eq_sum is tagged `ghost` (iterates all
        // user balances) — skipped per PHASE-N1 budget. The contract's
        // `_addPoints` writes both `balances[user]` and
        // `totalPointsOutstanding` in the same SSTORE pair so the
        // structural invariant is preserved by construction.
    }

    /// @notice Preview the token amount a redemption of `points` for
    ///         `token` would deliver. Reverts on unregistered token or
    ///         zero rate (matches the same error surface as `redeem`).
    function previewRedeem(address token, uint256 points) external view returns (uint256) {
        if (!rewardTokenRegistered[token]) revert TokenNotRegistered(token);
        uint256 rate = redemptionRates[token];
        if (rate == 0) revert ZeroRate();
        return MembraneMath.mulRatio(points, rate, MembraneConstants.DECIMAL_FRACTIONAL);
    }
}
