// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";
import {ICuratorVault} from "./interfaces/ICuratorVault.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";

interface IUtilizationFeeQuote {
    function currentUtilizationFeeWad() external view returns (uint256);
}

interface IAvoidanceRateQuote {
    function avoidanceRate() external view returns (uint256);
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
///         USDC-or-slash (G9, load-bearing): every redemption-exposed (non-CDT)
///         vault MUST deliver USDC for its pro-rata bucket share — sourcing OR
///         swapping into USDC is a required ruleset, exactly like paying revenue
///         in CDT. The engine asks each exposed vault for its full AUM-pro-rata
///         share (NOT capped by self-reported liquidity — a vault cannot dodge
///         by reporting zero) and slashes any shortfall (or a full revert). This
///         is safe because `serveRedemption` pulls only the CDT it actually
///         serves (G2: no leak on under-serve) — the swap is exactly 1:1 at peg.
///
///         Seniority: claims carry a monotonic id = creation order = seniority.
///         `fulfillClaim` is permissionless but ENFORCES oldest-first (only the
///         `nextSeniorClaim` may be filled), so a junior claimant cannot drain
///         returning liquidity ahead of a senior one (G5). No deadlock — anyone
///         can crank the senior, and a stuck senior lender can `cancelClaim`
///         (G3) to reclaim its CDT and let juniors past. (A fresh `redeem`
///         serves the active redeemer immediately rather than diverting to the
///         queued claims — the queue itself is strict FIFO.)
contract RedemptionEngine is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // =================================================================
    // Immutables
    // =================================================================

    ICuratorRegistry public immutable registry;
    IERC20 public immutable cdt;
    /// @notice The asset the redemption lane serves to lenders (USDC). Vaults
    ///         read this via `servedAsset()` to know what to deliver; a non-USDC
    ///         vault must source/swap into it or be slashed (G9).
    address public immutable servedAsset;
    address public immutable transmuter;
    uint256 public constant MIN_PHI_BASE_WAD = 5e15;
    uint256 public constant PHI_QUOTE_GAS = 30_000;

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

    /// @notice Σ cdtRemaining over ACTIVE claims — the CDT the engine MUST hold
    ///         to back them. Every money path asserts the real CDT balance
    ///         covers it (exploit tripwire).
    uint256 public claimedCdt;

    // =================================================================
    // Events / errors
    // =================================================================

