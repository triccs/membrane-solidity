// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CarryDecimalToken, CarryCloneFactoryHarness} from "./CuratorCarryLedger.t.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";

/// @dev Versioned test lens, not a production ABI. Anchors: existing
/// CarryFullCloseMaturityEquivalence.t.sol:_close/_lotContents (slots16..21,
/// three words/lot); CuratorCarryLedger.sol:MaturityLot and field declarations.
/// The mixed-state setup below independently pins every nonzero scalar anchor.
library CarryMaturityQueueLens {
    struct Lot {
        uint64 ts;
        uint256 cumulative;
        uint256 weighted;
    }

    struct Snapshot {
        uint256 length;
        uint256 head;
        uint256 tail;
        uint256 base;
        uint256 baseW;
        uint256 mature;
        bool oversized;
        bytes32 backing;
        Lot[] lots;
    }

    function read(Vm vm_, address ledger) internal view returns (Snapshot memory s) {
        s.length = uint256(vm_.load(ledger, bytes32(uint256(16))));
        s.head = uint256(vm_.load(ledger, bytes32(uint256(17))));
        s.tail = uint256(vm_.load(ledger, bytes32(uint256(18))));
        s.base = uint256(vm_.load(ledger, bytes32(uint256(19))));
        s.baseW = uint256(vm_.load(ledger, bytes32(uint256(20))));
        s.mature = uint256(vm_.load(ledger, bytes32(uint256(21))));
        // Each selected action has at most four checkpoints; depth50 plus setup
        // can append fewer than256 lots. A larger length FAILS observation.
        if (s.length > 256) {
            s.oversized = true;
            return s;
        }
        s.lots = new Lot[](s.length);
        uint256 data = uint256(keccak256(abi.encode(uint256(16))));
        s.backing = keccak256(abi.encode(s.length));
        for (uint256 i; i < s.length; ++i) {
            bytes32 a = vm_.load(ledger, bytes32(data + 3 * i));
            bytes32 b = vm_.load(ledger, bytes32(data + 3 * i + 1));
            bytes32 c = vm_.load(ledger, bytes32(data + 3 * i + 2));
            s.backing = keccak256(abi.encode(s.backing, a, b, c));
            s.lots[i] = Lot(uint64(uint256(a)), uint256(b), uint256(c));
        }
    }

    function sameBacking(Snapshot memory a, Snapshot memory b) internal pure returns (bool) {
        return !a.oversized && !b.oversized && a.length == b.length && a.backing == b.backing;
    }

    function valid(Snapshot memory s, uint256 live, uint256 nowTs, uint256 cap) internal pure returns (bool) {
        if (s.oversized || s.head > s.tail || s.tail > s.length || live > cap || s.mature > live || s.base > s.mature) {
            return false;
        }
        if (s.head == s.tail) {
            return s.head == 0 && s.base == 0 && s.baseW == 0 && s.mature == live;
        }
        uint256 expectedBase = s.head == 0 ? 0 : s.lots[s.head - 1].cumulative;
        uint256 expectedBaseW = s.head == 0 ? 0 : s.lots[s.head - 1].weighted;
        if (s.base != expectedBase || s.baseW != expectedBaseW) return false;
        uint256 priorC;
        uint256 priorW;
        uint64 priorTs;
        // Include expired prefix [0,head), not only active indices.
        for (uint256 i; i < s.tail; ++i) {
            Lot memory lot = s.lots[i];
            if (lot.cumulative <= priorC || lot.cumulative > live || lot.ts > nowTs || (i != 0 && lot.ts <= priorTs)) {
                return false;
            }
            if (lot.weighted > lot.cumulative * uint256(type(uint64).max)) return false;
            uint256 amount = lot.cumulative - priorC;
            if (lot.weighted != priorW + amount * uint256(lot.ts)) return false;
            priorC = lot.cumulative;
            priorW = lot.weighted;
            priorTs = lot.ts;
        }
        if (s.tail > priorC || s.base > priorC || s.baseW > priorW || s.head + s.tail > 2 * cap) return false;
        return s.mature + (priorC - s.base) == live;
    }

    /// @dev Linear positive-lot reconstruction, independent of binary search,
    /// cumulative expiry differences and the implementation's view algorithm.
    function virtualState(Snapshot memory s, uint256 nowTs, uint256 duration)
        internal
        pure
        returns (uint256 mature, uint256 young, uint256 eligible)
    {
        mature = s.mature;
        uint256 weightedAge;
        for (uint256 i = s.head; i < s.tail; ++i) {
            uint256 prior = i == 0 ? 0 : s.lots[i - 1].cumulative;
            uint256 amount = s.lots[i].cumulative - prior;
            uint256 age = nowTs - uint256(s.lots[i].ts);
            if (age >= duration) {
                mature += amount;
            } else {
                young += amount;
                weightedAge += amount * age;
            }
        }
        eligible = mature + weightedAge / duration;
    }
}

