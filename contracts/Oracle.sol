// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {IUniswapV3Pool} from "./interfaces/IUniswapV3.sol";
import {V3PoolSelector} from "./lib/V3PoolSelector.sol";
import {DecimalNormalizer} from "./lib/DecimalNormalizer.sol";
import {IOracleSource} from "./interfaces/IOracleSource.sol";
import {IOracleTemplateFactory} from "./interfaces/IOracleTemplateFactory.sol";

/// @title  Oracle
/// @notice Two-tier price oracle for the Membrane Solidity port. Mirrors
///         `specs/quint/shared/oracle.qnt:22-345` but DROPS the Chainlink
///         tier per the port-design directive — the protocol routes prices
///         through Uniswap V3 TWAP plus an operator-supplied last-good
///         fallback, with a per-asset circuit breaker.
/// @dev    Resolution hierarchy:
///           1. Uniswap V3 TWAP `observe([twapSecs, 0])` (primary)
///                — always "fresh" by construction: the TWAP is computed
///                  on the same call. There is no stale-TWAP scenario;
///                  `observe()` either returns a window-averaged price as
///                  of now, or reverts.
///           2. Operator-supplied last-good fallback     (secondary)
///                — bounded by `fallbackStalenessS`. Capped at
///                  `MembraneConstants.MAX_ORACLE_STALENESS_S` (1h).
///         The picker `_resolvePrice` is `pure` and accepts price tuples
///         only — it performs zero storage reads.
///
///         `whenPriceSafe` modifier: gates every consumer read on
///         (a) at least one tier valid (UV3 unavailable AND fallback
///         expired ⇒ revert `PriceStale`) AND
///         (b) when UV3 and the fallback are BOTH usable, their deviation
///         `<= maxDeviationPct`. Trip-state on the asset reverts.
///
///         Three distinct errors guard the deviation paths:
///           - `FallbackPriceJumpTooLarge`     — `setFallbackPrice` move > maxDeviation
///           - `DeviationBelowTripThreshold`   — `tripCircuitBreaker` observed too close to fallback
///           - `OracleSourcesDisagree`         — `whenPriceSafe` Uniswap vs fallback drift
contract Oracle is MembraneAccessControl, ReentrancyGuard {
    using MembraneMath for uint256;

    // -----------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------

    /// @notice Per-asset oracle source configuration. Owner-set initially;
    ///         mutations gated by the timelocked `_applyConfigChange`
    ///         path. `uniswapPool` is REQUIRED — the operator-fallback tier
    ///         on its own does not constitute a valid source.
    /// @param  uniswapPool         Uniswap V3 pool address for TWAP
    /// @param  twapSecs            TWAP window length in seconds
    /// @param  uniswapInverted     true if pool quote ordering is token1/token0
    /// @param  decimals            asset's native decimals
    /// @param  isUsdPar            mirrors `oracle.qnt:51 is_usd_par` —
    ///                              caps the resolved price at $1
    struct OracleSource {
        IUniswapV3Pool uniswapPool;
        uint32 twapSecs;
        bool uniswapInverted;
        uint8 decimals;
        bool isUsdPar;
    }

    /// @notice (price, timestamp, valid) returned from each tier.
    struct PriceTuple {
        uint256 price;
        uint256 updatedAt;
        bool valid;
    }

    // -----------------------------------------------------------------
    // State
    // -----------------------------------------------------------------

    mapping(bytes32 => OracleSource) public sources;
    mapping(bytes32 => PriceTuple) public fallbackPrices;
    mapping(bytes32 => bool) public circuitBreaker;

    /// @notice Canonical adapter factory. `setAdapterSource` accepts ONLY
    ///         adapters this factory minted (`isAdapter`) — the gate that keeps
    ///         an arbitrary attacker contract out of the price path. Owner-set,
    ///         launch-window only (dies at renounce).
    address public oracleFactory;

    /// @notice Per-asset AUTHORITATIVE adapter price source (share-wrapped 4626
    ///         collateral). When set, `getPrice`/`isPriceSafe` delegate to it and
    ///         DO NOT fall through to routes/legacy (fail-closed — memo R2).
    mapping(bytes32 => address) public adapterSource;

    /// @notice How long an operator-set fallback price stays usable. Past
    ///         this window the resolver skips it. UV3 is NOT subject to
    ///         this — its TWAP is fresh by construction whenever the pool
    ///         observe call succeeds.
    uint256 public fallbackStalenessS;
    uint256 public maxDeviationPct;
    uint256 public cbTripThresholdPct;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error UnknownAsset(bytes32 asset);
    error AssetAlreadyConfigured(bytes32 asset);
    error NoSourceConfigured(bytes32 asset);
    error PriceUnavailable(bytes32 asset);
    error PriceStale(bytes32 asset, uint256 oldestUpdatedAt, uint256 nowTs);
    /// @notice REMEDIATION (Phase O.1.B): every route's TWAP read reverted
    ///         on `getMedianRoutePrice`. The unified `getPrice` catches this
    ///         and falls through to the legacy 2-tier path.
    error NoRouteSurvivors(bytes32 asset);

    /// @notice The operator's `setFallbackPrice(price)` move exceeds
    ///         `maxDeviationPct` from the previously cached fallback —
    ///         hard cap on per-update fallback movement.
    error FallbackPriceJumpTooLarge(bytes32 asset, uint256 deviationPct, uint256 maxDeviationPct);

    /// @notice The observed price passed to `tripCircuitBreaker` is NOT
    ///         deviant enough from the cached fallback to justify tripping
    ///         (i.e., `dev <= cbTripThresholdPct`).
    error DeviationBelowTripThreshold(bytes32 asset, uint256 deviationPct, uint256 trip);

    /// @notice The Uniswap TWAP and the operator fallback disagree by more
    ///         than `maxDeviationPct` while both are fresh — `whenPriceSafe`
    ///         refuses the read.
    error OracleSourcesDisagree(bytes32 asset, uint256 deviationPct, uint256 maxDeviationPct);

    error CircuitBreakerTripped(bytes32 asset);
    /// @notice `setAdapterSource` called before the adapter factory is wired.
    error FactoryNotSet();
    /// @notice `adapter` was not minted by the wired `oracleFactory` — only
    ///         template-minted adapter code may be a price source.
    error NotFactoryAdapter(address adapter);
    error StalenessOutOfRange(uint256 attempted);
    error DeviationOutOfRange(uint256 attempted);
    error TripThresholdBelowDeviation(uint256 trip, uint256 dev);
    error UnknownConfigField(bytes32 fieldId);
    error InvalidTwapWindow();
    error TwapWindowBelowMin(uint32 attempted, uint32 minSecs);
    error TickOutOfRange(int24 tick);

    /// @notice The on-chain UV3 read inside `tripCircuitBreaker` failed —
    ///         no oracle-attested observation is available to bind the trip
    ///         against. Caller cannot fabricate `observedPrice` (OR-5 fix).
    error NoUniswapObservation(bytes32 asset);

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event AssetAdded(bytes32 indexed asset, address uniswapPool);
    event AssetUpdated(bytes32 indexed asset, address uniswapPool);
    event AssetRemoved(bytes32 indexed asset);
    event FallbackPriceSet(bytes32 indexed asset, uint256 price, uint256 updatedAt);
    event CircuitBreakerTrippedEvent(bytes32 indexed asset, uint256 deviationPct);
    event CircuitBreakerReset(bytes32 indexed asset);
    event FallbackStalenessUpdated(uint256 previous, uint256 current);
    event MaxDeviationUpdated(uint256 previous, uint256 current);
    event TripThresholdUpdated(uint256 previous, uint256 current);
    event FallbackForceCleared(bytes32 indexed asset);
    event UniswapReadFailed(bytes32 indexed asset);
    event OracleFactoryUpdated(address previous, address current);
    event AdapterSourceSet(bytes32 indexed asset, address adapter);

    // -----------------------------------------------------------------
    // Tick math constants (Uniswap V3 TickMath)
    // -----------------------------------------------------------------

    int24 private constant MIN_TICK = -887_272;
    int24 private constant MAX_TICK = 887_272;

    /// @notice Minimum TWAP window in seconds. Below this, a UV3 `observe`
    ///         call collapses into a spot read (flash-loan manipulable).
    /// @dev    REMEDIATION (Stream 1 / Phase O): bumped 300 → 3600 (1h).
    ///         Permissionless onboarding rests on the TWAP being a hostile-
    ///         resistance feed; 1h aligns the minimum with
    ///         `MembraneConstants.MAX_ORACLE_STALENESS_S` (also 1h). The
    ///         lower 300s minimum is no longer permitted on any route.
    uint32 public constant MIN_TWAP_SECS = 3600;

    /// @notice H14 — minimum interval between deviation-anchor (`lastGoodMedian`)
    ///         updates via `commitMedianPrice`. Without a floor, the anchor was
    ///         re-anchored to the current median on every (permissionless)
    ///         commit, so an attacker could walk it arbitrarily far via many
    ///         small in-tolerance commits ("boiling-frog" ratchet). Rate-limited
    ///         re-anchoring (once per hour) + a per-step clamp to
    ///         `maxDeviationPct` bounds the anchor to genuine price movement.
    uint32 public constant ANCHOR_UPDATE_INTERVAL = 3600;

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(
        address owner_,
        address governance_,
        uint256 fallbackStalenessS_,
        uint256 maxDeviationPct_,
        uint256 cbTripThresholdPct_
    ) {
        _initAccessControl(owner_, governance_);
        _validateStaleness(fallbackStalenessS_);
        _validateDeviation(maxDeviationPct_);
        if (cbTripThresholdPct_ < maxDeviationPct_) {
            revert TripThresholdBelowDeviation(cbTripThresholdPct_, maxDeviationPct_);
        }
        fallbackStalenessS = fallbackStalenessS_;
        maxDeviationPct = maxDeviationPct_;
        cbTripThresholdPct = cbTripThresholdPct_;
    }

    // -----------------------------------------------------------------
    // Modifier
    // -----------------------------------------------------------------

    modifier whenPriceSafe(bytes32 asset) {
        _enforcePriceSafe(asset);
        _;
    }

    // -----------------------------------------------------------------
    // Owner / governance setters
    // -----------------------------------------------------------------

    function addAsset(bytes32 asset, OracleSource calldata src) external onlyOwner nonReentrant {
        if (_isConfigured(sources[asset])) revert AssetAlreadyConfigured(asset);
        _validateSource(asset, src);
        sources[asset] = src;
        emit AssetAdded(asset, address(src.uniswapPool));
    }

    function editAsset(bytes32 asset, OracleSource calldata src) external onlyOwner nonReentrant {
        if (!_isConfigured(sources[asset])) revert UnknownAsset(asset);
        _validateSource(asset, src);
        sources[asset] = src;
        emit AssetUpdated(asset, address(src.uniswapPool));
    }

    function removeAsset(bytes32 asset) external onlyOwner nonReentrant {
        if (!_isConfigured(sources[asset])) revert UnknownAsset(asset);
        delete sources[asset];
        emit AssetRemoved(asset);
    }

    /// @notice Wire the canonical adapter factory. Owner-only, launch-window
    ///         only (dies at renounce). AAW-A1.
    function setOracleFactory(address factory_) external onlyOwner {
        if (factory_ == address(0)) revert ZeroAddress();
        emit OracleFactoryUpdated(oracleFactory, factory_);
        oracleFactory = factory_;
    }

    /// @notice Wire a factory-minted adapter as the AUTHORITATIVE price source
    ///         for `asset` (memo R2 — fail-closed, no fallthrough). Owner-only,
    ///         launch-window only. Rejects any adapter the factory did not mint.
    ///         AAW-A2.
    function setAdapterSource(bytes32 asset, address adapter) external onlyOwner {
        if (oracleFactory == address(0)) revert FactoryNotSet();
        if (!IOracleTemplateFactory(oracleFactory).isAdapter(adapter)) {
            revert NotFactoryAdapter(adapter);
        }
        adapterSource[asset] = adapter;
        emit AdapterSourceSet(asset, adapter);
    }

    /// @notice Operator-supplied fallback price (Amendment-5 last-good).
    /// @dev    Reverts with `FallbackPriceJumpTooLarge` if the new price
    ///         deviates by more than `maxDeviationPct` from the cached
    ///         fallback. Auto-trips the circuit breaker if the move
    ///         exceeds `cbTripThresholdPct`.
    function setFallbackPrice(bytes32 asset, uint256 price) external onlyGovernance nonReentrant {
        if (price == 0) revert PriceUnavailable(asset);
        PriceTuple memory prev = fallbackPrices[asset];
        uint256 dev = _deviationPct(price, prev.valid ? prev.price : 0);
        if (prev.valid && dev > maxDeviationPct) {
            revert FallbackPriceJumpTooLarge(asset, dev, maxDeviationPct);
        }
        fallbackPrices[asset] = PriceTuple({price: price, updatedAt: block.timestamp, valid: true});
        if (prev.valid && dev > cbTripThresholdPct) {
            circuitBreaker[asset] = true;
            emit CircuitBreakerTrippedEvent(asset, dev);
        }
        emit FallbackPriceSet(asset, price, block.timestamp);
    }

    /// @notice Permissionless trip when an ON-CHAIN-ATTESTED UV3 observation
    ///         deviates from the cached fallback by more than
    ///         `cbTripThresholdPct`. The `_unusedObservedPriceHint` parameter
    ///         is retained for ABI compatibility but is NO LONGER USED — the
    ///         function re-reads the UV3 TWAP inside this call (OR-5 fix).
    /// @dev    Reverts with `DeviationBelowTripThreshold` when the on-chain
    ///         observation is NOT deviant enough to justify tripping.
    ///         Reverts with `NoUniswapObservation` if UV3 itself is unavailable
    ///         (no observation can be attested ⇒ no trip can be justified).
    ///         Reverts with `UnknownAsset` if there is no cached fallback to
    ///         deviate FROM (the trip surface is undefined without a prior
    ///         operator price).
    ///
    ///         AUDIT OR-5 FIX: removed the caller-supplied `observedPrice`
    ///         channel — the contract now re-reads the on-chain primary
    ///         (UV3) inside this function and computes deviation against
    ///         THAT, not against caller-controlled input. Indefinite DoS is
    ///         no longer possible at zero cost.
    ///
    ///         The `_unusedObservedPriceHint` argument is preserved purely
    ///         for ABI compatibility with the prior `(bytes32, uint256)`
    ///         signature; off-chain callers can pass any value (we recommend
    ///         the value they would have observed off-chain, for log
    ///         observability).
    function tripCircuitBreaker(bytes32 asset, uint256 /* _unusedObservedPriceHint */) external nonReentrant {
        // [STEP TCB-1: require cached fallback to deviate against]
        // Without an operator-published fallback, there is no anchor for
        // "deviation"; the trip is undefined.
        PriceTuple memory prev = fallbackPrices[asset];
        if (!prev.valid) revert UnknownAsset(asset);
        // [/STEP TCB-1]

        // [STEP TCB-2: re-read UV3 on-chain]
        // The whole point of OR-5 is to BIND the observation to the actual
        // on-chain primary feed. If UV3 is down, we cannot attest to a
        // deviation; revert NoUniswapObservation rather than trip blindly.
        OracleSource memory src = sources[asset];
        if (!_isConfigured(src)) revert UnknownAsset(asset);
        PriceTuple memory uv3 = _readUniswap(src);
        if (!uv3.valid) revert NoUniswapObservation(asset);
        // [/STEP TCB-2]

        // [STEP TCB-3: deviation gate]
        // The observed UV3 price vs the cached fallback. Same threshold
        // semantics as before (strict `>`): boundary case
        // `dev == cbTripThresholdPct` does NOT trip — conservative.
        uint256 dev = _deviationPct(uv3.price, prev.price);
        if (dev <= cbTripThresholdPct) {
            revert DeviationBelowTripThreshold(asset, dev, cbTripThresholdPct);
        }
        // [/STEP TCB-3]

        // [STEP TCB-4: trip + emit]
        circuitBreaker[asset] = true;
        emit CircuitBreakerTrippedEvent(asset, dev);
        // [/STEP TCB-4]
    }

    /// @notice Reset the per-asset circuit breaker. Governance-only.
    /// @dev    Does NOT clear the cached fallback price; use
    ///         `forceClearFallback` after a confirmed flash-crash to
    ///         re-open the unbounded first-write path.
    function resetCircuitBreaker(bytes32 asset) external onlyGovernance nonReentrant {
        circuitBreaker[asset] = false;
        emit CircuitBreakerReset(asset);
    }

    /// @notice Emergency governance escape: wipe the cached fallback for
    ///         `asset` so the NEXT `setFallbackPrice` is unbounded (treated
    ///         as a first-time set).
    /// @dev    AUDIT OR-6 FIX: after a real ≥10% market move, the deviation
    ///         gate in `setFallbackPrice` would otherwise block a corrected
    ///         price from being published. This admin-only path lets
    ///         governance acknowledge the move and re-anchor the fallback.
    ///         The circuit breaker is independently reset via
    ///         `resetCircuitBreaker` so a governance committee can sequence
    ///         the operations explicitly (clear → publish → reset).
    function forceClearFallback(bytes32 asset) external onlyGovernance nonReentrant {
        delete fallbackPrices[asset];
        emit FallbackForceCleared(asset);
    }

    // -----------------------------------------------------------------
    // Timelocked config
    // -----------------------------------------------------------------

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("oracle.fallback_staleness_s")) {
            uint256 v = abi.decode(newValue, (uint256));
            _validateStaleness(v);
            uint256 prev = fallbackStalenessS;
            fallbackStalenessS = v;
            emit FallbackStalenessUpdated(prev, v);
        } else if (fieldId == bytes32("oracle.max_deviation_pct")) {
            uint256 v = abi.decode(newValue, (uint256));
            _validateDeviation(v);
            if (cbTripThresholdPct < v) {
                revert TripThresholdBelowDeviation(cbTripThresholdPct, v);
            }
            uint256 prev = maxDeviationPct;
            maxDeviationPct = v;
            emit MaxDeviationUpdated(prev, v);
        } else if (fieldId == bytes32("oracle.cb_trip_threshold_pct")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < maxDeviationPct) {
                revert TripThresholdBelowDeviation(v, maxDeviationPct);
            }
            uint256 prev = cbTripThresholdPct;
            cbTripThresholdPct = v;
            emit TripThresholdUpdated(prev, v);
        } else {
            revert UnknownConfigField(fieldId);
        }
    }

    // -----------------------------------------------------------------
    // External views
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (Phase O.1.B): unified price path.
    ///         Resolution order:
    ///           1. Median-of-survivor-routes (`getMedianRoutePrice`).
    ///           2. Iff median is missing OR deviates from
    ///              `lastGoodMedian[asset]` by more than `maxDeviationPct`,
    ///              fall through to the legacy 2-tier path.
    ///           3. If neither produces a usable price, revert
    ///              `PriceUnavailable(asset)`.
    function getPrice(bytes32 asset)
        external
        view
        returns (uint256 price, uint256 timestamp)
    {
        // M1: consult the circuit breaker on EVERY price path. Previously the
        // route/median path (STEP GP-1) returned before any breaker check, so a
        // tripped breaker was silently ineffective for route-mode assets — the
        // exact assets the permissionless-trip infrastructure was built for.
        if (circuitBreaker[asset]) revert CircuitBreakerTripped(asset);

        // [STEP GP-0.5: authoritative adapter source (memo R2).]
        // WHY: a deliberately-wired 4626-unwrap adapter OUTRANKS routes/legacy
        // and is FAIL-CLOSED — an unrealizable venue (`ok==false`) reverts
        // rather than falling through to a manipulable secondary source.
        address adapter = adapterSource[asset];
        if (adapter != address(0)) {
            (uint256 ap, bool aok) = IOracleSource(adapter).readPrice(asset);
            if (!aok) revert PriceUnavailable(asset);
            return (ap, block.timestamp);
        }
        // [/STEP GP-0.5]

        // [STEP GP-1: try the median-of-routes path.]
        // WHY: assets with a Stream-1 route set have their canonical price
        // resolved as the median TWAP across surviving routes — manipulating
        // one route cannot move the median, and the per-route 1h TWAP floor
        // resists flash-loan attacks.
        if (_routeSets[asset].count > 0) {
            (bool ok, uint256 m) = _tryMedian(asset);
            if (ok) {
                // [STEP GP-1a: deviation gate against lastGoodMedian.]
                // WHY (Phase O.1.B): a freshly-recovered median that drifted
                // beyond maxDeviationPct from history is suspicious — fall
                // through to the legacy path rather than return it. The
                // anchor is bootstrapped to 0 (no prior reading) ⇒ first
                // successful read always returns the median.
                uint256 anchor = lastGoodMedian[asset];
                if (anchor == 0 || _deviationPct(m, anchor) <= maxDeviationPct) {
                    return (m, block.timestamp);
                }
                // Anchor exists AND deviation exceeds cap ⇒ fall through.
            }
        }
        // [/STEP GP-1]

        // [STEP GP-2: legacy 2-tier path.]
        // For genesis / owner-configured assets this is the only path. For
        // route-mode assets it is the fallback when the median path
        // collapses or diverges.
        OracleSource memory src = sources[asset];
        if (_isConfigured(src)) {
            _enforcePriceSafe(asset);
            (PriceTuple memory uv3, PriceTuple memory fb) = _readAllTiers(asset);
            uint256 resolved = _resolvePrice(uv3, fb, block.timestamp, fallbackStalenessS);
            if (src.isUsdPar && resolved > MembraneMath.DECIMAL_FRACTIONAL) {
                resolved = MembraneMath.DECIMAL_FRACTIONAL;
            }
            return (resolved, _freshestTimestamp(uv3, fb));
        }
        // [/STEP GP-2]

        // [STEP GP-3: neither path produced a price.
        //              Distinguish "asset never registered" (UnknownAsset)
        //              from "asset known but no usable price right now"
        //              (PriceUnavailable). WHY: external callers switch on
        //              error type — UnknownAsset signals a config bug, while
        //              PriceUnavailable signals a transient oracle failure
        //              that may resolve on its own.]
        if (_routeSets[asset].count == 0 && !_isConfigured(sources[asset])) {
            revert UnknownAsset(asset);
        }
        revert PriceUnavailable(asset);
        // [/STEP GP-3]
    }

    /// @dev `getMedianRoutePrice` wrapper that catches `NoRouteSurvivors`
    ///      (every route's TWAP read failed) so the caller can fall through
    ///      to the legacy 2-tier path. Returns (false, 0) on revert.
    ///      Implemented via an external self-call so the `try/catch` works
    ///      from inside the same contract's view.
    function _tryMedian(bytes32 asset) internal view returns (bool ok, uint256 m) {
        try this.getMedianRoutePrice(asset) returns (uint256 v) {
            // `v == 0` means "no route set" — treat as not-ok so the caller
            // falls through. A non-zero v is a real median.
            if (v == 0) return (false, 0);
            return (true, v);
        } catch {
            return (false, 0);
        }
    }

    function getRawPrices(bytes32 asset)
        external
        view
        returns (PriceTuple memory uniswapPrice, PriceTuple memory fallbackPrice)
    {
        (uniswapPrice, fallbackPrice) = _readAllTiers(asset);
    }

    /// @notice REMEDIATION (Phase O.1.B): mirrors `getPrice`'s unified path
    ///         in a no-revert form. True iff either:
    ///           - the median-of-survivor-routes path is available AND
    ///             within `maxDeviationPct` of `lastGoodMedian` (or there
    ///             is no anchor yet), OR
    ///           - the legacy 2-tier path would not revert
    ///             (`_enforcePriceSafe` doesn't trip).
    function isPriceSafe(bytes32 asset) external view returns (bool) {
        if (circuitBreaker[asset]) return false;

        // [STEP IPS-0.5: authoritative adapter source (memo R2) — no
        //  fallthrough. The adapter's `ok` bool IS the safety signal.]
        address adapter = adapterSource[asset];
        if (adapter != address(0)) {
            (, bool aok) = IOracleSource(adapter).readPrice(asset);
            return aok;
        }
        // [/STEP IPS-0.5]

        // [STEP IPS-1: median-of-routes branch.]
        if (_routeSets[asset].count > 0) {
            (bool ok, uint256 m) = _tryMedian(asset);
            if (ok) {
                uint256 anchor = lastGoodMedian[asset];
                if (anchor == 0 || _deviationPct(m, anchor) <= maxDeviationPct) {
                    return true;
                }
                // Median path is unsafe ⇒ try the legacy fallback below.
            }
        }
        // [/STEP IPS-1]

        // [STEP IPS-2: legacy 2-tier branch.]
        OracleSource memory src = sources[asset];
        if (!_isConfigured(src)) return false;
        (PriceTuple memory uv3, PriceTuple memory fb) = _readAllTiers(asset);
        bool fbUsable = fb.valid && _isFresh(fb.updatedAt, block.timestamp, fallbackStalenessS);
        if (!uv3.valid && !fbUsable) return false;
        if (uv3.valid && fbUsable) {
            uint256 dev = _deviationPct(uv3.price, fb.price);
            if (dev > maxDeviationPct) return false;
        }
        return true;
        // [/STEP IPS-2]
    }

    // -----------------------------------------------------------------
    // 2-tier resolution — `pure`, on-tuple-only
    // -----------------------------------------------------------------

    /// @notice Pure 2-tier price resolver. UV3 is always fresh by
    ///         construction (its `updatedAt` is set in the same call), so
    ///         the only freshness check applies to the fallback against
    ///         `fallbackStaleness`.
    /// @dev    `pure` — performs zero storage reads.
    function _resolvePrice(
        PriceTuple memory uv3,
        PriceTuple memory fb,
        uint256 nowTs,
        uint256 fallbackStaleness
    ) internal pure returns (uint256) {
        if (uv3.valid) {
            return uv3.price;
        }
        if (fb.valid && _isFresh(fb.updatedAt, nowTs, fallbackStaleness)) {
            return fb.price;
        }
        revert PriceUnavailable(bytes32(0));
    }

    // -----------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------

    function _enforcePriceSafe(bytes32 asset) internal view {
        if (circuitBreaker[asset]) revert CircuitBreakerTripped(asset);
        OracleSource memory src = sources[asset];
        if (!_isConfigured(src)) revert UnknownAsset(asset);

        (PriceTuple memory uv3, PriceTuple memory fb) = _readAllTiers(asset);
        uint256 nowTs = block.timestamp;
        bool fbUsable = fb.valid && _isFresh(fb.updatedAt, nowTs, fallbackStalenessS);

        if (!uv3.valid && !fbUsable) {
            // UV3 down AND fallback expired ⇒ no usable price.
            revert PriceStale(asset, fb.valid ? fb.updatedAt : 0, nowTs);
        }
        if (uv3.valid && fbUsable) {
            uint256 dev = _deviationPct(uv3.price, fb.price);
            if (dev > maxDeviationPct) {
                revert OracleSourcesDisagree(asset, dev, maxDeviationPct);
            }
        }
    }

    function _readAllTiers(bytes32 asset)
        internal
        view
        returns (PriceTuple memory uv3, PriceTuple memory fb)
    {
        OracleSource memory src = sources[asset];
        uv3 = _readUniswap(src);
        fb = fallbackPrices[asset];
    }

    function _readUniswap(OracleSource memory src) internal view returns (PriceTuple memory out) {
        // [STEP RU-1: source-presence guard]
        // If the pool isn't wired or the window is zero (defense-in-depth;
        // `_validateSource` already rejects this at config time), short out
        // with `valid=false`.
        if (address(src.uniswapPool) == address(0) || src.twapSecs == 0) {
            return out;
        }
        // [/STEP RU-1]

        // [STEP RU-2: observe(twapSecs, 0)]
        // Canonical UV3 TWAP query: `[twapSecs_ago, now_ago]`. The
        // try/catch swallows OLD-window reverts and other pool failures so
        // the caller can fall through to the operator fallback tier.
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = src.twapSecs;
        secondsAgos[1] = 0;
        try src.uniswapPool.observe(secondsAgos) returns (
            int56[] memory tickCumulatives, uint160[] memory
        ) {
            // [STEP RU-3: tick-cumulative delta → mean tick]
            if (tickCumulatives.length < 2) return out;
            int56 delta = tickCumulatives[1] - tickCumulatives[0];
            int24 meanTick = int24(delta / int56(int32(src.twapSecs)));
            // Round toward negative infinity per OracleLibrary.consult —
            // matches the convention Uniswap uses for negative cumulative
            // deltas (truncated integer division biases toward zero, which
            // would be a positive offset for negative numbers).
            if (delta < 0 && (delta % int56(int32(src.twapSecs)) != 0)) {
                meanTick--;
            }
            // [/STEP RU-3]

            // [STEP RU-4: tick → price (18-decimal output)]
            uint256 px = _tickToPrice(meanTick, src.decimals, src.uniswapInverted);
            if (px == 0) return out;
            out.price = px;
            out.updatedAt = block.timestamp;
            out.valid = true;
            // [/STEP RU-4]
        } catch {
            // [STEP RU-5: log observability + swallow]
            // OR-14 partial mitigation: emit on swallow so off-chain
            // monitoring sees the UV3-down signal. This is a view function,
            // so `emit` is forbidden — instead, surfacing via a try/catch
            // wrapper in the calling site is the only path. For now we
            // accept the silent-swallow tradeoff; the public
            // `getRawPrices` view exposes `valid=false` directly.
            //
            // Note: `event UniswapReadFailed(bytes32 asset)` is declared
            // above but not emitted here (compiler would reject `emit` in
            // a view context). Callers that need the alert should rely on
            // the `getRawPrices` `valid` flag.
        }
        // [/STEP RU-5]
    }

    function _tickToPrice(int24 tick, uint8 assetDecimals, bool inverted) internal pure returns (uint256) {
        if (tick < MIN_TICK || tick > MAX_TICK) revert TickOutOfRange(tick);
        uint160 sqrtRatioX96 = _getSqrtRatioAtTick(tick);
        uint256 priceX192 = uint256(sqrtRatioX96) * uint256(sqrtRatioX96);
        uint256 scale = MembraneMath.DECIMAL_FRACTIONAL;
        if (assetDecimals < 18) {
            scale = scale * (10 ** (18 - uint256(assetDecimals)));
        } else if (assetDecimals > 18) {
            scale = scale / (10 ** (uint256(assetDecimals) - 18));
        }
        uint256 raw = MembraneMath.mulRatio(priceX192, scale, 1 << 192);
        if (inverted && raw > 0) {
            raw = MembraneMath.mulRatio(MembraneMath.DECIMAL_FRACTIONAL, MembraneMath.DECIMAL_FRACTIONAL, raw);
        }
        return raw;
    }

    /// @dev Verbatim port of Uniswap V3's `TickMath.getSqrtRatioAtTick`.
    function _getSqrtRatioAtTick(int24 tick) internal pure returns (uint160 sqrtRatioX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            uint256 ratio = absTick & 0x1 != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
            if (absTick & 0x2 != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
            if (absTick & 0x4 != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if (absTick & 0x8 != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if (absTick & 0x10 != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if (absTick & 0x20 != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if (absTick & 0x40 != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if (absTick & 0x80 != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if (absTick & 0x100 != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if (absTick & 0x200 != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if (absTick & 0x400 != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if (absTick & 0x800 != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if (absTick & 0x1000 != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if (absTick & 0x2000 != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if (absTick & 0x4000 != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if (absTick & 0x8000 != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if (absTick & 0x10000 != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if (absTick & 0x20000 != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if (absTick & 0x40000 != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if (absTick & 0x80000 != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;
            if (tick > 0) ratio = type(uint256).max / ratio;
            sqrtRatioX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
        }
    }

    /// @dev Fallback-only freshness check. UV3 has no staleness check; if
    ///      `_readUniswap` returned `valid = true` it set `updatedAt` to
    ///      `block.timestamp` in the same call.
    function _isFresh(uint256 updatedAt, uint256 nowTs, uint256 staleness) internal pure returns (bool) {
        if (updatedAt == 0) return false;
        if (nowTs < updatedAt) return false;
        return (nowTs - updatedAt) <= staleness;
    }

    /// @dev Returns the freshest timestamp across whichever tiers are valid.
    ///      Used by `getPrice` for the returned timestamp parameter.
    function _freshestTimestamp(PriceTuple memory uv3, PriceTuple memory fb)
        internal
        pure
        returns (uint256 ts)
    {
        if (uv3.valid && uv3.updatedAt > ts) ts = uv3.updatedAt;
        if (fb.valid && fb.updatedAt > ts) ts = fb.updatedAt;
    }

    function _deviationPct(uint256 a, uint256 b) internal pure returns (uint256) {
        if (a == 0 || b == 0) return 0;
        (uint256 hi, uint256 lo) = a >= b ? (a, b) : (b, a);
        unchecked {
            return MembraneMath.mulRatio(hi - lo, MembraneMath.DECIMAL_FRACTIONAL, lo);
        }
    }

    function _isConfigured(OracleSource memory src) internal pure returns (bool) {
        return address(src.uniswapPool) != address(0);
    }

    function _validateSource(bytes32 asset, OracleSource calldata src) internal pure {
        // [STEP VS-1: pool must be set]
        if (address(src.uniswapPool) == address(0)) {
            revert NoSourceConfigured(asset);
        }
        // [/STEP VS-1]

        // [STEP VS-2: window must be ≥ MIN_TWAP_SECS]
        // OR-7 fix: a 1-second TWAP is functionally a spot read and is
        // flash-loan-manipulable. Industry minimum is 300 s.
        if (src.twapSecs == 0) {
            revert InvalidTwapWindow();
        }
        if (src.twapSecs < MIN_TWAP_SECS) {
            revert TwapWindowBelowMin(src.twapSecs, MIN_TWAP_SECS);
        }
        // [/STEP VS-2]
    }

    function _validateStaleness(uint256 v) internal pure {
        if (v == 0 || v > MembraneConstants.MAX_ORACLE_STALENESS_S) {
            revert StalenessOutOfRange(v);
        }
    }

    function _validateDeviation(uint256 v) internal pure {
        if (v > MembraneConstants.MAX_PRICE_DEVIATION_PCT) {
            revert DeviationOutOfRange(v);
        }
    }

    // =================================================================
    // REMEDIATION (Stream 1 / Phase O) — V3-route oracle path
    // =================================================================
    //
    // WHY: assets onboarded autonomously via `LtvDisco._bootstrapAsset`
    //      do not have a single owner-configured pool. Instead, Disco
    //      depositors vote on candidate routes (1- or 2-hop V3 paths);
    //      LtvDisco recomputes the top-5 active set on every vote and
    //      pushes it to this contract via `setRouteOracle`. Reads then
    //      report the median TWAP across those routes — manipulating
    //      one route does not move the median.
    //
    // Mirrors quint/solidity_lift/onboarding_oracle_voting.qnt action
    // `RecomputeActive` (push from LtvDisco) and the `median_price`
    // pure helper (read here).
    // =================================================================

    /// @notice Per-asset route set pushed by LtvDisco. `count == 0` means
    ///         the asset uses the legacy single-pool path (genesis or
    ///         owner-configured).
    struct RouteSet {
        V3PoolSelector.Route[5] routes;
        uint8 count;
        uint32 twapSecs; // TWAP window applied to every route in the set
        bool exists;
    }

    mapping(bytes32 => RouteSet) internal _routeSets;

    /// @notice LtvDisco address — the only caller permitted to push route
    ///         oracle updates. Defaults to `address(0)` (feature disabled
    ///         until Stream 1 wires Disco). All non-Disco callers see the
    ///         pre-Stream-1 single-pool oracle behavior.
    address public ltvDiscoContract;

    /// @notice REMEDIATION (Phase O.1.B): last successful median-route read
    ///         for `asset`. Acts as the deviation anchor in `getPrice` so
    ///         a freshly-manipulated median (≤ 50% of routes survived) that
    ///         deviates excessively from history falls through to the
    ///         legacy 2-tier path instead of poisoning consumers.
    /// @dev    Updated by the permissionless `commitMedianPrice(asset)`
    ///         entry. `getPrice` is intentionally view-only (CDP and other
    ///         consumers staticcall it from view contexts), so a separate
    ///         non-view updater is required to evolve the anchor over time.
    mapping(bytes32 => uint256) public lastGoodMedian;
    mapping(bytes32 => uint64) public lastGoodMedianAt;

    error NotLtvDisco();
    error RouteSetTooLarge(uint8 count);
    error RouteTwapBelowMin(uint32 attempted, uint32 minSecs);

    event LtvDiscoContractUpdated(address previous, address current);
    event RouteOracleUpdated(bytes32 indexed asset, uint8 routeCount, uint32 twapSecs);
    /// @notice Emitted when `commitMedianPrice` advances the anchor.
    event LastGoodMedianUpdated(bytes32 indexed asset, uint256 price, uint64 at);

    // -----------------------------------------------------------------
    // Route liquidity floor (specs/ORACLE_ROUTE_HEALTH.md §4)
    // -----------------------------------------------------------------

    /// @notice Per-QUOTE-TOKEN minimum trusted-side route depth, in 18-dec USD.
    ///         Keyed by the quote token's asset id (`bytes32(uint256(uint160(
    ///         quoteToken)))`). `0` ⇒ the liquidity gate is DISABLED for routes
    ///         quoted in that token (back-compat default). A route quoted in a
    ///         token with no trusted/exogenous price (route-mode, not legacy)
    ///         cannot be valued and is treated as failing the floor whenever
    ///         the floor is non-zero. See §4 for the circularity argument: the
    ///         floor values the QUOTE side at the TWAP price and the quote
    ///         token's own exogenous oracle — the asset's manipulable price is
    ///         never used.
    mapping(bytes32 => uint256) public minQuoteLiqUsd;

    /// @notice Governance sets the per-quote-token USD floor. Quote set is
    ///         small (USDC, WETH, CDT, …); not a per-asset parameter.
    event MinQuoteLiqUsdUpdated(bytes32 indexed quoteAsset, uint256 previous, uint256 current);

    /// @notice A route was dropped from the median because its trusted-side
    ///         depth fell below the quote token's floor. Emitted from the
    ///         non-view `commitMedianPrice` heartbeat (view reads cannot emit).
    event RouteDroppedLowLiquidity(
        bytes32 indexed asset, uint8 routeIndex, uint256 liquidityUsd, uint256 floorUsd
    );

    /// @notice The median for `asset` was computed over fewer routes than the
    ///         active set (some dropped for liquidity or a broken TWAP).
    ///         `fellBackToLegacy` is true when EVERY route dropped and the
    ///         price resolves via the legacy 2-tier path instead.
    event MedianDegraded(bytes32 indexed asset, uint8 survivors, uint8 total, bool fellBackToLegacy);

    /// @notice Governance-only: set the USD liquidity floor for routes quoted
    ///         in `quoteAsset` (= `bytes32(uint256(uint160(quoteToken)))`).
    function setMinQuoteLiqUsd(bytes32 quoteAsset, uint256 floorUsd) external onlyGovernance {
        emit MinQuoteLiqUsdUpdated(quoteAsset, minQuoteLiqUsd[quoteAsset], floorUsd);
        minQuoteLiqUsd[quoteAsset] = floorUsd;
    }

    /// @notice §14.5 — `quoteToken` is priceable iff it is NOT route-mode
    ///         (must be exogenous/legacy) AND `getPrice` returns non-zero.
    function quoteHasExogenousPrice(address quoteToken) external view returns (bool) {
        if (quoteToken == address(0)) return false;
        bytes32 quoteAsset = bytes32(uint256(uint160(quoteToken)));
        if (_routeSets[quoteAsset].count != 0) return false;
        try this.getPrice(quoteAsset) returns (uint256 p, uint256) {
            return p != 0;
        } catch {
            return false;
        }
    }

    /// @notice §14.6 — reset the median deviation anchor after a quote switch/
    ///         add re-bases the price. LtvDisco-only (the organ that resolves
    ///         quote windows). No-op-safe if already zero.
    function resetMedianAnchor(bytes32 asset) external {
        if (msg.sender != ltvDiscoContract) revert NotLtvDisco();
        lastGoodMedian[asset] = 0;
        lastGoodMedianAt[asset] = 0;
        emit LastGoodMedianUpdated(asset, 0, 0);
    }

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. Replaces the legacy `setLtvDiscoContract`.
    /// @dev    OPTIONAL: `ltvDiscoContract_` may be zero — Oracle then
    ///         refuses Stream-1 route pushes (no caller authorised).
    function initialize(address ltvDiscoContract_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();

        emit LtvDiscoContractUpdated(ltvDiscoContract, ltvDiscoContract_);
        ltvDiscoContract = ltvDiscoContract_;

        _initialized = true;
        emit Initialized(msg.sender);
    }

    /// @notice Push the active top-5 routes for `asset`. LtvDisco-only.
    /// @dev    Mirrors `RecomputeActive` in onboarding_oracle_voting.qnt —
    ///         the active set is recomputed on every vote / unvote and the
    ///         updated list lands here. `count == 0` clears the route mode
    ///         (asset reverts to the legacy single-pool path if configured).
    ///
    /// REENTRANCY: intra-protocol callback gated by `onlyLtvDisco` —
    /// matches the docstring contract for `maybeOnboard` / other Disco-
    /// gated callbacks. We do not `nonReentrant` here because Disco may
    /// call this synchronously from inside its own `nonReentrant` paths.
    function setRouteOracle(
        bytes32 asset,
        V3PoolSelector.Route[] calldata activeRoutes,
        uint32 twapSecs
    ) external {
        if (msg.sender != ltvDiscoContract) revert NotLtvDisco();
        if (activeRoutes.length > 5) revert RouteSetTooLarge(uint8(activeRoutes.length));
        if (activeRoutes.length > 0) {
            if (twapSecs < MIN_TWAP_SECS) revert RouteTwapBelowMin(twapSecs, MIN_TWAP_SECS);
        }

        // [STEP RO-1: clear prior set fully so stale routes do not leak.]
        // WHY: shrinking from N to M (M<N) without zeroing leaves the
        // `(M..N-1)` slots populated. Median would then include zombie
        // routes. Explicit nuke.
        RouteSet storage rs = _routeSets[asset];
        for (uint8 i = 0; i < 5; i++) {
            delete rs.routes[i];
        }
        // [/STEP RO-1]

        // [STEP RO-2: write the new set.]
        for (uint256 i = 0; i < activeRoutes.length; i++) {
            rs.routes[i] = activeRoutes[i];
        }
        rs.count = uint8(activeRoutes.length);
        rs.twapSecs = twapSecs;
        rs.exists = true;
        // [/STEP RO-2]

        emit RouteOracleUpdated(asset, rs.count, twapSecs);
    }

    /// @notice Public view of the active route count for `asset`.
    function activeRouteCount(bytes32 asset) external view returns (uint8) {
        return _routeSets[asset].count;
    }

    /// @notice Result of `_scanSurvivors` — shared by the view read path and
    ///         the non-view `commitMedianPrice` event path so they can never
    ///         diverge (§6/§7). `prices[0..n-1]` are the survivor TWAPs; the
    ///         per-route arrays (length = active count) carry drop detail for
    ///         event emission.
    struct SurvivorScan {
        uint256[] prices;
        uint8 n;
        uint256[] routeLiqUsd; // trusted-side USD depth per route (0 if broken/unpriced)
        bool[] routeDroppedLiq; // dropped for liquidity (priced<floor OR unpriceable with floor>0)
        uint256[] routeFloorUsd; // floor applied per route
    }

    /// @notice Collect surviving routes for `asset`: a route survives iff its
    ///         TWAP reads non-zero AND (the quote's floor is disabled OR its
    ///         trusted-side USD depth ≥ the floor). Centralizes the §4 gate.
    function _scanSurvivors(bytes32 asset) internal view returns (SurvivorScan memory s) {
        RouteSet storage rs = _routeSets[asset];
        uint8 count = rs.count;
        s.prices = new uint256[](count);
        s.routeLiqUsd = new uint256[](count);
        s.routeDroppedLiq = new bool[](count);
        s.routeFloorUsd = new uint256[](count);
        for (uint8 i = 0; i < count; i++) {
            V3PoolSelector.RouteEval memory e = V3PoolSelector.evalRoute(rs.routes[i], rs.twapSecs);
            if (e.price18 == 0) continue; // broken TWAP — dropped (not a low-liq drop)
            // §14.5 — normalize to USD via the route's TERMINAL quote price so a
            // multi-quote asset's routes are median-comparable. Identity for a
            // single (USD-par) quote; raw when the quote is unpriceable (legacy).
            uint256 pm = _normalizedRoutePrice(rs.routes[i], e.price18);
            bytes32 trustedAsset = bytes32(uint256(uint160(e.trustedToken)));
            uint256 floor = minQuoteLiqUsd[trustedAsset];
            s.routeFloorUsd[i] = floor;
            if (floor == 0) {
                s.prices[s.n++] = pm; // gate disabled for this quote
                continue;
            }
            (uint256 usd, bool priced) = _routeLiqUsd(e);
            s.routeLiqUsd[i] = usd;
            if (priced && usd >= floor) {
                s.prices[s.n++] = pm;
            } else {
                s.routeDroppedLiq[i] = true; // fail closed
            }
        }
    }

    /// @notice Value a route's hop[0] trusted-side reserve in 18-dec USD, using
    ///         the trusted token's OWN exogenous price (§4 — never the asset's
    ///         price). `priced == false` iff the trusted token has no usable
    ///         exogenous (legacy-path) price; the caller then fails the route
    ///         closed whenever the floor is non-zero.
    function _routeLiqUsd(V3PoolSelector.RouteEval memory e)
        internal
        view
        returns (uint256 usd, bool priced)
    {
        if (e.trustedToken == address(0) || e.trustedReserveRaw == 0) return (0, false);
        bytes32 trustedAsset = bytes32(uint256(uint160(e.trustedToken)));
        // The quote token MUST be exogenously priced (legacy single-pool path),
        // not itself route-mode — else the floor would inherit the very
        // manipulability it exists to bound.
        if (_routeSets[trustedAsset].count != 0) return (0, false);
        try this.getPrice(trustedAsset) returns (uint256 p, uint256) {
            if (p == 0) return (0, false);
            uint8 dec = sources[trustedAsset].decimals;
            if (dec == 0) dec = 18;
            uint256 reserve18 = DecimalNormalizer.toCanonical(e.trustedReserveRaw, dec);
            usd = MembraneMath.mulRatio(reserve18, p, MembraneMath.DECIMAL_FRACTIONAL);
            priced = true;
        } catch {
            return (0, false);
        }
    }

    /// @notice §14.5 — normalize a route's raw TWAP (`asset` per its terminal
    ///         quote) into USD by multiplying by the terminal quote's OWN
    ///         exogenous price. Returns `rawPrice` unchanged when the terminal
    ///         quote is route-mode or unpriceable (legacy single-quote assets
    ///         stay on their existing scale; §14 only ever adopts priceable
    ///         quotes, so a multi-quote set normalizes uniformly).
    function _normalizedRoutePrice(V3PoolSelector.Route storage route, uint256 rawPrice)
        internal
        view
        returns (uint256)
    {
        address tq = V3PoolSelector.routeTerminalQuote(route);
        if (tq == address(0)) return rawPrice;
        bytes32 tqAsset = bytes32(uint256(uint160(tq)));
        if (_routeSets[tqAsset].count != 0) return rawPrice; // must be exogenous
        try this.getPrice(tqAsset) returns (uint256 p, uint256) {
            if (p == 0) return rawPrice;
            return MembraneMath.mulRatio(rawPrice, p, MembraneMath.DECIMAL_FRACTIONAL);
        } catch {
            return rawPrice; // unpriceable ⇒ raw (legacy back-compat)
        }
    }

    /// @notice External view used by `LtvDisco` at active-set entry (§8): does
    ///         `route` clear the quote token's USD liquidity floor right now?
    ///         Returns true when the route is readable AND (floor disabled OR
    ///         depth ≥ floor). The maturity/authenticity gates are checked by
    ///         the library directly in LtvDisco; this covers only the floor.
    function routeMeetsLiquidityFloor(V3PoolSelector.Route calldata route, uint32 twapSecs)
        external
        view
        returns (bool)
    {
        V3PoolSelector.RouteEval memory e = V3PoolSelector.evalRoute(route, twapSecs);
        if (e.price18 == 0) return false;
        bytes32 trustedAsset = bytes32(uint256(uint160(e.trustedToken)));
        uint256 floor = minQuoteLiqUsd[trustedAsset];
        if (floor == 0) return true;
        (uint256 usd, bool priced) = _routeLiqUsd(e);
        return priced && usd >= floor;
    }

    /// @notice Public view: median TWAP across surviving routes for `asset`.
    ///         A route survives iff its TWAP reads non-zero AND it clears the
    ///         quote token's USD liquidity floor (§4). Returns 0 if the asset
    ///         has no route mode set. Reverts `NoRouteSurvivors` if a route set
    ///         exists but every route was dropped — the caller (`getPrice`)
    ///         catches the revert and falls through to the legacy 2-tier path.
    ///         Mirrors `median_price` in onboarding_oracle_voting.qnt.
    /// @dev    VIEW — cannot emit drop events. Observability lives in the
    ///         non-view `commitMedianPrice` heartbeat (§7).
    function getMedianRoutePrice(bytes32 asset) public view returns (uint256) {
        RouteSet storage rs = _routeSets[asset];
        if (!rs.exists || rs.count == 0) return 0;
        SurvivorScan memory s = _scanSurvivors(asset);
        if (s.n == 0) revert NoRouteSurvivors(asset);
        return _medianOf(s.prices, s.n);
    }

    /// @notice REMEDIATION (Phase O.1.B): permissionless updater that advances
    ///         `lastGoodMedian[asset]` to the current median TWAP, AND the
    ///         §7 observability heartbeat — emits per-route low-liquidity drops
    ///         and a degradation event. Reverts `NoRouteSurvivors` if every
    ///         route dropped (events for the all-dropped case roll back with
    ///         the revert; the revert itself is the signal, and `getPrice`
    ///         falls back to legacy).
    /// @dev    Permissionless because the median is itself hard to manipulate
    ///         (single-route attacks cannot move it). REENTRANCY: nonReentrant.
    function commitMedianPrice(bytes32 asset) external nonReentrant returns (uint256) {
        RouteSet storage rs = _routeSets[asset];
        if (!rs.exists || rs.count == 0) revert NoRouteSurvivors(asset);
        uint8 count = rs.count;

        SurvivorScan memory s = _scanSurvivors(asset);

        for (uint8 i = 0; i < count; i++) {
            if (s.routeDroppedLiq[i]) {
                emit RouteDroppedLowLiquidity(asset, i, s.routeLiqUsd[i], s.routeFloorUsd[i]);
            }
        }
        if (s.n < count) {
            emit MedianDegraded(asset, s.n, count, s.n == 0);
        }
        if (s.n == 0) revert NoRouteSurvivors(asset);

        uint256 med = _medianOf(s.prices, s.n);

        // H14: rate-limit + clamp the deviation-anchor update so a permissionless
        // caller cannot ratchet `lastGoodMedian` arbitrarily far via repeated
        // in-tolerance commits. Bootstrap freely; thereafter re-anchor at most
        // once per ANCHOR_UPDATE_INTERVAL and by at most maxDeviationPct.
        uint256 prev = lastGoodMedian[asset];
        if (prev == 0) {
            lastGoodMedian[asset] = med;
            lastGoodMedianAt[asset] = uint64(block.timestamp);
            emit LastGoodMedianUpdated(asset, med, uint64(block.timestamp));
        } else if (block.timestamp >= uint256(lastGoodMedianAt[asset]) + ANCHOR_UPDATE_INTERVAL) {
            uint256 newAnchor;
            if (_deviationPct(med, prev) <= maxDeviationPct) {
                newAnchor = med;
            } else {
                uint256 maxStep = MembraneMath.mulRatio(prev, maxDeviationPct, MembraneMath.DECIMAL_FRACTIONAL);
                newAnchor = med > prev ? prev + maxStep : (prev > maxStep ? prev - maxStep : 0);
            }
            lastGoodMedian[asset] = newAnchor;
            lastGoodMedianAt[asset] = uint64(block.timestamp);
            emit LastGoodMedianUpdated(asset, newAnchor, uint64(block.timestamp));
        }
        // else: within the interval — anchor unchanged (ratchet-resistant).
        return med;
    }

    /// @notice Median of the first `n` entries in `arr` (in-place
    ///         insertion sort — small array, simple, gas-cheap).
    /// @dev    Pure helper; mirrors `median(sort_decimals(...))` in qnt.
    function _medianOf(uint256[] memory arr, uint8 n) internal pure returns (uint256) {
        if (n == 0) return 0;
        // Insertion sort on the n-prefix.
        for (uint8 i = 1; i < n; i++) {
            uint256 v = arr[i];
            uint8 j = i;
            while (j > 0 && arr[j - 1] > v) {
                arr[j] = arr[j - 1];
                j--;
            }
            arr[j] = v;
        }
        if (n % 2 == 1) return arr[n / 2];
        return (arr[n / 2 - 1] + arr[n / 2]) / 2;
    }
}
