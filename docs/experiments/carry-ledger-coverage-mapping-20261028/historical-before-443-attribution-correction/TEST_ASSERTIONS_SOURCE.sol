// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";

contract CarryDecimalToken is ERC20 {
    uint8 private immutable _nativeDecimals;

    constructor(uint8 decimals_) ERC20("Carry asset", "CARRY") {
        _nativeDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _nativeDecimals;
    }
}

contract CarryCloneFactoryHarness {
    address public immutable carryLedgerImplementation;

    constructor(address implementation_) {
        carryLedgerImplementation = implementation_;
    }

    function deploy(address vault, address asset, address registry, bytes32 salt) external returns (address ledger) {
        ledger = Clones.cloneDeterministic(carryLedgerImplementation, salt);
        ICuratorCarryLedger(ledger).initialize(vault, asset, registry);
    }

    function predict(bytes32 salt) external view returns (address) {
        return Clones.predictDeterministicAddress(carryLedgerImplementation, salt, address(this));
    }
}

contract CuratorCarryLedgerTest is Test {
    CuratorCarryLedger internal implementation;
    CarryCloneFactoryHarness internal factory;
    CarryDecimalToken internal asset;
    CuratorCarryLedger internal ledger;

    address internal constant VENUE = address(0xBEE1);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant CURATOR_A = address(0xCA);
    address internal constant CURATOR_B = address(0xCB);

    function setUp() public {
        vm.warp(100);
        (implementation, factory, asset, ledger) = _deploy(18, bytes32("default"));
    }

    function _deploy(uint8 decimals_, bytes32 salt)
        internal
        returns (
            CuratorCarryLedger impl,
            CarryCloneFactoryHarness cloneFactory,
            CarryDecimalToken token,
            CuratorCarryLedger clone
        )
    {
        impl = new CuratorCarryLedger();
        cloneFactory = new CarryCloneFactoryHarness(address(impl));
        token = new CarryDecimalToken(decimals_);
        clone = CuratorCarryLedger(cloneFactory.deploy(address(this), address(token), address(this), salt));
    }

    function test_DeterministicCloneAuthInitializationAndPrediction() public {
        bytes32 salt = keccak256("second");
        address predicted = factory.predict(salt);
        address deployed = factory.deploy(address(this), address(asset), address(this), salt);
        assertEq(deployed, predicted);
        assertEq(CuratorCarryLedger(deployed).factory(), address(factory));
        assertEq(CuratorCarryLedger(deployed).vault(), address(this));
        assertEq(CuratorCarryLedger(deployed).asset(), address(asset));
        assertEq(CuratorCarryLedger(deployed).registry(), address(this));
        assertEq(CuratorCarryLedger(deployed).assetDecimals(), 18);
        assertEq(deployed.code.length, 45, "not an EIP-1167 runtime");

        vm.expectRevert(CuratorCarryLedger.AlreadyInitialized.selector);
        CuratorCarryLedger(deployed).initialize(address(this), address(asset), address(this));
        vm.expectRevert(CuratorCarryLedger.DirectImplementationCall.selector);
        implementation.initialize(address(this), address(asset), address(this));

        address foreign = Clones.clone(address(implementation));
        vm.expectRevert(CuratorCarryLedger.UnauthorizedFactory.selector);
        CuratorCarryLedger(foreign).initialize(address(this), address(asset), address(this));
    }

    function test_ExposureHistoryCoalescesSameTimestampAndSkipsNoOp() public {
        ledger.recordExposureCheckpoint(0, 100);
        ledger.recordExposureCheckpoint(100, 250);
        assertEq(ledger.exposureCheckpointCount(), 1, "same timestamp appended");
        assertEq(ledger.liveExposure(), 250);

        vm.warp(110);
        ledger.recordExposureCheckpoint(250, 250);
        assertEq(ledger.exposureCheckpointCount(), 1, "no-op appended");
        assertEq(ledger.cumulativeExposureAt(110), 2500);

        vm.warp(115);
        ledger.recordExposureCheckpoint(250, 40);
        assertEq(ledger.exposureCheckpointCount(), 2);
        ICuratorCarryLedger.ExposureCheckpoint memory second = ledger.exposureCheckpointAt(1);
        assertEq(second.timestamp, 115);
        assertEq(second.liveExposure, 40);
        assertEq(second.cumulativeExposureSeconds, 3750);
        assertEq(ledger.cumulativeExposureAt(100), 0);
        assertEq(ledger.cumulativeExposureAt(112), 3000);
        assertEq(ledger.cumulativeExposureAt(115), 3750);
    }

    function test_ExposureCheckpointAuthStateAndArithmeticBounds() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(CuratorCarryLedger.NotRegistry.selector);
        ledger.recordExposureCheckpoint(0, 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorCarryLedger.MaturityExposureTooLarge.selector, type(uint256).max, ledger.MAX_MATURITY_EXPOSURE()
            )
        );
        ledger.recordExposureCheckpoint(0, type(uint256).max);
        assertEq(ledger.exposureCheckpointCount(), 0, "bound failure mutated history");
        assertEq(ledger.liveExposure(), 0);

        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidExposureState.selector, 0, 7));
        ledger.recordExposureCheckpoint(7, 6);
    }

    function test_SevenDayLinearMaturationExactBoundariesAndPermanentGrace() public {
        uint64 started = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, 700);
        assertEq(ledger.graceStartedAt(), started);
        assertEq(ledger.graceEndsAt(), started + 7 days);
        (uint256 live, uint256 mature, uint256 maturing, uint256 eligible) = ledger.maturityStateAt(started);
        assertEq(live, 700);
        assertEq(mature, 0);
        assertEq(maturing, 700);
        assertEq(eligible, 0);

        vm.warp(uint256(started) + 7 days - 1);
        (live, mature, maturing, eligible) = ledger.maturityStateAt(started + 7 days - 1);
        assertEq(live, 700);
        assertEq(mature, 0);
        assertEq(maturing, 700);
        assertEq(eligible, 699);

        vm.warp(uint256(started) + 7 days);
        (live, mature, maturing, eligible) = ledger.maturityStateAt(started + 7 days);
        assertEq(live, 700);
        assertEq(mature, 700);
        assertEq(maturing, 0);
        assertEq(eligible, 700);

        ledger.recordExposureCheckpoint(700, 0);
        vm.warp(uint256(started) + 9 days);
        ledger.recordExposureCheckpoint(0, 100);
        assertEq(ledger.graceStartedAt(), started, "zero/redraw reset grace");
        assertEq(ledger.graceEndsAt(), started + 7 days, "zero/redraw extended grace");
        (live, mature, maturing, eligible) = ledger.maturityStateAt(started + 9 days);
        assertEq(live, 100);
        assertEq(mature, 0);
        assertEq(maturing, 100);
        assertEq(eligible, 0, "redraw inherited prior maturity");
    }

    function test_C3NewestMaturingFirstAndSplitClosePartitionInvariant() public {
        (,,, CuratorCarryLedger splitLedger) = _deploy(18, bytes32("split-close"));
        uint64 started = uint64(block.timestamp);

        ledger.recordExposureCheckpoint(0, 700);
        splitLedger.recordExposureCheckpoint(0, 700);
        vm.warp(uint256(started) + 1 days);
        ledger.recordExposureCheckpoint(700, 1400);
        splitLedger.recordExposureCheckpoint(700, 1400);
        vm.warp(uint256(started) + 2 days);
        ledger.recordExposureCheckpoint(1400, 2100);
        splitLedger.recordExposureCheckpoint(1400, 2100);
        vm.warp(uint256(started) + 3 days);

        ledger.recordExposureCheckpoint(2100, 1300);
        splitLedger.recordExposureCheckpoint(2100, 1700);
        splitLedger.recordExposureCheckpoint(1700, 1300);

        (uint256 live, uint256 mature, uint256 maturing, uint256 eligible) = ledger.maturityStateAt(started + 3 days);
        (uint256 splitLive, uint256 splitMature, uint256 splitMaturing, uint256 splitEligible) =
            splitLedger.maturityStateAt(started + 3 days);
        assertEq(live, 1300);
        assertEq(mature, 0);
        assertEq(maturing, 1300);
        assertEq(eligible, 471, "newest lots were not consumed first");
        assertEq(splitLive, live);
        assertEq(splitMature, mature);
        assertEq(splitMaturing, maturing);
        assertEq(splitEligible, eligible, "split closure changed maturity");
    }

    function test_SplitDrawSameTimestampAndHistoricalExposureSurviveClosure() public {
        (,,, CuratorCarryLedger splitLedger) = _deploy(18, bytes32("split-draw"));
        uint64 started = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, 1000);
        splitLedger.recordExposureCheckpoint(0, 400);
        splitLedger.recordExposureCheckpoint(400, 1000);
        vm.warp(uint256(started) + 2 days);

        (,,, uint256 wholeEligible) = ledger.maturityStateAt(started + 2 days);
        (,,, uint256 splitEligible) = splitLedger.maturityStateAt(started + 2 days);
        assertEq(wholeEligible, splitEligible);
        ledger.recordExposureCheckpoint(1000, 0);
        splitLedger.recordExposureCheckpoint(1000, 0);
        uint256 expectedExposureSeconds = 1000 * 2 days;
        assertEq(ledger.cumulativeExposureAt(started + 2 days), expectedExposureSeconds);
        assertEq(splitLedger.cumulativeExposureAt(started + 2 days), expectedExposureSeconds);
        (uint256 live, uint256 mature, uint256 maturing, uint256 eligible) = ledger.maturityStateAt(started + 2 days);
        assertEq(live, 0);
        assertEq(mature, 0);
        assertEq(maturing, 0);
        assertEq(eligible, 0);
    }

    function test_Gas_MaturityFirstDrawTopUpAndNewestClose() public {
        uint256 gasBefore = gasleft();
        ledger.recordExposureCheckpoint(0, 100e18);
        uint256 firstDrawGas = gasBefore - gasleft();
        vm.warp(1 days + 100);
        gasBefore = gasleft();
        ledger.recordExposureCheckpoint(100e18, 150e18);
        uint256 topUpGas = gasBefore - gasleft();
        vm.warp(2 days + 100);
        gasBefore = gasleft();
        ledger.recordExposureCheckpoint(150e18, 75e18);
        uint256 closeGas = gasBefore - gasleft();

        emit log_named_uint("maturity first-draw gas", firstDrawGas);
        emit log_named_uint("maturity top-up gas", topUpGas);
        emit log_named_uint("maturity newest-close gas", closeGas);
        assertLt(firstDrawGas, 500_000);
        assertLt(topUpGas, 400_000);
        assertLt(closeGas, 400_000);
    }

    function testFuzz_ExposureIntegralMatchesNaiveSegments(
        uint128 firstExposure,
        uint128 secondExposure,
        uint128 thirdExposure,
        uint32 firstElapsed,
        uint32 secondElapsed,
        uint32 thirdElapsed
    ) public {
        firstElapsed = uint32(bound(firstElapsed, 0, 30 days));
        secondElapsed = uint32(bound(secondElapsed, 0, 30 days));
        thirdElapsed = uint32(bound(thirdElapsed, 0, 30 days));

        uint64 startedAt = uint64(block.timestamp);
        ledger.recordExposureCheckpoint(0, firstExposure);
        vm.warp(uint256(startedAt) + firstElapsed);
        ledger.recordExposureCheckpoint(firstExposure, secondExposure);
        vm.warp(uint256(startedAt) + firstElapsed + secondElapsed);
        ledger.recordExposureCheckpoint(secondExposure, thirdExposure);
        uint64 finalAt = uint64(uint256(startedAt) + firstElapsed + secondElapsed + thirdElapsed);
        vm.warp(finalAt);

        uint256 expected = uint256(firstExposure) * firstElapsed + uint256(secondExposure) * secondElapsed
            + uint256(thirdExposure) * thirdElapsed;
        // Pass the explicit warped timestamp: the optimizer may common-subexpression
        // eliminate BLOCKTIMESTAMP inside one test call, while `vm.warp` changes the
        // timestamp observed by subsequent external calls.
        assertEq(ledger.cumulativeExposureAt(finalAt), expected);
        assertEq(ledger.liveExposure(), thirdExposure);
    }

    function test_PositiveWithdrawalAppendsExactZeroExposureZeroDurationRawLot() public {
        ledger.recordVenueSupply(VENUE, 100, 0, 100, 100);
        _withdraw(ledger, VENUE, 110, 100, 100, 100);
        assertEq(ledger.exposureCheckpointCount(), 0, "fixture unexpectedly had exposure");
        assertEq(ledger.rawObservationLotCount(), 1);

        ICuratorCarryLedger.RawObservationLot memory lot = ledger.rawObservationLotAt(0);
        assertEq(lot.venue, VENUE);
        assertEq(lot.observationFrom, 100);
        assertEq(lot.observationTo, 100);
        assertEq(lot.withdrawalBatchId, 0);
        assertEq(lot.batchEntryIndex, 0);
        assertEq(lot.amountNative, 10);
        assertEq(ledger.cumulativeExposureAt(lot.observationFrom), 0);
        assertEq(ledger.cumulativeExposureAt(lot.observationTo), 0);

        ICuratorCarryLedger.WithdrawalReceipt memory receipt =
            _plainWithdrawal(VENUE, 100, 100, 100, 100, 100, 100, 0, 110, 100, 10, 0, 0);
        assertEq(lot.receiptHash, keccak256(abi.encode(receipt)));
        assertTrue(ledger.verifyRawObservationLot(0, receipt));
        receipt.realizedYield = 11;
        assertFalse(ledger.verifyRawObservationLot(0, receipt));
    }

    function test_FrozenUpperPaginationIsStableAndPageCapIsEnforced() public {
        _appendYieldLot(address(0x101), 1);
        _appendYieldLot(address(0x102), 2);
        uint256 frozenUpper = ledger.rawObservationLotCount();
        _appendYieldLot(address(0x103), 3);

        (ICuratorCarryLedger.RawObservationLot[] memory first, uint256 cursor) =
            ledger.rawObservationLots(0, frozenUpper, 1);
        assertEq(first.length, 1);
        assertEq(first[0].amountNative, 1);
        (ICuratorCarryLedger.RawObservationLot[] memory second, uint256 endCursor) =
            ledger.rawObservationLots(cursor, frozenUpper, 32);
        assertEq(second.length, 1);
        assertEq(second[0].amountNative, 2);
        assertEq(endCursor, frozenUpper);

        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidObservationPageSize.selector, 33));
        ledger.rawObservationLots(0, frozenUpper, 33);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorCarryLedger.InvalidObservationRange.selector, uint256(0), uint256(4), uint256(3)
            )
        );
        ledger.rawObservationLots(0, 4, 1);
    }

    function test_RawObservationLowerBoundSkipsOnlyLotsEndingAtOrBeforeWindowStart() public {
        ledger.recordVenueSupply(VENUE, 1, 0, 1, 1);
        vm.warp(101);
        _withdraw(ledger, VENUE, 2, 1, 1, 1);
        ledger.recordVenueSupply(address(0xCAFE), 1, 0, 1, 1);
        vm.warp(102);
        _withdraw(ledger, address(0xCAFE), 2, 1, 1, 1);

        assertEq(ledger.firstRawObservationAfter(99), 0);
        assertEq(ledger.firstRawObservationAfter(100), 0);
        assertEq(ledger.firstRawObservationAfter(101), 1);
        assertEq(ledger.firstRawObservationAfter(102), 2);
        assertEq(ledger.firstRawObservationAfter(type(uint64).max), 2);
    }

    function _appendYieldLot(address venue, uint256 yieldAmount) internal {
        ledger.recordVenueSupply(venue, 100, 0, 100, 100);
        _withdraw(ledger, venue, 100 + yieldAmount, 100, 100, 100);
    }

    function test_NativeZeroSixAndEighteenDecimalsRemainExact() public {
        uint8[3] memory decimals_ = [uint8(0), uint8(6), uint8(18)];
        for (uint256 i; i < decimals_.length; ++i) {
            (,,, CuratorCarryLedger clone) = _deploy(decimals_[i], bytes32(i + 1));
            uint256 one = 10 ** decimals_[i];
            address venue = address(uint160(0x100 + i));
            clone.recordVenueSupply(venue, 7 * one, 0, 3 * one, 7 * one);
            ICuratorCarryLedger.ReceiptPartition memory partition =
                _withdraw(clone, venue, 7 * one, 3 * one, 3 * one, 7 * one);
            assertEq(clone.assetDecimals(), decimals_[i]);
            assertEq(partition.principalRecovery, 7 * one);
            assertEq(partition.realizedYield, 0);
            assertEq(partition.realizedLoss, 0);
        }
    }

    function test_FloorPartialRetirementAndFinalBurnConsumesResidue() public {
        ledger.recordVenueSupply(VENUE, 100, 0, 3, 100);
        ICuratorCarryLedger.ReceiptPartition memory first = _withdraw(ledger, VENUE, 40, 3, 1, 100);
        assertEq(first.principalRecovery, 33);
        assertEq(first.realizedYield, 7);
        (uint256 units,, uint256 basis) = ledger.venueState(VENUE);
        assertEq(units, 2);
        assertEq(basis, 67);

        ICuratorCarryLedger.ReceiptPartition memory final_ = _withdraw(ledger, VENUE, 67, 2, 2, 67);
        assertEq(final_.principalRecovery, 67, "final burn did not consume floor residue");
        (units,, basis) = ledger.venueState(VENUE);
        assertEq(units, 0);
        assertEq(basis, 0);
    }

    function test_GainLossEqualPartitionsConserveNativeReceipts() public {
        _assertPartition(address(0xE1), 100, 100, 0, 0);
        _assertPartition(address(0xE2), 120, 100, 20, 0);
        _assertPartition(address(0xE3), 70, 70, 0, 30);
    }

    function test_ClearedMaxReceiptCycleLeavesLaterAuthenticatedYieldBlockedByLifetimeSourceTotal() public {
        address firstVenue = address(0xE1);
        address laterVenue = address(0xE2);
        (,,, CuratorCarryLedger highDecimalLedger) = _deploy(77, bytes32("d77-lifetime-source-total"));
        highDecimalLedger.recordVenueSupply(firstVenue, 1, 0, 1, 1);
        ICuratorCarryLedger.ReceiptPartition memory first =
            _withdraw(highDecimalLedger, firstVenue, type(uint256).max, 1, 1, 1);
        assertEq(first.realizedYield, type(uint256).max - 1);
        (uint256 firstUnits,, uint256 firstBasis) = highDecimalLedger.venueState(firstVenue);
        assertEq(firstUnits, 0);
        assertEq(firstBasis, 0);

        highDecimalLedger.recordVenueSupply(laterVenue, 1, 0, 1, 1);
        vm.expectRevert(stdError.arithmeticError);
        highDecimalLedger.recordVenueWithdrawal(laterVenue, 3, 1, 1, 1);

        assertEq(
            highDecimalLedger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT),
            type(uint256).max - 1
        );
        (uint256 laterUnits, uint256 laterDonationFraction, uint256 laterBasis) =
            highDecimalLedger.venueState(laterVenue);
        assertEq(laterUnits, 1, "failed withdrawal burned claim units");
        assertEq(laterDonationFraction, 0);
        assertEq(laterBasis, 1);
        assertEq(highDecimalLedger.withdrawalBatchCount(), 1, "failed withdrawal committed a batch");
        assertEq(highDecimalLedger.rawObservationLotCount(), 1, "failed withdrawal appended a yield lot");
    }

    function test_ZeroShareSupplyRecordsAuthenticatedLossFact() public {
        ledger.recordVenueSupply(VENUE, 5, 0, 0, 0);
        assertEq(ledger.receiptCount(), 1);
        ICuratorCarryLedger.Receipt memory receipt = _receipt(
            VENUE,
            ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT,
            uint64(block.timestamp),
            uint64(block.timestamp),
            0,
            0,
            0,
            0,
            5,
            0,
            0
        );
        assertTrue(ledger.verifyReceipt(0, receipt));
    }

    function test_DonatedVenueSharesDoNotBlockWithdrawalOrBecomeEligibleYield() public {
        ledger.recordVenueSupply(VENUE, 100, 0, 100, 100);

        ICuratorCarryLedger.ReceiptPartition memory first = _withdraw(ledger, VENUE, 100, 200, 100, 100);
        assertEq(first.principalRecovery, 0);
        assertEq(first.realizedYield, 0);
        assertEq(first.realizedLoss, 0);
        (uint256 units, uint256 donationFraction, uint256 basis) = ledger.venueState(VENUE);
        assertEq(units, 100);
        assertEq(donationFraction, 0);
        assertEq(basis, 100);
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT), 0);

        ICuratorCarryLedger.ReceiptPartition memory final_ = _withdraw(ledger, VENUE, 100, 100, 100, 100);
        assertEq(final_.principalRecovery, 100);
        assertEq(final_.realizedYield, 0);
        assertEq(final_.realizedLoss, 0);
        (units, donationFraction, basis) = ledger.venueState(VENUE);
        assertEq(units, 0);
        assertEq(donationFraction, 0);
        assertEq(basis, 0);
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT), 0);
        ICuratorCarryLedger.WithdrawalReceipt memory firstWithdrawal = ICuratorCarryLedger.WithdrawalReceipt({
            venue: VENUE,
            observationFrom: 100,
            observedAt: 100,
            claimUnitsBefore: 200,
            claimUnitsBurned: 100,
            basisBeforeNative: 100,
            retiredBasis: 0,
            basisAfterNative: 100,
            authenticatedReceived: 0,
            donatedReceived: 100,
            roundingUnclassified: 0,
            principalRecovery: 0,
            realizedYield: 0,
            realizedLoss: 0,
            globalShareSeconds: 0,
            venueBasisSeconds: 0
        });
        assertTrue(_verifyOneWithdrawal(ledger, 0, firstWithdrawal));
        assertEq(ledger.withdrawalBatchCount(), 2, "one physical burn did not aggregate once");
        assertEq(ledger.receiptCount(), 0, "withdrawal duplicated reduced source receipts");
    }

    function test_NonDivisibleDonationFractionCarriesWithoutManufacturedGainOrLoss() public {
        ledger.recordVenueSupply(VENUE, 120, 0, 3, 120);

        ICuratorCarryLedger.ReceiptPartition memory first = _withdraw(ledger, VENUE, 40, 4, 1, 120);
        assertEq(first.principalRecovery, 0);
        assertEq(first.realizedYield, 0);
        assertEq(first.realizedLoss, 0);
        (uint256 units, uint256 donationFraction, uint256 basis) = ledger.venueState(VENUE);
        assertEq(units, 3);
        assertEq(donationFraction, 0);
        assertEq(basis, 120);

        ICuratorCarryLedger.ReceiptPartition memory final_ = _withdraw(ledger, VENUE, 120, 3, 3, 120);
        assertEq(final_.principalRecovery, 120);
        assertEq(final_.realizedYield, 0);
        assertEq(final_.realizedLoss, 0);
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT), 0);
        ICuratorCarryLedger.WithdrawalReceipt memory firstWithdrawal = ICuratorCarryLedger.WithdrawalReceipt({
            venue: VENUE,
            observationFrom: 100,
            observedAt: 100,
            claimUnitsBefore: 4,
            claimUnitsBurned: 1,
            basisBeforeNative: 120,
            retiredBasis: 0,
            basisAfterNative: 120,
            authenticatedReceived: 0,
            donatedReceived: 40,
            roundingUnclassified: 0,
            principalRecovery: 0,
            realizedYield: 0,
            realizedLoss: 0,
            globalShareSeconds: 0,
            venueBasisSeconds: 0
        });
        assertTrue(_verifyOneWithdrawal(ledger, 0, firstWithdrawal));
        assertEq(ledger.withdrawalBatchCount(), 2);
        assertEq(ledger.receiptCount(), 0);
    }

    function test_DonationFirstJointRetirementDoesNotManufactureAtomGainOrLoss() public {
        ledger.recordVenueSupply(VENUE, 2, 0, 2, 2);

        // One donated claim unit arrives at the unchanged one-asset price.
        // Retiring it first must not retire authenticated basis or qualify its
        // receipt as yield.
        ICuratorCarryLedger.ReceiptPartition memory donated = _withdraw(ledger, VENUE, 1, 3, 1, 2);
        assertEq(donated.principalRecovery, 0);
        assertEq(donated.realizedYield, 0);
        assertEq(donated.realizedLoss, 0);
        (uint256 units,, uint256 basis) = ledger.venueState(VENUE);
        assertEq(units, 2);
        assertEq(basis, 2);

        ICuratorCarryLedger.ReceiptPartition memory authentic = _withdraw(ledger, VENUE, 2, 2, 2, 2);
        assertEq(authentic.principalRecovery, 2);
        assertEq(authentic.realizedYield, 0);
        assertEq(authentic.realizedLoss, 0);
        (units,, basis) = ledger.venueState(VENUE);
        assertEq(units, 0);
        assertEq(basis, 0);
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT), 0);
    }

    function test_MixedDonationAndAuthenticBurnUsesJointBoundsWithoutGainOrLoss() public {
        ledger.recordVenueSupply(VENUE, 30, 0, 3, 30);
        ICuratorCarryLedger.ReceiptPartition memory mixed = _withdraw(ledger, VENUE, 30, 5, 3, 30);
        assertEq(mixed.principalRecovery, 10);
        assertEq(mixed.realizedYield, 0);
        assertEq(mixed.realizedLoss, 0);
        (uint256 units,, uint256 basis) = ledger.venueState(VENUE);
        assertEq(units, 2);
        assertEq(basis, 20);

        ICuratorCarryLedger.ReceiptPartition memory final_ = _withdraw(ledger, VENUE, 20, 2, 2, 20);
        assertEq(final_.principalRecovery, 20);
        assertEq(final_.realizedYield, 0);
        assertEq(final_.realizedLoss, 0);
    }

    function testFuzz_MixedDonationBoundsConserveAtNativeDecimals(
        uint8 decimalSeed,
        uint16 authenticSeed,
        uint16 donatedSeed,
        uint16 burnSeed,
        uint32 receivedSeed
    ) public {
        uint8[3] memory supported = [uint8(0), uint8(6), uint8(18)];
        uint8 decimals_ = supported[decimalSeed % supported.length];
        (,,, CuratorCarryLedger clone) = _deploy(
            decimals_, keccak256(abi.encode("split-donation", decimalSeed, authenticSeed, donatedSeed, burnSeed))
        );
        uint256 authenticUnits = bound(uint256(authenticSeed), 1, 1000);
        uint256 donatedUnits = bound(uint256(donatedSeed), 1, 1000);
        uint256 unitValue = 10 ** decimals_;
        uint256 basis = authenticUnits * unitValue;
        clone.recordVenueSupply(VENUE, basis, 0, authenticUnits, basis);

        uint256 totalUnits = authenticUnits + donatedUnits;
        uint256 firstBurn = bound(uint256(burnSeed), 1, totalUnits - 1);
        uint256 received = bound(uint256(receivedSeed), 0, firstBurn * unitValue * 2 + 1);
        (ICuratorCarryLedger.ReceiptPartition memory first, uint256 retired) =
            clone.recordVenueWithdrawal(VENUE, received, totalUnits, firstBurn, basis);
        uint256 donatedBurned = firstBurn < donatedUnits ? firstBurn : donatedUnits;
        uint256 authenticBurned = firstBurn - donatedBurned;
        uint256 expectedRetired = authenticBurned == 0
            ? 0
            : authenticBurned == authenticUnits ? basis : basis * authenticBurned / authenticUnits;
        uint256 donatedFloor = received * donatedBurned / firstBurn;
        uint256 authenticatedFloor = received * authenticBurned / firstBurn;
        uint256 unclassified = received - donatedFloor - authenticatedFloor;
        assertLe(unclassified, 1);
        assertEq(donatedFloor + authenticatedFloor + unclassified, received, "source bounds do not conserve");
        assertEq(retired, expectedRetired);
        assertEq(first.realizedYield, authenticatedFloor > retired ? authenticatedFloor - retired : 0);
        assertEq(
            first.realizedLoss,
            retired > authenticatedFloor + unclassified ? retired - authenticatedFloor - unclassified : 0
        );

        (uint256 remainingUnits,, uint256 remainingBasis) = clone.venueState(VENUE);
        _withdraw(clone, VENUE, remainingUnits * unitValue, remainingUnits, remainingUnits, remainingBasis);
        (remainingUnits,, remainingBasis) = clone.venueState(VENUE);
        assertEq(remainingUnits, 0);
        assertEq(remainingBasis, 0);
    }

    function test_FinalExitRoundsSubAtomDonationRemainderAwayFromEligibleYieldAcrossDecimals() public {
        uint8[3] memory decimals_ = [uint8(0), uint8(6), uint8(18)];
        for (uint256 i; i < decimals_.length; ++i) {
            (,,, CuratorCarryLedger clone) = _deploy(decimals_[i], keccak256(abi.encode("donation-dust", i)));
            address venue = address(uint160(0xD000 + i));
            clone.recordVenueSupply(venue, 2, 0, 2, 2);
            ICuratorCarryLedger.ReceiptPartition memory partition = _withdraw(clone, venue, 1, 3, 3, 2);
            assertEq(partition.realizedYield, 0);
            assertEq(clone.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT), 0);
            ICuratorCarryLedger.WithdrawalReceipt memory withdrawal = ICuratorCarryLedger.WithdrawalReceipt({
                venue: venue,
                observationFrom: 100,
                observedAt: 100,
                claimUnitsBefore: 3,
                claimUnitsBurned: 3,
                basisBeforeNative: 2,
                retiredBasis: 2,
                basisAfterNative: 0,
                authenticatedReceived: 0,
                donatedReceived: 0,
                roundingUnclassified: 1,
                principalRecovery: 0,
                realizedYield: 0,
                realizedLoss: 1,
                globalShareSeconds: 0,
                venueBasisSeconds: 0
            });
            assertTrue(_verifyOneWithdrawal(clone, 0, withdrawal), "unclassified atom was assigned to a source");
            assertEq(clone.withdrawalBatchCount(), 1);
            assertEq(clone.receiptCount(), 0);
        }
    }

    function _assertPartition(address venue, uint256 received, uint256 principal, uint256 yield_, uint256 loss)
        internal
    {
        ledger.recordVenueSupply(venue, 100, 0, 100, 100);
        ICuratorCarryLedger.ReceiptPartition memory partition = _withdraw(ledger, venue, received, 100, 100, 100);
        assertEq(partition.principalRecovery, principal);
        assertEq(partition.realizedYield, yield_);
        assertEq(partition.realizedLoss, loss);
        assertEq(partition.principalRecovery + partition.realizedYield, received);
        assertEq(partition.principalRecovery + partition.realizedLoss, 100);
    }

    function test_ExposureAndShareTimePartitionAggregateExactly() public {
        ledger.recordShareChange(ALICE, 0, 100, 0, 100);
        ledger.recordVenueSupply(VENUE, 100, 0, 100, 100);
        uint64 start = uint64(block.timestamp);
        vm.warp(start + 10);
        ledger.recordShareChange(BOB, 0, 100, 100, 200);
        vm.warp(start + 20);
        _withdraw(ledger, VENUE, 110, 100, 100, 100);
        uint64 end = start + 20;

        uint256 aliceSeconds = ledger.userShareSecondsBetween(ALICE, start, end);
        uint256 bobSeconds = ledger.userShareSecondsBetween(BOB, start, end);
        assertEq(aliceSeconds, 2000);
        assertEq(bobSeconds, 1000, "late depositor received historical share-time");
        assertEq(ledger.globalShareSecondsBetween(start, end), aliceSeconds + bobSeconds);
        ICuratorCarryLedger.WithdrawalReceipt memory withdrawal = ICuratorCarryLedger.WithdrawalReceipt({
            venue: VENUE,
            observationFrom: start,
            observedAt: end,
            claimUnitsBefore: 100,
            claimUnitsBurned: 100,
            basisBeforeNative: 100,
            retiredBasis: 100,
            basisAfterNative: 0,
            authenticatedReceived: 110,
            donatedReceived: 0,
            roundingUnclassified: 0,
            principalRecovery: 100,
            realizedYield: 10,
            realizedLoss: 0,
            globalShareSeconds: 3000,
            venueBasisSeconds: 2000
        });
        assertTrue(_verifyOneWithdrawal(ledger, 0, withdrawal));
    }

    function test_SplitWithdrawalsRetainObservationHistoryAndExcludeLateDepositorHistory() public {
        ledger.recordShareChange(ALICE, 0, 100, 0, 100);
        ledger.recordVenueSupply(VENUE, 100, 0, 2, 100);
        uint64 start = uint64(block.timestamp);
        vm.warp(start + 10);
        _withdraw(ledger, VENUE, 110, 2, 1, 100);
        ledger.recordShareChange(BOB, 0, 100, 100, 200);
        _withdraw(ledger, VENUE, 110, 1, 1, 50);

        ICuratorCarryLedger.WithdrawalReceipt memory first =
            _plainWithdrawal(VENUE, start, start + 10, 2, 1, 100, 50, 50, 110, 50, 60, 500, 500);
        ICuratorCarryLedger.WithdrawalReceipt memory second =
            _plainWithdrawal(VENUE, start, start + 10, 1, 1, 50, 50, 0, 110, 50, 60, 500, 500);
        assertTrue(_verifyOneWithdrawal(ledger, 0, first));
        assertTrue(_verifyOneWithdrawal(ledger, 1, second));
        assertEq(ledger.userShareSecondsBetween(BOB, start, start + 10), 0, "late depositor gained history");
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT), 120);
    }

    function test_SplitWithdrawalsCarryResidualSecondsAcrossLaterObservation() public {
        ledger.recordShareChange(ALICE, 0, 100, 0, 100);
        ledger.recordVenueSupply(VENUE, 100, 0, 2, 100);
        uint64 start = uint64(block.timestamp);
        vm.warp(start + 10);
        _withdraw(ledger, VENUE, 110, 2, 1, 100);
        ledger.recordShareChange(BOB, 0, 50, 100, 150);
        vm.warp(start + 11);
        _withdraw(ledger, VENUE, 55, 1, 1, 50);

        ICuratorCarryLedger.WithdrawalReceipt memory first =
            _plainWithdrawal(VENUE, start, start + 10, 2, 1, 100, 50, 50, 110, 50, 60, 500, 500);
        ICuratorCarryLedger.WithdrawalReceipt memory second =
            _plainWithdrawal(VENUE, start, start + 11, 1, 1, 50, 50, 0, 55, 50, 5, 650, 550);
        assertTrue(_verifyOneWithdrawal(ledger, 0, first));
        assertTrue(_verifyOneWithdrawal(ledger, 1, second));
        assertEq(ledger.userShareSecondsBetween(BOB, start, start + 11), 50);
    }

    function test_ExitKeepsHistoricalShareTimeAndLateDepositGetsNone() public {
        uint64 start = uint64(block.timestamp);
        ledger.recordShareChange(ALICE, 0, 100, 0, 100);
        vm.warp(block.timestamp + 10);
        ledger.recordShareChange(ALICE, 100, 0, 100, 0);
        vm.warp(block.timestamp + 20);
        uint64 end = start + 30;

        assertEq(ledger.userShareSecondsBetween(ALICE, start, end), 1000);
        assertEq(ledger.userCheckpointCount(ALICE), 2);
        ledger.recordShareChange(BOB, 0, 50, 0, 50);
        assertEq(ledger.userShareSecondsBetween(BOB, start, end), 0);
    }

    function test_HistoricalViewsRejectFutureExposureProjection() public {
        uint64 nowTs = uint64(block.timestamp);
        uint64 future = nowTs + 1;
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidInterval.selector, nowTs, future));
        ledger.userShareSecondsBetween(ALICE, nowTs, future);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidInterval.selector, nowTs, future));
        ledger.globalShareSecondsBetween(nowTs, future);
    }

    function test_CuratorSuccessionAndRenouncePreserveTenureHistory() public {
        ledger.recordCurator(CURATOR_A);
        vm.warp(block.timestamp + 10);
        ledger.recordCurator(CURATOR_B);
        vm.warp(block.timestamp + 20);
        ledger.recordCurator(address(0));

        assertEq(ledger.curatorTenureCount(), 2);
        CuratorCarryLedger.CuratorTenure memory first = ledger.curatorTenureAt(0);
        CuratorCarryLedger.CuratorTenure memory second = ledger.curatorTenureAt(1);
        assertEq(first.curator, CURATOR_A);
        assertEq(first.endedAt - first.startedAt, 10);
        assertEq(second.curator, CURATOR_B);
        assertEq(second.endedAt - second.startedAt, 20);
        assertEq(ledger.currentCurator(), address(0));
    }

    function test_SourceEligibilityExcludesRecoveryBackingAndDonation() public {
        assertTrue(ledger.yieldComponentEligible(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT));
        assertTrue(ledger.yieldComponentEligible(ICuratorCarryLedger.ReceiptSource.CONVERTED_REWARD));
        assertFalse(ledger.yieldComponentEligible(ICuratorCarryLedger.ReceiptSource.PRINCIPAL_RECOVERY));
        assertFalse(ledger.yieldComponentEligible(ICuratorCarryLedger.ReceiptSource.BOND));
        assertFalse(ledger.yieldComponentEligible(ICuratorCarryLedger.ReceiptSource.BRIDGE));
        assertFalse(ledger.yieldComponentEligible(ICuratorCarryLedger.ReceiptSource.DONATION));

        ledger.recordShareChange(ALICE, 0, 1, 0, 1);
        uint64 start = uint64(block.timestamp);
        uint64 end = start + 1;
        vm.warp(end);
        uint256 receiptId = ledger.recordConvertedReward(VENUE, 9, start, end);
        ICuratorCarryLedger.Receipt memory receipt =
            _receipt(VENUE, ICuratorCarryLedger.ReceiptSource.CONVERTED_REWARD, start, end, 0, 0, 0, 9, 0, 1, 0);
        assertTrue(ledger.verifyReceipt(receiptId, receipt));
    }

    function test_UnauthorizedMutationAndInvalidJournalRevertAtomically() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(CuratorCarryLedger.NotVault.selector);
        ledger.recordVenueSupply(VENUE, 100, 0, 3, 100);

        ledger.recordVenueSupply(VENUE, 100, 0, 3, 100);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidBasis.selector, VENUE, 100, 34));
        _withdraw(ledger, VENUE, 40, 3, 1, 34);
        (uint256 units,, uint256 basis) = ledger.venueState(VENUE);
        assertEq(units, 3);
        assertEq(basis, 100);
        assertEq(ledger.receiptCount(), 0);
    }

    function test_SingleWithdrawalCommitmentRejectsWrongPreimageAndMissingId() public {
        ledger.recordVenueSupply(VENUE, 100, 0, 100, 100);
        _withdraw(ledger, VENUE, 110, 100, 100, 100);
        ICuratorCarryLedger.WithdrawalReceipt memory withdrawal =
            _plainWithdrawal(VENUE, 100, 100, 100, 100, 100, 100, 0, 110, 100, 10, 0, 0);
        assertTrue(_verifyOneWithdrawal(ledger, 0, withdrawal));
        withdrawal.realizedYield = 11;
        assertFalse(_verifyOneWithdrawal(ledger, 0, withdrawal));
        assertFalse(_verifyOneWithdrawal(ledger, 1, withdrawal));
    }

    function test_WithdrawalBatchCommitsOrderAndDonationAdjustedLoss() public {
        address secondVenue = address(0xBEE2);
        ledger.recordVenueSupply(VENUE, 100, 0, 100, 100);
        ledger.recordVenueSupply(secondVenue, 100, 0, 100, 100);
        ICuratorCarryLedger.WithdrawalFact[] memory facts = new ICuratorCarryLedger.WithdrawalFact[](2);
        facts[0] = ICuratorCarryLedger.WithdrawalFact(VENUE, 75, 200, 100, 100);
        facts[1] = ICuratorCarryLedger.WithdrawalFact(secondVenue, 110, 100, 100, 100);
        (uint256[] memory losses, uint256[] memory retiredBases) = ledger.recordVenueWithdrawalBatch(facts);
        assertEq(losses[0], 0);
        assertEq(losses[1], 0);
        assertEq(retiredBases[0], 0);
        assertEq(retiredBases[1], 100);

        ICuratorCarryLedger.WithdrawalReceipt[] memory receipts = new ICuratorCarryLedger.WithdrawalReceipt[](2);
        receipts[0] = ICuratorCarryLedger.WithdrawalReceipt({
            venue: VENUE,
            observationFrom: 100,
            observedAt: 100,
            claimUnitsBefore: 200,
            claimUnitsBurned: 100,
            basisBeforeNative: 100,
            retiredBasis: 0,
            basisAfterNative: 100,
            authenticatedReceived: 0,
            donatedReceived: 75,
            roundingUnclassified: 0,
            principalRecovery: 0,
            realizedYield: 0,
            realizedLoss: 0,
            globalShareSeconds: 0,
            venueBasisSeconds: 0
        });
        receipts[1] = ICuratorCarryLedger.WithdrawalReceipt({
            venue: secondVenue,
            observationFrom: 100,
            observedAt: 100,
            claimUnitsBefore: 100,
            claimUnitsBurned: 100,
            basisBeforeNative: 100,
            retiredBasis: 100,
            basisAfterNative: 0,
            authenticatedReceived: 110,
            donatedReceived: 0,
            roundingUnclassified: 0,
            principalRecovery: 100,
            realizedYield: 10,
            realizedLoss: 0,
            globalShareSeconds: 0,
            venueBasisSeconds: 0
        });
        assertTrue(ledger.verifyWithdrawalBatch(0, receipts));
        ICuratorCarryLedger.WithdrawalReceipt memory first = receipts[0];
        receipts[0] = receipts[1];
        receipts[1] = first;
        assertFalse(ledger.verifyWithdrawalBatch(0, receipts), "entry order not committed");
        receipts[1].realizedLoss = 14;
        assertFalse(ledger.verifyWithdrawalBatch(0, receipts), "tampered batch verified");

        ICuratorCarryLedger.WithdrawalFact[] memory finalFact = new ICuratorCarryLedger.WithdrawalFact[](1);
        finalFact[0] = ICuratorCarryLedger.WithdrawalFact(VENUE, 100, 100, 100, 100);
        (losses, retiredBases) = ledger.recordVenueWithdrawalBatch(finalFact);
        assertEq(losses[0], 0, "donation-first retirement manufactured a final loss");
        assertEq(retiredBases[0], 100);
    }

    function test_WithdrawalBatchRejectsZeroAndOversize() public {
        ICuratorCarryLedger.WithdrawalFact[] memory empty = new ICuratorCarryLedger.WithdrawalFact[](0);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidBatchSize.selector, 0));
        ledger.recordVenueWithdrawalBatch(empty);
        ICuratorCarryLedger.WithdrawalFact[] memory oversized = new ICuratorCarryLedger.WithdrawalFact[](9);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidBatchSize.selector, 9));
        ledger.recordVenueWithdrawalBatch(oversized);
    }

    function test_Gas_ColdWorstBranchWithdrawalBatchFitsReserveSchedule() public {
        ICuratorCarryLedger.WithdrawalFact[] memory facts = new ICuratorCarryLedger.WithdrawalFact[](8);
        for (uint256 i; i < facts.length; ++i) {
            address venue = address(uint160(0xF000 + i));
            ledger.recordVenueSupply(venue, 100, 0, 100, 100);
            // Physical units include a same-size donation. Burning all units
            // exercises donation synchronization, basis retirement, and the
            // eligible-yield storage path in the same fact.
            facts[i] = ICuratorCarryLedger.WithdrawalFact(venue, 300, 200, 200, 100);
        }
        vm.warp(block.timestamp + 14 days);
        uint256 snapshot = vm.snapshotState();

        ICuratorCarryLedger.WithdrawalFact[] memory one = new ICuratorCarryLedger.WithdrawalFact[](1);
        one[0] = facts[0];
        vm.cool(address(ledger));
        uint256 beforeGas = gasleft();
        ledger.recordVenueWithdrawalBatch(one);
        uint256 oneGas = beforeGas - gasleft();

        assertTrue(vm.revertToState(snapshot));
        vm.cool(address(ledger));
        beforeGas = gasleft();
        ledger.recordVenueWithdrawalBatch(facts);
        uint256 eightGas = beforeGas - gasleft();

        emit log_named_uint("cold one-fact carry journal gas", oneGas);
        emit log_named_uint("cold eight-fact carry journal gas", eightGas);
        assertLt(oneGas, 360_000, "one-fact journal exceeds staged reserve allowance");
        assertLt(eightGas, 2_460_000, "eight-fact journal exceeds staged reserve allowance");
    }

    function _withdraw(
        CuratorCarryLedger target,
        address venue,
        uint256 received,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        uint256 basisBeforeNative
    ) internal returns (ICuratorCarryLedger.ReceiptPartition memory partition) {
        (partition,) = target.recordVenueWithdrawal(
            venue, received, claimUnitsBefore, claimUnitsBurned, basisBeforeNative
        );
    }

    function _verifyOneWithdrawal(
        CuratorCarryLedger target,
        uint256 batchId,
        ICuratorCarryLedger.WithdrawalReceipt memory withdrawal
    ) internal view returns (bool) {
        ICuratorCarryLedger.WithdrawalReceipt[] memory receipts = new ICuratorCarryLedger.WithdrawalReceipt[](1);
        receipts[0] = withdrawal;
        return target.verifyWithdrawalBatch(batchId, receipts);
    }

    function _plainWithdrawal(
        address venue,
        uint64 observationFrom,
        uint64 observedAt,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        uint256 basisBeforeNative,
        uint256 retiredBasis,
        uint256 basisAfterNative,
        uint256 authenticatedReceived,
        uint256 principalRecovery,
        uint256 realizedYield,
        uint256 globalShareSeconds,
        uint256 venueBasisSeconds
    ) internal pure returns (ICuratorCarryLedger.WithdrawalReceipt memory withdrawal) {
        withdrawal = ICuratorCarryLedger.WithdrawalReceipt({
                venue: venue,
                observationFrom: observationFrom,
                observedAt: observedAt,
                claimUnitsBefore: claimUnitsBefore,
                claimUnitsBurned: claimUnitsBurned,
                basisBeforeNative: basisBeforeNative,
                retiredBasis: retiredBasis,
                basisAfterNative: basisAfterNative,
                authenticatedReceived: authenticatedReceived,
                donatedReceived: 0,
                roundingUnclassified: 0,
                principalRecovery: principalRecovery,
                realizedYield: realizedYield,
                realizedLoss: 0,
                globalShareSeconds: globalShareSeconds,
                venueBasisSeconds: venueBasisSeconds
            });
    }

    function _receipt(
        address venue,
        ICuratorCarryLedger.ReceiptSource source,
        uint64 earnedFrom,
        uint64 earnedTo,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        uint256 principalRecovery,
        uint256 realizedYield,
        uint256 realizedLoss,
        uint256 globalShareSeconds,
        uint256 venueBasisSeconds
    ) internal pure returns (ICuratorCarryLedger.Receipt memory receipt) {
        receipt = ICuratorCarryLedger.Receipt({
            venue: venue,
            source: source,
            earnedFrom: earnedFrom,
            earnedTo: earnedTo,
            claimUnitsBefore: claimUnitsBefore,
            claimUnitsBurned: claimUnitsBurned,
            principalRecovery: principalRecovery,
            realizedYield: realizedYield,
            realizedLoss: realizedLoss,
            roundingUnclassified: 0,
            globalShareSeconds: globalShareSeconds,
            venueBasisSeconds: venueBasisSeconds
        });
    }
}