/// @dev Unit Registry/vault seam only: real initialized ledger/factory/token;
/// no production Registry, draw, custody or allocator wiring is claimed.
contract CarryFullCloseMaturityHandler is Test {
    CuratorCarryLedger public immutable ledger;
    CuratorCarryLedger public immutable implementation;
    CarryCloneFactoryHarness public immutable factory;
    CarryDecimalToken public immutable asset;
    uint256 public immutable cap;
    uint256 public constant DURATION = 7 days;
    uint256 public totalCalls;
    uint256[6] public calls;
    uint256 public ghostIntegral;
    uint256 public ghostObservedAt;
    uint256 public ghostLive;
    bool public unexpectedRevert;
    bool public transitionViolation;
    bool public layoutPinned;
    bytes public lastRevert;

    constructor() {
        implementation = CuratorCarryLedger(payable(VmContractHelper49(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D).deployCode({_artifact: "contracts/vaults/CuratorCarryLedger.sol:CuratorCarryLedger"})));
        factory = new CarryCloneFactoryHarness(address(implementation));
        asset = new CarryDecimalToken(18);
        ledger = CuratorCarryLedger(
            factory.deploy(address(this), address(asset), address(this), bytes32("stateful-maturity"))
        );
        cap = ledger.MAX_MATURITY_EXPOSURE();
        ghostObservedAt = vm.getBlockTimestamp();
        // Reachable anchor: preexisting mature5, then expire3 while a younger
        // boundary survives and is shortened. This distinguishes base3/mature8.
        _checkpoint(7);
        vm.warp(100 + DURATION);
        _checkpoint(5);
        _checkpoint(8);
        vm.warp(100 + DURATION + DURATION / 2);
        _checkpoint(12);
        vm.warp(100 + 2 * DURATION);
        _checkpoint(11);
        CarryMaturityQueueLens.Snapshot memory s = CarryMaturityQueueLens.read(vm, address(ledger));
        layoutPinned = s.length == 2 && s.head == 1 && s.tail == 2 && s.base == 3 && s.baseW == 3 * (100 + DURATION)
            && s.mature == 8 && s.lots[0].ts == 100 + DURATION && s.lots[0].cumulative == 3
            && s.lots[0].weighted == 3 * (100 + DURATION) && s.lots[1].ts == 100 + DURATION + DURATION / 2
            && s.lots[1].cumulative == 6
            && s.lots[1].weighted == 3 * (100 + DURATION) + 3 * (100 + DURATION + DURATION / 2);
    }

    function increase(uint256 raw) external {
        _count(0);
        uint256 live = ledger.liveExposure();
        _checkpoint(live == cap ? live : live + bound(raw, 1, cap - live));
    }

    function partialClose(uint256 raw) external {
        _count(1);
        uint256 live = ledger.liveExposure();
        _checkpoint(live > 1 ? live - bound(raw, 1, live - 1) : 0);
    }

    function fullClose() external {
        _count(2);
        _checkpoint(0);
    }

    function advanceAndChange(uint256 raw, uint256 dt) external {
        _count(3);
        _advance(bound(dt, 0, 2 * DURATION));
        uint256 mode = raw % 4;
        _checkpoint(mode == 0 ? 0 : mode == 1 ? cap : mode == 2 ? cap / 2 : bound(raw, 1, cap));
    }

    function refill(uint256 raw, bool later) external {
        _count(4);
        if (!_checkpoint(0)) return;
        if (later) _advance(1 days);
        _checkpoint(bound(raw, 1, cap));
    }

    function sameTimeCycle(uint256 raw) external {
        _count(5);
        if (!_checkpoint(0)) return;
        uint256 amount = bound(raw, 2, cap);
        if (!_checkpoint(amount) || !_checkpoint(amount - 1)) return;
        _checkpoint(amount); // Shorten then merge the same timestamp boundary.
    }

    function _count(uint256 i) private {
        ++calls[i];
        ++totalCalls;
    }

    function _advance(uint256 dt) private {
        uint256 next = vm.getBlockTimestamp() + dt;
        uint256 limit = uint256(type(uint64).max) - DURATION;
        vm.warp(next > limit ? limit : next);
    }

    function _checkpoint(uint256 next) private returns (bool) {
        uint256 live = ledger.liveExposure();
        uint64 nowTs = uint64(vm.getBlockTimestamp());
        uint256 beforeCount = ledger.exposureCheckpointCount();
        uint64 lastTs = beforeCount == 0 ? 0 : ledger.exposureCheckpointAt(beforeCount - 1).timestamp;
        uint64 graceStart = ledger.graceStartedAt();
        uint64 graceEnd = ledger.graceEndsAt();
        CarryMaturityQueueLens.Snapshot memory prior = CarryMaturityQueueLens.read(vm, address(ledger));
        vm.recordLogs();
        (bool ok, bytes memory reason) =
            address(ledger).call(abi.encodeCall(CuratorCarryLedger.recordExposureCheckpoint, (live, next)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // fail_on_revert=false must not silently discard unexpected valid-call failures.
        if (!ok) {
            unexpectedRevert = true;
            lastRevert = reason;
            return false;
        }
        ghostIntegral += ghostLive * (uint256(nowTs) - ghostObservedAt);
        ghostObservedAt = nowTs;
        ghostLive = next;
        uint256 expectedCount =
            live == next ? beforeCount : beforeCount != 0 && lastTs == nowTs ? beforeCount : beforeCount + 1;
        if (ledger.exposureCheckpointCount() != expectedCount) transitionViolation = true;
        try ledger.cumulativeExposureAt(nowTs) returns (uint256 integral) {
            if (integral != ghostIntegral) transitionViolation = true;
        } catch {
            transitionViolation = true;
        }
        uint64 expectedStart = live < next && graceStart == 0 ? nowTs : graceStart;
        uint64 expectedEnd = live < next && graceStart == 0 ? nowTs + uint64(DURATION) : graceEnd;
        if (ledger.graceStartedAt() != expectedStart || ledger.graceEndsAt() != expectedEnd) {
            transitionViolation = true;
        }
        if (live != 0 && next == 0) {
            CarryMaturityQueueLens.Snapshot memory after_ = CarryMaturityQueueLens.read(vm, address(ledger));
            if (
                !CarryMaturityQueueLens.sameBacking(prior, after_) || after_.head != 0 || after_.tail != 0
                    || after_.base != 0 || after_.baseW != 0 || after_.mature != 0
            ) transitionViolation = true;
        }
        _events(logs, live == next, nowTs, next);
        return true;
    }

    function _events(Vm.Log[] memory logs, bool noOp, uint64 nowTs, uint256 next) private {
        if (noOp) {
            if (logs.length != 0) transitionViolation = true;
            return;
        }
        if (logs.length != 2) {
            transitionViolation = true;
            return;
        }
        if (
            logs[0].emitter != address(ledger) || logs[1].emitter != address(ledger) || logs[0].topics.length != 2
                || logs[1].topics.length != 2
        ) {
            transitionViolation = true;
            return;
        }
        if (
            logs[0].topics[0] != keccak256("MaturityExposureUpdated(uint64,uint256,uint256,uint256)")
                || logs[1].topics[0] != keccak256("ExposureCheckpointed(uint64,uint256,uint256)")
                || logs[0].topics[1] != bytes32(uint256(nowTs)) || logs[1].topics[1] != bytes32(uint256(nowTs))
                || keccak256(logs[1].data) != keccak256(abi.encode(next, ghostIntegral))
        ) transitionViolation = true;
        try ledger.maturityStateAt(nowTs) returns (
            uint256 observedLive, uint256 mature, uint256 young, uint256 eligible
        ) {
            if (observedLive != next) {
                transitionViolation = true;
            }
            if (keccak256(logs[0].data) != keccak256(abi.encode(mature, young, eligible))) transitionViolation = true;
        } catch {
            transitionViolation = true;
        }
    }
}

/// @notice Actual-storage reachability checks at repository defaults: 256 runs x 50 depth.
/// Bounded stateful unit evidence, not an unbounded theorem or mutation kill rate.
contract CarryFullCloseMaturityInvariantTest is Test {
    CarryFullCloseMaturityHandler internal handler;
    CuratorCarryLedger internal ledger;

    function setUp() public {
        vm.warp(100);
        handler = new CarryFullCloseMaturityHandler();
        ledger = handler.ledger();
        assertTrue(handler.layoutPinned(), "storage lens drift: mixed anchor mismatch");
        assertFalse(handler.unexpectedRevert(), "anchor checkpoint reverted");
        assertFalse(handler.transitionViolation(), "anchor transition mismatch");
        assertEq(ledger.registry(), address(handler));
        assertEq(ledger.vault(), address(handler));
        assertEq(ledger.factory(), address(handler.factory()));
        assertEq(ledger.asset(), address(handler.asset()));
        assertEq(ledger.assetDecimals(), 18);
        assertEq(ledger.implementationSelf(), address(handler.implementation()));
        assertEq(address(ledger).code.length, 45);
        assertEq(handler.cap(), type(uint256).max / type(uint64).max);
        bytes4[] memory selectors = new bytes4[](6);
        selectors[0] = handler.increase.selector;
        selectors[1] = handler.partialClose.selector;
        selectors[2] = handler.fullClose.selector;
        selectors[3] = handler.advanceAndChange.selector;
        selectors[4] = handler.refill.selector;
        selectors[5] = handler.sameTimeCycle.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function invariant_ActualQueueHasPositiveWeightedPrefixAndTrackedMass() public view {
        CarryMaturityQueueLens.Snapshot memory s = CarryMaturityQueueLens.read(vm, address(ledger));
        assertTrue(CarryMaturityQueueLens.valid(s, ledger.liveExposure(), vm.getBlockTimestamp(), handler.cap()));
    }

    function invariant_VirtualMaturityMatchesIndependentLotReconstruction() public view {
        CarryMaturityQueueLens.Snapshot memory s = CarryMaturityQueueLens.read(vm, address(ledger));
        assertTrue(CarryMaturityQueueLens.valid(s, ledger.liveExposure(), vm.getBlockTimestamp(), handler.cap()));
        (uint256 mature, uint256 young, uint256 eligible) =
            CarryMaturityQueueLens.virtualState(s, vm.getBlockTimestamp(), handler.DURATION());
        (uint256 live, uint256 actualMature, uint256 actualYoung, uint256 actualEligible) =
            ledger.maturityStateAt(uint64(vm.getBlockTimestamp()));
        assertEq(live, ledger.liveExposure());
        assertEq(actualMature, mature);
        assertEq(actualYoung, young);
        assertEq(actualEligible, eligible);
        assertLe(eligible, live);
    }

    function invariant_ValidCallsPreserveHistoryEventsGraceAndFullBacking() public view {
        assertFalse(handler.unexpectedRevert(), "valid Registry call reverted");
        assertFalse(handler.transitionViolation(), "history/events/grace/full backing mismatch");
    }

    function invariant_ExposureIntegralMatchesIndependentLiveIntegration() public view {
        uint256 expected =
            handler.ghostIntegral() + handler.ghostLive() * (vm.getBlockTimestamp() - handler.ghostObservedAt());
        assertEq(ledger.cumulativeExposureAt(uint64(vm.getBlockTimestamp())), expected);
        assertEq(ledger.liveExposure(), handler.ghostLive());
    }

    function afterInvariant() public view {
        assertGt(handler.totalCalls(), 0, "stateful runner called no selected actions");
    }

    function test_AllSixHandlerActionsHaveDeterministicCoverage() public {
        handler.increase(7);
        handler.partialClose(3);
        handler.fullClose();
        handler.advanceAndChange(1, 7 days);
        handler.refill(5, true);
        handler.sameTimeCycle(9);
        for (uint256 i; i < 6; ++i) {
            assertEq(handler.calls(i), 1);
        }
        assertEq(handler.totalCalls(), 6);
        invariant_ActualQueueHasPositiveWeightedPrefixAndTrackedMass();
        invariant_VirtualMaturityMatchesIndependentLotReconstruction();
        invariant_ValidCallsPreserveHistoryEventsGraceAndFullBacking();
        invariant_ExposureIntegralMatchesIndependentLiveIntegration();
    }

    /// @dev Vm.store faults test these detectors, not a production mutation kill rate.
    function test_DetectorRejectsFaultInjectedBase() public {
        CarryMaturityQueueLens.Snapshot memory before_ = CarryMaturityQueueLens.read(vm, address(ledger));
        assertTrue(CarryMaturityQueueLens.valid(before_, ledger.liveExposure(), vm.getBlockTimestamp(), handler.cap()));
        vm.store(address(ledger), bytes32(uint256(19)), bytes32(uint256(9))); // mature8: base<=mature broken.
        CarryMaturityQueueLens.Snapshot memory s = CarryMaturityQueueLens.read(vm, address(ledger));
        assertFalse(CarryMaturityQueueLens.valid(s, ledger.liveExposure(), vm.getBlockTimestamp(), handler.cap()));
    }

    function test_DetectorRejectsFaultInjectedBackingReset() public {
        CarryMaturityQueueLens.Snapshot memory before_ = CarryMaturityQueueLens.read(vm, address(ledger));
        handler.fullClose();
        assertFalse(handler.transitionViolation(), "ordinary full close must preserve backing");
        assertTrue(CarryMaturityQueueLens.sameBacking(before_, CarryMaturityQueueLens.read(vm, address(ledger))));
        vm.store(address(ledger), bytes32(uint256(16)), bytes32(0));
        CarryMaturityQueueLens.Snapshot memory after_ = CarryMaturityQueueLens.read(vm, address(ledger));
        assertFalse(CarryMaturityQueueLens.sameBacking(before_, after_));
    }
}



interface VmContractHelper49 {
    function deployCode(string memory _artifact) external returns (address);
    function deployCode(string memory _artifact, bytes32 _salt) external returns (address);
    function deployCode(string memory _artifact, bytes memory _args) external returns (address);
    function deployCode(string memory _artifact, bytes memory _args, bytes32 _salt) external returns (address);
    function deployCode(string memory _artifact, uint256 _value) external returns (address);
    function deployCode(string memory _artifact, uint256 _value, bytes32 _salt) external returns (address);
    function deployCode(string memory _artifact, bytes memory _args, uint256 _value) external returns (address);
    function deployCode(string memory _artifact, bytes memory _args, uint256 _value, bytes32 _salt) external returns (address);
    function getCode(string memory _artifact) external returns (bytes memory);
}