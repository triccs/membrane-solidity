// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {VolatilityTracker, IVolPriceSource} from "../contracts/VolatilityTracker.sol";

/// @notice Oracle mock the test fully controls: a settable price per asset and
///         an arm-able revert. `getPrice` returns the current block timestamp
///         alongside the price, matching the `IOracleMin` shape.
contract MockVolOracle is IVolPriceSource {
    mapping(bytes32 => uint256) public priceOf;
    bool public shouldRevert;

    function setPrice(bytes32 asset, uint256 price) external {
        priceOf[asset] = price;
    }

    function setRevert(bool v) external {
        shouldRevert = v;
    }

    function getPrice(bytes32 asset) external view returns (uint256, uint256) {
        if (shouldRevert) revert("oracle down");
        return (priceOf[asset], block.timestamp);
    }
}

contract VolatilityTrackerTest is Test {
    VolatilityTracker internal tracker;
    MockVolOracle internal oracle;

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant OSMO = bytes32("OSMO");

    uint256 internal constant BASE = 1000e18;
    uint256 internal constant INTERVAL = 1 hours;

    // Reference ring the fuzz/wraparound tests mirror the contract against.
    uint256[] internal ref;

    // Mirror of the contract events for expectEmit.
    event VolatilitySampled(
        bytes32 indexed asset, uint256 price, uint32 sample, uint256 newMean, bool isVolatile
    );
    event ObservationSkipped(bytes32 indexed asset, uint8 reason);

    function setUp() public {
        oracle = new MockVolOracle();
        tracker = new VolatilityTracker(IVolPriceSource(address(oracle)));
        // Push block.timestamp well past the interval so the first seed's
        // lastSampledAt has room below it and cutoff math is never negative.
        vm.warp(10_000_000);
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @dev Set the oracle price and crank one observation for ATOM.
    function _observeAt(uint256 price) internal returns (bool) {
        oracle.setPrice(ATOM, price);
        return tracker.observe(ATOM);
    }

    /// @dev Advance past the cadence gate, set the price, and observe. Used by
    ///      the predicate suite where every save must land in its own hour.
    function _tick(uint256 price) internal returns (bool) {
        skip(INTERVAL + 1);
        oracle.setPrice(ATOM, price);
        return tracker.observe(ATOM);
    }

    /// @dev Mirror of the contract's `_ewmaStep`: `ew += (x - ew) >> gainShift`,
    ///      signed truncating. Kept here so the relative-arm test can assert
    ///      `ewmaOf` against the exact shift math independently.
    function _ewStep(uint128 ew, uint32 x, uint256 g) internal pure returns (uint128) {
        if (uint256(x) >= uint256(ew)) {
            return uint128(uint256(ew) + ((uint256(x) - uint256(ew)) >> g));
        }
        return uint128(uint256(ew) - ((uint256(ew) - uint256(x)) >> g));
    }

    function _state(bytes32 asset)
        internal
        view
        returns (uint8 count, uint8 head, uint48 lastAt, uint64 sum, uint128 stored)
    {
        (count, head, lastAt, sum, stored) = tracker.volStateOf(asset);
    }

    function _refSumTail() internal view returns (uint256 sum, uint256 cnt) {
        uint256 n = ref.length;
        cnt = n < 48 ? n : 48;
        for (uint256 i = n - cnt; i < n; ++i) {
            sum += ref[i];
        }
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    function test_Constructor_SetsOracle() public view {
        assertEq(address(tracker.oracle()), address(oracle));
    }

    function test_Constructor_RejectsZeroOracle() public {
        vm.expectRevert(VolatilityTracker.ZeroAddress.selector);
        new VolatilityTracker(IVolPriceSource(address(0)));
    }

    function test_CodelessOracle_ObservationsSkipWithoutState() public {
        address ghost = address(0xC0DE1E55);
        assertEq(ghost.code.length, 0, "fixture must be code-less");
        VolatilityTracker codeless = new VolatilityTracker(IVolPriceSource(ghost));

        assertFalse(codeless.observe(ATOM), "single observation skips");
        bytes32[] memory assets = new bytes32[](2);
        assets[0] = ATOM;
        assets[1] = OSMO;
        assertEq(codeless.observeMany(assets), 0, "batch observations skip");
        assertEq(codeless.sampleCount(ATOM), 0, "no partial state write");
        assertEq(codeless.sampleCount(OSMO), 0, "no batch state write");
    }

    // -----------------------------------------------------------------
    // First sighting: seed only, no sample
    // -----------------------------------------------------------------

    function test_FirstObservation_SeedsNoSample() public {
        bool sampled = _observeAt(BASE);
        assertFalse(sampled);

        (uint8 count,,, uint64 sum, uint128 stored) = _state(ATOM);
        assertEq(count, 0);
        assertEq(sum, 0);
        assertEq(uint256(stored), BASE);
        assertEq(tracker.sampleCount(ATOM), 0);
        assertFalse(tracker.isVolatile(ATOM));
        assertEq(tracker.meanVolatility(ATOM), 0);
        assertEq(tracker.latestVolatility(ATOM), 0);
    }

    // -----------------------------------------------------------------
    // Sub-1% move: nothing written, anchor stays, reason 2
    // -----------------------------------------------------------------

    function test_SubOnePercentMove_SkipsReason2_NoStateChange() public {
        _observeAt(BASE); // seed
        skip(INTERVAL + 1); // clear the cadence gate so reason 2 is reachable

        oracle.setPrice(ATOM, BASE + 5e18); // +0.5%
        vm.expectEmit(true, false, false, true);
        emit ObservationSkipped(ATOM, 2);
        bool sampled = tracker.observe(ATOM);
        assertFalse(sampled);

        // Anchor unmoved, no sample, count still 0.
        (uint8 count,,, uint64 sum, uint128 stored) = _state(ATOM);
        assertEq(count, 0);
        assertEq(sum, 0);
        assertEq(uint256(stored), BASE);
        assertEq(tracker.sampleCount(ATOM), 0);
    }

    function test_CumulativeDrift_CrossesFloor_RecordsOneFromOriginalAnchor() public {
        _observeAt(BASE); // seed at 1000
        skip(INTERVAL + 1);

        // 0.5% — below floor, anchor stays at 1000 (not 1005).
        oracle.setPrice(ATOM, BASE + 5e18);
        assertFalse(tracker.observe(ATOM));
        (,,,, uint128 storedAfterDrift) = _state(ATOM);
        assertEq(uint256(storedAfterDrift), BASE);

        // Now 1% away from the ORIGINAL anchor of 1000 → records exactly one
        // sample of 10_000 (1%), measured from 1000 not from 1005.
        oracle.setPrice(ATOM, BASE + 10e18);
        assertTrue(tracker.observe(ATOM));
        assertEq(tracker.sampleCount(ATOM), 1);
        assertEq(tracker.latestVolatility(ATOM), 10_000);
    }

    // -----------------------------------------------------------------
    // Interval dedup
    // -----------------------------------------------------------------

    function test_IntervalDedup_SecondWithinHour_SkipsReason1_ThenRecords() public {
        _observeAt(BASE); // seed
        skip(INTERVAL + 1);
        assertTrue(_observeAt(1100e18)); // +10%, saves sample 1
        assertEq(tracker.sampleCount(ATOM), 1);

        // Second >=1% move, same hour → reason 1 skip, nothing recorded.
        oracle.setPrice(ATOM, 1200e18);
        vm.expectEmit(true, false, false, true);
        emit ObservationSkipped(ATOM, 1);
        assertFalse(tracker.observe(ATOM));
        assertEq(tracker.sampleCount(ATOM), 1);

        // After the interval elapses it records.
        skip(INTERVAL + 1);
        assertTrue(_observeAt(1300e18));
        assertEq(tracker.sampleCount(ATOM), 2);
    }

    function test_SecondsUntilNextSample_CountsDown() public {
        _observeAt(BASE); // seed sets lastSampledAt = now
        assertEq(tracker.secondsUntilNextSample(ATOM), INTERVAL);
        skip(INTERVAL);
        assertEq(tracker.secondsUntilNextSample(ATOM), 0);
    }

    // -----------------------------------------------------------------
    // Volatility predicate — NEW two-arm rule (owner ruling 2026-08-20):
    //   staleness gate (count>0 && now-lastSampledAt <= 48h) THEN
    //   absolute arm  (latest saved sample >= 2%) OR
    //   relative arm  (count >= 8 && ewShort*4 > ewLong*5, ratio > 1.25)
    // -----------------------------------------------------------------

    // ---- Absolute arm ----

    /// A single saved move at/above 2% opens the window immediately. The old
    /// "count<=1 is never volatile" invariant only survives for sub-2% samples.
    function test_CountOne_AbsoluteArm_TwoPercent_IsVolatile() public {
        _observeAt(BASE); // seed 1000
        assertTrue(_tick(1020e18)); // +2% => sample 20_000 == SPIKE_ABS_MOVE
        assertEq(tracker.sampleCount(ATOM), 1);
        assertEq(tracker.latestVolatility(ATOM), tracker.SPIKE_ABS_MOVE());
        assertTrue(tracker.isVolatile(ATOM)); // absolute arm, count == 1
    }

    /// count == 1 with a sub-2% move stays closed: below the absolute arm and
    /// under MIN_SAMPLES_LIVE for the relative arm.
    function test_CountOne_BelowAbsolute_NotVolatile() public {
        _observeAt(BASE); // seed 1000
        assertTrue(_tick(1015e18)); // +1.5% => sample 15_000 < SPIKE_ABS_MOVE
        assertEq(tracker.sampleCount(ATOM), 1);
        assertEq(tracker.latestVolatility(ATOM), 15_000);
        assertFalse(tracker.isVolatile(ATOM));
    }

    /// The absolute arm fires on the newest move regardless of a calm EWMA:
    /// two calm 1.2% samples (ratio ~1.0) then a 3% spike => volatile.
    function test_AbsoluteArm_FiresRegardlessOfEwma() public {
        _observeAt(BASE); // seed 1000
        assertTrue(_tick(1012e18)); // +1.2% => sample1 12_000, seeds EWMAs
        assertTrue(_tick(1000e18)); // -1.185% => sample2 ~11_857, still calm
        assertLt(tracker.sampleCount(ATOM), tracker.MIN_SAMPLES_LIVE()); // count 2 < 8
        (uint128 ewShort, uint128 ewLong) = tracker.ewmaOf(ATOM);
        assertFalse(uint256(ewShort) * 4 > uint256(ewLong) * 5); // relative arm silent
        assertFalse(tracker.isVolatile(ATOM)); // calm

        assertTrue(_tick(1030e18)); // 1000 -> 1030 = +3% => sample 30_000 >= 2%
        assertTrue(tracker.isVolatile(ATOM)); // absolute arm alone
    }

    /// A sub-2% latest with count < MIN_SAMPLES_LIVE keeps the window closed
    /// even if the buffer already holds several samples.
    function test_AbsoluteArm_BelowThreshold_LowCount_NotVolatile() public {
        _observeAt(BASE); // seed 1000
        assertTrue(_tick(1012e18)); // +1.2%
        assertTrue(_tick(1000e18)); // ~-1.185%
        assertTrue(_tick(1012e18)); // ~+1.2% -- count 3, all sub-2%
        assertEq(tracker.sampleCount(ATOM), 3);
        assertLt(tracker.latestVolatility(ATOM), tracker.SPIKE_ABS_MOVE());
        assertFalse(tracker.isVolatile(ATOM));
    }

    // ---- EWMA seeding ----

    /// After the very first save both EWMAs equal that sample, so the ratio is
    /// exactly 1.0 and the relative arm cannot fire off a single point.
    function test_EwmaSeeding_FirstSampleEqualsBothArms_RatioOne() public {
        _observeAt(BASE); // seed 1000
        assertTrue(_tick(1012e18)); // +1.2% => sample 12_000
        (uint128 ewShort, uint128 ewLong) = tracker.ewmaOf(ATOM);
        assertEq(uint256(ewShort), 12_000);
        assertEq(uint256(ewLong), 12_000);
        assertEq(uint256(ewShort), uint256(ewLong)); // ratio 1.0
        assertFalse(tracker.isVolatile(ATOM));
    }

    // ---- Relative arm ----

    /// The self-calibrating arm: a calm 1.2% baseline, then a 1.9% burst
    /// (deliberately BELOW the 2% absolute arm) drives ewShort/ewLong past
    /// 1.25 and opens the window; a small-move decay closes it again. Every
    /// EWMA checkpoint exact-matches the contract's shift math.
    ///
    /// Price sequence is precomputed (seed 1e8, alternating up/down): 8 samples
    /// ~1.2%, 6 samples ~1.9%, 3 samples ~1.05%. See the accompanying model.
    function test_RelativeArm_BurstOpensThenDecayCloses() public {
        uint256[17] memory prices = [
            uint256(101200000), // i0  ~1.2%  sample 12000  (seeds EWMAs)
            99985600, //           i1  ~1.2%  sample 12000
            101185427, //          i2  ~1.2%  sample 11999
            99971202, //           i3  ~1.2%  sample 11999
            101170856, //          i4  ~1.2%  sample 11999
            99956806, //           i5  ~1.2%  sample 11999
            101156287, //          i6  ~1.2%  sample 11999
            99942412, //           i7  ~1.2%  sample 11999  -> count 8
            101841317, //          i8  ~1.9%  sample 18999
            99906332, //           i9  ~1.9%  sample 18999
            101804552, //          i10 ~1.9%  sample 18999
            99870266, //           i11 ~1.9%  sample 18999
            101767801, //          i12 ~1.9%  sample 18999  (ratio not yet > 1.25)
            99834213, //           i13 ~1.9%  sample 18999  -> OPENS (relative)
            100882472, //          i14 ~1.05% sample 10499  -> CLOSES
            99823207, //           i15 ~1.05% sample 10499
            100871350 //           i16 ~1.05% sample 10499
        ];

        _observeAt(100000000); // seed at 1e8, no sample

        // -- baseline: 8 calm samples, EWMAs pinned at 12_000, ratio 1.0 --
        for (uint256 i = 0; i < 8; ++i) {
            assertTrue(_tick(prices[i]));
        }
        assertEq(tracker.sampleCount(ATOM), tracker.MIN_SAMPLES_LIVE()); // exactly 8
        (uint128 s8, uint128 l8) = tracker.ewmaOf(ATOM);
        assertEq(uint256(s8), 12_000);
        assertEq(uint256(l8), 12_000);
        assertFalse(tracker.isVolatile(ATOM)); // calm, ratio 1.0

        // -- burst: first five 1.9% samples still under the 1.25 ratio --
        for (uint256 i = 8; i < 13; ++i) {
            assertTrue(_tick(prices[i]));
        }
        assertFalse(tracker.isVolatile(ATOM)); // ratio still <= 1.25 at i12

        // -- sixth burst sample crosses the ratio: window OPENS --
        assertTrue(_tick(prices[13]));
        (uint128 sB, uint128 lB) = tracker.ewmaOf(ATOM);
        assertEq(uint256(sB), 15_856); // exact shift math
        assertEq(uint256(lB), 12_628);
        assertTrue(uint256(sB) * 4 > uint256(lB) * 5); // ratio > 1.25
        // Proven RELATIVE, not absolute: the latest saved move is below 2%.
        assertLt(tracker.latestVolatility(ATOM), tracker.SPIKE_ABS_MOVE());
        assertTrue(tracker.isVolatile(ATOM));

        // -- decay: one small move drags the fast arm back under the ratio --
        assertTrue(_tick(prices[14]));
        (uint128 sD, uint128 lD) = tracker.ewmaOf(ATOM);
        assertEq(uint256(sD), 15_187); // exact shift math
        assertEq(uint256(lD), 12_595);
        assertFalse(uint256(sD) * 4 > uint256(lD) * 5); // ratio back <= 1.25
        assertFalse(tracker.isVolatile(ATOM));

        // further calm samples keep it closed
        assertTrue(_tick(prices[15]));
        assertTrue(_tick(prices[16]));
        assertFalse(tracker.isVolatile(ATOM));
    }

    /// Warm-up guard: with only 7 live samples the relative arm is silent even
    /// though the EWMA ratio already exceeds 1.25 (all moves sub-2%, so the
    /// absolute arm is silent too).
    function test_RelativeArm_WarmupGuard_SilentBelowMinSamples() public {
        // seed 1e8; sample1 ~1.0% seeds the EWMAs low, then a 1.9% rising burst.
        uint256[7] memory prices = [
            uint256(101000000), // 1.0%  sample 10000 (low seed)
            99081000, //           1.9%  sample 19000
            100963539, //          1.9%  sample 19000
            99045232, //           1.9%  sample 18999
            100927091, //          1.9%  sample 18999
            99009477, //           1.9%  sample 18999
            100890657 //           1.9%  sample 18999  -> count 7
        ];
        _observeAt(100000000); // seed
        for (uint256 i = 0; i < 7; ++i) {
            assertTrue(_tick(prices[i]));
        }
        assertEq(tracker.sampleCount(ATOM), 7);
        assertLt(uint256(7), uint256(tracker.MIN_SAMPLES_LIVE())); // 7 < 8

        // Ratio WOULD fire, but count < MIN_SAMPLES_LIVE gates it.
        (uint128 ewShort, uint128 ewLong) = tracker.ewmaOf(ATOM);
        assertTrue(uint256(ewShort) * 4 > uint256(ewLong) * 5); // ratio > 1.25
        assertLt(tracker.latestVolatility(ATOM), tracker.SPIKE_ABS_MOVE()); // sub-2%
        assertFalse(tracker.isVolatile(ATOM)); // silent: relative arm gated
    }

    // ---- Staleness gate ----

    /// An open window (absolute arm) goes closed once no qualifying save lands
    /// within STALENESS_GATE_S, and a fresh qualifying save re-opens it.
    function test_StalenessGate_ClosesThenReopens() public {
        _observeAt(BASE); // seed 1000
        assertTrue(_tick(1020e18)); // +2% => volatile (absolute)
        assertTrue(tracker.isVolatile(ATOM));

        // 49h with no new save -> past the 48h horizon -> closed.
        skip(49 hours);
        assertFalse(tracker.isVolatile(ATOM));

        // A fresh >=2% save re-opens it (interval already elapsed).
        oracle.setPrice(ATOM, 1050e18); // 1020 -> 1050 = ~2.94% => >= 2%
        assertTrue(tracker.observe(ATOM));
        assertTrue(tracker.isVolatile(ATOM));
    }

    // ---- anyVolatile OR across assets ----

    function test_AnyVolatile_OrsAcrossAssets() public {
        // ATOM goes volatile (absolute arm), OSMO stays flat/unsampled.
        _observeAt(BASE);
        assertTrue(_tick(1020e18)); // +2% => volatile

        bytes32[] memory assets = new bytes32[](2);
        assets[0] = OSMO;
        assets[1] = ATOM;
        assertTrue(tracker.anyVolatile(assets));

        bytes32[] memory none = new bytes32[](1);
        none[0] = OSMO;
        assertFalse(tracker.anyVolatile(none));
    }

    // -----------------------------------------------------------------
    // Ring wraparound: count caps at 48, running sum == tail-48 sum
    // -----------------------------------------------------------------

    function test_RingWraparound_CapsAndSumMatches() public {
        uint256 stored = BASE;
        _observeAt(stored); // seed, no sample

        for (uint256 i = 0; i < 55; ++i) {
            skip(INTERVAL + 1);
            // Deterministic move, varied magnitude (2%..5%), alternating
            // direction so the price oscillates and stays well within uint128.
            // Kept a margin above the 1% floor so integer flooring of the move
            // never drops a step below MIN_SAMPLE_MOVE and skips it.
            uint256 pct = 20_000 + (i % 7) * 5_000; // 2e4 .. 5e4 (2%..5%)
            uint256 delta = (stored * pct) / 1e6;
            uint256 newPrice = (i % 2 == 0) ? stored + delta : stored - delta;
            uint256 rawSample = ((newPrice > stored ? newPrice - stored : stored - newPrice) * 1e6)
                / stored;

            assertTrue(_observeAt(newPrice));
            ref.push(rawSample);
            stored = newPrice;
        }

        assertEq(tracker.sampleCount(ATOM), 48); // saturated

        (uint256 refSum, uint256 refCnt) = _refSumTail();
        assertEq(refCnt, 48);
        (uint8 count,,, uint64 sum,) = _state(ATOM);
        assertEq(uint256(count), refCnt);
        assertEq(uint256(sum), refSum); // running sum == recomputed tail-48 sum
        assertEq(tracker.meanVolatility(ATOM), refSum / refCnt); // mean == sum/count
    }

    // -----------------------------------------------------------------
    // Oracle failure modes: never revert, never write
    // -----------------------------------------------------------------

    function test_OracleRevert_ObserveReturnsFalse_NoState() public {
        oracle.setRevert(true);
        bool sampled = tracker.observe(ATOM);
        assertFalse(sampled);
        (uint8 count,,, uint64 sum, uint128 stored) = _state(ATOM);
        assertEq(count, 0);
        assertEq(sum, 0);
        assertEq(uint256(stored), 0);
    }

    function test_OracleRevert_AfterSeed_DoesNotBrick() public {
        _observeAt(BASE); // seed
        skip(INTERVAL + 1);
        oracle.setRevert(true);
        assertFalse(tracker.observe(ATOM)); // no revert, no write
        (,,,, uint128 stored) = _state(ATOM);
        assertEq(uint256(stored), BASE);
    }

    function test_ZeroPrice_ReturnsFalse_NoState() public {
        assertFalse(_observeAt(0));
        (uint8 count,,,, uint128 stored) = _state(ATOM);
        assertEq(count, 0);
        assertEq(uint256(stored), 0);
    }

    function test_ObserveMany_TolerantAndCounts() public {
        // Seed both assets, then a >=1% move on each; a reverting oracle mid
        // batch would be skipped, but here both should sample.
        bytes32[] memory assets = new bytes32[](2);
        assets[0] = ATOM;
        assets[1] = OSMO;

        oracle.setPrice(ATOM, BASE);
        oracle.setPrice(OSMO, BASE);
        assertEq(tracker.observeMany(assets), 0); // both seed, no samples

        skip(INTERVAL + 1);
        oracle.setPrice(ATOM, 1100e18);
        oracle.setPrice(OSMO, 1100e18);
        assertEq(tracker.observeMany(assets), 2);
        assertEq(tracker.sampleCount(ATOM), 1);
        assertEq(tracker.sampleCount(OSMO), 1);
    }

    // -----------------------------------------------------------------
    // Fuzz: running sum and mean always track a reference FIFO
    // -----------------------------------------------------------------

    function testFuzz_SumAndMeanTrackReferenceFifo(uint256 seed) public {
        uint256 stored = BASE;
        oracle.setPrice(ATOM, stored);
        tracker.observe(ATOM); // seed, no sample

        uint256 steps = 20 + (seed % 45); // 20..64 steps, exercises the wrap
        for (uint256 i = 0; i < steps; ++i) {
            skip(INTERVAL + 1);
            uint256 h = uint256(keccak256(abi.encode(seed, i)));
            // 1%..20% move, always >= floor so it always records.
            uint256 pct = 10_000 + (h % 190_001);
            uint256 delta = (stored * pct) / 1e6;
            // Alternate direction; on a down move keep the price strictly > 0.
            uint256 newPrice = (h & 1 == 0) ? stored + delta : stored - delta;
            if (newPrice == 0) newPrice = stored + delta;

            uint256 rawSample =
                ((newPrice > stored ? newPrice - stored : stored - newPrice) * 1e6) / stored;
            if (rawSample < 10_000) continue; // below floor after flooring: skip both

            oracle.setPrice(ATOM, newPrice);
            bool sampled = tracker.observe(ATOM);
            assertTrue(sampled);
            ref.push(rawSample);
            stored = newPrice;
        }

        (uint256 refSum, uint256 refCnt) = _refSumTail();
        (uint8 count,,, uint64 sum,) = _state(ATOM);
        assertEq(uint256(count), refCnt);
        assertEq(uint256(sum), refSum); // sum == sum of live samples
        if (refCnt > 0) {
            assertEq(tracker.meanVolatility(ATOM), refSum / refCnt); // mean == sum/count
        }
    }
}
