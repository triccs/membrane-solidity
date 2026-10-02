// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";

contract Stage4RateToken is ERC20 {
    uint8 private immutable _tokenDecimals;

    constructor(uint8 decimals_) ERC20("Stage4 paired", "S4P") {
        _tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _tokenDecimals;
    }
}

contract Stage4CarryFactory {
    address public immutable carryLedgerImplementation;

    constructor(address implementation_) {
        carryLedgerImplementation = implementation_;
    }

    function deploy(address vault, address asset, address registry, bytes32 salt) external returns (address ledger) {
        ledger = Clones.cloneDeterministic(carryLedgerImplementation, salt);
        CuratorCarryLedger(ledger).initialize(vault, asset, registry);
    }
}

contract CuratorRateStage4Test is Test {
    uint256 private constant WAD = 1e18;
    uint256 private constant EXPOSURE = 1_000_000e18;
    address private constant VENUE = address(0xBEEF);

    Stage4RateToken private asset;
    CuratorCarryLedger private implementation;
    Stage4CarryFactory private factory;

    function setUp() public {
        vm.warp(30 days);
        asset = new Stage4RateToken(6);
        implementation = new CuratorCarryLedger();
        factory = new Stage4CarryFactory(address(implementation));
    }

    function test_T1PartialOverlapSumsNativeBeforeFinalDivisionAndO1CapsEconomics() public {
        CuratorCarryLedger ledger = _ledger(bytes32("partial-overlap"));
        CuratorRateIndex index = new CuratorRateIndex(address(this));
        uint64 started = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 8e16);
        ledger.recordVenueSupply(VENUE, 1, 0, 1, 1);

        vm.warp(uint256(started) + 28 days);
        uint256 realizedYield = 100_000e6;
        ledger.recordVenueWithdrawal(VENUE, realizedYield + 1, 1, 1, 1);
        _refresh(index, ledger, 5e16);

        (
            ,,
            uint256 cap,
            uint256 rawRate,
            uint256 observedRate,
            uint64 lastRealizedAt,
            uint64 asOf,
            uint64 windowStart,
            uint256 fundedNative,
            uint256 exposureSeconds
        ) = index.publishedRateState(address(this));
        uint256 expectedFunded = realizedYield / 2;
        uint256 expectedExposureSeconds = EXPOSURE * 14 days;
        uint256 expectedRaw = expectedFunded * 1e12 * 365 days * WAD / expectedExposureSeconds;
        assertEq(cap, 5e16);
        assertEq(fundedNative, expectedFunded, "partial interval native amount");
        assertEq(exposureSeconds, expectedExposureSeconds);
        assertEq(rawRate, expectedRaw, "raw telemetry");
        assertGt(rawRate, cap);
        assertEq(observedRate, cap, "economic rate not capped");
        assertEq(lastRealizedAt, block.timestamp);
        assertEq(asOf, block.timestamp);
        assertEq(windowStart, block.timestamp - 14 days);

        (uint256 live, uint256 indexedAum, uint256 band,,) = index.vaultState(address(this));
        assertEq(live, EXPOSURE);
        assertEq(indexedAum, EXPOSURE);
        assertEq(band, index.bandForRate(cap));
    }

    function test_K1HoldsThroughDaySevenThenDecaysOneSecondAtATimeToZero() public {
        CuratorCarryLedger ledger = _ledger(bytes32("stale-decay"));
        CuratorRateIndex index = new CuratorRateIndex(address(this));
        uint64 started = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 1);
        ledger.recordVenueSupply(VENUE, 1, 0, 1, 1);
        vm.warp(uint256(started) + 14 days);
        uint256 realizedYield = 14_000e6;
        ledger.recordVenueWithdrawal(VENUE, realizedYield + 1, 1, 1, 1);
        uint64 receiptAt = started + 14 days;
        _refresh(index, ledger, type(uint256).max);
        (,,, uint256 initialRaw,,,,,,) = index.publishedRateState(address(this));

        vm.warp(uint256(receiptAt) + 7 days);
        _refresh(index, ledger, type(uint256).max);
        (,,, uint256 heldRaw,,, uint64 heldAsOf,, uint256 heldFunded,) = index.publishedRateState(address(this));
        assertEq(heldAsOf, receiptAt, "exact day seven must remain frozen");
        assertEq(heldRaw, initialRaw);
        assertEq(heldFunded, realizedYield);

        vm.warp(uint256(receiptAt) + 7 days + 1);
        _refresh(index, ledger, type(uint256).max);
        (,,, uint256 decayedRaw,,, uint64 decayedAsOf,, uint256 decayedFunded,) =
            index.publishedRateState(address(this));
        uint256 expectedFunded = realizedYield * (14 days - 1) / 14 days;
        assertEq(decayedAsOf, receiptAt + 1);
        assertEq(decayedFunded, expectedFunded);
        assertLt(decayedRaw, heldRaw);

        vm.warp(uint256(receiptAt) + 21 days);
        _refresh(index, ledger, type(uint256).max);
        (,,, uint256 zeroRaw, uint256 zeroEconomic,, uint64 zeroAsOf,, uint256 zeroFunded,) =
            index.publishedRateState(address(this));
        assertEq(zeroAsOf, receiptAt + 14 days);
        assertEq(zeroFunded, 0);
        assertEq(zeroRaw, 0);
        assertEq(zeroEconomic, 0);
    }

    function test_B1ExactDaySevenMissingSealZerosButValidSealWins() public {
        uint64 started = uint64(block.timestamp);
        CuratorCarryLedger missing = _ledger(bytes32("missing-seal"));
        CuratorRateIndex missingIndex = new CuratorRateIndex(address(this));
        missing.recordExposureCheckpoint(0, EXPOSURE);
        missingIndex.recordFirstDrawBootstrap(address(this), address(missing), 7e16);
        missingIndex.recordFirstDrawBootstrap(address(this), address(missing), 99e16);
        (, uint256 immutableBootstrap,,,,,,,,) = missingIndex.publishedRateState(address(this));
        assertEq(immutableBootstrap, 7e16, "idempotent replay replaced first-draw snapshot");
        assertEq(missingIndex.ordinaryRate(address(this)), 7e16);
        vm.warp(uint256(started) + 7 days - 1);
        CuratorRateIndex lateIndex = new CuratorRateIndex(address(this));
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorRateIndex.BootstrapNotAtFirstDraw.selector, started, uint64(started + 7 days - 1)
            )
        );
        lateIndex.recordFirstDrawBootstrap(address(this), address(missing), 99e16);
        assertTrue(missingIndex.beginRateRefresh(address(this), address(missing), 9e16));
        (,,,, uint256 beforeExpiry,,,,,) = missingIndex.publishedRateState(address(this));
        assertEq(beforeExpiry, 7e16);
        vm.warp(uint256(started) + 7 days);
        assertEq(missingIndex.ordinaryRate(address(this)), 0, "unsealed bootstrap survived exact day seven");
        (,, uint256 staleBand,,) = missingIndex.vaultState(address(this));
        assertEq(staleBand, missingIndex.bandForRate(7e16), "time-only expiry unexpectedly mutated membership");
        (uint256 live,,, uint256 eligible) = missing.maturityStateAt(uint64(block.timestamp));
        missingIndex.syncVault(address(this), live, eligible, missingIndex.ordinaryRate(address(this)));
        (,, uint256 resyncedBand,,) = missingIndex.vaultState(address(this));
        assertEq(resyncedBand, 0, "Registry resync did not apply expired authority");
        assertTrue(missingIndex.beginRateRefresh(address(this), address(missing), 9e16));
        (,,,, uint256 atExpiry,,,,,) = missingIndex.publishedRateState(address(this));
        assertEq(atExpiry, 0, "missing receipt retained bootstrap at day seven");

        vm.warp(60 days);
        started = 60 days;
        CuratorCarryLedger sealedLedger = _ledger(bytes32("sealed-at-boundary"));
        CuratorRateIndex sealedIndex = new CuratorRateIndex(address(this));
        sealedLedger.recordExposureCheckpoint(0, EXPOSURE);
        sealedIndex.recordFirstDrawBootstrap(address(this), address(sealedLedger), 7e16);
        sealedLedger.recordVenueSupply(VENUE, 1, 0, 1, 1);
        vm.warp(uint256(started) + 7 days);
        sealedLedger.recordVenueWithdrawal(VENUE, 1000e6 + 1, 1, 1, 1);
        _refresh(sealedIndex, sealedLedger, type(uint256).max);
        (,,, uint256 rawRate, uint256 economicRate, uint64 lastRealizedAt,,,,) =
            sealedIndex.publishedRateState(address(this));
        assertEq(lastRealizedAt, started + 7 days);
        assertGt(rawRate, 0);
        assertEq(economicRate, rawRate, "day-seven receipt lost to bootstrap expiry");
        assertEq(sealedIndex.ordinaryRate(address(this)), economicRate);
        assertEq(sealedIndex.rawVenueRate(address(this)), rawRate);
    }

    function test_BootstrapRecordedIsAuthNeutralAndPermanentAfterExpiry() public {
        CuratorCarryLedger ledger = _ledger(bytes32("bootstrap-recorded"));
        CuratorRateIndex index = new CuratorRateIndex(address(this));
        address reader = address(0xB007);

        vm.prank(reader);
        assertFalse(index.bootstrapRecorded(address(this)));
        uint64 started = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 7e16);
        vm.prank(reader);
        assertTrue(index.bootstrapRecorded(address(this)));

        ledger.recordExposureCheckpoint(EXPOSURE, 0);
        vm.warp(uint256(started) + 7 days);
        assertEq(index.ordinaryRate(address(this)), 0);
        vm.prank(reader);
        assertTrue(index.bootstrapRecorded(address(this)), "expiry or full retirement re-granted first draw");
    }

    function test_R1FragmentPartitionWithSameIntervalProducesSameRate() public {
        CuratorCarryLedger whole = _ledger(bytes32("whole"));
        CuratorCarryLedger split = _ledger(bytes32("split"));
        CuratorRateIndex wholeIndex = new CuratorRateIndex(address(this));
        CuratorRateIndex splitIndex = new CuratorRateIndex(address(this));
        address venue2 = address(0xCAFE);
        uint64 started = uint64(block.timestamp);
        whole.recordExposureCheckpoint(0, EXPOSURE);
        split.recordExposureCheckpoint(0, EXPOSURE);
        wholeIndex.recordFirstDrawBootstrap(address(this), address(whole), 1);
        splitIndex.recordFirstDrawBootstrap(address(this), address(split), 1);
        whole.recordVenueSupply(VENUE, 2, 0, 2, 2);
        split.recordVenueSupply(VENUE, 1, 0, 1, 1);
        split.recordVenueSupply(venue2, 1, 0, 1, 1);

        vm.warp(uint256(started) + 14 days);
        whole.recordVenueWithdrawal(VENUE, 1000e6 + 2, 2, 2, 2);
        split.recordVenueWithdrawal(VENUE, 400e6 + 1, 1, 1, 1);
        split.recordVenueWithdrawal(venue2, 600e6 + 1, 1, 1, 1);
        _refresh(wholeIndex, whole, type(uint256).max);
        _refresh(splitIndex, split, type(uint256).max);
        (,,, uint256 wholeRaw, uint256 wholeEconomic,,,, uint256 wholeFunded,) =
            wholeIndex.publishedRateState(address(this));
        (,,, uint256 splitRaw, uint256 splitEconomic,,,, uint256 splitFunded,) =
            splitIndex.publishedRateState(address(this));
        assertEq(splitFunded, wholeFunded);
        assertEq(splitRaw, wholeRaw);
        assertEq(splitEconomic, wholeEconomic);
    }

    function test_NativeZeroSixAndEighteenDecimalsAnnualizeToSameCanonicalRate() public {
        Stage4RateToken asset0 = new Stage4RateToken(0);
        Stage4RateToken asset18 = new Stage4RateToken(18);
        CuratorCarryLedger ledger0 = CuratorCarryLedger(
            factory.deploy(address(this), address(asset0), address(this), bytes32("rate-decimals-0"))
        );
        CuratorCarryLedger ledger6 = _ledger(bytes32("rate-decimals-6"));
        CuratorCarryLedger ledger18 = CuratorCarryLedger(
            factory.deploy(address(this), address(asset18), address(this), bytes32("rate-decimals-18"))
        );
        CuratorRateIndex index0 = new CuratorRateIndex(address(this));
        CuratorRateIndex index6 = new CuratorRateIndex(address(this));
        CuratorRateIndex index18 = new CuratorRateIndex(address(this));
        uint256 canonicalExposure = 1000e18;
        uint64 started = uint64(block.timestamp);

        ledger0.recordExposureCheckpoint(0, canonicalExposure);
        ledger6.recordExposureCheckpoint(0, canonicalExposure);
        ledger18.recordExposureCheckpoint(0, canonicalExposure);
        index0.recordFirstDrawBootstrap(address(this), address(ledger0), 1);
        index6.recordFirstDrawBootstrap(address(this), address(ledger6), 1);
        index18.recordFirstDrawBootstrap(address(this), address(ledger18), 1);
        ledger0.recordVenueSupply(VENUE, 1, 0, 1, 1);
        ledger6.recordVenueSupply(VENUE, 1, 0, 1, 1);
        ledger18.recordVenueSupply(VENUE, 1, 0, 1, 1);

        vm.warp(uint256(started) + 14 days);
        ledger0.recordVenueWithdrawal(VENUE, 27, 1, 1, 1);
        ledger6.recordVenueWithdrawal(VENUE, 26e6 + 1, 1, 1, 1);
        ledger18.recordVenueWithdrawal(VENUE, 26e18 + 1, 1, 1, 1);
        _refresh(index0, ledger0, type(uint256).max);
        _refresh(index6, ledger6, type(uint256).max);
        _refresh(index18, ledger18, type(uint256).max);

        (,,, uint256 raw0,,,,,,) = index0.publishedRateState(address(this));
        (,,, uint256 raw6,,,,,,) = index6.publishedRateState(address(this));
        (,,, uint256 raw18,,,,,,) = index18.publishedRateState(address(this));
        assertEq(ledger0.assetScale(), 1e18);
        assertEq(ledger6.assetScale(), 1e12);
        assertEq(ledger18.assetScale(), 1);
        assertEq(raw0, raw6);
        assertEq(raw6, raw18);
    }

    function test_RefreshPagesFreezeUpperBoundAtThirtyTwoPerCall() public {
        CuratorCarryLedger ledger = _ledger(bytes32("pages"));
        CuratorRateIndex index = new CuratorRateIndex(address(this));
        uint64 started = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 1);
        for (uint256 i; i < 34; ++i) {
            ledger.recordVenueSupply(address(uint160(100 + i)), 1, 0, 1, 1);
        }
        vm.warp(uint256(started) + 1 days);
        for (uint256 i; i < 33; ++i) {
            ledger.recordVenueWithdrawal(address(uint160(100 + i)), 2, 1, 1, 1);
        }

        assertFalse(index.beginRateRefresh(address(this), address(ledger), type(uint256).max));
        uint256 priorAuthority = index.ordinaryRate(address(this));
        assertEq(priorAuthority, 1);
        ledger.recordVenueWithdrawal(address(uint160(133)), 2, 1, 1, 1);
        vm.warp(uint256(started) + 7 days);
        assertEq(index.ordinaryRate(address(this)), 0, "starting refresh extended bootstrap grace");
        (bool finalized, uint256 cursor) = index.continueRateRefresh(address(this), 32);
        assertFalse(finalized);
        assertEq(index.ordinaryRate(address(this)), 0, "partial page renewed bootstrap authority");
        assertEq(cursor, 32);
        (finalized, cursor) = index.continueRateRefresh(address(this), 32);
        assertTrue(finalized);
        assertEq(cursor, 33, "refresh escaped frozen upper bound");
        (,,,,,,,, uint256 firstFunded,) = index.publishedRateState(address(this));
        assertEq(firstFunded, 33);

        _refresh(index, ledger, type(uint256).max);
        (,,,,,,,, uint256 secondFunded,) = index.publishedRateState(address(this));
        assertEq(secondFunded, 34);
    }

    function test_RefreshStartsAtFirstPossiblyOverlappingReceipt() public {
        CuratorCarryLedger ledger = _ledger(bytes32("lower-bound"));
        CuratorRateIndex index = new CuratorRateIndex(address(this));
        uint64 started = uint64(block.timestamp);
        address venue2 = address(0xCAFE);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 1);
        ledger.recordVenueSupply(VENUE, 1, 0, 1, 1);
        vm.warp(uint256(started) + 1 days);
        ledger.recordVenueWithdrawal(VENUE, 2, 1, 1, 1);
        ledger.recordVenueSupply(venue2, 1, 0, 1, 1);
        vm.warp(uint256(started) + 16 days);
        ledger.recordVenueWithdrawal(venue2, 16, 1, 1, 1);

        assertFalse(index.beginRateRefresh(address(this), address(ledger), type(uint256).max));
        (,,, uint256 cursor, uint256 upper,,) = index.rateRefreshState(address(this));
        assertEq(cursor, 1, "lifetime history was not skipped");
        assertEq(upper, 2);
        (bool finalized, uint256 next) = index.continueRateRefresh(address(this), 32);
        assertTrue(finalized);
        assertEq(next, 2);
        (,,,,,,,, uint256 fundedNative,) = index.publishedRateState(address(this));
        assertEq(fundedNative, 14);
    }

    function test_DelayedPagedRefreshAtReceiptPlusSevenDaysKeepsFrozenWindow() public {
        (CuratorCarryLedger exactLedger, CuratorRateIndex exactIndex) =
            _heterogeneousPagedReceipt(bytes32("delay-exact"));
        uint64 exactReceipt = exactLedger.rawObservationLotAt(32).observationTo;
        assertFalse(exactIndex.beginRateRefresh(address(this), address(exactLedger), type(uint256).max));
        (bool finalized,) = exactIndex.continueRateRefresh(address(this), 32);
        assertFalse(finalized);
        vm.warp(uint256(exactReceipt) + 7 days);
        (finalized,) = exactIndex.continueRateRefresh(address(this), 32);
        assertTrue(finalized, "exact receipt+7d must retain the frozen K1 window");
        (,,,,,, uint64 exactAsOf,,,) = exactIndex.publishedRateState(address(this));
        assertEq(exactAsOf, exactReceipt);
    }

    function test_DelayedPagedRefreshAtReceiptPlusSevenDaysOneSecondRestartsFromScratch() public {
        (CuratorCarryLedger shiftedLedger, CuratorRateIndex shiftedIndex) =
            _heterogeneousPagedReceipt(bytes32("delay-plus-one"));
        uint64 shiftedReceipt = shiftedLedger.rawObservationLotAt(32).observationTo;
        assertFalse(shiftedIndex.beginRateRefresh(address(this), address(shiftedLedger), type(uint256).max));
        (bool finalized,) = shiftedIndex.continueRateRefresh(address(this), 32);
        assertFalse(finalized);
        vm.warp(uint256(shiftedReceipt) + 7 days + 1);
        (finalized,) = shiftedIndex.continueRateRefresh(address(this), 32);
        assertFalse(finalized, "receipt+7d+1 published the stale frozen window");
        _finishActive(shiftedIndex);
        (,,,,,, uint64 shiftedAsOf,, uint256 shiftedFunded,) = shiftedIndex.publishedRateState(address(this));
        uint256 overlap = 14 days - 1;
        uint256 expectedShifted = 16 * (100 * overlap / 28 days) + 17 * (100 * overlap / 21 days);
        assertEq(shiftedAsOf, shiftedReceipt + 1);
        assertEq(shiftedFunded, expectedShifted, "heterogeneous lots were not recomputed from scratch");
    }

    function test_DelayedPagedRefreshAtReceiptPlusTwentyOneDaysExpiresFromScratch() public {
        (CuratorCarryLedger expiredLedger, CuratorRateIndex expiredIndex) =
            _heterogeneousPagedReceipt(bytes32("delay-expired"));
        uint64 expiredReceipt = expiredLedger.rawObservationLotAt(32).observationTo;
        assertFalse(expiredIndex.beginRateRefresh(address(this), address(expiredLedger), type(uint256).max));
        (bool finalized,) = expiredIndex.continueRateRefresh(address(this), 32);
        assertFalse(finalized);
        vm.warp(uint256(expiredReceipt) + 21 days);
        (finalized,) = expiredIndex.continueRateRefresh(address(this), 32);
        assertFalse(finalized, "receipt+21d published the stale frozen window");
        _finishActive(expiredIndex);
        (,,, uint256 expiredRaw,, uint64 lastMeasured, uint64 expiredAsOf,, uint256 expiredFunded,) =
            expiredIndex.publishedRateState(address(this));
        assertEq(lastMeasured, expiredReceipt, "restart lost the proven measurable receipt");
        assertEq(expiredAsOf, expiredReceipt + 14 days);
        assertEq(expiredFunded, 0);
        assertEq(expiredRaw, 0);
    }

    function test_LaterReceiptDuringPaginationRestartsAndExpandsFrozenUpper() public {
        (CuratorCarryLedger ledger, CuratorRateIndex index) = _heterogeneousPagedReceipt(bytes32("append-during-page"));
        uint64 receiptAt = ledger.rawObservationLotAt(32).observationTo;
        assertFalse(index.beginRateRefresh(address(this), address(ledger), type(uint256).max));
        (bool finalized,) = index.continueRateRefresh(address(this), 32);
        assertFalse(finalized);

        address appendedVenue = address(0xA990);
        ledger.recordVenueSupply(appendedVenue, 1, 0, 1, 1);
        vm.warp(uint256(receiptAt) + 7 days + 1);
        ledger.recordVenueWithdrawal(appendedVenue, 101, 1, 1, 1);
        (finalized,) = index.continueRateRefresh(address(this), 32);
        assertFalse(finalized, "later receipt was omitted by a stale frozen publication");
        (bool active, uint64 restartedAsOf,, uint256 cursor, uint256 upper,,) = index.rateRefreshState(address(this));
        assertTrue(active);
        assertEq(restartedAsOf, block.timestamp);
        assertEq(cursor, 0);
        assertEq(upper, 34, "restart did not adopt the newly frozen receipt upper bound");

        _finishActive(index);
        (,,,,,,,, uint256 funded,) = index.publishedRateState(address(this));
        uint256 oldOverlap = 7 days - 1;
        uint256 expected = 16 * (100 * oldOverlap / 28 days) + 17 * (100 * oldOverlap / 21 days) + 100;
        assertEq(funded, expected);
    }

    function test_ZeroDurationReceiptDoesNotEndBootstrapAuthority() public {
        CuratorCarryLedger ledger = _ledger(bytes32("zero-duration"));
        CuratorRateIndex index = new CuratorRateIndex(address(this));
        uint64 drawAt = uint64(block.timestamp);
        ledger.recordVenueSupply(VENUE, 1, 0, 1, 1);
        ledger.recordVenueWithdrawal(VENUE, 2, 1, 1, 1);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 7e16);

        _refresh(index, ledger, type(uint256).max);
        (,,,,, uint64 lastRealizedAt,,,,) = index.publishedRateState(address(this));
        assertEq(lastRealizedAt, 0, "zero-duration lot established observed authority");
        assertEq(index.ordinaryRate(address(this)), 7e16);
        vm.warp(uint256(drawAt) + 7 days - 1);
        assertEq(index.ordinaryRate(address(this)), 7e16);
        vm.warp(uint256(drawAt) + 7 days);
        assertEq(index.ordinaryRate(address(this)), 0);
    }

    function test_PositiveDurationZeroExposureReceiptDoesNotEndBootstrapAuthority() public {
        CuratorCarryLedger ledger = _ledger(bytes32("zero-exposure"));
        CuratorRateIndex index = new CuratorRateIndex(address(this));
        ledger.recordVenueSupply(VENUE, 1, 0, 1, 1);
        vm.warp(block.timestamp + 1 days);
        ledger.recordVenueWithdrawal(VENUE, 2, 1, 1, 1);
        uint64 drawAt = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 8e16);

        _refresh(index, ledger, type(uint256).max);
        (,,,,, uint64 lastRealizedAt,,,,) = index.publishedRateState(address(this));
        assertEq(lastRealizedAt, 0, "zero-exposure lot established observed authority");
        assertEq(index.ordinaryRate(address(this)), 8e16);
        vm.warp(uint256(drawAt) + 7 days - 1);
        assertEq(index.ordinaryRate(address(this)), 8e16);
        vm.warp(uint256(drawAt) + 7 days);
        assertEq(index.ordinaryRate(address(this)), 0);
    }

    function test_MeasurableReceiptEndsBootstrapEvenWhenProratedNativeFloorsToZero() public {
        CuratorCarryLedger ledger = _ledger(bytes32("valid-zero-proration"));
        CuratorRateIndex index = new CuratorRateIndex(address(this));
        uint64 started = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 9e16);
        ledger.recordVenueSupply(VENUE, 1, 0, 1, 1);
        vm.warp(uint256(started) + 28 days);
        ledger.recordVenueWithdrawal(VENUE, 2, 1, 1, 1);

        _refresh(index, ledger, type(uint256).max);
        (,,, uint256 rawRate, uint256 observedRate, uint64 lastRealizedAt,,, uint256 funded,) =
            index.publishedRateState(address(this));
        assertEq(funded, 0, "partial native amount did not floor to zero");
        assertEq(rawRate, 0);
        assertEq(observedRate, 0);
        assertEq(lastRealizedAt, block.timestamp, "measurable zero-proration lot did not seal");
        assertEq(index.ordinaryRate(address(this)), 0);
    }

    function _heterogeneousPagedReceipt(bytes32 salt)
        private
        returns (CuratorCarryLedger ledger, CuratorRateIndex index)
    {
        ledger = _ledger(salt);
        index = new CuratorRateIndex(address(this));
        uint64 started = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, EXPOSURE);
        index.recordFirstDrawBootstrap(address(this), address(ledger), 1);
        for (uint256 i; i < 16; ++i) {
            ledger.recordVenueSupply(address(uint160(0x1000 + i)), 1, 0, 1, 1);
        }
        vm.warp(uint256(started) + 7 days);
        for (uint256 i = 16; i < 33; ++i) {
            ledger.recordVenueSupply(address(uint160(0x1000 + i)), 1, 0, 1, 1);
        }
        vm.warp(uint256(started) + 28 days);
        for (uint256 i; i < 33; ++i) {
            ledger.recordVenueWithdrawal(address(uint160(0x1000 + i)), 101, 1, 1, 1);
        }
    }

    function _finishActive(CuratorRateIndex index) private {
        bool finalized;
        while (!finalized) (finalized,) = index.continueRateRefresh(address(this), 32);
    }

    function _ledger(bytes32 salt) private returns (CuratorCarryLedger) {
        return CuratorCarryLedger(factory.deploy(address(this), address(asset), address(this), salt));
    }

    function _refresh(CuratorRateIndex index, CuratorCarryLedger ledger, uint256 obligationCap) private {
        bool finalized = index.beginRateRefresh(address(this), address(ledger), obligationCap);
        while (!finalized) (finalized,) = index.continueRateRefresh(address(this), 32);
    }
}
