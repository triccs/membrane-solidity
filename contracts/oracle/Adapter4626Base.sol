// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IOracleSource} from "../interfaces/IOracleSource.sol";
import {IOracleView} from "../interfaces/IOracleView.sol";
import {MembraneMath} from "../lib/Math.sol";

/// @title  Adapter4626Base
/// @notice Abstract price-source adapter for share-wrapped ("unwrap") assets
///         whose USD price is `share-rate × underlying-USD-price`. It is the
///         critical-path primitive for listing yield-bearing collateral
///         (sUSDS / syrupUSDC / scrvUSD) that has NO deep UniV3 pool of its own:
///         the underlying leg (USDS / USDC / crvUSD) is priced through the
///         EXISTING Oracle UV3/median path, and only the share exchange-rate is
///         read from the venue.
///
/// @dev    SAFETY MODEL (mirrors `Oracle`'s median-anchor pattern):
///
///         1. GROWTH CLAMP. The share rate may rise no faster than
///            `lastAcceptedRate × (1 + maxYieldPerSecondWad × elapsed)`. A donation
///            / inflation spike that jumps the rate in one block is CLAMPED to
///            the ceiling (never reverts) — a real yield stream stays under it
///            and passes untouched. DOWNWARD moves are accepted instantly (a
///            share rate can legitimately fall on a loss; under-pricing
///            collateral is the safe direction).
///
///         2. REALIZABILITY PROBE. On every read `previewRedeem(1 share unit)`
///            must be callable and consistent with `convertToAssets(1 share
///            unit)` within `redeemDivergenceToleranceWad`. A venue whose
///            *quoted* rate diverges
///            from what a redeemer would actually receive is marked UNSAFE
///            (`readPrice` returns `ok=false`) — the same "skip, never a zero
///            price" contract `IOracleSource` already defines, and the same
///            signal `Oracle.isPriceSafe` surfaces to consumers.
///
///         3. VIEW / HEARTBEAT SPLIT. `readPrice` is `view` (consumers
///            staticcall `Oracle.getPrice`), so it CANNOT persist the accepted
///            rate or emit. It clamps LIVE against the stored anchor. The
///            non-view `poke()` heartbeat advances the anchor to the realized
///            (clamped) rate and emits the clamp / realizability events — this
///            is exactly how `Oracle.commitMedianPrice` evolves `lastGoodMedian`
///            behind the view `getPrice`. Between pokes the ceiling widens at
///            `maxYieldPerSecondWad`, so growth is bounded by the max yield rate
///            regardless of poke cadence; poking tightens it to reality.
///
///         The venue-specific rate read and realizability probe are the only
///         abstract hooks; every clamp / anchor / underlying-price / assembly
///         step lives here so future template families (e.g. PT linear-discount)
///         reuse it by implementing just those two methods.
abstract contract Adapter4626Base is IOracleSource {
    using MembraneMath for uint256;

    uint256 internal constant ONE = 1e18;

    /// @notice Canonical collateral Oracle (underlying-leg price source).
    IOracleView public immutable oracle;

    /// @notice Asset id of the UNDERLYING denomination, as Oracle keys it
    ///         (`bytes32(uint256(uint160(underlyingToken)))`). Priced via the
    ///         existing UV3/median path — the adapter performs NO spot read.
    bytes32 public immutable underlyingDenom;

    /// @notice The fastest the vault's SHARE PRICE is allowed to grow in our
    ///         accepted pricing, per second, WAD-scaled (1e18-fixed). Genuine
    ///         yield accrues slower than this ceiling and passes through
    ///         untouched; any faster jump (donation attack, manipulated
    ///         totalAssets) is clamped to the ceiling and flagged, so
    ///         manufactured spikes never raise borrowing power. Immutable — set
    ///         once at deploy. The upward clamp slope.
    uint256 public immutable maxYieldPerSecondWad;

    /// @notice The maximum allowed gap between the vault's CLAIMED rate
    ///         (convertToAssets) and its REALIZABLE rate (previewRedeem) before
    ///         the price is marked unsafe — the on-chain form of the "liquid, no
    ///         -lock" listing rule; a vault that can't actually redeem near its
    ///         claimed rate stops being priceable. 1e18-fixed (e.g. `1e16` = 1%).
    ///         Max allowed `|previewRedeem − convertToAssets| / convertToAssets`.
    uint256 public immutable redeemDivergenceToleranceWad;

    /// @notice Last ACCEPTED (post-clamp) share rate — underlying-per-share in
    ///         1e18 — and the timestamp it was accepted at. The clamp anchor.
    ///         Initialised explicitly in the derived constructor via
    ///         `_initAnchor()` (no first-observation clamp bypass).
    uint256 public lastAcceptedRate;
    uint64 public lastAcceptedAt;

    error InitRateUnavailable();
    error ZeroConfig();

    /// @notice The upward growth clamp bound the accepted rate this poke.
    event RateClamped(uint256 rawRate, uint256 acceptedRate, uint256 elapsed);
    /// @notice The realizability probe failed — price is unsafe until it clears.
    event RealizabilityFailed(uint256 quotedAssets, uint256 realizableAssets);
    /// @notice `poke()` advanced the anchor to a fresh realized rate.
    event AnchorAdvanced(uint256 acceptedRate, uint64 at);

    constructor(
        address oracle_,
        bytes32 underlyingDenom_,
        uint256 maxYieldPerSecondWad_,
        uint256 redeemDivergenceToleranceWad_
    ) {
        if (oracle_ == address(0) || underlyingDenom_ == bytes32(0)) revert ZeroConfig();
        oracle = IOracleView(oracle_);
        underlyingDenom = underlyingDenom_;
        maxYieldPerSecondWad = maxYieldPerSecondWad_;
        redeemDivergenceToleranceWad = redeemDivergenceToleranceWad_;
    }

    // -----------------------------------------------------------------
    // Abstract venue hooks (implemented per template family)
    // -----------------------------------------------------------------

    /// @notice Venue share rate: underlying-per-share, normalised to 1e18.
    /// @return rate 1e18 underlying-per-share; `ok=false` on any venue failure.
    function _readRawRateWad() internal view virtual returns (uint256 rate, bool ok);

    /// @notice Realizability probe: does what a redeemer would actually receive
    ///         track the quoted conversion within `redeemDivergenceToleranceWad`?
    /// @return true iff realizable AND the probe call succeeded.
    function _probeRealizable() internal view virtual returns (bool);

    // -----------------------------------------------------------------
    // Anchor init (called from the derived constructor AFTER its immutables)
    // -----------------------------------------------------------------

    /// @dev Explicit first-observation initialisation. MUST be the last line of
    ///      the derived constructor (its immutables — vault, units — must be set
    ///      before the virtual `_readRawRateWad` reads them). Reverts if the
    ///      venue cannot produce a rate at deploy — an adapter is never born
    ///      with a zero/unclamped anchor.
    function _initAnchor() internal {
        (uint256 r, bool ok) = _readRawRateWad();
        if (!ok || r == 0) revert InitRateUnavailable();
        lastAcceptedRate = r;
        lastAcceptedAt = uint64(block.timestamp);
    }

    // -----------------------------------------------------------------
    // Clamp
    // -----------------------------------------------------------------

    /// @notice Upward growth ceiling given the anchor and elapsed time.
    ///         `ceiling = anchor + anchor·maxYieldPerSecondWad·elapsed`.
    function _ceiling(uint256 anchor, uint256 elapsed) internal view returns (uint256) {
        // anchor·maxYieldPerSecondWad/1e18 is the per-second absolute growth; ×elapsed.
        return anchor + MembraneMath.mulRatio(anchor, maxYieldPerSecondWad, ONE) * elapsed;
    }

    /// @notice Clamp `raw` up to the ceiling. Downward moves pass untouched
    ///         (raw < anchor ≤ ceiling ⇒ returned as-is).
    function _clamp(uint256 raw) internal view returns (uint256 accepted, bool clamped) {
        uint256 elapsed = block.timestamp - uint256(lastAcceptedAt);
        uint256 ceil = _ceiling(lastAcceptedRate, elapsed);
        if (raw > ceil) return (ceil, true);
        return (raw, false);
    }

    // -----------------------------------------------------------------
    // IOracleSource — view read (consumer path)
    // -----------------------------------------------------------------

    /// @notice Current accepted share rate (post-clamp), 1e18. Observability.
    function acceptedRateView() external view returns (uint256 rate, bool clamped, bool realizable) {
        (uint256 raw, bool ok) = _readRawRateWad();
        realizable = ok && _probeRealizable();
        if (!ok) return (0, false, false);
        (rate, clamped) = _clamp(raw);
    }

    /// @inheritdoc IOracleSource
    /// @dev `asset` is ignored: an adapter is bound to a single wrapped asset at
    ///      deploy. Returns `ok=false` (never a zero price) whenever the venue
    ///      rate is unavailable, the realizability probe fails, or the UNDERLYING
    ///      leg is unsafe/absent per `Oracle.isPriceSafe` — mirroring the exact
    ///      unsafe-signalling the collateral oracle already uses.
    function readPrice(bytes32 /* asset */) external view returns (uint256 price, bool ok) {
        (uint256 raw, bool rateOk) = _readRawRateWad();
        if (!rateOk) return (0, false);
        if (!_probeRealizable()) return (0, false);

        // Underlying leg — routed through the existing Oracle path, gated by its
        // own safety view. No spot read here.
        if (!oracle.isPriceSafe(underlyingDenom)) return (0, false);
        uint256 uPrice;
        try oracle.getPrice(underlyingDenom) returns (uint256 up, uint256) {
            if (up == 0) return (0, false);
            uPrice = up;
        } catch {
            return (0, false);
        }

        (uint256 rate,) = _clamp(raw);
        price = MembraneMath.mulRatio(rate, uPrice, ONE);
        ok = price != 0;
    }

    // -----------------------------------------------------------------
    // Heartbeat — advances the anchor + emits (non-view)
    // -----------------------------------------------------------------

    /// @notice Permissionless heartbeat. Re-anchors `lastAcceptedRate` to the
    ///         current realized (clamped) rate and emits the clamp /
    ///         realizability events the view path cannot. Does NOT advance the
    ///         anchor while the realizability probe is failing (a bad rate must
    ///         not become the new baseline).
    function poke() external {
        (uint256 raw, bool rateOk) = _readRawRateWad();
        if (!rateOk) {
            emit RealizabilityFailed(0, 0);
            return;
        }
        if (!_probeRealizable()) {
            emit RealizabilityFailed(raw, 0);
            return;
        }
        (uint256 accepted, bool clamped) = _clamp(raw);
        uint256 elapsed = block.timestamp - uint256(lastAcceptedAt);
        if (clamped) emit RateClamped(raw, accepted, elapsed);
        lastAcceptedRate = accepted;
        lastAcceptedAt = uint64(block.timestamp);
        emit AnchorAdvanced(accepted, uint64(block.timestamp));
    }

    // -----------------------------------------------------------------
    // IOracleSource metadata
    // -----------------------------------------------------------------

    /// @inheritdoc IOracleSource
    /// @dev 3 = ERC-4626 share-unwrap (0=UniV3, 1=Chainlink, 2=Curve).
    function sourceKind() external pure virtual returns (uint8) {
        return 3;
    }

    /// @inheritdoc IOracleSource
    /// @dev A wrapped-asset adapter is authoritative for its asset (its
    ///      underlying leg is itself an LP-primary source).
    function canBePrimary() external pure virtual returns (bool) {
        return true;
    }
}
