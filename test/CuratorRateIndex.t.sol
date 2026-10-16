// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";

contract CuratorRateIndexTest is Test {
    CuratorRateIndex internal index;

    address internal constant REGISTRY = address(0xA11CE);
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BAND_WIDTH = 1e15;
    uint256 internal constant MIN_AUM = 5e18;

    function setUp() public {
        index = new CuratorRateIndex(REGISTRY);
    }

    function _sync(address vault, uint256 aum, uint256 rate) internal {
        _syncWithEligibility(vault, aum, aum, rate);
    }

    function _syncWithEligibility(address vault, uint256 liveExposure, uint256 avoidanceEligibleExposure, uint256 rate)
        internal
    {
        vm.prank(REGISTRY);
        index.syncVault(vault, liveExposure, avoidanceEligibleExposure, rate);
    }

    function _assertScalarMatchesSlice(uint256 band, uint256 cursor) internal view {
        (bool found, address vault, uint256 liveExposure) = index.bandMemberAtOrNone(band, cursor);
        (address[] memory vaults, uint256[] memory exposures,) = index.bandMembers(band, cursor, 1);
        assertEq(found, vaults.length != 0);
        assertEq(vault, found ? vaults[0] : address(0));
        assertEq(liveExposure, found ? exposures[0] : 0);
    }

    function test_ScalarMemberMatchesSliceForPresentEmptyAndOutOfRange() public {
        _syncWithEligibility(address(1), 7e18, 0, 30 * BAND_WIDTH);
        _syncWithEligibility(address(2), 13e18, 6e18, 30 * BAND_WIDTH);
        _assertScalarMatchesSlice(30, 0);
        _assertScalarMatchesSlice(30, 1);
        _assertScalarMatchesSlice(30, 2);
        _assertScalarMatchesSlice(30, type(uint256).max);
        _assertScalarMatchesSlice(31, 0);
        _assertScalarMatchesSlice(31, type(uint256).max);
    }

    function test_ScalarMemberMatchesSliceAfterSwapPop() public {
        _sync(address(1), 7e18, 30 * BAND_WIDTH);
        _sync(address(2), 13e18, 30 * BAND_WIDTH);
        _sync(address(3), 19e18, 30 * BAND_WIDTH);
        _sync(address(2), 0, 0);
        (bool found, address replacement, uint256 exposure) = index.bandMemberAtOrNone(30, 1);
        assertTrue(found);
        assertEq(replacement, address(3));
        assertEq(exposure, 19e18);
        _assertScalarMatchesSlice(30, 0);
        _assertScalarMatchesSlice(30, 1);
        _assertScalarMatchesSlice(30, 2);
        _assertScalarMatchesSlice(30, type(uint256).max);
    }

    function testFuzz_ScalarMemberMatchesSlice(uint256 cursor, uint128 exposure) public {
        uint256 liveExposure = bound(uint256(exposure), 1, index.MAX_SUPPORTED_AUM());
        _syncWithEligibility(address(1), liveExposure, 0, 30 * BAND_WIDTH);
        _assertScalarMatchesSlice(30, 0);
        _assertScalarMatchesSlice(30, bound(cursor, 0, 2));
        _assertScalarMatchesSlice(30, cursor);
    }

    function test_ScalarMemberInvalidBandMatchesSlice() public {
        uint256 invalidBand = index.MAX_BAND_INDEX() + 1;
        bytes memory expected = abi.encodeWithSelector(CuratorRateIndex.InvalidBand.selector, invalidBand);
        vm.expectRevert(expected);
        index.bandMemberAtOrNone(invalidBand, type(uint256).max);
        vm.expectRevert(expected);
        index.bandMembers(invalidBand, type(uint256).max, 1);
    }

    function test_ConstructorRejectsZeroRegistry() public {
        vm.expectRevert(CuratorRateIndex.ZeroRegistry.selector);
        new CuratorRateIndex(address(0));
    }

    function test_SyncOnlyRegistry() public {
        vm.expectRevert(abi.encodeWithSelector(CuratorRateIndex.OnlyRegistry.selector, address(this)));
        index.syncVault(address(1), MIN_AUM, MIN_AUM, WAD);
    }

    function test_SyncRejectsZeroVaultAndOversizedAum() public {
        vm.prank(REGISTRY);
        vm.expectRevert(CuratorRateIndex.ZeroVault.selector);
        index.syncVault(address(0), MIN_AUM, MIN_AUM, WAD);

        uint256 tooLarge = index.MAX_SUPPORTED_AUM() + 1;
        vm.prank(REGISTRY);
        vm.expectRevert(abi.encodeWithSelector(CuratorRateIndex.AumTooLarge.selector, tooLarge, tooLarge - 1));
        index.syncVault(address(1), tooLarge, tooLarge, WAD);
    }

    function test_SyncRejectsAvoidanceExposureAboveLiveExposure() public {
        vm.prank(REGISTRY);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorRateIndex.AvoidanceExposureExceedsLive.selector, MIN_AUM, MIN_AUM - 1)
        );
        index.syncVault(address(1), MIN_AUM - 1, MIN_AUM, WAD);
    }

    function test_BandBoundariesRoundDownAndClamp() public view {
        assertEq(index.bandForRate(0), 0);
        assertEq(index.bandForRate(BAND_WIDTH - 1), 0);
        assertEq(index.bandForRate(BAND_WIDTH), 1);
        assertEq(index.bandForRate(44 * BAND_WIDTH + BAND_WIDTH - 1), 44);
        assertEq(index.bandForRate(10e18), 10_000);
        assertEq(index.bandForRate(type(uint256).max), 10_000);
    }

    function test_SubFloorPositiveExposureStaysReachableInActualRedemptionBand() public {
        address vault = address(0xBEEF);
        _sync(vault, MIN_AUM - 1, 7e16);

        (uint256 exactAum, uint256 indexedAum, uint256 band, bool present,) = index.vaultState(vault);
        assertEq(exactAum, MIN_AUM - 1);
        assertEq(indexedAum, 0);
        assertEq(band, 70);
        assertTrue(present);
        assertEq(index.bandMemberCount(70), 1);
        (address redemptionCandidate, uint256 redeemableAum) = index.bandMemberAt(70, 0);
        assertEq(redemptionCandidate, vault);
        assertEq(redeemableAum, MIN_AUM - 1);

        _sync(vault, MIN_AUM, 7e16);
        (exactAum, indexedAum, band, present,) = index.vaultState(vault);
        assertEq(exactAum, MIN_AUM);
        assertEq(indexedAum, MIN_AUM);
        assertEq(band, 70);
        assertTrue(present);
        assertEq(index.bandMemberCount(70), 1);

        _sync(vault, MIN_AUM - 1, 7e16);
        (exactAum, indexedAum, band, present,) = index.vaultState(vault);
        assertEq(indexedAum, 0);
        assertEq(band, 70);
        assertTrue(present);
        assertEq(index.bandMemberCount(70), 1);

        _sync(vault, 0, 7e16);
        (exactAum, indexedAum, band, present,) = index.vaultState(vault);
        assertEq(exactAum, 0);
        assertEq(indexedAum, 0);
        assertEq(band, 0);
        assertFalse(present);
        assertEq(index.bandMemberCount(70), 0);
    }

    function test_SubFloorPositiveExposureContributesZeroAvoidanceDepthAndWeight() public {
        _sync(address(0xD057), MIN_AUM - 1, 70 * BAND_WIDTH);

        (uint256 indexedAum, uint256 weightedBandAum) = index.aggregateState();
        assertEq(indexedAum, 0);
        assertEq(weightedBandAum, 0);
        (uint256 bandAum, uint256 bandWeight) = index.bandAggregate(70);
        assertEq(bandAum, 0);
        assertEq(bandWeight, 0);
        (uint256 avoidance, uint256 selectedAum) = index.avoidanceRate();
        assertEq(avoidance, 0);
        assertEq(selectedAum, 0);
    }

    function test_ExplicitAvoidanceEligibilityCanLagLiveRedemptionExposure() public {
        address vault = address(0xE11B1E);
        uint256 liveExposure = 25e18;
        _syncWithEligibility(vault, liveExposure, 0, 42 * BAND_WIDTH);

        (uint256 exactAum, uint256 indexedAum, uint256 band, bool present,) = index.vaultState(vault);
        assertEq(exactAum, liveExposure);
        assertEq(indexedAum, 0);
        assertEq(band, 42);
        assertTrue(present);
        (address candidate, uint256 redeemableAum) = index.bandMemberAt(42, 0);
        assertEq(candidate, vault);
        assertEq(redeemableAum, liveExposure);
        (uint256 totalBefore,) = index.aggregateState();
        assertEq(totalBefore, 0);

        _syncWithEligibility(vault, liveExposure, 10e18, 42 * BAND_WIDTH);
        (exactAum, indexedAum, band, present,) = index.vaultState(vault);
        assertEq(exactAum, liveExposure);
        assertEq(indexedAum, 10e18);
        assertEq(band, 42);
        assertTrue(present);
        (uint256 totalAfter, uint256 weightedAfter) = index.aggregateState();
        assertEq(totalAfter, 10e18);
        assertEq(weightedAfter, 42 * 10e18);
    }

    function testFuzz_SubFloorPositiveExposureKeepsRoundedRedemptionBand(uint256 exactAum, uint256 rate) public {
        exactAum = bound(exactAum, 1, MIN_AUM - 1);
        rate = bound(rate, BAND_WIDTH, type(uint256).max);
        address vault = address(0xF022);

        _sync(vault, exactAum, rate);

        (uint256 storedExact, uint256 indexedAum, uint256 band, bool present,) = index.vaultState(vault);
        uint256 expectedBand = index.bandForRate(rate);
        assertEq(storedExact, exactAum);
        assertEq(indexedAum, 0);
        assertEq(band, expectedBand);
        assertTrue(present);
        (address candidate, uint256 redeemableAum) = index.bandMemberAt(expectedBand, 0);
        assertEq(candidate, vault);
        assertEq(redeemableAum, exactAum);
    }

    function test_AggregateConservationAcrossMoveResizeAndRemove() public {
        address a = address(0xA);
        address b = address(0xB);
        _sync(a, 100e18, 15 * BAND_WIDTH);
        _sync(b, 300e18, 40 * BAND_WIDTH);

        (uint256 total, uint256 weighted) = index.aggregateState();
        assertEq(total, 400e18);
        assertEq(weighted, 15 * 100e18 + 40 * 300e18);

        _sync(a, 150e18, 25 * BAND_WIDTH);
        (total, weighted) = index.aggregateState();
        assertEq(total, 450e18);
        assertEq(weighted, 25 * 150e18 + 40 * 300e18);

        _sync(b, 0, 0);
        (total, weighted) = index.aggregateState();
        assertEq(total, 150e18);
        assertEq(weighted, 25 * 150e18);
    }

    function test_AggregateOverflowRevertsAtomically() public {
        uint256 maximum = index.MAX_SUPPORTED_AUM();
        address first = address(0xA);
        address second = address(0xB);
        _sync(first, maximum, 10e18);

        uint256 combined = maximum + MIN_AUM;
        uint256 maxBand = index.MAX_BAND_INDEX();
        uint256 leaf = index.LEAF_COUNT() + maxBand;
        vm.prank(REGISTRY);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorRateIndex.AggregateOverflow.selector, leaf, combined, maxBand * combined)
        );
        index.syncVault(second, MIN_AUM, MIN_AUM, 10e18);

        (uint256 total, uint256 weighted) = index.aggregateState();
        assertEq(total, maximum);
        assertEq(weighted, 10_000 * maximum);
        assertEq(index.bandMemberCount(10_000), 1);
        (,,, bool present,) = index.vaultState(second);
        assertFalse(present);
    }

    function test_AvoidanceUsesExactPartialBoundaryAndFloors() public {
        _sync(address(1), 50e18, 10 * BAND_WIDTH);
        _sync(address(2), 950e18, 20 * BAND_WIDTH);

        (uint256 rate, uint256 selected) = index.avoidanceRate();
        assertEq(selected, 90e18);
        uint256 expected = ((10 * 50e18 + 20 * 40e18) * BAND_WIDTH) / selected;
        assertEq(rate, expected);
        assertEq(rate, 14_444_444_444_444_444);
    }

    function test_AvoidanceEmptyDiscoveryReturnsZero() public {
        _sync(address(1), MIN_AUM - 1, 9e16);
        (uint256 rate, uint256 selected) = index.avoidanceRate();
        assertEq(rate, 0);
        assertEq(selected, 0);
    }

    function test_AvoidanceZeroWeightedRootKeepsNonzeroSelection() public {
        _sync(address(1), 100e18, 0);
        _sync(address(2), 200e18, BAND_WIDTH - 1);

        (uint256 indexedAum, uint256 weightedBandAum) = index.aggregateState();
        assertEq(indexedAum, 300e18);
        assertEq(weightedBandAum, 0);
        (uint256 rate, uint256 selected) = index.avoidanceRate();
        assertEq(rate, 0);
        assertEq(selected, 27e18);
    }

    function test_AvoidanceReturnsToZeroRootAfterPositiveBandRemoval() public {
        _sync(address(1), 100e18, 20 * BAND_WIDTH);
        (uint256 indexedAum, uint256 weightedBandAum) = index.aggregateState();
        assertEq(indexedAum, 100e18);
        assertEq(weightedBandAum, 20 * 100e18);

        _sync(address(1), 100e18, 0);
        (indexedAum, weightedBandAum) = index.aggregateState();
        assertEq(indexedAum, 100e18);
        assertEq(weightedBandAum, 0);
        (uint256 rate, uint256 selected) = index.avoidanceRate();
        assertEq(rate, 0);
        assertEq(selected, 9e18);
    }

    function test_AvoidancePositiveRootWeightStillSelectsCheapestBands() public {
        _sync(address(1), 5e18, 0);
        _sync(address(2), 95e18, 20 * BAND_WIDTH);

        (uint256 indexedAum, uint256 weightedBandAum) = index.aggregateState();
        assertEq(indexedAum, 100e18);
        assertEq(weightedBandAum, 20 * 95e18);
        (uint256 rate, uint256 selected) = index.avoidanceRate();
        assertEq(selected, 9e18);
        assertEq(rate, (20 * 4e18 * BAND_WIDTH) / selected);
    }

    function test_MoveAndRemoveUseSwapPopWithoutDuplicates() public {
        address a = address(0xA);
        address b = address(0xB);
        address c = address(0xC);
        _sync(a, 10e18, 30 * BAND_WIDTH);
        _sync(b, 20e18, 30 * BAND_WIDTH);
        _sync(c, 30e18, 30 * BAND_WIDTH);

        _sync(b, 20e18, 31 * BAND_WIDTH);
        assertEq(index.bandMemberCount(30), 2);
        assertEq(index.bandMemberCount(31), 1);
        (address moved,) = index.bandMemberAt(30, 1);
        assertEq(moved, c);
        (,,,, uint256 cPosition) = index.vaultState(c);
        assertEq(cPosition, 2);

        _sync(c, 0, 0);
        assertEq(index.bandMemberCount(30), 1);
        (address remaining,) = index.bandMemberAt(30, 0);
        assertEq(remaining, a);
    }

    function test_PositiveLiveZeroEligibleBandMoveMigratesMembershipWithoutTreeWeight() public {
        address a = address(0xA001);
        address b = address(0xB001);
        address c = address(0xC001);
        uint256 liveExposure = 25e18;
        _syncWithEligibility(a, liveExposure, 0, 30 * BAND_WIDTH);
        _syncWithEligibility(b, liveExposure, 0, 30 * BAND_WIDTH);
        _syncWithEligibility(c, liveExposure, 0, 30 * BAND_WIDTH);

        _syncWithEligibility(b, liveExposure, 0, 31 * BAND_WIDTH);

        assertEq(index.bandMemberCount(30), 2);
        assertEq(index.bandMemberCount(31), 1);
        (address swappedIntoOldSlot, uint256 swappedLive) = index.bandMemberAt(30, 1);
        assertEq(swappedIntoOldSlot, c);
        assertEq(swappedLive, liveExposure);
        (address movedVault, uint256 movedLive) = index.bandMemberAt(31, 0);
        assertEq(movedVault, b);
        assertEq(movedLive, liveExposure);
        (uint256 storedLive, uint256 indexedAum, uint256 band, bool present, uint256 memberIndexPlusOne) =
            index.vaultState(b);
        assertEq(storedLive, liveExposure);
        assertEq(indexedAum, 0);
        assertEq(band, 31);
        assertTrue(present);
        assertEq(memberIndexPlusOne, 1);
        (uint256 aggregateAum, uint256 aggregateWeight) = index.aggregateState();
        assertEq(aggregateAum, 0);
        assertEq(aggregateWeight, 0);
        (uint256 oldBandAum, uint256 oldBandWeight) = index.bandAggregate(30);
        (uint256 newBandAum, uint256 newBandWeight) = index.bandAggregate(31);
        assertEq(oldBandAum, 0);
        assertEq(oldBandWeight, 0);
        assertEq(newBandAum, 0);
        assertEq(newBandWeight, 0);
    }

    function test_LiveBandBitmapTracksAddMoveResizeRemoveAndDust() public {
        address dust = address(0xD057);
        address full = address(0xF011);
        _syncWithEligibility(dust, 1, 0, 2e15);
        assertTrue(index.inSet(dust));
        assertEq(index.bandOf(dust), 2);
        assertEq(index.liveBandAum(2), 1);
        assertEq(index.nextLiveBand(0), 2);

        _sync(full, 10e18, 5e15);
        assertEq(index.liveBandAum(5), 10e18);
        assertEq(index.nextLiveBand(3), 5);

        _syncWithEligibility(dust, 2, 0, 7e15);
        assertEq(index.liveBandAum(2), 0);
        assertEq(index.liveBandAum(7), 2);
        assertEq(index.nextLiveBand(0), 5);
        assertEq(index.nextLiveBand(6), 7);

        _sync(full, 11e18, 5e15);
        assertEq(index.liveBandAum(5), 11e18);
        _sync(full, 0, 0);
        assertFalse(index.inSet(full));
        assertEq(index.liveBandAum(5), 0);
        assertEq(index.nextLiveBand(0), 7);

        _syncWithEligibility(dust, 0, 0, 0);
        assertFalse(index.inSet(dust));
        assertEq(index.liveBandAum(7), 0);
        assertEq(index.nextLiveBand(0), index.NO_LIVE_BAND());
        assertEq(index.nextLiveBand(index.MAX_BAND_INDEX() + 1), index.NO_LIVE_BAND());
    }

    function test_ThousandSameBandMembersPaginationAndO1Removal() public {
        uint256 count = 1000;
        for (uint256 i; i < count; ++i) {
            _sync(address(uint160(0x1000 + i)), 1e18, 80 * BAND_WIDTH);
        }
        assertEq(index.bandMemberCount(80), count);

        address middle = address(uint160(0x1000 + 400));
        uint256 gasBefore = gasleft();
        _sync(middle, 0, 0);
        uint256 removeGas = gasBefore - gasleft();
        emit log_named_uint("thousand-member swap-pop removal gas", removeGas);
        assertLt(removeGas, 80_000, "same-band removal must remain O(1)");
        assertEq(index.bandMemberCount(80), count - 1);

        gasBefore = gasleft();
        (address[] memory vaults, uint256[] memory aums, uint256 cursor) = index.bandMembers(80, 128, 64);
        uint256 pageGas = gasBefore - gasleft();
        emit log_named_uint("thousand-member 64-vault page gas", pageGas);
        assertLt(pageGas, 400_000, "bounded page must not scale with band population");
        assertEq(vaults.length, 64);
        assertEq(aums.length, 64);
        assertEq(cursor, 192);
        for (uint256 i; i < aums.length; ++i) {
            assertEq(aums[i], 1e18);
        }

        vm.expectRevert(abi.encodeWithSelector(CuratorRateIndex.PageTooLarge.selector, 129, 128));
        index.bandMembers(0, 0, 129);
    }

    /// @dev Production redemption must not resume `bandMembers` pagination
    ///      after a swap-pop mutation. It fetches one member at the current
    ///      index, processes it, and keeps that index when the member leaves the
    ///      band. The tail member swapped into the slot is then processed next.
    ///      Dust vaults exercise a positive observed-rate band while carrying
    ///      no avoidance weight.
    function test_MutationSafeCandidateWalkProcessesEveryDustMember() public {
        uint256 count = 257;
        uint256 dustBand = 61;
        bool[] memory processed = new bool[](count);
        for (uint256 i; i < count; ++i) {
            _sync(address(uint160(0x5000 + i)), MIN_AUM - 1, dustBand * BAND_WIDTH);
        }
        assertEq(index.bandMemberCount(dustBand), count);

        uint256 cursor;
        uint256 processedCount;
        while (index.bandMemberCount(dustBand) != 0) {
            (address candidate,) = index.bandMemberAt(dustBand, cursor);
            uint256 slot = uint160(candidate) - 0x5000;
            assertFalse(processed[slot], "candidate processed twice");
            processed[slot] = true;
            ++processedCount;

            _sync(candidate, 0, 0);
            // Removal swap-pops an unvisited member into `cursor`, so do not
            // increment. If a real redemption only partially serves a vault
            // and it remains in-band, the engine advances instead.
            if (cursor >= index.bandMemberCount(dustBand) && cursor != 0) cursor = 0;
        }

        assertEq(processedCount, count);
        for (uint256 i; i < count; ++i) {
            assertTrue(processed[i], "dust member skipped after swap-pop");
        }
    }

    function testFuzz_DifferentialCheapestNinePercent(uint256 seed) public {
        uint256 vaultCount = 32;
        uint256[] memory aums = new uint256[](vaultCount);
        uint256[] memory bands = new uint256[](vaultCount);

        for (uint256 step; step < 96; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            uint256 slot = seed % vaultCount;
            uint256 exact = (seed >> 8) % (500e18);
            uint256 rate = (seed >> 80) % (12e18);
            _sync(address(uint160(0x100 + slot)), exact, rate);
            aums[slot] = exact >= MIN_AUM ? exact : 0;
            bands[slot] = rate / BAND_WIDTH > 10_000 ? 10_000 : rate / BAND_WIDTH;

            (uint256 expectedRate, uint256 expectedSelected, uint256 expectedTotal, uint256 expectedWeighted) =
                _naive(aums, bands);
            (uint256 actualTotal, uint256 actualWeighted) = index.aggregateState();
            (uint256 actualRate, uint256 actualSelected) = index.avoidanceRate();
            assertEq(actualTotal, expectedTotal);
            assertEq(actualWeighted, expectedWeighted);
            assertEq(actualSelected, expectedSelected);
            assertEq(actualRate, expectedRate);
        }
    }

    function testFuzz_DifferentialIndependentLiveAndAvoidanceEligibleExposure(uint256 seed) public {
        uint256 vaultCount = 32;
        uint256 stepCount = 96;
        uint256[] memory liveExposures = new uint256[](vaultCount);
        uint256[] memory indexedAums = new uint256[](vaultCount);
        uint256[] memory bands = new uint256[](vaultCount);
        bool[] memory touchedBand = new bool[](10_001);
        uint256[] memory touchedBands = new uint256[](stepCount * 2);
        uint256 touchedCount;

        for (uint256 step; step < stepCount; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            uint256 slot = step % vaultCount;
            uint256 oldBand = bands[slot];
            if (liveExposures[slot] != 0 && !touchedBand[oldBand]) {
                touchedBand[oldBand] = true;
                touchedBands[touchedCount++] = oldBand;
            }

            (uint256 liveExposure, uint256 avoidanceEligibleExposure) = _independentExposureCase(seed, step);
            uint256 expectedBand = ((step / vaultCount) * 1000 + slot * 7 + (seed % 5)) % 10_001;
            uint256 rate = expectedBand * BAND_WIDTH + ((seed >> 192) % BAND_WIDTH);
            address vault = address(uint160(0x9000 + slot));
            _syncWithEligibility(vault, liveExposure, avoidanceEligibleExposure, rate);

            liveExposures[slot] = liveExposure;
            indexedAums[slot] = avoidanceEligibleExposure >= MIN_AUM ? avoidanceEligibleExposure : 0;
            bands[slot] = liveExposure == 0 ? 0 : expectedBand;
            if (liveExposure != 0 && !touchedBand[expectedBand]) {
                touchedBand[expectedBand] = true;
                touchedBands[touchedCount++] = expectedBand;
            }

            _assertVaultMatchesNaive(vault, liveExposure, indexedAums[slot], bands[slot]);
            (uint256 expectedRate, uint256 expectedSelected, uint256 expectedTotal, uint256 expectedWeighted) =
                _naive(indexedAums, bands);
            (uint256 actualTotal, uint256 actualWeighted) = index.aggregateState();
            (uint256 actualRate, uint256 actualSelected) = index.avoidanceRate();
            assertEq(actualTotal, expectedTotal);
            assertEq(actualWeighted, expectedWeighted);
            assertEq(actualSelected, expectedSelected);
            assertEq(actualRate, expectedRate);
        }

        _assertMembershipMatchesNaive(liveExposures, bands, touchedBands, touchedCount);
    }

    function test_AllBandsPopulatedTreeQueryMatchesNaive() public {
        uint256 unit = MIN_AUM;
        for (uint256 band; band <= 10_000; ++band) {
            _sync(address(uint160(0x10000 + band)), unit, band * BAND_WIDTH);
        }
        (uint256 total, uint256 weighted) = index.aggregateState();
        assertEq(total, 10_001 * unit);
        assertEq(weighted, 50_005_000 * unit);

        uint256 gasBefore = gasleft();
        (uint256 rate, uint256 selected) = index.avoidanceRate();
        uint256 queryGas = gasBefore - gasleft();
        emit log_named_uint("all-bands avoidance query gas", queryGas);
        assertLt(queryGas, 90_000, "all-bands query must remain tree-depth bounded");
        uint256 target = (total * 900) / 10_000;
        assertEq(selected, target);
        assertEq(rate, _naiveAllBands(unit, target));
    }

    /// @dev These pins measure direct satellite calls. The first insertion
    ///      initializes previously-zero satellite tree slots; later calls in
    ///      this test are warm steady-state measurements. They intentionally do
    ///      not include Registry authentication, accounting, or external-call
    ///      overhead. A cold end-to-end Registry integration pin remains
    ///      required when the Registry integration is implemented.
    function test_DirectSatelliteGasPins_RegistryIntegrationPending() public {
        address a = address(0xA);
        uint256 beforeGas = gasleft();
        _sync(a, 100e18, 40 * BAND_WIDTH);
        uint256 directColdStateInsert = beforeGas - gasleft();

        beforeGas = gasleft();
        _sync(a, 100e18, 40 * BAND_WIDTH + BAND_WIDTH - 1);
        uint256 warmSameBand = beforeGas - gasleft();

        beforeGas = gasleft();
        _sync(a, 100e18, 90 * BAND_WIDTH);
        uint256 warmBandMove = beforeGas - gasleft();

        address dust = address(0xD057);
        _sync(dust, MIN_AUM - 1, 50 * BAND_WIDTH);
        beforeGas = gasleft();
        _sync(dust, MIN_AUM, 50 * BAND_WIDTH);
        uint256 warmFloorUp = beforeGas - gasleft();

        beforeGas = gasleft();
        _sync(dust, MIN_AUM - 1, 50 * BAND_WIDTH);
        uint256 warmFloorDown = beforeGas - gasleft();

        beforeGas = gasleft();
        index.avoidanceRate();
        uint256 warmQuery = beforeGas - gasleft();

        emit log_named_uint("direct satellite cold-state insertion gas", directColdStateInsert);
        emit log_named_uint("direct satellite warm same-band sync gas", warmSameBand);
        emit log_named_uint("direct satellite warm band move gas", warmBandMove);
        emit log_named_uint("direct satellite warm floor-up gas", warmFloorUp);
        emit log_named_uint("direct satellite warm floor-down gas", warmFloorDown);
        emit log_named_uint("direct satellite warm avoidance query gas", warmQuery);

        assertLt(directColdStateInsert, 550_000, "direct cold-state insertion gas ceiling");
        assertLt(warmSameBand, 45_000, "warm same-band sync gas ceiling");
        assertLt(warmBandMove, 400_000, "warm band move gas ceiling");
        assertLt(warmFloorUp, 500_000, "warm floor-up gas ceiling");
        assertLt(warmFloorDown, 250_000, "warm floor-down gas ceiling");
        assertLt(warmQuery, 90_000, "warm avoidance query gas ceiling");
    }

    /// @dev Exact time-only B=1 expiry shape used by RedemptionEngine's fixed
    ///      checkpoint stipend: live and avoidance-eligible exposure are
    ///      unchanged while ordinary authority moves from band 10 to band 0.
    function test_ExpiredBootstrapBandTenToZeroFitsSatelliteCheckpointBudget() public {
        address vault = address(0xB007);
        uint256 live = 1000e18;
        _sync(vault, live, 10 * BAND_WIDTH);

        vm.cool(address(index));
        uint256 gasBefore = gasleft();
        _sync(vault, live, 0);
        uint256 checkpointGas = gasBefore - gasleft();
        emit log_named_uint("expired bootstrap band 10 to zero gas", checkpointGas);

        assertLt(checkpointGas, 190_000, "time-only band move exceeds satellite checkpoint budget");
        assertEq(index.bandOf(vault), 0);
        assertEq(index.liveBandAum(10), 0);
        assertEq(index.liveBandAum(0), live);
        (uint256 indexedAum, uint256 weightedBandAum) = index.aggregateState();
        assertEq(indexedAum, live);
        assertEq(weightedBandAum, 0);
    }

    function _naive(uint256[] memory aums, uint256[] memory bands)
        internal
        pure
        returns (uint256 rate, uint256 selected, uint256 total, uint256 weightedTotal)
    {
        uint256[10_001] memory byBand;
        for (uint256 i; i < aums.length; ++i) {
            if (aums[i] == 0) continue;
            byBand[bands[i]] += aums[i];
            total += aums[i];
            weightedTotal += bands[i] * aums[i];
        }
        selected = (total * 900) / 10_000;
        if (selected == 0) return (0, 0, total, weightedTotal);
        uint256 remaining = selected;
        uint256 cheapestWeighted;
        for (uint256 band; band <= 10_000; ++band) {
            uint256 take = byBand[band] < remaining ? byBand[band] : remaining;
            cheapestWeighted += band * take;
            remaining -= take;
            if (remaining == 0) break;
        }
        rate = (cheapestWeighted * BAND_WIDTH) / selected;
    }

    function _independentExposureCase(uint256 seed, uint256 step)
        internal
        pure
        returns (uint256 liveExposure, uint256 avoidanceEligibleExposure)
    {
        uint256 mode = step % 6;
        if (mode == 0) return (MIN_AUM - 1, MIN_AUM - 1);
        if (mode == 1) return (MIN_AUM, MIN_AUM);
        if (mode == 2) return (25e18, 0);
        if (mode == 3) return (25e18, MIN_AUM - 1);
        if (mode == 4) {
            liveExposure = 1 + ((seed >> 8) % (500e18));
            avoidanceEligibleExposure = (seed >> 80) % (liveExposure + 1);
            return (liveExposure, avoidanceEligibleExposure);
        }
        return (0, 0);
    }

    function _assertVaultMatchesNaive(address vault, uint256 liveExposure, uint256 indexedAum, uint256 band)
        internal
        view
    {
        (uint256 actualLive, uint256 actualIndexed, uint256 actualBand, bool present, uint256 memberIndexPlusOne) =
            index.vaultState(vault);
        assertEq(actualLive, liveExposure);
        assertEq(actualIndexed, indexedAum);
        assertEq(actualBand, band);
        assertEq(present, liveExposure != 0);
        if (liveExposure == 0) {
            assertEq(memberIndexPlusOne, 0);
            return;
        }
        assertGt(memberIndexPlusOne, 0);
        (address member, uint256 memberLive) = index.bandMemberAt(band, memberIndexPlusOne - 1);
        assertEq(member, vault);
        assertEq(memberLive, liveExposure);
    }

    function _assertMembershipMatchesNaive(
        uint256[] memory liveExposures,
        uint256[] memory bands,
        uint256[] memory touchedBands,
        uint256 touchedCount
    ) internal view {
        for (uint256 touched; touched < touchedCount; ++touched) {
            uint256 band = touchedBands[touched];
            uint256 expectedCount;
            for (uint256 slot; slot < liveExposures.length; ++slot) {
                if (liveExposures[slot] != 0 && bands[slot] == band) ++expectedCount;
            }
            uint256 actualCount = index.bandMemberCount(band);
            assertEq(actualCount, expectedCount);
            for (uint256 memberIndex; memberIndex < actualCount; ++memberIndex) {
                (address member, uint256 memberLive) = index.bandMemberAt(band, memberIndex);
                uint256 slot = uint160(member) - 0x9000;
                assertLt(slot, liveExposures.length);
                assertEq(bands[slot], band);
                assertEq(memberLive, liveExposures[slot]);
            }
        }
    }

    function _naiveAllBands(uint256 unit, uint256 target) internal pure returns (uint256 rate) {
        uint256 remaining = target;
        uint256 weighted;
        for (uint256 band; band <= 10_000; ++band) {
            uint256 take = unit < remaining ? unit : remaining;
            weighted += band * take;
            remaining -= take;
            if (remaining == 0) break;
        }
        rate = (weighted * BAND_WIDTH) / target;
    }
}
