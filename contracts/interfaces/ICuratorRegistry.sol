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
///           point declared-APR buckets (code constant).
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

    // ---------------- declared-APR ranking ----------------

    /// @notice Attribute and record the primary factory template's
    ///         already-transferred CDT for cumulative observability. This does
    ///         not pull tokens again and does not change ranking or avoidance;
    ///         declared APR remains the canonical ordering key.
    ///         Auth: listed primary-factory vault, for itself. Extra templates
    ///         must use the atomic pull-based settlePayment path below.
    function recordPayment(address vault, uint256 cdtAmount) external;

    /// @notice Settle a protocol payment atomically: the registry PULLS
    ///         `cdtAmount` CDT from the calling vault (which must approve
    ///         first) to the RevenueDistributor, attributes it, and records
    ///         the cumulative payment entry for exactly what moved (owner ruling
    ///         2026-08-19: payments are reported automatically as revenue
    ///         gets distributed, never claimed). Auth: listed vaults, for
    ///         themselves.
    function settlePayment(uint256 cdtAmount) external;

    /// @notice PointsSystem address (zero until wired) — listed vaults read
    ///         this to award their curator's settled fee as
    ///         RiskManager-class emission weight.
    function pointsSystem() external view returns (address);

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
    function consumeAprAllowance(address vault, uint256 amount) external returns (uint256 remaining);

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
    function bucketMembers(uint256 index) external view returns (address[] memory vaults, uint256[] memory aums);

    // ---------------- slash (redemption-engine only) ----------------

    /// @notice Slash `vault` for a failed redemption of `failedAmount`
    ///         (HP-8: min(failedAmount, 10% of bond); CDT routes to the
    ///         RevenueDistributor; reputation clock resets). Auth: the
    ///         redemption engine only. Conjunctive condition (below-market %
    ///         AND failure) is established by the caller's context — the
    ///         engine only reaches a vault via the ascending bucket walk.
    function slash(address vault, uint256 failedAmount) external returns (uint256 slashed);

    /// @notice Slash `vault`'s bond PRO-RATA to a realized allocation loss
    ///         (`lossRatioWad` = realized principal loss ÷ managed TVL, WAD,
    ///         clamped to 1e18): `slashed = bond × lossRatioWad`. Auth: the
    ///         listed vault ITSELF (`msg.sender == vault`) — the same trust
    ///         root as `settlePayment`/`beginUnbond`. Slashed CDT follows the
    ///         same RevenueDistributor destination as `slash`, and the
    ///         reputation clock resets. Bond remains an independent loss
    ///         backstop; permissionless bond is excluded from curator skin
    ///         until its economic owner can be attributed. The
    ///         calling vault reports its own curator's loss to PointsSystem in
    ///         the same tx, so this does NOT re-report.
    function slashOnLoss(address vault, uint256 lossRatioWad) external returns (uint256 slashed);

    /// @notice Slash an exact allocation-loss amount already derived from a
    ///         stable incident bond basis. CuratorVault uses this form so one
    ///         economic loss has the same bond cost whether realized in one
    ///         exit or many. Auth and routing match `slashOnLoss`.
    function slashAmountOnLoss(address vault, uint256 amount, uint256 lossRatioWad) external returns (uint256 slashed);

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
