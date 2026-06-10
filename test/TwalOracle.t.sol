// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TwalOracle, ITwalOracle} from "../contracts/TwalOracle.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

contract TwalOracleTest is Test {
    TwalOracle internal twal;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant WRITER = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant CAROL = address(0x3333);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant OSMO = bytes32("OSMO");

    // Convenience: BUFFER_CAP local copy.
    uint256 internal BUFFER_CAP;
    uint256 internal BUCKET_S;

    function setUp() public {
        twal = new TwalOracle(OWNER, GOV);
        BUFFER_CAP = twal.BUFFER_CAP();
        BUCKET_S = twal.SAMPLE_BUCKET_S();

        vm.startPrank(OWNER);
        twal.registerAsset(ATOM);
        twal.addWriter(WRITER);
        vm.stopPrank();

        // Ensure block.timestamp is large enough to do lookbacks.
        vm.warp(10_000_000); // > BUFFER_CAP * BUCKET_S so cutoff math is safe.
    }

    // -----------------------------------------------------------------
    // Constructor / admin
    // -----------------------------------------------------------------

    function test_Constructor_SetsOwnerAndGovernance() public view {
        assertEq(twal.owner(), OWNER);
        assertEq(twal.governance(), GOV);
    }

    function test_RegisterAsset_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        twal.registerAsset(OSMO);
    }

    function test_RegisterAsset_HappyPath() public {
        vm.prank(OWNER);
        twal.registerAsset(OSMO);
        assertTrue(twal.assetRegistered(OSMO));
    }

    function test_RegisterAsset_RejectsDuplicate() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.AssetAlreadyRegistered.selector, ATOM));
        twal.registerAsset(ATOM);
    }

    function test_AddWriter_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        twal.addWriter(CAROL);
    }

    function test_AddWriter_RejectsZero() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        twal.addWriter(address(0));
    }

    function test_AddWriter_RejectsDuplicate() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.WriterAlreadySet.selector, WRITER));
        twal.addWriter(WRITER);
    }

    function test_RemoveWriter_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        twal.removeWriter(WRITER);
    }

    function test_RemoveWriter_HappyPath() public {
        vm.prank(OWNER);
        twal.removeWriter(WRITER);
        assertFalse(twal.isWriter(WRITER));
    }

    function test_RemoveWriter_RejectsMissing() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.WriterNotSet.selector, BOB));
        twal.removeWriter(BOB);
    }

    // -----------------------------------------------------------------
    // recordObservation — auth gate
    // -----------------------------------------------------------------

    function test_RecordObservation_Writer_HappyPath() public {
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 1_000e18);
        assertEq(twal.count(ATOM), 1);
        assertEq(twal.head(ATOM), 0);
        TwalOracle.Observation memory o = twal.observationAt(ATOM, 0);
        assertEq(o.timestamp, uint64(block.timestamp));
        assertEq(o.liquidity, uint192(1_000e18));
    }

    function test_RecordObservation_Owner_Authorized() public {
        vm.prank(OWNER);
        twal.recordObservation(ATOM, 500e18);
        assertEq(twal.count(ATOM), 1);
    }

    function test_RecordObservation_Governance_Authorized() public {
        vm.prank(GOV);
        twal.recordObservation(ATOM, 500e18);
        assertEq(twal.count(ATOM), 1);
    }

    function test_RecordObservation_RejectsNonWriter() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.NotWriter.selector, BOB));
        twal.recordObservation(ATOM, 1_000e18);
    }

    function test_RecordObservation_RejectsUnregisteredAsset() public {
        vm.prank(WRITER);
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.AssetNotRegistered.selector, OSMO));
        twal.recordObservation(OSMO, 1_000e18);
    }

    function test_RecordObservation_RejectsLiquidityOverflow() public {
        uint256 tooBig = uint256(type(uint192).max) + 1;
        vm.prank(WRITER);
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.LiquidityOverflow.selector, tooBig));
        twal.recordObservation(ATOM, tooBig);
    }

    // -----------------------------------------------------------------
    // recordObservation — bucket dedup
    // -----------------------------------------------------------------

    function test_RecordObservation_DedupSameBucket() public {
        // Align nowTs forward to the next bucket boundary so the
        // same-bucket assertion is robust regardless of the setUp warp.
        vm.warp(((block.timestamp / BUCKET_S) + 1) * BUCKET_S);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 1_000e18);
        // Stay within the same SAMPLE_BUCKET_S bucket.
        vm.warp(block.timestamp + BUCKET_S - 1);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 9_999e18);
        // Count and head unchanged.
        assertEq(twal.count(ATOM), 1);
        TwalOracle.Observation memory o = twal.observationAt(ATOM, 0);
        assertEq(o.liquidity, uint192(1_000e18));
    }

    function test_RecordObservation_AcceptsNextBucket() public {
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 1_000e18);
        // Cross a bucket boundary.
        vm.warp(block.timestamp + BUCKET_S + 1);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 2_000e18);
        assertEq(twal.count(ATOM), 2);
        assertEq(twal.head(ATOM), 1);
    }

    // -----------------------------------------------------------------
    // recordObservation — head rotation + wrap-around
    // -----------------------------------------------------------------

    function test_RecordObservation_HeadRotates() public {
        // Write 3 observations, each in a fresh bucket.
        for (uint256 i = 0; i < 3; ++i) {
            vm.warp(block.timestamp + BUCKET_S + 1);
            vm.prank(WRITER);
            twal.recordObservation(ATOM, 1_000e18 * (i + 1));
        }
        assertEq(twal.count(ATOM), 3);
        assertEq(twal.head(ATOM), 2);
    }

    function test_RecordObservation_WrapsAtBufferBoundary() public {
        // Fill the entire ring + 2 extra to verify the oldest got overwritten.
        uint256 n = BUFFER_CAP + 2;
        for (uint256 i = 0; i < n; ++i) {
            vm.warp(block.timestamp + BUCKET_S + 1);
            vm.prank(WRITER);
            // Encode the iteration index in the liquidity so we can recognize slots.
            twal.recordObservation(ATOM, (i + 1) * 1e18);
        }
        // count saturates at BUFFER_CAP.
        assertEq(twal.count(ATOM), BUFFER_CAP);
        // head wrapped to (n - 1) % BUFFER_CAP = 1.
        assertEq(twal.head(ATOM), (n - 1) % BUFFER_CAP);

        // Slot 1 has the very latest sample.
        TwalOracle.Observation memory latest = twal.observationAt(ATOM, twal.head(ATOM));
        assertEq(latest.liquidity, uint192(n * 1e18));

        // Slot 0 holds the second-to-latest (it was overwritten last cycle).
        TwalOracle.Observation memory slot0 = twal.observationAt(ATOM, 0);
        assertEq(slot0.liquidity, uint192((n - 1) * 1e18));

        // Oldest live observation is at (head + 1) % BUFFER_CAP.
        uint256 oldestIdx = (twal.head(ATOM) + 1) % BUFFER_CAP;
        TwalOracle.Observation memory oldest = twal.observationAt(ATOM, oldestIdx);
        // After n writes, the oldest live observation has index (n - BUFFER_CAP).
        // Liquidity of that observation = ((n - BUFFER_CAP) + 1) * 1e18.
        assertEq(oldest.liquidity, uint192((n - BUFFER_CAP + 1) * 1e18));
    }

    // -----------------------------------------------------------------
    // getTimeWeightedAverageLiquidity — happy paths
    // -----------------------------------------------------------------

    function test_TWAL_EmptyBufferReturnsZero() public view {
        assertEq(twal.getTimeWeightedAverageLiquidity(ATOM, 1 hours), 0);
    }

    function test_TWAL_SingleObservation() public {
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 5_000e18);
        // Walk forward into a different bucket so the lookback strictly contains
        // the observation; the single sample's weight is `now − ts`.
        vm.warp(block.timestamp + BUCKET_S + 100);
        uint256 v = twal.getTimeWeightedAverageLiquidity(ATOM, 1 hours);
        assertEq(v, 5_000e18);
    }

    function test_TWAL_MultipleObservations_HappyPath() public {
        // Three observations spaced 3600 seconds (≥ SAMPLE_BUCKET_S = 1800)
        // apart so bucket-dedup does not skip any write. Uses `skip(N)`
        // (relative-time advance) instead of `vm.warp(t0 + N)` because
        // via_ir re-reads `t0 = block.timestamp` live, breaking the latter.
        // Weights: 100 over [0,3600), 200 over [3600,7200), 300 over [7200,10800).
        // TWAL = (100+200+300)*3600 / 10800 = 200.
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 100);
        skip(3600);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 200);
        skip(3600);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 300);
        skip(3600);
        uint256 v = twal.getTimeWeightedAverageLiquidity(ATOM, 10800);
        assertEq(v, 200);
    }

    function test_TWAL_LookbackTruncatesOldest() public {
        // Same setup; lookback = 7200 truncates the oldest sample entirely.
        //   200 weighted by [3600, 7200)  ⇒ 3600
        //   300 weighted by [7200, 10800) ⇒ 3600
        // TWAL = (200+300) / 2 = 250.
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 100);
        skip(3600);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 200);
        skip(3600);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 300);
        skip(3600);
        uint256 v = twal.getTimeWeightedAverageLiquidity(ATOM, 7200);
        assertEq(v, 250);
    }

    function test_TWAL_LookbackPartiallyClipsOldest() public {
        // Two observations 3600s apart. now = 7200, lookback = 5400, cutoff = 1800.
        //   100 weighted by [1800, 3600) ⇒ 1800
        //   200 weighted by [3600, 7200) ⇒ 3600
        // TWAL = (100*1800 + 200*3600) / 5400 = 166.
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 100);
        skip(3600);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 200);
        skip(3600);
        uint256 v = twal.getTimeWeightedAverageLiquidity(ATOM, 5400);
        assertEq(v, 166);
    }

    function test_TWAL_AllObservationsBeforeCutoff_ReturnsLatest() public {
        // When all observations predate `cutoff`, only the most-recent sample
        // contributes — its weight extends from cutoff (clipped) up to nowTs.
        uint256 t0 = block.timestamp;
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 777);
        // Move far ahead so the observation is older than the lookback.
        vm.warp(t0 + 10_000);
        // lookback = 100 ⇒ cutoff = 9900, observation at t0 is well before.
        uint256 v = twal.getTimeWeightedAverageLiquidity(ATOM, 100);
        assertEq(v, 777);
    }

    function test_TWAL_FlatLiquidity_ReturnsThatValue() public {
        // Many observations, all at the same liquidity, should produce that
        // exact value irrespective of weighting.
        uint256 t0 = block.timestamp;
        for (uint256 i = 0; i < 5; ++i) {
            vm.warp(t0 + i * (BUCKET_S + 1));
            vm.prank(WRITER);
            twal.recordObservation(ATOM, 4_242);
        }
        vm.warp(t0 + 10 * (BUCKET_S + 1));
        uint256 v = twal.getTimeWeightedAverageLiquidity(ATOM, 30 days);
        assertEq(v, 4_242);
    }

    function test_TWAL_WrapAround_StillCorrect() public {
        // Fill the ring with a constant value so we can check that walking
        // backwards across the wrap boundary still produces the right average.
        for (uint256 i = 0; i < BUFFER_CAP + 5; ++i) {
            vm.warp(block.timestamp + BUCKET_S + 1);
            vm.prank(WRITER);
            twal.recordObservation(ATOM, 9_876);
        }
        uint256 v = twal.getTimeWeightedAverageLiquidity(ATOM, 30 days);
        assertEq(v, 9_876);
    }

    // -----------------------------------------------------------------
    // getTimeWeightedAverageLiquidity — revert paths
    // -----------------------------------------------------------------

    function test_TWAL_RejectsZeroLookback() public {
        vm.expectRevert(TwalOracle.ZeroLookback.selector);
        twal.getTimeWeightedAverageLiquidity(ATOM, 0);
    }

    function test_TWAL_RejectsLookbackOverflow() public {
        // Lookback > nowTs.
        vm.warp(100);
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.LookbackOverflow.selector, 200, 100));
        twal.getTimeWeightedAverageLiquidity(ATOM, 200);
    }

    function test_TWAL_RejectsUnregisteredAsset() public {
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.AssetNotRegistered.selector, OSMO));
        twal.getTimeWeightedAverageLiquidity(OSMO, 1 hours);
    }

    // -----------------------------------------------------------------
    // queryTwal — convenience wrapper at default window
    // -----------------------------------------------------------------

    function test_QueryTwal_DefaultWindow() public {
        // Single observation, queried via default window.
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 1_234);
        vm.warp(block.timestamp + 1 hours);
        assertEq(twal.queryTwal(ATOM), 1_234);
    }

    function test_QueryTwal_RejectsUnregisteredAsset() public {
        vm.expectRevert(abi.encodeWithSelector(TwalOracle.AssetNotRegistered.selector, OSMO));
        twal.queryTwal(OSMO);
    }

    function test_QueryTwal_EmptyReturnsZero() public view {
        assertEq(twal.queryTwal(ATOM), 0);
    }

    function test_QueryTwal_NowTsBelowDefaultWindow() public {
        // When `nowTs <= DEFAULT_TWAL_WINDOW_S` the cutoff should clamp to 0.
        vm.warp(1);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 42);
        vm.warp(2);
        assertEq(twal.queryTwal(ATOM), 42);
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    function test_LatestObservation_Empty() public view {
        (uint64 ts, uint192 liq) = twal.latestObservation(ATOM);
        assertEq(ts, 0);
        assertEq(liq, 0);
    }

    function test_LatestObservation_AfterWrites() public {
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 11);
        vm.warp(block.timestamp + BUCKET_S + 1);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 22);

        (uint64 ts, uint192 liq) = twal.latestObservation(ATOM);
        assertEq(ts, uint64(block.timestamp));
        assertEq(liq, 22);
    }

    function test_ObservationAt_RawSlot() public {
        vm.prank(WRITER);
        twal.recordObservation(ATOM, 42);
        TwalOracle.Observation memory o = twal.observationAt(ATOM, 0);
        assertEq(o.liquidity, uint192(42));
    }

    // -----------------------------------------------------------------
    // Config / governance plumbing
    // -----------------------------------------------------------------

    function test_ApplyConfigChange_AlwaysReverts() public {
        bytes32 fid = bytes32("twal.bogus");
        vm.prank(OWNER);
        twal.requestConfigChange(fid, abi.encode(uint256(1)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        twal.executeConfigChange(fid);
    }

    // -----------------------------------------------------------------
    // Fuzz: TWAL is bracketed by min and max observation values.
    // -----------------------------------------------------------------

    function testFuzz_TWAL_BoundedByMinMax(uint96 a, uint96 b, uint96 c) public {
        vm.assume(a > 0 && b > 0 && c > 0);
        uint256 t0 = block.timestamp;
        vm.prank(WRITER);
        twal.recordObservation(ATOM, a);
        vm.warp(t0 + BUCKET_S + 1);
        vm.prank(WRITER);
        twal.recordObservation(ATOM, b);
        vm.warp(t0 + 2 * (BUCKET_S + 1));
        vm.prank(WRITER);
        twal.recordObservation(ATOM, c);

        vm.warp(t0 + 3 * (BUCKET_S + 1));
        uint256 v = twal.getTimeWeightedAverageLiquidity(ATOM, 30 days);

        uint256 lo = a < b ? (a < c ? a : c) : (b < c ? b : c);
        uint256 hi = a > b ? (a > c ? a : c) : (b > c ? b : c);
        assertGe(v, lo);
        assertLe(v, hi);
    }

    // -----------------------------------------------------------------
    // Multi-asset isolation
    // -----------------------------------------------------------------

    function test_MultiAsset_BuffersIsolated() public {
        vm.prank(OWNER);
        twal.registerAsset(OSMO);

        vm.prank(WRITER);
        twal.recordObservation(ATOM, 100);
        vm.prank(WRITER);
        twal.recordObservation(OSMO, 999);

        assertEq(twal.count(ATOM), 1);
        assertEq(twal.count(OSMO), 1);

        TwalOracle.Observation memory atom0 = twal.observationAt(ATOM, 0);
        TwalOracle.Observation memory osmo0 = twal.observationAt(OSMO, 0);
        assertEq(atom0.liquidity, 100);
        assertEq(osmo0.liquidity, 999);
    }

    // -----------------------------------------------------------------
    // ITwalOracle ABI
    // -----------------------------------------------------------------

    function test_ITwalOracle_InterfaceAddressable() public {
        // Sanity: cast through the interface and confirm the call routes.
        ITwalOracle iface = ITwalOracle(address(twal));
        assertEq(iface.getTimeWeightedAverageLiquidity(ATOM, 1 hours), 0);
    }
}
