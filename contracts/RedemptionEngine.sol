// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";
import {CuratorRateIndex} from "./CuratorRateIndex.sol";
import {ICuratorVault} from "./interfaces/ICuratorVault.sol";
import {IRedemptionEngine, ITransmuterRedemptionClose} from "./interfaces/IRedemptionEngine.sol";
import {DecimalNormalizer} from "./lib/DecimalNormalizer.sol";

interface ICuratorRateCheckpoint {
    function checkpointVaultRate(address vault, uint256 limit) external returns (bool finalized, uint256 nextCursor);
}

/// @title  RedemptionEngine
/// @notice The fast-lane lender-liquidity path (deployment-vault honey-pot,
///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md). The Transmuter routes an
///         authenticated lender-share exit through curator vaults ASCENDING by
///         realized-payment bucket — the lowest payers are redeemed FIRST
///         (HP-38c) — swapping in place via `CuratorVault.serveRedemption`
///         (HP-3: the position is NOT closed; the vault ends up holding CDT =
///         automatic buffer top-up). Within a 0.1% band the redemption is
///         distributed PRO-RATA by AUM (HP-25). The walk is bounded (HP-6);
///         any unserved remainder is refunded in the same transaction. Child
///         venue failures are isolated and retried by their owning vault; they
///         do not create an aggregate CuratorVault slash or exclusion here.
///
/// @dev    PORT-ONLY (N4) — NO Rust analogue; a honey-pot-redesign surface.
///         The sole caller of each vault's `serveRedemption`. Vaults read
///         the engine from the registry (`registry.redemptionEngine()`), so
///         every listed vault is redemption-wired by construction (G1) — a
///         vault cannot opt out of redemption service by staying unwired.
///
///         USDC settlement (G9, load-bearing): every redemption-exposed (non-CDT)
///         vault MUST deliver USDC for its pro-rata bucket share — sourcing OR
///         swapping into USDC is a required ruleset, exactly like paying revenue
///         in CDT. The engine asks each exposed vault for its full AUM-pro-rata
///         share. Under-service leaves CDT unspent for same-transaction refund;
///         exact child failures follow the vault's venue-keyed retry policy.
///
contract RedemptionEngine is ReentrancyGuard, IRedemptionEngine {
    using SafeERC20 for IERC20;

    // =================================================================
    // Immutables
    // =================================================================

    ICuratorRegistry public immutable registry;
    /// @dev Bound once to the Registry's canonical immutable satellite.
    CuratorRateIndex private immutable _rateIndex;
    IERC20 public immutable cdt;
    /// @notice The asset the redemption lane serves to lenders (USDC). Vaults
    ///         read this via `servedAsset()` to know what to deliver; a non-USDC
    ///         vault must source/swap into it to serve (G9).
    address public immutable servedAsset;
    uint8 public immutable servedAssetDecimals;
    uint256 public immutable pairedScale;
    address public immutable transmuter;
    /// @notice Every vault receives the same bounded service budget. The
    ///         preflight includes EIP-150 headroom and a fixed post-call reserve
    ///         for allowance cleanup, failure recording, fee routing and refund.
    uint256 public constant SERVICE_GAS = 1_200_000;
    /// @dev Persistent cold first-maturity reindex measured 464,311 gas after
    ///      the same checkpoint both expires bootstrap band 10 -> 0 and moves
    ///      newly mature AUM 0 -> positive into the avoidance tree. The natural
    ///      maximum 604,800-lot search composed with phi expiry and the same
    ///      first insertion measured 463,566 gas. The 525k stipend leaves at
    ///      least 60,689 execution headroom; `_hasCheckpointAndServiceGas`
    ///      separately reserves the EIP-150 1/64 forwarding margin and the
    ///      complete service/post-service envelope before selecting a vault.
    uint256 public constant RATE_CHECKPOINT_GAS = 525_000;
    uint256 public constant POST_SERVICE_GAS = 350_000;
    uint256 internal constant CALL_OVERHEAD_GAS = 25_000;

    /// @notice Max registry entries inspected per bounded redemption walk (HP-6).
    uint256 public constant MAX_WALK = 32;

    /// @notice Persistent position in the independent redemption-active index.
    uint256 public cursorBucket;
    uint256 public cursorIndex;

    /// @notice Timestamp of the most recent under-service by ANY vault
    ///         (`got < requestedNative`), phi-eligible or not. Read by
    ///         `LiquidityStressController` as the recall-failure half of the
    ///         lender-illiquidity gate (POINTS-ALLOCATION-RESEARCH §5, F-1b:
    ///         phi trips skip vaults above avoidance, so they cannot be the
    ///         sole signal). A slippage revert erases it with the rest of the
    ///         redemption; accepted, since a lender taking a partial fill
    ///         records it (R14).
    uint64 public lastShortfallAt;

    // =================================================================
    // Events / errors
    // =================================================================

    event Redeemed(
        address indexed lender, uint256 cdtIn, uint256 pairedOutNative, uint256 canonicalServed, uint256 unusedCdt
    );
    event VaultServed(
        address indexed vault, uint256 bucket, uint256 requestedNative, uint256 servedNative, uint256 canonicalServed
    );
    event RedemptionRefunded(address indexed transmuter, uint256 amount);
    event WalkDeferredForGas(uint256 indexed bucket, uint256 index, uint256 gasLeft);

    error ZeroAddress();
    error InvalidRateIndex(address index);
    error ZeroAmount();
    error SlippageExceeded(uint256 served, uint256 minOut);
    error NotTransmuter();
    error DeprecatedWalletRedemption();
    error InvalidVaultSettlement(address vault, uint256 served, uint256 cdtPulled);
    error InvalidPairedSettlement(address vault, uint256 served, uint256 pairedDelivered);
    error InvalidRecipientSettlement(address recipient, uint256 expected, uint256 delivered);
    error StrandedPairedAsset(uint256 beforeBalance, uint256 afterBalance);
    error StrandedCdt(uint256 beforeBalance, uint256 afterBalance);
    error InvalidDecimals(address asset, uint8 decimals);
    error RateCheckpointFailed(address vault, uint256 bucket, uint256 index);

    // sentinel: "no claim opened"
    uint256 internal constant NO_CLAIM = type(uint256).max;

    constructor(address registry_, address cdt_, address servedAsset_, address transmuter_) {
        if (registry_ == address(0) || cdt_ == address(0) || servedAsset_ == address(0) || transmuter_ == address(0)) {
            revert ZeroAddress();
        }
        registry = ICuratorRegistry(registry_);
        CuratorRateIndex rateIndex_ = CuratorRateIndex(ICuratorRegistry(registry_).rateIndex());
        if (address(rateIndex_).code.length == 0 || rateIndex_.registry() != registry_) {
            revert InvalidRateIndex(address(rateIndex_));
        }
        // Fail at deployment if a legacy satellite lacks the scalar cursor API.
        (bool found, address vault, uint256 liveExposure) = rateIndex_.bandMemberAtOrNone(0, type(uint256).max);
        if (found || vault != address(0) || liveExposure != 0) revert InvalidRateIndex(address(rateIndex_));
        _rateIndex = rateIndex_;
        cdt = IERC20(cdt_);
        servedAsset = servedAsset_;
        uint8 cdtDecimals = IERC20Metadata(cdt_).decimals();
        if (cdtDecimals != 18) revert InvalidDecimals(cdt_, cdtDecimals);
        uint8 pairedDecimals = IERC20Metadata(servedAsset_).decimals();
        if (pairedDecimals > 77) revert InvalidDecimals(servedAsset_, pairedDecimals);
        servedAssetDecimals = pairedDecimals;
        pairedScale = DecimalNormalizer.scale(pairedDecimals);
        transmuter = transmuter_;
    }

    // =================================================================
    // Redeem
    // =================================================================

    /// @inheritdoc IRedemptionEngine
    /// @dev    G12: the walk ranks on the registry's CURRENT bucket placement.
    ///         `CuratorRegistry.pokeRank` (permissionless) refreshes
    ///         a vault's placement. Per HP-38c this is left to keeper/rival
    ///         cranking rather than force-poked in-walk (poking mid-walk would
    ///         mutate bucket membership under iteration); a redeemer wanting the
    ///         freshest ranks pokes the relevant vaults first.
    function routeRedemption(address recipient, uint256 cdtAmount, uint256 minServedOut, uint256 maxVaults)
        external
        override
        nonReentrant
        returns (uint256 pairedOutNative, uint256 canonicalServed, uint256 unusedCdt)
    {
        if (msg.sender != transmuter) revert NotTransmuter();
        if (recipient == address(0)) revert ZeroAddress();
        if (cdtAmount == 0) revert ZeroAmount();
        IERC20 paired = IERC20(servedAsset);
        uint256 pairedHeldBefore = paired.balanceOf(address(this));
        uint256 cdtHeldBefore = cdt.balanceOf(address(this));
        cdt.safeTransferFrom(msg.sender, address(this), cdtAmount);

        (pairedOutNative, canonicalServed, unusedCdt) = _walk(cdtAmount, maxVaults);

        if (pairedOutNative < minServedOut) revert SlippageExceeded(pairedOutNative, minServedOut);

        if (pairedOutNative != 0) {
            uint256 recipientBefore = paired.balanceOf(recipient);
            paired.safeTransfer(recipient, pairedOutNative);
            uint256 recipientAfter = paired.balanceOf(recipient);
            uint256 delivered = recipientAfter > recipientBefore ? recipientAfter - recipientBefore : 0;
            if (delivered != pairedOutNative) {
                revert InvalidRecipientSettlement(recipient, pairedOutNative, delivered);
            }
        }
        uint256 pairedHeldAfter = paired.balanceOf(address(this));
        if (pairedHeldAfter < pairedHeldBefore) revert StrandedPairedAsset(pairedHeldBefore, pairedHeldAfter);

        if (unusedCdt > 0) {
            cdt.safeTransfer(transmuter, unusedCdt);
            emit RedemptionRefunded(transmuter, unusedCdt);
        }
        uint256 cdtHeldAfter = cdt.balanceOf(address(this));
        if (cdtHeldAfter < cdtHeldBefore) revert StrandedCdt(cdtHeldBefore, cdtHeldAfter);
        emit Redeemed(recipient, cdtAmount, pairedOutNative, canonicalServed, unusedCdt);
    }

    /// @notice Retired wallet-CDT redemption selector retained only so stale
    ///         integrations fail explicitly. The only live route is
    ///         `routeRedemption`, called by the immutable Transmuter.
    function redeem(uint256, uint256, uint256) external view returns (uint256, uint256) {
        if (msg.sender != transmuter) revert NotTransmuter();
        revert DeprecatedWalletRedemption();
    }

    // =================================================================
    // Internal — the ascending bucket walk
    // =================================================================

    /// @dev Walk buckets ascending (lowest realized-rate first, HP-38c),
    ///      distributing canonical `remaining` CDT pro-rata by canonical AUM.
    ///      Paired requests and service are native token units; the second
    ///      return is the exact canonical value consumed and the third is CDT
    ///      returned to the Transmuter.
    function _walk(uint256 remaining, uint256 maxVaults)
        internal
        returns (uint256 servedNative, uint256 canonicalServed, uint256 leftover)
    {
        uint256 cap = maxVaults < MAX_WALK ? maxVaults : MAX_WALK;
        if (cap == 0 || remaining == 0) return (0, 0, remaining);

        uint256 inspected;
        uint256 reindexed;
        // One in-walk retry may reuse the successful checkpoint that just
        // moved this vault to another band. This never survives a service or
        // a different candidate, and is never stored across calls.
        address retryCheckpointVault;
        uint256 bucket = registry.nextRedemptionBucket(cursorBucket);
        uint256 none = registry.noBucketSentinel();
        if (bucket == none) {
            cursorBucket = 0;
            cursorIndex = 0;
            return (0, 0, remaining);
        }
        if (bucket != cursorBucket) {
            cursorBucket = bucket;
            cursorIndex = 0;
        }

        uint256 bucketNeed = remaining;
        uint256 totalAum = registry.redemptionBucketAum(bucket);
        while (inspected < cap && remaining > 0 && bucket != none) {
            uint256 entryIndex = cursorIndex;
            (bool found, address vault, uint256 aum) = _rateIndex.bandMemberAtOrNone(bucket, entryIndex);
            if (!found) {
                bucket = registry.nextRedemptionBucket(bucket + 1);
                cursorBucket = bucket == none ? 0 : bucket;
                cursorIndex = 0;
                if (bucket != none) {
                    bucketNeed = remaining;
                    totalAum = registry.redemptionBucketAum(bucket);
                }
                continue;
            }

            bool reuseCheckpoint = vault == retryCheckpointVault && retryCheckpointVault != address(0);
            retryCheckpointVault = address(0);
            ++inspected; // every returned entry consumes walk budget
            if (reuseCheckpoint ? !_hasServiceGas() : !_hasCheckpointAndServiceGas()) {
                emit WalkDeferredForGas(bucket, entryIndex, gasleft());
                leftover = remaining;
                return (servedNative, canonicalServed, leftover);
            }

            // Apply phi/bootstrap/stale expiry and current maturity without
            // scanning receipt lots. This trusted Registry checkpoint must
            // succeed: skipping on failure would let a stale rung escape service.
            if (!reuseCheckpoint) {
                (bool checkpointed,) = address(registry).call{gas: RATE_CHECKPOINT_GAS}(
                    abi.encodeCall(ICuratorRateCheckpoint.checkpointVaultRate, (vault, 1))
                );
                if (!checkpointed) revert RateCheckpointFailed(vault, bucket, entryIndex);
            }
            // Reindexing uses swap-pop. Retry this exact slot when the candidate
            // moved so the replacement member cannot be skipped.
            bool stillIndexed = registry.inRedemptionSet(vault);
            if (!stillIndexed || registry.redemptionBucketIndexOf(vault) != bucket) {
                if (reindexed == cap) {
                    leftover = remaining;
                    return (servedNative, canonicalServed, leftover);
                }
                ++reindexed;
                --inspected;
                if (stillIndexed && !reuseCheckpoint) retryCheckpointVault = vault;
                cursorIndex = entryIndex;
                bucket = registry.nextRedemptionBucket(0);
                cursorBucket = bucket == none ? 0 : bucket;
                cursorIndex = 0;
                if (bucket != none) {
                    bucketNeed = remaining;
                    totalAum = registry.redemptionBucketAum(bucket);
                }
                continue;
            }
            if (!_hasServiceGas()) {
                emit WalkDeferredForGas(bucket, entryIndex, gasleft());
                leftover = remaining;
                return (servedNative, canonicalServed, leftover);
            }
            uint256 take;
            if (aum != 0 && totalAum != 0) {
                take = Math.mulDiv(bucketNeed, aum, totalAum);
                if (take > aum) take = aum;
                if (take > remaining) take = remaining;
            }

            uint256 requestedNative = DecimalNormalizer.fromCanonical(take, servedAssetDecimals, Math.Rounding.Floor);
            uint256 allocatedCdt =
                DecimalNormalizer.toCanonical(requestedNative, servedAssetDecimals, Math.Rounding.Floor);
            if (allocatedCdt != 0) {
                cdt.forceApprove(vault, allocatedCdt);
                uint256 heldBefore = cdt.balanceOf(address(this));
                uint256 pairedBefore = IERC20(servedAsset).balanceOf(address(this));
                (bool ok, bytes memory result) = vault.call{gas: SERVICE_GAS}(
                    abi.encodeCall(ICuratorVault.serveRedemption, (requestedNative, allocatedCdt, address(this)))
                );
                cdt.forceApprove(vault, 0);

                uint256 heldAfter = cdt.balanceOf(address(this));
                uint256 pulled = heldBefore > heldAfter ? heldBefore - heldAfter : 0;
                uint256 pairedAfter = IERC20(servedAsset).balanceOf(address(this));
                uint256 delivered = pairedAfter > pairedBefore ? pairedAfter - pairedBefore : 0;
                uint256 got;
                if (ok && result.length == 32) {
                    got = abi.decode(result, (uint256)); // native paired units
                    if (got > requestedNative) revert InvalidVaultSettlement(vault, got, 0);
                    if (!DecimalNormalizer.isCanonicalRepresentable(got, servedAssetDecimals)) {
                        revert InvalidVaultSettlement(vault, got, pulled);
                    }
                    uint256 settledCdt = DecimalNormalizer.toCanonical(got, servedAssetDecimals, Math.Rounding.Floor);
                    if (pulled != settledCdt) revert InvalidVaultSettlement(vault, settledCdt, pulled);
                    if (delivered < got) {
                        revert InvalidPairedSettlement(vault, got, delivered);
                    }
                    servedNative += got;
                    canonicalServed += settledCdt;
                    remaining -= settledCdt;
                    emit VaultServed(vault, bucket, requestedNative, got, settledCdt);
                    if (got > 0) {
                        ITransmuterRedemptionClose(transmuter).recordVaultRedemption(vault, settledCdt);
                    }
                }
                // Phi is a consequence of failing to honor a positive
                // assignment at the vault's current ladder spot. Full service
                // is never an incident. The Registry remains responsible for
                // deciding whether the under-served vault was below avoidance
                // and for idempotently charging/latching the incident.
                if (got < requestedNative) {
                    lastShortfallAt = uint64(block.timestamp);
                    registry.recordPhiBreach(vault);
                }
                // Under-service is aggregate-only at this layer. The unserved
                // CDT remains in the engine and is returned to the Transmuter;
                // exact child-venue failures are isolated inside CuratorVault.
                // The outer vault stays ranked and no Registry exclusion or
                // slash is created from a partial/reverting service call.
            }

            // The Registry can still be changed by an independent crank during
            // a callback, so retain swap-pop-safe cursor advancement.
            if (registry.inRedemptionSet(vault) && registry.redemptionBucketIndexOf(vault) == bucket) {
                cursorIndex = entryIndex + 1;
            }
        }
        leftover = remaining;
    }

    function _hasServiceGas() internal view returns (bool) {
        uint256 eip150Headroom = SERVICE_GAS / 63 + 1;
        return gasleft() >= SERVICE_GAS + eip150Headroom + POST_SERVICE_GAS + CALL_OVERHEAD_GAS;
    }

    function _hasCheckpointAndServiceGas() internal view returns (bool) {
        uint256 checkpointHeadroom = RATE_CHECKPOINT_GAS / 63 + 1;
        return
            gasleft() >= RATE_CHECKPOINT_GAS + checkpointHeadroom + SERVICE_GAS + POST_SERVICE_GAS + CALL_OVERHEAD_GAS;
    }

    // =================================================================
    // Views
    // =================================================================

    /// @dev Read-only compatibility surface for integrations deployed against
    ///      the former deferred-claim ABI. New claims can no longer be created.
    function claims(uint256) external pure returns (address lender, uint256 cdtRemaining, bool active) {}

    function claimsLength() external pure returns (uint256) {
        return 0;
    }

    function nextSeniorClaim() external pure returns (uint256) {
        return 0;
    }

    function claimedCdt() external pure returns (uint256) {
        return 0;
    }

    /// @notice Sentinel returned by `redeem` when no claim was opened.
    function noClaimSentinel() external pure returns (uint256) {
        return NO_CLAIM;
    }
}
