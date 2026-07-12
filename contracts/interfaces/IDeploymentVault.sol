// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IDeployableVenue} from "./IDeployableVenue.sol";

/// @title  IDeploymentVault
/// @notice The protocol's reference `IDeployableVenue` implementation: an
///         EIP-4626 vault (asset = USDC or CDT) deploying into ONE external
///         yield venue, unwound on demand by the LiquidationEngine.
/// @dev    Spec: specs/AUTONOMOUS_COLLATERAL.md §11.8. Quint:
///         specs/quint/solidity_lift/deployment_vault.qnt.
///
///         Shares are NON-TRANSFERABLE (mint/burn only, `receiver ==
///         msg.sender`, no approvals): transferable shares would let a
///         borrower hollow out `retrievableCdt` pre-liquidation (§11.8.1).
interface IDeploymentVault is IDeployableVenue {
    // =================================================================
    // Yield intents (§11.8.6)
    // =================================================================

    enum IntentMode {
        None,       // 0 — no intent; yield stays in the vault (compounds via rate)
        Compound,   // 1 — explicit no-op alias of None (checkpoint maintained)
        RepayCdp,   // 2 — realized yield repays the user's CDP position
        Distribute  // 3 — realized yield pays out to `recipient`
    }

    struct YieldIntent {
        IntentMode mode;
        address recipient;           // Distribute target
        uint256 positionId;          // RepayCdp target
        bytes32 borrowAsset;         // RepayCdp: Cdp.repay borrow-asset denom
        uint256 lastConversionRate;  // 1e18-scaled assets-per-share checkpoint
        uint16 keeperFeeBps;         // ≤ MAX_KEEPER_FEE_BPS
        uint96 minYieldValue;        // griefing floor, deposit-token units
    }

    /// @notice Depositor-only. First set checkpoints `lastConversionRate`
    ///         to the CURRENT rate so pre-existing yield is never
    ///         keeper-extractable.
    function setIntent(
        IntentMode mode,
        address recipient,
        uint256 positionId,
        bytes32 borrowAsset,
        uint16 keeperFeeBps,
        uint96 minYieldValue
    ) external;

    /// @notice Permissionless keeper crank, per-user try-continue. Realizes
    ///         only yield above each user's checkpoint — principal is never
    ///         keeper-touchable.
    function fulfillIntents(address[] calldata users) external;

    /// @notice Permissionless: claim external reward tokens, swap to the
    ///         deposit token via the shared SellWallRouter, credit idle.
    ///         The ONLY DEX swap in the system.
    function compoundRewards() external;

    // =================================================================
    // Queries (§11.8.2)
    // =================================================================

    /// @notice "What do I own": total claim in deposit-token units,
    ///         round-down, UNCAPPED by liquidity. Distinct from
    ///         `retrievableCdt` ("what can liquidation pull right now").
    function userDeposit(address user)
        external
        view
        returns (uint256 shares, uint256 depositTokenValue);

    // =================================================================
    // Yield history (§11.8.7)
    // =================================================================

    /// @notice Permissionless: append a rate checkpoint to the ring buffer
    ///         (merge-same-rate; min 1h interval).
    function crankRealizedAPR() external;

    /// @notice Annualized realized rate over `window` seconds of history.
    function realizedApr(uint256 window)
        external
        view
        returns (uint256 apr, bool negative);

    // =================================================================
    // Divest / config (§11.8.5, §11.8.4)
    // =================================================================

    /// @notice Owner: pull all venue liquidity to idle and stop deploying.
    function divest() external;

    /// @notice Permissionless circuit breaker: same as `divest()` but
    ///         callable by anyone once the venue health probe has failed
    ///         persistently (≥ DIVEST_TRIGGER_WINDOW).
    function emergencyDivest() external;

    /// @notice Owner: re-enable deployment after recovery.
    function reinvest() external;

    /// @notice Owner: pause/unpause DEPOSITS only. Withdrawals and
    ///         `repayUserDebt` are never pausable.
    function setDepositsPaused(bool paused) external;

    /// @notice Owner: buffer target (bps of totalAssets, hard-bounded) and
    ///         the pre-converted CDT slice of it (USDC vaults).
    function setBufferBps(uint16 bufferBps_, uint16 bufferCdtBps_) external;

    // =================================================================
    // Events
    // =================================================================

    event DepositedForUser(address indexed user, uint256 assets, uint256 shares);
    event WithdrawnForUser(address indexed user, uint256 assets, uint256 shares);
    event RecallServed(address indexed user, uint256 requested, uint256 sent);
    event IntentSet(address indexed user, IntentMode mode, address recipient, uint256 positionId);
    event IntentFulfilled(
        address indexed user, IntentMode mode, uint256 yieldValue, uint256 keeperFee
    );
    event RewardsCompounded(address indexed keeper, uint256 depositTokenCredited);
    event CheckpointAppended(uint256 rate, uint64 timestamp);
    event Divested(address indexed caller, bool emergency, uint256 recovered);
    event Reinvested(address indexed owner);
    event DepositsPaused(bool paused);
    event BufferUpdated(uint16 bufferBps, uint16 bufferCdtBps);
    event VenueProbeFailed(uint64 since);
    event VenueProbeRecovered();
}
