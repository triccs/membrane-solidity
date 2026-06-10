// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";

/// @title  ITwalOracle
/// @notice Read-only Time-Weighted Average Liquidity API consumed by other
///         organs (Collateral borrow caps, LtvDisco discount calibration,
///         Auction sizing). The value is an opaque liquidity-depth scalar
///         in token-amount units (Uniswap V3 `liquidity` × √P semantics
///         applied off-chain by the writer); consumers treat it as a
///         monotone-meaningful quantity rather than a price.
interface ITwalOracle {
    /// @notice Time-weighted average liquidity for `asset` over `lookbackSeconds`.
    ///         Returns 0 when no in-window observations exist or the asset is
    ///         unregistered. Cited: `twal_oracle.qnt:89-107` (`pure def twal`).
    function getTimeWeightedAverageLiquidity(bytes32 asset, uint256 lookbackSeconds)
        external
        view
        returns (uint256);
}

/// @title  TwalOracle
/// @notice Solidity port of `specs/quint/shared/twal_oracle.qnt` (~183 lines).
///         Per-asset circular buffer of `(timestamp, liquidity)` observations.
///         Sourced piggy-back from routine writes against the configured
///         Uniswap V3 pool snapshot (Transmute, EnterVault, IncreaseDebt, ...);
///         dedup'd to ≤1 sample per `SAMPLE_BUCKET_S`-second bucket so storage
///         growth is bounded regardless of block density.
/// @dev    Port-specific decisions:
///           1. Per-asset circular buffer of fixed size `BUFFER_CAP = 48`
///              (24h at 30-min buckets — chosen vs. the 1440-slot Quint
///              constant to keep the on-chain footprint tight while still
///              comfortably covering common 1h–24h TWAL windows; 30-day
///              windows are not an L1 use case for this contract). Cited:
///              `twal_oracle.qnt:42-43` `TWAL_BUFFER_CAP`.
///           2. Two-write rotation pattern: `recordObservation` advances
///              `head[asset]`, writes `observations[asset][head]`, and once
///              the buffer is filled marks `filled[asset] = true` so that
///              the entire ring participates in averaging.
///           3. **Time-weighted average** (per port plan §3): each
///              observation's weight is `next.timestamp − this.timestamp`,
///              with the final observation weighted by `now − last.timestamp`,
///              clipped at the lookback floor `cutoff = now − lookbackSeconds`.
///              The Quint spec's arithmetic-mean simplification (line 105)
///              is upgraded here to a true time-weighted form because the
///              port plan explicitly asks for it and downstream consumers
///              are sensitive to recency-weighting under volatile flow.
///           4. Auth: `recordObservation` is gated to a *registered writer
///              set* maintained by owner. Owner / governance addresses are
///              implicitly authorized (defense-in-depth for emergency manual
///              writes). Bucket-dedup remains the spam guard inside the
///              auth check. Cited: `twal_oracle.qnt:115-133` ObserveLiquidity
///              (the spec is "permissionless" but the port plan §5 specifies
///              registered-writer auth so the on-chain contract is not
///              dependent on the keeper's incentive alignment).
///           5. No rate-assurance hook (port plan §6).
contract TwalOracle is MembraneAccessControl, ReentrancyGuard, ITwalOracle {
    // -----------------------------------------------------------------
    // Constants — qnt:42-45
    // -----------------------------------------------------------------

    /// @notice Per-asset ring-buffer capacity. Cited: `twal_oracle.qnt:43`
    ///         `TWAL_BUFFER_CAP`. Tuned down from 1440 → 48 (24 hours at
    ///         the default 30-min bucket) per port decision #1.
    uint256 public constant BUFFER_CAP = 48;

    /// @notice Bucket granularity in seconds. Cited: `twal_oracle.qnt:44`
    ///         `SAMPLE_BUCKET_S`. 30 minutes.
    uint256 public constant SAMPLE_BUCKET_S = 1800;

    /// @notice Default lookback window for TWAL queries. Cited:
    ///         `twal_oracle.qnt:45` `DEFAULT_TWAL_WINDOW_S`. 30 days.
    ///         Port-side queries pass the window explicitly, but this is
    ///         exposed as a default for off-chain readers.
    uint256 public constant DEFAULT_TWAL_WINDOW_S = 30 days;

    // -----------------------------------------------------------------
    // Types — qnt:33-39
    // -----------------------------------------------------------------

    /// @notice qnt:33-39 LiquiditySample. We collapse the four fields
    ///         (block_time, block_height, pool_liquidity, token0/1_amount)
    ///         to (timestamp, liquidity) — block_height is recoverable from
    ///         events, and the writer is responsible for reducing the V3
    ///         pool reading to a single `liquidity` scalar.
    struct Observation {
        uint64 timestamp;
        uint192 liquidity;
    }

    // -----------------------------------------------------------------
    // State — qnt:55-57
    // -----------------------------------------------------------------

    /// @notice Per-asset circular buffer. `observations[asset]` is a
    ///         length-BUFFER_CAP fixed array; `head[asset]` is the index
    ///         of the most recent write.
    mapping(bytes32 => Observation[BUFFER_CAP]) internal _observations;

    /// @notice Index of the most recently written slot. Pre-first-write
    ///         this reads as 0 with `count[asset] == 0`.
    mapping(bytes32 => uint256) public head;

    /// @notice Number of observations written. Saturates at BUFFER_CAP
    ///         once the ring is full; `count[asset] == BUFFER_CAP` means
    ///         every slot is valid and `head` rotates through them.
    mapping(bytes32 => uint256) public count;

    /// @notice Asset registry. An asset must be added before any observation
    ///         can be recorded against it. Cited: `twal_oracle.qnt:50`
    ///         `pool_for: Denom -> Addr` (we collapse the pool identifier
    ///         to a boolean flag; the writer is the one consulting the V3
    ///         pool, so on-chain we only need to gate which assets are tracked).
    mapping(bytes32 => bool) public assetRegistered;

    /// @notice Registered writer set. Only addresses in this set (plus
    ///         owner / governance) may call `recordObservation`. Cited:
    ///         port plan §5.
    mapping(address => bool) public isWriter;

    // -----------------------------------------------------------------
    // Errors — typed per style rule 2
    // -----------------------------------------------------------------

    error AssetNotRegistered(bytes32 asset);
    error AssetAlreadyRegistered(bytes32 asset);
    error NotWriter(address caller);
    error ZeroLookback();
    error LookbackOverflow(uint256 lookback, uint256 nowTs);
    error LiquidityOverflow(uint256 value);
    error UnknownConfigField(bytes32 fieldId);
    error WriterAlreadySet(address writer);
    error WriterNotSet(address writer);
    // ZeroAddress() is inherited from MembraneAccessControl.

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event AssetRegistered(bytes32 indexed asset);
    event ObservationRecorded(bytes32 indexed asset, uint256 indexed slot, uint64 timestamp, uint192 liquidity);
    event ObservationSkipped(bytes32 indexed asset, uint64 timestamp);
    event WriterAdded(address indexed writer);
    event WriterRemoved(address indexed writer);

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(address owner_, address governance_) {
        _initAccessControl(owner_, governance_);
    }

    // -----------------------------------------------------------------
    // Admin — asset registry + writer set
    // -----------------------------------------------------------------

    /// @notice Register a new asset for liquidity tracking. Owner-only.
    ///         Once registered, observations can be appended via
    ///         `recordObservation`.
    function registerAsset(bytes32 asset) external onlyOwner nonReentrant {
        if (assetRegistered[asset]) revert AssetAlreadyRegistered(asset);
        assetRegistered[asset] = true;
        emit AssetRegistered(asset);
    }

    /// @notice Add a writer to the registered-writer set. Owner-only.
    function addWriter(address writer) external onlyOwner {
        if (writer == address(0)) revert ZeroAddress();
        if (isWriter[writer]) revert WriterAlreadySet(writer);
        isWriter[writer] = true;
        emit WriterAdded(writer);
    }

    /// @notice Remove a writer from the set. Owner-only.
    function removeWriter(address writer) external onlyOwner {
        if (!isWriter[writer]) revert WriterNotSet(writer);
        isWriter[writer] = false;
        emit WriterRemoved(writer);
    }

    // -----------------------------------------------------------------
    // Append (qnt:115-133 ObserveLiquidity)
    // -----------------------------------------------------------------

    /// @notice Append a `(now, liquidity)` observation to `asset`'s ring.
    /// @dev    Per port decision #2 + #4:
    ///           - If the most recent observation falls in the same
    ///             `SAMPLE_BUCKET_S`-second bucket as `block.timestamp`,
    ///             the call no-ops (event-only). Cited: qnt:76-78
    ///             `already_sampled_this_bucket` + qnt:124-128 skip path.
    ///           - Otherwise: rotate `head` to `(head + 1) % BUFFER_CAP`,
    ///             write to `_observations[asset][head]`, bump `count`
    ///             (saturating at BUFFER_CAP — old entries are overwritten).
    /// @param  asset     denom registered via `registerAsset`.
    /// @param  liquidity scalar V3 liquidity reading reduced by the writer.
    function recordObservation(bytes32 asset, uint256 liquidity) external nonReentrant {
        // Auth — registered writer OR owner OR governance.
        if (!isWriter[msg.sender] && msg.sender != owner && msg.sender != governance) {
            revert NotWriter(msg.sender);
        }
        if (!assetRegistered[asset]) revert AssetNotRegistered(asset);
        if (liquidity > type(uint192).max) revert LiquidityOverflow(liquidity);

        uint256 c = count[asset];
        uint64 nowTs = uint64(block.timestamp);

        // Bucket-dedup: skip if last sample is in the same bucket.
        if (c > 0) {
            Observation storage last = _observations[asset][head[asset]];
            if (uint256(last.timestamp) / SAMPLE_BUCKET_S == uint256(nowTs) / SAMPLE_BUCKET_S) {
                emit ObservationSkipped(asset, nowTs);
                return;
            }
        }

        // Rotate head. Pre-first-write `head[asset] == 0` and we want slot 0
        // to be the first written entry.
        uint256 newHead;
        if (c == 0) {
            newHead = 0;
        } else {
            newHead = (head[asset] + 1) % BUFFER_CAP;
        }

        _observations[asset][newHead] = Observation({timestamp: nowTs, liquidity: uint192(liquidity)});
        head[asset] = newHead;

        if (c < BUFFER_CAP) {
            count[asset] = c + 1;
        }

        emit ObservationRecorded(asset, newHead, nowTs, uint192(liquidity));
    }

    // -----------------------------------------------------------------
    // Query (qnt:89-107 + qnt:137-144 query_twal)
    // -----------------------------------------------------------------

    /// @notice Time-weighted average liquidity for `asset` over the last
    ///         `lookbackSeconds`. Returns 0 when no in-window observations
    ///         exist; reverts when `asset` is unregistered.
    /// @dev    Walks the ring backward from `head` until the cutoff
    ///         (`now − lookbackSeconds`) is crossed. Each observation's
    ///         weight is the duration it was the latest reading
    ///         (`next.timestamp − this.timestamp`); the most-recent
    ///         observation gets weight `now − last.timestamp`. Per port
    ///         decision #3 this is a true time-weighted average — an
    ///         upgrade over the qnt:105 arithmetic-mean simplification.
    function getTimeWeightedAverageLiquidity(bytes32 asset, uint256 lookbackSeconds)
        external
        view
        returns (uint256)
    {
        if (!assetRegistered[asset]) revert AssetNotRegistered(asset);
        if (lookbackSeconds == 0) revert ZeroLookback();
        uint256 nowTs = block.timestamp;
        if (lookbackSeconds > nowTs) revert LookbackOverflow(lookbackSeconds, nowTs);

        return _twal(asset, nowTs, nowTs - lookbackSeconds);
    }

    /// @notice Convenience query at the spec-default 30-day window.
    ///         Cited: qnt:137-144 `query_twal`.
    function queryTwal(bytes32 asset) external view returns (uint256) {
        if (!assetRegistered[asset]) revert AssetNotRegistered(asset);
        uint256 nowTs = block.timestamp;
        uint256 cutoff = nowTs > DEFAULT_TWAL_WINDOW_S ? nowTs - DEFAULT_TWAL_WINDOW_S : 0;
        return _twal(asset, nowTs, cutoff);
    }

    // -----------------------------------------------------------------
    // Buffer views
    // -----------------------------------------------------------------

    /// @notice Inspect a single slot. Useful for off-chain indexers and
    ///         the test suite.
    function observationAt(bytes32 asset, uint256 index) external view returns (Observation memory) {
        return _observations[asset][index];
    }

    /// @notice Returns `(timestamp, liquidity)` of the most recently
    ///         recorded observation, or `(0, 0)` if none.
    function latestObservation(bytes32 asset) external view returns (uint64 ts, uint192 liq) {
        if (count[asset] == 0) return (0, 0);
        Observation storage o = _observations[asset][head[asset]];
        return (o.timestamp, o.liquidity);
    }

    // -----------------------------------------------------------------
    // Internal — TWAL math
    // -----------------------------------------------------------------

    /// @dev  Time-weighted average liquidity of the ring buffer over
    ///       [cutoff, nowTs]. Walks logically newest → oldest by stepping
    ///       backward from `head`, accumulating
    ///       `Σ (liquidity_i × dt_i) / Σ dt_i` where `dt_i` is the duration
    ///       each observation was the latest reading inside the window.
    function _twal(bytes32 asset, uint256 nowTs, uint256 cutoff) internal view returns (uint256) {
        uint256 c = count[asset];
        if (c == 0) return 0;
        uint256 h = head[asset];

        uint256 weightedSum;
        uint256 totalWeight;
        // The "next timestamp" used to compute the duration each successive
        // observation was the latest. For the first iteration (newest sample)
        // it's `nowTs`.
        uint256 nextTs = nowTs;

        for (uint256 i = 0; i < c; ++i) {
            // Step back from head: index = (h + BUFFER_CAP - i) % BUFFER_CAP.
            uint256 idx = (h + BUFFER_CAP - i) % BUFFER_CAP;
            Observation storage o = _observations[asset][idx];
            uint256 ots = uint256(o.timestamp);

            if (ots >= nextTs) {
                // Defensive: should never happen under normal append semantics,
                // but guard against a writer with a clock skew. Skip the entry.
                continue;
            }

            uint256 startTs = ots < cutoff ? cutoff : ots;
            uint256 dt;
            unchecked {
                dt = nextTs - startTs;
            }
            if (dt > 0) {
                weightedSum += uint256(o.liquidity) * dt;
                totalWeight += dt;
            }

            // If this observation crossed the cutoff, we're done — older
            // entries lie entirely outside the lookback window.
            if (ots <= cutoff) break;

            nextTs = ots;
        }

        if (totalWeight == 0) return 0;
        return weightedSum / totalWeight;
    }

    // -----------------------------------------------------------------
    // Config writes via timelocked AccessControl
    // -----------------------------------------------------------------

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory) internal pure override {
        // No timelocked config fields on TwalOracle — buffer cap and bucket
        // size are immutable; writer / asset registration use direct admin.
        revert UnknownConfigField(fieldId);
    }
}
