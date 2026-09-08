// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title  ICuratorRegistry
/// @notice The economic registry of the curator layer (honey-pot design memo,
///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md): listing, bonds, caps,
///         declared-APR ranking, and slashing for curator vaults. PORT-ONLY — no
///         Rust analogue.
///
///         Design anchors (stable IDs from the memo — do not re-derive):
///         - HP-7/37c: bond scales capacity. Bond-free base AUM cap = $100k
///           (CDT-value, 1e18); above it, required bond = bondCurve(t) ×
///           incremental cap, starting 20%, floor 5%, LINEAR decay over
///           3 months of clean record; any slash resets the ramp clock.
///         - HP-5: ranking uses declared APR, ordered exactly within bounded
///           0.5%-point buckets. Declared-rate changes are gated 7 days.
///         - HP-8:  slash = min(failedWithdrawal, 10% of bond) per incident,
///           routed to the RevenueDistributor (never to the lender).
///         - HP-25: redemption distribution is bucketed pro-rata per 0.5%-
///           point payment-rate buckets (code constant).
///         - HP-27: bond exit = declared-cap winddown + delay covering
///           pending redemption/slash claims; never withdrawable while
///           cap-consuming exposure is live.
///         - HP-30/34: payments remain limited to REALIZED gains measured by
///           the vault's standardized on-chain tracker. Ranking is the
///           declared APR; actual transfers are bookkeeping only.
interface ICuratorRegistry {
    function cdt() external view returns (IERC20);
    function revenueDistributor() external view returns (address);
    function curatorAllocator() external view returns (address);
    // ---------------- listing + bond ----------------

    /// @notice Register a curator vault (must be a factory-recognized
    ///         instance). Grants the bond-free base cap.
    function list(address vault) external;

    /// @notice Post CDT bond for `vault`, raising its AUM cap per the bond
    ///         curve at the vault's current reputation clock.
    function postBond(address vault, uint256 cdtAmount) external;

    /// @notice Begin bond withdrawal: declares a lower cap; withdrawable
    ///         after the winddown delay if no pending claims (HP-27).
    function beginUnbond(address vault, uint256 newCap) external;
    function completeUnbond(address vault) external;

    /// @notice Current AUM cap for `vault` = baseCap + bonded/bondCurve(t).
    function aumCap(address vault) external view returns (uint256);

    // ---------------- payment ranking ----------------

    /// @notice Record a settled protocol payment for cumulative observability.
    ///         This does not change ranking or avoidance. CDT is already at
    ///         the RevenueDistributor. Auth: listed vaults only, for themselves.
    function recordPayment(address vault, uint256 cdtAmount) external;

    /// @notice Declare/update the vault's unbounded annual WAD APR. Reverts if
    ///         the last change is younger than the 7-day gate (HP-5).
    function declareRate(address vault, uint256 rateWad) external;

    function creditAum(address vault, uint256 amount) external;

    function debitAum(address vault, uint256 amount) external;

    function rateDenominator(address vault) external view returns (uint256);

    /// @notice Compatibility alias for the canonical declared APR.
    function realizedRate(address vault) external view returns (uint256);

    /// @notice The vault's canonical declared annual WAD APR, used for exact
    ///         `(declaredRate,address)` ranking and segmented allowance accrual.
    function declaredRate(address vault) external view returns (uint256);

    /// @notice Checkpoint time-segmented APR allowance under the vault's
    ///         current declared rate and tracked AUM.
    function checkpointAprAllowance(address vault) external returns (uint256);

    /// @notice Consume a recognized gains-only protocol leg from the stored
    ///         allowance. Auth: the listed vault itself. Unused allowance and
    ///         the exact accrual remainder carry forward.
    function consumeAprAllowance(address vault, uint256 amount)
        external
        returns (uint256 remaining);

    /// @notice Stored allowance plus the live uncheckpointed segment, rounded
    ///         down with the carried remainder and saturated at uint256 max.
    function aprAllowance(address vault) external view returns (uint256);

    function accruedAprAllowance(address vault) external view returns (uint256);
    function aprAllowanceRemainder(address vault) external view returns (uint256);

    /// @notice The vault's current 0.5%-bucket index (HP-25), ascending from
    ///         the lowest-paying bucket. Queryable ex-ante by design.
    function bucketOf(address vault) external view returns (uint256);

    /// @notice All listed vaults in bucket `index` with their AUM weights —
    ///         the redemption engine's pro-rata distribution set (HP-25).
    function bucketMembers(uint256 index)
        external
        view
        returns (address[] memory vaults, uint256[] memory aums);

    // ---------------- slash (redemption-engine only) ----------------

    /// @notice Slash `vault` for a failed redemption of `failedAmount`
    ///         (HP-8: min(failedAmount, 10% of bond); CDT routes to the
    ///         RevenueDistributor; reputation clock resets). Auth: the
    ///         redemption engine only. Conjunctive condition (below-market %
    ///         AND failure) is established by the caller's context — the
    ///         engine only reaches a vault via the ascending bucket walk.
    function slash(address vault, uint256 failedAmount) external returns (uint256 slashed);

    // ---------------- views ----------------

    /// @notice The sole redemption engine (SET-ONCE at initialize). Vaults read
    ///         this as the single source of truth for `serveRedemption` auth, so
    ///         every listed vault is redemption-wired by construction — a vault
    ///         cannot opt out of redemption/slashing (G1).
    function redemptionEngine() external view returns (address);

    /// @notice True iff the vault is redemption-exposed (deposit asset != CDT).
    ///         The engine walks only these and requires each to deliver USDC or
    ///         be slashed (G9); CDT-denominated vaults are never redeemed.
    function redemptionExposed(address vault) external view returns (bool);

    function isListed(address vault) external view returns (bool);
    function bondOf(address vault) external view returns (uint256);
    /// @notice Reputation-clock progress in [0,1e18]: 0 = fresh/reset (20%
    ///         bond per cap), 1e18 = fully ramped (5%). Linear (HP-37c).
    function rampOf(address vault) external view returns (uint256);
}