    event Redeemed(address indexed lender, uint256 cdtIn, uint256 served, uint256 claimId);
    event ClaimOpened(uint256 indexed claimId, address indexed lender, uint256 cdtRemaining);
    event ClaimFulfilled(uint256 indexed claimId, uint256 served, uint256 cdtRemaining);
    event ClaimCancelled(uint256 indexed claimId, uint256 refunded);
    event VaultServed(address indexed vault, uint256 bucket, uint256 requested, uint256 served);
    event VaultSlashed(address indexed vault, uint256 shortfall, uint256 slashed);
    event RedemptionFeeCharged(address indexed vault, uint256 servedAmount, uint256 charged);
    event RedemptionFeeRouted(address indexed recipient, uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error SlippageExceeded(uint256 served, uint256 minOut);
    error UnknownClaim();
    error ClaimInactive();
    error NotSeniorClaim(uint256 claimId, uint256 senior);
    error NotClaimLender();
    error LedgerBalanceMismatch(uint256 held, uint256 owed);

    // sentinel: "no claim opened"
    uint256 internal constant NO_CLAIM = type(uint256).max;

    constructor(address registry_, address cdt_, address servedAsset_, address transmuter_) {
        if (registry_ == address(0) || cdt_ == address(0) || servedAsset_ == address(0) || transmuter_ == address(0)) {
            revert ZeroAddress();
        }
        registry = ICuratorRegistry(registry_);
        cdt = IERC20(cdt_);
        servedAsset = servedAsset_;
        transmuter = transmuter_;
    }

    // =================================================================
    // Redeem
    // =================================================================

    /// @notice Redeem `cdtAmount` CDT for the served asset by walking curator
    ///         vaults ascending by bucket, pro-rata within each bucket. Any
    ///         unserved remainder opens a seniority claim (returns its id, else
    ///         NO_CLAIM). `minServedOut` guards immediate slippage.
    /// @dev    G12: the walk ranks on the registry's CURRENT bucket placement.
    ///         Bucket = realizedRate/0.5%, which drifts as the 30d trailing
    ///         window rolls; `CuratorRegistry.pokeRank` (permissionless) refreshes
    ///         a vault's placement. Per HP-38c this is left to keeper/rival
    ///         cranking rather than force-poked in-walk (poking mid-walk would
    ///         mutate bucket membership under iteration); a redeemer wanting the
    ///         freshest ranks pokes the relevant vaults first.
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
            claimedCdt += remaining;
            emit ClaimOpened(claimId, msg.sender, remaining);
        }
        _assertSolvent();
        emit Redeemed(msg.sender, cdtAmount, served, claimId);
    }

    /// @notice Permissionlessly crank an open claim: walk the queue again (vault
    ///         liquidity may have replenished) to serve the claim's remaining
    ///         CDT to its lender. Serve oldest-first for seniority (advance the
    ///         hint). Bounded walk; the claim carries over if still short.
    function fulfillClaim(uint256 claimId, uint256 maxVaults) external nonReentrant returns (uint256 served) {
        if (claimId >= claims.length) revert UnknownClaim();
        // G5: strict seniority — only the OLDEST active claim may be filled, so a
        // junior claimant cannot drain returning liquidity ahead of a senior one.
        // Permissionless (anyone can crank the senior), so no deadlock; a truly
        // stuck senior can `cancelClaim` to release its CDT and let juniors past.
        if (claimId != nextSeniorClaim) revert NotSeniorClaim(claimId, nextSeniorClaim);
        Claim storage cl = claims[claimId];
        if (!cl.active) revert ClaimInactive();

        uint256 before = cl.cdtRemaining;
        uint256 remaining;
        (served, remaining) = _walk(cl.lender, before, maxVaults);
        cl.cdtRemaining = remaining;
        claimedCdt -= (before - remaining); // CDT consumed left to vaults
        if (remaining == 0) {
            cl.active = false;
            _advanceSenior();
        }
        _assertSolvent();
        emit ClaimFulfilled(claimId, served, remaining);
    }

    /// @notice The claim's lender reclaims its unserved CDT and closes the claim
    ///         (G3) — so CDT is never permanently locked when redemption
    ///         liquidity does not return. Cancelling the senior claim also
    ///         unblocks juniors (advances the seniority hint).
    function cancelClaim(uint256 claimId) external nonReentrant returns (uint256 refunded) {
        if (claimId >= claims.length) revert UnknownClaim();
        Claim storage cl = claims[claimId];
        if (!cl.active) revert ClaimInactive();
        if (msg.sender != cl.lender) revert NotClaimLender();

        refunded = cl.cdtRemaining;
        cl.cdtRemaining = 0;
        cl.active = false;
        claimedCdt -= refunded;
        if (claimId == nextSeniorClaim) _advanceSenior();
        if (refunded > 0) cdt.safeTransfer(cl.lender, refunded);
        _assertSolvent();
        emit ClaimCancelled(claimId, refunded);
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
        uint256 feeTotal;
        uint256 curveBase = MIN_PHI_BASE_WAD;
        // A failed or gas-burning live quote degrades to the hard 50bp floor;
        // it cannot block a lender exit.
        if (transmuter.code.length > 0) {
            try IUtilizationFeeQuote(transmuter).currentUtilizationFeeWad{gas: PHI_QUOTE_GAS}() returns (uint256 quoted) {
                if (quoted > curveBase) curveBase = quoted;
            } catch {}
        }
        if (curveBase > MembraneConstants.MAX_USAGE_FEE) curveBase = MembraneConstants.MAX_USAGE_FEE;
        uint256 avoidance = IAvoidanceRateQuote(address(registry)).avoidanceRate();
        for (uint256 b = lo; b <= hi && walked < cap && remaining > 0; ++b) {
            (address[] memory vaults, uint256[] memory aums) = registry.bucketMembers(b);
            uint256 nMembers = vaults.length;
            if (nMembers == 0) continue;

            // Pro-rata basis: total AUM of the served-asset members of this
            // bucket, snapshotted at bucket entry.
            uint256 totalAum;
            for (uint256 i = 0; i < nMembers; ++i) {
                if (registry.redemptionExposed(vaults[i])) totalAum += aums[i];
            }
            if (totalAum == 0) continue;

            uint256 bucketNeed = remaining; // pro-rata reference for this bucket
            for (uint256 i = 0; i < nMembers && walked < cap && remaining > 0; ++i) {
                address vault = vaults[i];
                // G9: every redemption-EXPOSED (non-CDT) vault must deliver USDC
                // for its pro-rata share or be slashed — sourcing OR swapping into
                // USDC is a required ruleset, exactly like paying revenue in CDT.
                // CDT-denominated vaults never redeem.
                if (!registry.redemptionExposed(vault)) continue;

                // Pro-rata by AUM, capped by the vault's own AUM and the
                // remaining need. NOT capped by self-reported liquidity — a vault
                // cannot dodge redemption/slash by reporting zero; it is
                // responsible for redeeming up to its AUM into USDC (endogenous
                // liquidity sizing via slash risk, HP-39) or being slashed the
                // shortfall. Safe because G2 makes the vault pull only the CDT it
                // actually serves (no leak on under-serve).
                uint256 share = (bucketNeed * aums[i]) / totalAum;
                uint256 take = share < aums[i] ? share : aums[i];
                if (take > remaining) take = remaining;
                if (take == 0) {
                    ++walked;
                    continue;
                }

                uint256 realized = registry.realizedRate(vault);
                uint256 feeRate;
                if (avoidance > 0 && realized < avoidance) {
                    feeRate = MembraneMath.mulRatio(curveBase, avoidance - realized, avoidance);
                }
                uint256 requestedFee = MembraneMath.mulRatio(take, feeRate, MembraneConstants.DECIMAL_FRACTIONAL);
                uint256 cdtIn = take - requestedFee;
                cdt.forceApprove(vault, cdtIn);
                uint256 heldBefore = cdt.balanceOf(address(this));
                // G1: a reverting vault is slashed, never allowed to DoS the walk.
                try ICuratorVault(vault).serveRedemption(take, cdtIn, lender) returns (uint256 got) {
                    cdt.forceApprove(vault, 0);
                    if (got > take) got = take; // defensive
                    uint256 heldAfter = cdt.balanceOf(address(this));
                    uint256 pulled = heldBefore > heldAfter ? heldBefore - heldAfter : 0;
                    uint256 charged = got > pulled ? got - pulled : 0;
                    served += got;
                    remaining -= got; // lender served at par; vault kept `got` net of φ
                    feeTotal += charged;
                    emit VaultServed(vault, b, take, got);
                    if (charged > 0) emit RedemptionFeeCharged(vault, got, charged);
                    if (got < take) {
                        uint256 slashed = registry.slash(vault, take - got);
                        emit VaultSlashed(vault, take - got, slashed);
                    }
                } catch {
                    cdt.forceApprove(vault, 0);
                    uint256 slashed = registry.slash(vault, take);
                    emit VaultSlashed(vault, take, slashed);
                }
                ++walked;
            }
        }
        leftover = remaining;
        if (feeTotal > 0) {
            cdt.safeTransfer(transmuter, feeTotal);
            emit RedemptionFeeRouted(transmuter, feeTotal);
        }
    }

    /// @dev Exploit tripwire (state-vs-balance): the engine's real CDT balance
    ///      must always cover what it owes to open claims. A drain that bypasses
    ///      the ledger trips this immediately. `>=` tolerates donations.
    function _assertSolvent() internal view {
        uint256 held = cdt.balanceOf(address(this));
        if (held < claimedCdt) revert LedgerBalanceMismatch(held, claimedCdt);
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
