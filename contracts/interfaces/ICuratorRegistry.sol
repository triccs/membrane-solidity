// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title  ICuratorRegistry
/// @notice The economic registry of the curator layer (honey-pot design memo,
///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md): listing, bonds, caps,
///         observed-funded/phi redemption ranking, APR obligations, and loss
///         backstops for curator vaults. PORT-ONLY — no Rust analogue.
///
///         Design anchors (stable IDs from the memo — do not re-derive):
///         - HP-7/37c: bond scales capacity. Bond-free base AUM cap = $100k
///           (CDT-value, 1e18); above it, required bond = bondCurve(t) ×
///           incremental cap, starting 20%, floor 5%, LINEAR decay over
///           3 months of clean record; any slash resets the ramp clock.
///         - HP-5: ordinary ranking uses authenticated observed-funded yield;
///           active phi incidents temporarily supply the effective rank.
///           Rates are floor-rounded into bounded 0.1%-point bands with
///           swap-pop membership and no within-band ordering promise.
///         - HP-8: realized allocation losses slash attributed bond pro rata,
///           or by an exact vault-reported amount capped at the bonded balance;
///           slashed CDT routes through the RevenueDistributor.
///         - HP-25: redemption distribution is weighted by live Transmuter
///           exposure in effective-rate bands; avoidance discovery separately
///           uses matured eligible exposure subject to the $5 floor.
///         - HP-27: bond exit = declared-cap winddown + fourteen-day delay;
///           completion requires allocator-tracked AUM at or below the new cap.
///         - HP-30/34: payments remain limited to REALIZED gains measured by
///           the vault's standardized on-chain tracker. Cumulative transfers
///           are observability only and cannot buy observed rank.
interface ICuratorRegistry {
    event RateIncreaseDeclared(address indexed vault, uint256 rateWad, uint64 validAt);

    function cdt() external view returns (IERC20);
    function revenueDistributor() external view returns (address);
    function curatorAllocator() external view returns (address);
    function transmuter() external view returns (address);
    // ---------------- listing + bond ----------------

    /// @notice Register a curator vault (must be a factory-recognized
    ///         instance). Grants the bond-free base cap.
    function list(address vault) external;

    /// @notice Post CDT bond for `vault`, raising its AUM cap per the bond
    ///         curve at the vault's current reputation clock.
    function postBond(address vault, uint256 cdtAmount) external;

    /// @notice Begin bond withdrawal: declares a lower cap; withdrawable after
    ///         the delay once allocator-tracked AUM is at or below that cap (HP-27).
    function beginUnbond(address vault, uint256 newCap) external;
    function completeUnbond(address vault) external;

    /// @notice Current AUM cap for `vault` = baseCap + bonded/bondCurve(t).
    function aumCap(address vault) external view returns (uint256);

    // ---------------- APR obligation + observed ranking ----------------

    /// @notice Attribute and record the primary factory template's
    ///         already-transferred CDT for cumulative observability. This does
    ///         not pull tokens again and does not change observed ranking or
    ///         avoidance discovery.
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

    /// @notice Declare/update the vault's unbounded annual WAD APR. Every
    ///         primary CuratorVault increase gives users seven days' notice;
    ///         decreases are immediate, subject to an active paired-vault phi
    ///         lock. Legacy families retain their original HP-5 cadence.
    function declareRate(address vault, uint256 rateWad) external;

    /// @notice Permissionlessly activate a matured primary-vault rate raise.
    /// @dev A pre-maturity or absent pending raise is a no-op.
    function applyPendingRate(address vault) external returns (bool activated);

    /// @notice Pending primary-vault rate raise and its exact activation time.
    function pendingRate(address vault) external view returns (uint256 rateWad, uint64 validAt);

    function creditAum(address vault, uint256 amount) external;

    function debitAum(address vault, uint256 amount) external;

    function rateDenominator(address vault) external view returns (uint256);

    /// @notice The vault's active declared annual WAD APR obligation/cap, used
    ///         for segmented allowance accrual. It is not the ordinary
    ///         redemption ordering key.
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

    /// @notice The vault's settled 0.1%-band index in the immutable rate satellite.
    function bucketOf(address vault) external view returns (uint256);

    /// @notice Lender-redemption bucket. Primary paired phi vaults use an
    ///         active incident-authenticated `phiRankRate`, falling back to
    ///         their ordinary observed rate after the override is released.
    function redemptionBucketOf(address vault) external view returns (uint256);

    /// @notice Bounded compatibility page over satellite redemption membership.
    function bucketMembers(uint256 index) external view returns (address[] memory vaults, uint256[] memory aums);

    /// @notice Redemption-only active members weighted by authenticated live
    ///         Transmuter exposure, independent of exact tracked AUM. The slice is bounded by `limit`;
    ///         `nextIndex` is the first unreturned index in the same bucket.
    function redemptionBucketSlice(uint256 index, uint256 start, uint256 limit)
        external
        view
        returns (address[] memory vaults, uint256[] memory aums, uint256 nextIndex);

    /// @notice Canonical immutable rate satellite, also used for direct scalar
    ///         redemption membership reads.
    function rateIndex() external view returns (address);

    /// @notice Sum of live Transmuter exposure for active redemption members.
    function redemptionBucketAum(uint256 index) external view returns (uint256);

    /// @notice Lowest active redemption bucket at or above `from`, or the
    ///         registry's no-bucket sentinel. Scans at most forty bitmap words.
    function nextRedemptionBucket(uint256 from) external view returns (uint256);

    function inRedemptionSet(address vault) external view returns (bool);
    function bucketIndexOf(address vault) external view returns (uint256);
    function redemptionBucketIndexOf(address vault) external view returns (uint256);

    function noBucketSentinel() external pure returns (uint256);

    /// @notice Snapshot and charge one positive assignment that was actually
    ///         under-served while the vault was below avoidance.
    /// @dev Auth: redemption engine only; the engine calls this hook only after
    ///      observing actual service below its positive assignment. Ordinary
    ///      bond insufficiency records `owedPhi` and does not block lender
    ///      service; infrastructure failure reverts the whole route.
    function recordPhiBreach(address vault) external returns (bool tripped, uint256 paid, uint256 charge);

    /// @notice Permissionlessly repay up to `owedPhi(vault)` in the vault's
    ///         exact native paired asset and route it as Transmuter-only revenue.
    /// @return paid Exact paired units pulled from the payer and routed.
    /// @return remaining Outstanding phi liability after this settlement.
    function repayPhi(address vault, uint256 amount) external returns (uint256 paid, uint256 remaining);


    function avoidanceRate() external view returns (uint256);
    function phiRankRate(address vault) external view returns (uint256);
    function phiLockUntil(address vault) external view returns (uint64);
    function owedPhi(address vault) external view returns (uint256);
    function declarationVersion(address vault) external view returns (uint256);

    /// @notice Slash `vault`'s bond PRO-RATA to a realized allocation loss
    ///         (`lossRatioWad` = realized principal loss ÷ managed TVL, WAD,
    ///         clamped to 1e18): `slashed = bond × lossRatioWad`. Auth: the
    ///         listed vault ITSELF (`msg.sender == vault`) — the same trust
    ///         root as `settlePayment`/`beginUnbond`. Slashed CDT follows the
    ///         RevenueDistributor destination, and the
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
