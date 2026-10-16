// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CarryDecimalToken, CarryCloneFactoryHarness} from "./CuratorCarryLedger.t.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";

/// @notice Original/candidate trace characterization, not arbitrary-storage equivalence.
contract CarryFullCloseMaturityEquivalenceTest is Test {
    CuratorCarryLedger internal ledger;
    uint64 internal constant START = 100;
    uint256 internal constant DURATION = 7 days;
    address internal constant USER = address(0xA11CE);
    address internal constant VENUE = address(0xBEE1);

    function setUp() public {
        vm.warp(START);
        CuratorCarryLedger impl = new CuratorCarryLedger();
        CarryCloneFactoryHarness factory = new CarryCloneFactoryHarness(address(impl));
        CarryDecimalToken token = new CarryDecimalToken(18);
        ledger = CuratorCarryLedger(factory.deploy(address(this), address(token), address(this), bytes32("full-close")));
        assertEq(ledger.vault(), address(this));
        assertEq(address(ledger).code.length, 45);
    }

    function test_YoungFullClosePreservesHistoryAndEvents() public {
        _singleClose(2 days);
    }

    function test_ExactExpiryFullClosePreservesHistoryAndEvents() public {
        _singleClose(7 days);
    }

    function test_MatureFullClosePreservesHistoryAndEvents() public {
        _singleClose(37 days);
    }

    function _singleClose(uint256 elapsed) internal {
        ledger.recordExposureCheckpoint(0, 700);
        vm.warp(START + elapsed);
        _close(700, 700 * elapsed);
        assertEq(ledger.cumulativeExposureAt(uint64(START + elapsed / 2)), 700 * (elapsed / 2));
        _snapshot("single close");
    }

    function test_MixedPartiallyConsumedYoungFirstFullClose() public {
        ledger.recordExposureCheckpoint(0, 700);
        vm.warp(START + 6 days);
        ledger.recordExposureCheckpoint(700, 1400);
        vm.warp(START + 8 days);
        ledger.recordExposureCheckpoint(1400, 1000);
        _assertMaturity(1000, 700, 300, 700 + 300 * 2 days / DURATION);
        vm.warp(START + 9 days);
        _close(1000, 700 * 6 days + 1400 * 2 days + 1000 * 1 days);
        assertEq(ledger.cumulativeExposureAt(START + 7 days), 700 * 6 days + 1400 * 1 days);
        _snapshot("mixed partial close");
    }

    function test_SameTimestampCloseRefillKeepsGraceAndCoalescesHistory() public {
        ledger.recordExposureCheckpoint(0, 700);
        uint64 graceStart = ledger.graceStartedAt();
        uint64 graceEnd = ledger.graceEndsAt();
        _close(700, 0);
        assertEq(ledger.exposureCheckpointCount(), 1);
        ledger.recordExposureCheckpoint(0, 1400);
        assertEq(ledger.exposureCheckpointCount(), 1);
        assertEq(ledger.graceStartedAt(), graceStart);
        assertEq(ledger.graceEndsAt(), graceEnd);
        vm.warp(START + 2 days);
        _assertMaturity(1400, 0, 1400, 400);
        _close(1400, 1400 * 2 days);
        _snapshot("same time refill");
    }

    function test_LaterRefillPreservesHistoryAndDownstreamReceiptAttribution() public {
        ledger.recordShareChange(USER, 0, 100, 0, 100);
        ledger.recordVenueSupply(VENUE, 100, 0, 100, 100);
        ledger.recordExposureCheckpoint(0, 700);
        vm.warp(START + 10 days);
        _close(700, 700 * 10 days);
        vm.warp(START + 12 days);
        ledger.recordExposureCheckpoint(0, 350);
        assertEq(ledger.graceStartedAt(), START);
        assertEq(ledger.graceEndsAt(), START + DURATION);
        vm.warp(START + 14 days);
        _assertMaturity(350, 0, 350, 100);
        uint256 totalIntegral = 700 * 10 days + 350 * 2 days;
        _close(350, totalIntegral);
        (ICuratorCarryLedger.ReceiptPartition memory partition, uint256 retiredBasis) =
            ledger.recordVenueWithdrawal(VENUE, 110, 100, 100, 100);
        assertEq(partition.principalRecovery, 100);
        assertEq(partition.realizedYield, 10);
        assertEq(partition.realizedLoss, 0);
        assertEq(retiredBasis, 100);
        ICuratorCarryLedger.WithdrawalReceipt[] memory receipts = new ICuratorCarryLedger.WithdrawalReceipt[](1);
        receipts[0] = ICuratorCarryLedger.WithdrawalReceipt({
            venue: VENUE,
            observationFrom: START,
            observedAt: START + 14 days,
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
            globalShareSeconds: 100 * 14 days,
            venueBasisSeconds: 100 * 14 days
        });
        assertEq(ledger.withdrawalBatchCount(), 1);
        assertEq(ledger.withdrawalBatchHash(0), keccak256(abi.encode(receipts)));
        assertTrue(ledger.verifyWithdrawalBatch(0, receipts));
        assertEq(ledger.receiptCount(), 0, "ordinary withdrawal does not append legacy receipts");
        assertEq(ledger.rawObservationLotCount(), 1);
        ICuratorCarryLedger.RawObservationLot memory lot = ledger.rawObservationLotAt(0);
        assertEq(lot.venue, VENUE);
        assertEq(lot.observationFrom, START);
        assertEq(lot.observationTo, START + 14 days);
        assertEq(lot.withdrawalBatchId, 0);
        assertEq(lot.batchEntryIndex, 0);
        assertEq(lot.amountNative, 10);
        assertEq(lot.receiptHash, keccak256(abi.encode(receipts[0])));
        assertTrue(ledger.verifyRawObservationLot(0, receipts[0]));
        assertEq(ledger.cumulativeExposureAt(lot.observationTo), totalIntegral);
        assertEq(ledger.globalShareSecondsBetween(START, START + 14 days), 100 * 14 days);
        _snapshot("later refill receipt");
    }

    function test_ExistingValidationAndCumulativeOverflowStillRevert() public {
        ledger.recordExposureCheckpoint(0, 100);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidExposureState.selector, 100, 99));
        ledger.recordExposureCheckpoint(99, 0);
        vm.warp(uint256(type(uint64).max) + 1);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.TimestampOverflow.selector, vm.getBlockTimestamp()));
        ledger.recordExposureCheckpoint(100, 0);
        vm.warp(START);
        // Pin existing tracked-exposure validation. Corrupt-state equivalence
        // beyond this unchanged guard is expressly outside the hypothesis.
        vm.store(address(ledger), bytes32(uint256(21)), bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidMaturityState.selector, 100, 101));
        ledger.recordExposureCheckpoint(100, 0);
        vm.store(address(ledger), bytes32(uint256(21)), bytes32(0));
        uint256 checkpoints = uint256(keccak256(abi.encode(uint256(14))));
        vm.store(address(ledger), bytes32(checkpoints + 2), bytes32(type(uint256).max));
        vm.warp(START + 1);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorCarryLedger.ExposureCumulativeOverflow.selector, type(uint256).max, 100)
        );
        ledger.recordExposureCheckpoint(100, 0);
        assertEq(ledger.liveExposure(), 100);
        assertEq(ledger.exposureCheckpointCount(), 1);
    }

    function testFuzz_BoundedLotModelFullCloseAndRefill(uint256 seed, uint8 rawSteps) public {
        uint256 steps = bound(uint256(rawSteps), 1, 12);
        uint256[] memory amounts = new uint256[](steps);
        uint256[] memory timestamps = new uint256[](steps);
        uint256 exposure;
        uint256 integral;
        uint256 previousTime = START;
        for (uint256 i; i < steps; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 nowTs = previousTime + (seed % (3 days + 1));
            vm.warp(nowTs);
            integral += exposure * (nowTs - previousTime);
            uint256 next = exposure;
            if (i == 0 || seed & 1 == 0) {
                uint256 added = 1 + ((seed >> 32) % 1000);
                next += added;
                amounts[i] = added;
                timestamps[i] = nowTs;
            } else {
                uint256 removed = 1 + ((seed >> 32) % exposure);
                next -= removed;
                uint256 rest = removed;
                for (uint256 j = i; j > 0 && rest != 0;) {
                    --j;
                    uint256 taken = amounts[j] < rest ? amounts[j] : rest;
                    amounts[j] -= taken;
                    rest -= taken;
                }
                assertEq(rest, 0);
            }
            ledger.recordExposureCheckpoint(exposure, next);
            exposure = next;
            previousTime = nowTs;
            uint256 mature;
            uint256 weighted;
            for (uint256 j; j <= i; ++j) {
                if (nowTs - timestamps[j] >= DURATION) mature += amounts[j];
                else weighted += amounts[j] * (nowTs - timestamps[j]);
            }
            _assertMaturity(exposure, mature, exposure - mature, mature + weighted / DURATION);
            assertEq(ledger.cumulativeExposureAt(uint64(nowTs)), integral);
            if (exposure == 0) {
                // Keep the next bounded removal away from modulo zero.
                ledger.recordExposureCheckpoint(0, 1);
                amounts[i] += 1;
                timestamps[i] = nowTs;
                exposure = 1;
            }
        }
        if (exposure != 0) _close(exposure, integral);
        uint64 originalGrace = ledger.graceStartedAt();
        vm.warp(previousTime + 1 days);
        ledger.recordExposureCheckpoint(0, 700);
        assertEq(ledger.graceStartedAt(), originalGrace);
        vm.warp(previousTime + 3 days);
        _assertMaturity(700, 0, 700, 200);
        _close(700, integral + 700 * 2 days);
        _snapshot("bounded model close refill");
    }

    function _close(uint256 beforeExposure, uint256 cumulative) internal {
        uint256 lotArrayLength = uint256(vm.load(address(ledger), bytes32(uint256(16))));
        bytes32 lotContents = _lotContents(lotArrayLength);
        vm.recordLogs();
        ledger.recordExposureCheckpoint(beforeExposure, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2, "full close event count");
        assertEq(logs[0].emitter, address(ledger));
        assertEq(logs[0].topics[0], keccak256("MaturityExposureUpdated(uint64,uint256,uint256,uint256)"));
        assertEq(logs[0].topics[1], bytes32(vm.getBlockTimestamp()));
        assertEq(logs[0].data, abi.encode(uint256(0), uint256(0), uint256(0)));
        assertEq(logs[1].topics[0], keccak256("ExposureCheckpointed(uint64,uint256,uint256)"));
        assertEq(logs[1].topics[1], bytes32(vm.getBlockTimestamp()));
        assertEq(logs[1].data, abi.encode(uint256(0), cumulative));
        _assertMaturity(0, 0, 0, 0);
        assertEq(ledger.liveExposure(), 0);
        assertEq(ledger.cumulativeExposureAt(uint64(vm.getBlockTimestamp())), cumulative);
        assertEq(uint256(vm.load(address(ledger), bytes32(uint256(16)))), lotArrayLength, "lot array pruned");
        assertEq(_lotContents(lotArrayLength), lotContents, "full close edited lot contents");
        for (uint256 slot = 17; slot <= 21; ++slot) {
            assertEq(vm.load(address(ledger), bytes32(slot)), bytes32(0), "full-close scalar final state");
        }
    }

    function _assertMaturity(uint256 live, uint256 mature, uint256 maturing, uint256 eligible) internal view {
        (uint256 a, uint256 b, uint256 c, uint256 d) = ledger.maturityStateAt(uint64(vm.getBlockTimestamp()));
        assertEq(a, live);
        assertEq(b, mature);
        assertEq(c, maturing);
        assertEq(d, eligible);
    }

    function _lotContents(uint256 length) internal view returns (bytes32 digest) {
        uint256 data = uint256(keccak256(abi.encode(uint256(16))));
        for (uint256 i; i < 3 * length; ++i) {
            digest = keccak256(abi.encode(digest, vm.load(address(ledger), bytes32(data + i))));
        }
    }

    function _snapshot(string memory label) internal {
        bytes32 historyHash;
        for (uint256 i; i < ledger.exposureCheckpointCount(); ++i) {
            historyHash = keccak256(abi.encode(historyHash, ledger.exposureCheckpointAt(i)));
        }
        bytes32 receiptFacts;
        for (uint256 i; i < ledger.withdrawalBatchCount(); ++i) {
            receiptFacts = keccak256(abi.encode(receiptFacts, ledger.withdrawalBatchHash(i)));
        }
        for (uint256 i; i < ledger.rawObservationLotCount(); ++i) {
            receiptFacts = keccak256(abi.encode(receiptFacts, ledger.rawObservationLotAt(i)));
        }
        emit log_named_bytes32(
            label,
            keccak256(
                abi.encode(
                    historyHash,
                    receiptFacts,
                    ledger.graceStartedAt(),
                    ledger.graceEndsAt(),
                    ledger.liveExposure(),
                    ledger.cumulativeExposureAt(uint64(vm.getBlockTimestamp())),
                    ledger.withdrawalBatchCount(),
                    ledger.rawObservationLotCount()
                )
            )
        );
    }
}
