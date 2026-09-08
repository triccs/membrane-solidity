// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {MembraneConstants} from "./lib/Constants.sol";

/// @notice Minimal oracle surface. Deliberately the same shape as
///         `IOracleMin` in `Cdp.sol:43` and `UniswapV3SellWallRouter.sol:16`:
///         a price plus its timestamp, with NO commitment to the underlying
///         source. The tracker is oracle-AGNOSTIC by construction — it only
///         ever diffs successive observed prices, exactly like the Rust
///         reference, so it survives the adapter system scaling across
///         Chainlink / UniV3 / ERC4626-unwrap / future sources.
interface IVolPriceSource {
    function getPrice(bytes32 asset) external view returns (uint256 price, uint256 timestamp);
}

/// @title  VolatilityTracker
/// @notice Per-asset realized-volatility ring buffer and the "volatile
///         window" predicate that gates the borrower points class.
///
/// @dev    PORT OF the CosmWasm tracker that lives INSIDE the CDP contract:
///         - `CollateralVolatility { index, volatility_list, raw_volatility_list }`
///           `membrane-core/contracts/cdp/src/state.rs:91-98`
///         - `VOLATILITY` / `STORED_PRICES` maps, `state.rs:147-148`
///         - update path, `contracts/cdp/src/query.rs:402-434`
///         - `VOLATILITY_LIST_LIMIT = 48`, `query.rs:25`
///         - predicate `is_in_volatile_window`, `positions.rs:3871-3889`
///
///         It is a SEPARATE contract rather than CDP state for two reasons:
///         (1) `Cdp.sol` is already ~50,177 B against EIP-170's 24,576 B
///             ceiling, so it cannot absorb new bytecode; and
///         (2) every CDP price-fetch helper (`_resolvePrices`, Cdp.sol:4170;
///             `_resolvePricesView`, Cdp.sol:4531) is `internal view` and
///             therefore CANNOT host a storage write. Rust's
///             "update inside the price-fetch path" cadence is literally
///             unrepresentable at the fetch site in Solidity.
///
/// @dev    DELIBERATE DIVERGENCES FROM RUST, each load-bearing:
///
///         1. RING BUFFER, NOT SHIFTING FIFO. Rust evicts with
///            `remove(0)` (`query.rs:423-424,429-430`), an O(n) shift. In
///            Solidity that is 48 SSTOREs per observation. This uses a
///            write-index modulo N over a fixed array plus an
///            incrementally-maintained running `sum`, so an observation is
///            2 SSTOREs (header + one packed sample slot) and the mean is
///            O(1). The resulting SAMPLE SET is identical to Rust's — only
///            the eviction mechanics differ.
///
///         2. MIN_SAMPLE_MOVE (owner ruling, 2026-08-19): a sample is only
///            SAVED when the move since the last saved price is >= 1%.
///            Sub-1% drift accumulates against the anchored `storedPrice`
///            until it crosses the floor, then records as one sample. This
///            is the primary anti-manipulation property: every live sample
///            is >= 1%, so the trailing mean is >= 1% by construction and
///            the "flood the buffer with dust moves to drag the mean toward
///            zero" attack (cf. the Inverse Finance sampling exploit,
///            2022-04-02) is structurally dead — no window can ever open on
///            a sub-1% move.
///
///            MIN_SAMPLE_INTERVAL_S is the secondary cadence gate: at most
///            one sample per asset per hour, so the 48 slots span >= 48h of
///            real history and the CDP hot path almost never pays the
///            sample-write gas (only the first qualifying touch in an hour
///            writes).
///
///         3. `index` / `volatility_list` (the time-normalized "speed" list)
///            are NOT ported. In Rust they feed ONLY the supply-cap damping
///            in `rates.rs:737-748`, never the window predicate — the
///            predicate reads `raw_volatility_list` exclusively
///            (`positions.rs:3876`, `query.rs:1068`). Porting them here
///            would be dead weight in a points contract.
///
/// @dev    4. PREDICATE REPLACED (owner re-ruling 2026-08-20, cross-asset
///            study): Rust's `latest > buffer mean` is scale-free noise —
///            it flags ~30% of hours at ~13-15% precision on every asset.
///            Shipped predicate = staleness gate + two arms (absolute >=2%
///            move OR gated short/long EWMA ratio > 1.25). Full reasoning
///            and measurements on `isVolatile`. The ring buffer and its
///            running mean survive for views and the sample pipeline; the
///            predicate no longer reads the mean.
///
/// @dev    PARITY PRESERVED: the sample value is the raw fractional move
///         `|new - stored| / stored`; a price that did not move records
///         nothing; the position-level rule (any collateral asset volatile
///         => position in window) and the two-point debt comparison are
///         untouched.
contract VolatilityTracker {
    // -----------------------------------------------------------------
    // Constants
    // -----------------------------------------------------------------

    /// @notice Ring-buffer depth. Mirrors Rust `VOLATILITY_LIST_LIMIT`
    ///         (`membrane-core/contracts/cdp/src/query.rs:25`).
    uint256 public constant VOLATILITY_LIST_LIMIT = 48;

    /// @notice Samples packed per 256-bit storage slot (8 x uint32).
    uint256 private constant SAMPLES_PER_SLOT = 8;

    /// @notice Number of storage slots backing the sample ring: 48 / 8.
    uint256 private constant SAMPLE_SLOTS = 6;

    /// @notice Fixed-point scale of a stored sample. A sample is the raw
    ///         fractional price move scaled by 1e6, so 1e6 == a 100% move
    ///         and 1 == a 0.0001% move. `type(uint32).max` therefore
    ///         represents a ~429,496% move — far beyond any real observation,
    ///         and saturated rather than overflowed if ever exceeded.
    uint256 private constant SAMPLE_SCALE = 1e6;

    /// @notice Minimum move (1e6-scaled) for a sample to be SAVED: 1%.
    ///         Owner ruling — "if the price isn't more than 1% different we
    ///         don't save the sample." See divergence (2) above.
    uint32 public constant MIN_SAMPLE_MOVE = 10_000;

    /// @notice Minimum seconds between two recorded samples for one asset.
    ///         Cadence/gas gate; the manipulation defense is MIN_SAMPLE_MOVE.
    uint64 public constant MIN_SAMPLE_INTERVAL_S = 1 hours;

    /// @notice Absolute arm of the window predicate: a saved move at or
    ///         above 2% is a volatile event for ANY asset — this is the
    ///         depeg alarm (a DAI-style 5% depeg produced too few samples
    ///         for the relative arm to see; measured 2026-08-20).
    uint32 public constant SPIKE_ABS_MOVE = 20_000;

    /// @notice Staleness gate on the whole predicate: with no save inside
    ///         this horizon the window is closed regardless of arms. Kills
    ///         the frozen-open pathology (measured: 80-99% of naive open
    ///         time was stale carry; a starved ratio pair sat frozen-ON for
    ///         months) and bounds any window's tail to 48h past the last
    ///         qualifying move.
    uint64 public constant STALENESS_GATE_S = 48 hours;

    /// @notice Relative arm needs this many live samples before it speaks —
    ///         younger buffers give the short EWMA a meaningless baseline.
    uint8 public constant MIN_SAMPLES_LIVE = 8;

    // -----------------------------------------------------------------
    // Immutables
    // -----------------------------------------------------------------

    /// @notice Price source. Any contract exposing `getPrice(bytes32)`.
    /// @dev    Immutable-at-deploy: there is no setter and no owner path,
    ///         per the protocol rule that nothing is owner-gated outside
    ///         launch.
    IVolPriceSource public immutable oracle;

    // -----------------------------------------------------------------
    // State
    // -----------------------------------------------------------------

    /// @notice Packed per-asset tracker header. Laid out to occupy exactly
    ///         one 256-bit slot so an observation costs one header SSTORE:
    ///
    ///         count (8)  | head (8) | lastSampledAt (48) | sum (64) | storedPrice (128)
    ///
    ///         `sum` is the running total of every live sample. Holding it
    ///         incrementally is what makes the mean O(1); it is bounded by
    ///         48 * type(uint32).max ~= 2.06e11, so uint64 cannot overflow.
    struct VolState {
        uint8 count; // live samples, saturating at VOLATILITY_LIST_LIMIT
        uint8 head; // next write index, wraps modulo VOLATILITY_LIST_LIMIT
        uint48 lastSampledAt; // timestamp of the most recent recorded sample
        uint64 sum; // running sum of the `count` live samples
        uint128 storedPrice; // last observed price (Rust `STORED_PRICES`)
    }

    /// @notice Per-asset tracker header, keyed by denom.
    mapping(bytes32 asset => VolState) public volStateOf;

    /// @notice Per-asset packed sample ring. Each slot holds 8 uint32
    ///         samples; sample `i` lives at slot `i / 8`, bit offset
    ///         `(i % 8) * 32`.
    mapping(bytes32 asset => uint256[SAMPLE_SLOTS]) private _samples;

    /// @notice Per-asset EWMA pair for the relative predicate arm — one
    ///         packed slot. Both are 1e6-scaled like samples; uint128 is
    ///         absurd headroom. Updated only on save: shift-based
    ///         reciprocal-gain form (Aloe-style), no division.
    ///         ewShort: >>3 gain (~6-save half-life); ewLong: >>6
    ///         (~44-save half-life). Both seeded to the FIRST saved sample
    ///         so the ratio starts at exactly 1.0 — seeding from zero would
    ///         make the short arm converge faster than the long arm and
    ///         fire the ratio spuriously through a young buffer's whole
    ///         warm-up.
    struct EwmaState {
        uint128 ewShort;
        uint128 ewLong;
    }

    /// @notice Per-asset EWMA state, keyed by denom.
    mapping(bytes32 asset => EwmaState) public ewmaOf;

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    /// @notice A new volatility sample was recorded for `asset`.
    /// @param  sample     raw fractional move, scaled by 1e6
    /// @param  newMean    arithmetic mean of live samples after the write
    /// @param  isVolatile whether this sample opened/held a volatile window
    event VolatilitySampled(
        bytes32 indexed asset, uint256 price, uint32 sample, uint256 newMean, bool isVolatile
    );

    /// @notice An observation ran but recorded nothing. Mirrors TwalOracle's
    ///         `ObservationSkipped` house convention so indexers can see the
    ///         no-op paths. reason: 1 = sample interval not elapsed,
    ///         2 = move below MIN_SAMPLE_MOVE.
    event ObservationSkipped(bytes32 indexed asset, uint8 reason);

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error ZeroAddress();

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(IVolPriceSource oracle_) {
        if (address(oracle_) == address(0)) revert ZeroAddress();
        oracle = oracle_;
    }

    // -----------------------------------------------------------------
    // Observation
    // -----------------------------------------------------------------

    /// @notice Record a volatility sample for `asset` if one is due.
    ///         PERMISSIONLESS — anyone may crank it, and the CDP calls it on
    ///         its own write paths so the buffer stays fresh from ordinary
    ///         protocol traffic without a keeper.
    /// @dev    A no-op (returns false, writes nothing) when the sample
    ///         interval has not elapsed, when the oracle price is unchanged
    ///         (Rust `query.rs:392-393` skips identically), or when the
    ///         oracle reverts. Never reverts on the caller's behalf: this
    ///         sits on the CDP hot path and MUST NOT be able to brick a
    ///         repay or a liquidation.
    /// @return sampled True if a new sample was written.
    function observe(bytes32 asset) external returns (bool sampled) {
        if (address(oracle).code.length == 0) return false;
        uint256 price;
        try oracle.getPrice(asset) returns (uint256 p, uint256) {
            price = p;
        } catch {
            return false;
        }
        return _observe(asset, price);
    }

    /// @notice Batch form of `observe`, for callers that already hold a list
    ///         of an account's collateral denoms.
    /// @dev    Deliberately tolerant: a denom whose oracle read fails is
    ///         skipped, not reverted, for the same brick-safety reason.
    function observeMany(bytes32[] calldata assets) external returns (uint256 sampledCount) {
        if (address(oracle).code.length == 0) return 0;
        uint256 n = assets.length;
        for (uint256 i = 0; i < n; ++i) {
            uint256 price;
            try oracle.getPrice(assets[i]) returns (uint256 p, uint256) {
                price = p;
            } catch {
                continue;
            }
            if (_observe(assets[i], price)) ++sampledCount;
        }
    }

    /// @dev Core observation. Split out so `observe`/`observeMany` share it.
    function _observe(bytes32 asset, uint256 price) internal returns (bool) {
        if (price == 0) return false;

        VolState memory s = volStateOf[asset];

        // First ever sighting: seed the stored price, record no sample.
        // Mirrors Rust, where the first fetch populates STORED_PRICES and
        // the volatility list stays empty until a SECOND, different price.
        if (s.storedPrice == 0) {
            s.storedPrice = _toUint128(price);
            s.lastSampledAt = uint48(block.timestamp);
            volStateOf[asset] = s;
            return false;
        }

        // Cadence gate — at most one sample per asset per hour.
        if (block.timestamp < uint256(s.lastSampledAt) + MIN_SAMPLE_INTERVAL_S) {
            emit ObservationSkipped(asset, 1);
            return false;
        }

        // sample = |new - stored| / stored, scaled by 1e6.
        // Mirrors Rust `new_volatility` (`query.rs:403-405`). An unchanged
        // price yields raw == 0 and falls to the floor check below, matching
        // Rust's record-nothing branch (`query.rs:392-393`).
        uint256 stored = uint256(s.storedPrice);
        uint256 delta = price > stored ? price - stored : stored - price;
        uint256 raw = (delta * SAMPLE_SCALE) / stored;

        // 1% save-floor — see divergence (2). NOTHING is written: the stored
        // price stays anchored so sub-1% drift accumulates against it, and
        // the clock does not advance so the sample records the moment the
        // cumulative move crosses the floor.
        if (raw < MIN_SAMPLE_MOVE) {
            emit ObservationSkipped(asset, 2);
            return false;
        }

        uint32 sample = raw > type(uint32).max ? type(uint32).max : uint32(raw);

        // Evict the outgoing sample and fold in the new one. This is the
        // O(1) replacement for Rust's `remove(0)` shift.
        uint256 slotIdx = uint256(s.head) / SAMPLES_PER_SLOT;
        uint256 shift = (uint256(s.head) % SAMPLES_PER_SLOT) * 32;
        uint256 slot = _samples[asset][slotIdx];
        uint32 evicted = uint32(slot >> shift);

        _samples[asset][slotIdx] = (slot & ~(uint256(type(uint32).max) << shift))
            | (uint256(sample) << shift);

        // ADD BEFORE SUBTRACT. Under checked 0.8.x arithmetic the reverse
        // order (`sum - evicted + sample`) is a latent revert on any path
        // where the running sum has been driven to zero. Cf. Olympus
        // `OlympusPrice` C4 M-25, whose fix is this same shape.
        s.sum = s.sum + uint64(sample) - uint64(evicted);

        // EWMA pair for the relative predicate arm. Seed both to the first
        // saved sample (ratio starts at 1.0); thereafter shift-gain updates.
        {
            EwmaState memory e = ewmaOf[asset];
            if (s.count == 0) {
                e.ewShort = uint128(sample);
                e.ewLong = uint128(sample);
            } else {
                e.ewShort = _ewmaStep(e.ewShort, sample, 3);
                e.ewLong = _ewmaStep(e.ewLong, sample, 6);
            }
            ewmaOf[asset] = e;
        }
        s.head = uint8((uint256(s.head) + 1) % VOLATILITY_LIST_LIMIT);
        if (uint256(s.count) < VOLATILITY_LIST_LIMIT) s.count += 1;
        s.storedPrice = _toUint128(price);
        s.lastSampledAt = uint48(block.timestamp);

        volStateOf[asset] = s;

        // Evaluate the real predicate against the just-written state (two
        // arms + staleness gate — see `isVolatile`).
        emit VolatilitySampled(
            asset, price, sample, uint256(s.sum) / uint256(s.count), isVolatile(asset)
        );
        return true;
    }

    // -----------------------------------------------------------------
    // Predicate + views
    // -----------------------------------------------------------------

    /// @notice Whether `asset` is currently inside a volatile window.
    /// @dev    DELIBERATE DIVERGENCE from Rust's `is_in_volatile_window`
    ///         (`positions.rs:3871-3889`, latest > buffer mean). Owner
    ///         re-ruled 2026-08-20 after a cross-asset study: the mean rule
    ///         fires ~30% of hours at ~13-15% precision on EVERY asset (it
    ///         is scale-free noise), an absolute threshold alone only works
    ///         for majors, and the self-calibrating detector is the EWMA
    ///         RATIO — short-run vol of the asset elevated vs its own
    ///         long-run vol (~2% of hours flagged at 89-98% precision
    ///         across a 3x vol range, DOGE→BTC).
    ///
    ///         Two arms, both behind one staleness gate:
    ///         1. ABSOLUTE — newest saved move >= 2% (`SPIKE_ABS_MOVE`).
    ///            The depeg alarm: a $1-asset collapse produces too few
    ///            samples for the relative arm (DAI's real 5.6% depeg was
    ///            invisible to it), and a >=2% move is volatile for any
    ///            asset.
    ///         2. RELATIVE — ewShort/ewLong > 1.25, division-free as
    ///            `ewShort * 4 > ewLong * 5`, only once MIN_SAMPLES_LIVE
    ///            samples exist (a younger short-EWMA has no baseline).
    ///
    ///         The staleness gate (no save within 48h ⇒ closed) bounds
    ///         every window's tail: without it, a starved buffer froze the
    ///         flag ON for months (measured 99.9% stale carry on a ratio
    ///         pair) and any window could idle open for a week.
    function isVolatile(bytes32 asset) public view returns (bool) {
        VolState memory s = volStateOf[asset];
        if (s.count == 0) return false;
        if (block.timestamp - uint256(s.lastSampledAt) > STALENESS_GATE_S) return false;

        // Absolute arm — depeg / outsized single move.
        uint32 latest = _sampleAt(asset, _lastIndex(s.head));
        if (latest >= SPIKE_ABS_MOVE) return true;

        // Relative arm — self-calibrating short-vs-long vol ratio.
        if (s.count < MIN_SAMPLES_LIVE) return false;
        EwmaState memory e = ewmaOf[asset];
        return uint256(e.ewShort) * 4 > uint256(e.ewLong) * 5;
    }

    /// @notice True if ANY of `assets` is in a volatile window.
    /// @dev    PARITY: Rust makes a POSITION volatile when any single
    ///         collateral asset qualifies (`positions.rs:3875`, `.any()`).
    function anyVolatile(bytes32[] calldata assets) external view returns (bool) {
        uint256 n = assets.length;
        for (uint256 i = 0; i < n; ++i) {
            if (isVolatile(assets[i])) return true;
        }
        return false;
    }

    /// @notice Arithmetic mean of the live samples for `asset`, 1e6-scaled.
    ///         Zero when no samples exist.
    function meanVolatility(bytes32 asset) external view returns (uint256) {
        VolState memory s = volStateOf[asset];
        if (s.count == 0) return 0;
        return uint256(s.sum) / uint256(s.count);
    }

    /// @notice Most recent raw sample for `asset`, 1e6-scaled.
    function latestVolatility(bytes32 asset) external view returns (uint256) {
        VolState memory s = volStateOf[asset];
        if (s.count == 0) return 0;
        return uint256(_sampleAt(asset, _lastIndex(s.head)));
    }

    /// @notice Number of live samples for `asset` (saturates at 48).
    function sampleCount(bytes32 asset) external view returns (uint256) {
        return uint256(volStateOf[asset].count);
    }

    /// @notice Seconds until `asset` is eligible for another sample. Zero
    ///         means a call to `observe` would record one right now
    ///         (assuming the price has moved).
    function secondsUntilNextSample(bytes32 asset) external view returns (uint256) {
        VolState memory s = volStateOf[asset];
        uint256 ready = uint256(s.lastSampledAt) + MIN_SAMPLE_INTERVAL_S;
        return block.timestamp >= ready ? 0 : ready - block.timestamp;
    }

    // -----------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------

    /// @dev Index of the most recently written sample, given the next-write
    ///      head. Wraps backwards across the ring boundary.
    function _lastIndex(uint8 head) private pure returns (uint256) {
        return head == 0 ? VOLATILITY_LIST_LIMIT - 1 : uint256(head) - 1;
    }

    /// @dev Unpack sample `i` from the asset's packed ring.
    function _sampleAt(bytes32 asset, uint256 i) private view returns (uint32) {
        uint256 slot = _samples[asset][i / SAMPLES_PER_SLOT];
        return uint32(slot >> ((i % SAMPLES_PER_SLOT) * 32));
    }

    /// @dev Narrowing cast with an explicit saturation rather than a silent
    ///      truncation. uint128 holds prices up to ~3.4e38, i.e. ~3.4e20 at
    ///      the protocol's 1e18 price scale.
    function _toUint128(uint256 x) private pure returns (uint128) {
        return x > type(uint128).max ? type(uint128).max : uint128(x);
    }

    /// @dev One reciprocal-gain EWMA step: `ew += (x - ew) >> gainShift`,
    ///      signed. Truncation toward zero can stall the EWMA when
    ///      |x - ew| < 2^gainShift — at 1e6 sample scale that is a <=0.0064%
    ///      granularity, far below the 1% save floor, so the stall is
    ///      unreachable in practice and harmless at convergence.
    function _ewmaStep(uint128 ew, uint32 x, uint256 gainShift) private pure returns (uint128) {
        uint256 cur = uint256(ew);
        uint256 nxt = uint256(x);
        if (nxt >= cur) {
            return uint128(cur + ((nxt - cur) >> gainShift));
        }
        return uint128(cur - ((cur - nxt) >> gainShift));
    }
}
