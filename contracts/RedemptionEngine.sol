// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";
import {ICuratorVault} from "./interfaces/ICuratorVault.sol";

/// @dev Minimal 4626 asset probe — the engine only redeems against vaults whose
///      deposit asset is the served asset (USDC lane, v1).
interface IVaultAssetView {
    function asset() external view returns (address);
}

/// @dev Bucket-range views the engine needs to walk the queue ascending. These
///      are read from the CuratorRegistry (added alongside this engine).
interface IBucketRange {
    function lowestNonEmptyBucket() external view returns (uint256);
    function highestSeenBucket() external view returns (uint256);
    function noBucketSentinel() external view returns (uint256);
}

/// @title  RedemptionEngine
/// @notice The fast-lane lender-liquidity path (deployment-vault honey-pot,
///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md). A CDT holder redeems
///         CDT → served-asset (USDC) by walking curator vaults ASCENDING by
///         realized-payment bucket — the lowest payers are redeemed FIRST
///         (HP-38c) — swapping in place via `CuratorVault.serveRedemption`
///         (HP-3: the position is NOT closed; the vault ends up holding CDT =
///         automatic buffer top-up). Within a 0.5% bucket the redemption is
///         distributed PRO-RATA by AUM (HP-25). The walk is bounded (HP-6);
///         any unserved remainder becomes a SENIORITY claim serviced as vault
///         liquidity returns. A low-ranked vault that under-serves its reported
///         capacity is SLASHED (HP-8: the walk only reaches below-market vaults
///         first, so failure THERE is the conjunctive slash condition; the
///         registry caps the amount at 10%/incident and routes it to the
///         RevenueDistributor — never to the lender who triggers it).
///
/// @dev    PORT-ONLY (N4) — NO Rust analogue; a honey-pot-redesign surface.
///         The sole slasher wired into `CuratorRegistry` (initialize 3rd arg)
///         and the sole caller of each vault's `serveRedemption`. Vaults read
///         the engine from the registry (`registry.redemptionEngine()`), so
///         every listed vault is redemption-wired by construction (G1) — a
///         vault cannot opt out of redemption/slashing by staying unwired.
///
///         CDT-sizing (load-bearing): `serveRedemption` pulls the FULL `cdtIn`
///         but serves only up to its instant liquidity. So the engine sizes
///         `cdtIn == usdcRequested == min(remaining, vault.instantLiquidity(),
///         proRata)` — an honest vault then serves exactly that (1:1 at peg),
///         and any `served < requested` means the vault over-reported its
///         capacity and is slashed for the shortfall.
///
///         v1 seniority: claims carry a monotonic id = creation order = their
///         seniority. `fulfillClaim` is permissionless (keeper/lender cranked);
///         a `nextSeniorClaim` hint marks the oldest unfilled claim so cranks
///         serve oldest-first. Cross-redemption inflow routing (auto-diverting
///         a fresh redeem's liquidity to senior claims) is deferred; the crank
///         is the v1 fulfilment path.
contract RedemptionEngine is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // =================================================================
    // Immutables
    // =================================================================

    ICuratorRegistry public immutable registry;
    IERC20 public immutable cdt;
    /// @notice The deposit asset the redemption lane serves (USDC). Vaults with
    ///         a different `asset()` are skipped in v1.
    address public immutable servedAsset;

    /// @notice Max vaults touched per `redeem`/`fulfillClaim` walk (HP-6).
    uint256 public constant MAX_WALK = 32;

    // =================================================================
    // Seniority claim queue
    // =================================================================

    struct Claim {
        address lender; // who is owed the served asset
        uint256 cdtRemaining; // CDT held by the engine backing this claim
        bool active;
    }

    Claim[] public claims;
    /// @notice Oldest unfilled claim (FIFO seniority hint). Advances past filled
    ///         claims lazily on fulfilment.
    uint256 public nextSeniorClaim;

    // =================================================================
    // Events / errors
    // =================================================================

    event Redeemed(address indexed lender, uint256 cdtIn, uint256 served, uint256 claimId);
    event ClaimOpened(uint256 indexed claimId, address indexed lender, uint256 cdtRemaining);
    event ClaimFulfilled(uint256 indexed claimId, uint256 served, uint256 cdtRemaining);
    event VaultServed(address indexed vault, uint256 bucket, uint256 requested, uint256 served);
    event VaultSlashed(address indexed vault, uint256 shortfall, uint256 slashed);

    error ZeroAddress();
    error ZeroAmount();
    error SlippageExceeded(uint256 served, uint256 minOut);
    error UnknownClaim();
    error ClaimInactive();

    // sentinel: "no claim opened"
    uint256 internal constant NO_CLAIM = type(uint256).max;

    constructor(address registry_, address cdt_, address servedAsset_) {
        if (registry_ == address(0) || cdt_ == address(0) || servedAsset_ == address(0)) revert ZeroAddress();
        registry = ICuratorRegistry(registry_);
        cdt = IERC20(cdt_);
        servedAsset = servedAsset_;
    }

    // =================================================================
    // Redeem
    // =================================================================

    /// @notice Redeem `cdtAmount` CDT for the served asset by walking curator
    ///         vaults ascending by bucket, pro-rata within each bucket. Any
    ///         unserved remainder opens a seniority claim (returns its id, else
    ///         NO_CLAIM). `minServedOut` guards immediate slippage.
    /// @return served    served-asset delivered to the caller this tx.
    /// @return claimId   opened claim id, or NO_CLAIM if fully served.
    function redeem(uint256 cdtAmount, uint256 minServedOut, uint256 maxVaults)
        external
        nonReentrant
        returns (uint256 served, uint256 claimId)
    {
        if (cdtAmount == 0) revert ZeroAmount();
        cdt.safeTransferFrom(msg.sender, address(this), cdtAmount);

        uint256 remaining = cdtAmount;
        (served, remaining) = _walk(msg.sender, remaining, maxVaults);

        if (served < minServedOut) revert SlippageExceeded(served, minServedOut);

        claimId = NO_CLAIM;
        if (remaining > 0) {
            claimId = claims.length;
            claims.push(Claim({lender: msg.sender, cdtRemaining: remaining, active: true}));
            emit ClaimOpened(claimId, msg.sender, remaining);
        }
        emit Redeemed(msg.sender, cdtAmount, served, claimId);
    }

    /// @notice Permissionlessly crank an open claim: walk the queue again (vault
    ///         liquidity may have replenished) to serve the claim's remaining
    ///         CDT to its lender. Serve oldest-first for seniority (advance the
    ///         hint). Bounded walk; the claim carries over if still short.
    function fulfillClaim(uint256 claimId, uint256 maxVaults) external nonReentrant returns (uint256 served) {
        if (claimId >= claims.length) revert UnknownClaim();
        Claim storage cl = claims[claimId];
        if (!cl.active) revert ClaimInactive();

        uint256 remaining;
        (served, remaining) = _walk(cl.lender, cl.cdtRemaining, maxVaults);
        cl.cdtRemaining = remaining;
        if (remaining == 0) {
            cl.active = false;
            _advanceSenior();
        }
        emit ClaimFulfilled(claimId, served, remaining);
    }

    // =================================================================
    // Internal — the ascending bucket walk
    // =================================================================

    /// @dev Walk buckets ascending (lowest realized-rate first, HP-38c),
    ///      distributing `remaining` CDT pro-rata by AUM within each bucket
    ///      (HP-25) via in-place swaps to `lender`. Returns (served, leftover).
    function _walk(address lender, uint256 remaining, uint256 maxVaults)
        internal
        returns (uint256 served, uint256 leftover)
    {
        uint256 cap = maxVaults < MAX_WALK ? maxVaults : MAX_WALK;
        if (cap == 0 || remaining == 0) return (0, remaining);

        IBucketRange range = IBucketRange(address(registry));
        uint256 lo = range.lowestNonEmptyBucket();
        uint256 hi = range.highestSeenBucket();
        uint256 none = range.noBucketSentinel();
        if (lo == none) return (0, remaining);

        uint256 walked;
        for (uint256 b = lo; b <= hi && walked < cap && remaining > 0; ++b) {
            (address[] memory vaults, uint256[] memory aums) = registry.bucketMembers(b);
            uint256 nMembers = vaults.length;
            if (nMembers == 0) continue;

            // Pro-rata basis: total AUM of the served-asset members of this
            // bucket, snapshotted at bucket entry.
            uint256 totalAum;
            for (uint256 i = 0; i < nMembers; ++i) {
                if (_serves(vaults[i])) totalAum += aums[i];
            }
            if (totalAum == 0) continue;

            uint256 bucketNeed = remaining; // pro-rata reference for this bucket
            for (uint256 i = 0; i < nMembers && walked < cap && remaining > 0; ++i) {
                address vault = vaults[i];
                if (!_serves(vault)) continue;

                uint256 avail = ICuratorVault(vault).instantLiquidity();
                if (avail == 0) continue;

                // pro-rata by AUM, capped by the vault's instant liquidity and
                // the (shrinking) remaining need.
                uint256 share = (bucketNeed * aums[i]) / totalAum;
                uint256 take = share < avail ? share : avail;
                if (take > remaining) take = remaining;
                if (take == 0) {
                    ++walked;
                    continue;
                }

                cdt.forceApprove(vault, take);
                uint256 got = ICuratorVault(vault).serveRedemption(take, take, lender);
                cdt.forceApprove(vault, 0);

                served += got;
                remaining -= take; // the vault pulled the full `take` CDT
                ++walked;
                emit VaultServed(vault, b, take, got);

                // Under-serve vs its own reported capacity ⇒ slash the shortfall
                // (HP-8: low-bucket position + failure = conjunctive condition).
                if (got < take) {
                    uint256 shortfall = take - got;
                    uint256 slashed = registry.slash(vault, shortfall);
                    emit VaultSlashed(vault, shortfall, slashed);
                }
            }
        }
        leftover = remaining;
    }

    /// @dev True iff the vault's deposit asset is the served asset (v1 USDC lane).
    function _serves(address vault) internal view returns (bool) {
        try IVaultAssetView(vault).asset() returns (address a) {
            return a == servedAsset;
        } catch {
            return false;
        }
    }

    function _advanceSenior() internal {
        uint256 n = claims.length;
        uint256 i = nextSeniorClaim;
        while (i < n && !claims[i].active) {
            ++i;
        }
        nextSeniorClaim = i;
    }

    // =================================================================
    // Views
    // =================================================================

    function claimsLength() external view returns (uint256) {
        return claims.length;
    }

    /// @notice Sentinel returned by `redeem` when no claim was opened.
    function noClaimSentinel() external pure returns (uint256) {
        return NO_CLAIM;
    }
}
