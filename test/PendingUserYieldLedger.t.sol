// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {PendingUserYieldLedger} from "../contracts/vaults/PendingUserYieldLedger.sol";

contract PendingYieldToken is ERC20 {
    constructor() ERC20("Paired asset", "PAIR") {}
}

contract PendingYieldCarryFactory {
    address public immutable carryLedgerImplementation;
    address public immutable pendingUserYieldLedgerImplementation;

    constructor(address carryImplementation_, address pendingImplementation_) {
        carryLedgerImplementation = carryImplementation_;
        pendingUserYieldLedgerImplementation = pendingImplementation_;
    }

    function deployCarry(address vault, address asset, address registry, bytes32 salt)
        external
        returns (address deployed)
    {
        deployed = Clones.cloneDeterministic(carryLedgerImplementation, salt);
        ICuratorCarryLedger(deployed).initialize(vault, asset, registry);
    }

    function deployPending(address vault, address carry, bytes32 salt) external returns (address deployed) {
        deployed = Clones.cloneDeterministic(pendingUserYieldLedgerImplementation, salt);
        PendingUserYieldLedger(deployed).initialize(vault, carry);
    }

    function predictPending(bytes32 salt) external view returns (address) {
        return Clones.predictDeterministicAddress(pendingUserYieldLedgerImplementation, salt, address(this));
    }
}

contract CounterfeitPendingYieldFactory {
    address public immutable pendingUserYieldLedgerImplementation;

    constructor(address implementation_) {
        pendingUserYieldLedgerImplementation = implementation_;
    }

    function deployPending(address vault, address carry) external returns (address deployed) {
        deployed = Clones.clone(pendingUserYieldLedgerImplementation);
        PendingUserYieldLedger(deployed).initialize(vault, carry);
    }
}

contract PendingUserYieldLedgerTest is Test {
    PendingUserYieldLedger internal ledger;
    PendingUserYieldLedger internal implementation;
    CuratorCarryLedger internal carryLedger;
    PendingYieldCarryFactory internal carryFactory;
    PendingYieldToken internal pairedAsset;
    mapping(address user => uint256 shares) internal _shares;
    uint256 internal _totalShares;

    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant CAROL = address(0xCA1);
    address internal constant STRANGER = address(0xBAD);

    uint64 internal constant START = 1 days;

    function setUp() public {
        vm.warp(START);
        CuratorCarryLedger carryImplementation = new CuratorCarryLedger();
        implementation = new PendingUserYieldLedger();
        carryFactory = new PendingYieldCarryFactory(address(carryImplementation), address(implementation));
        pairedAsset = new PendingYieldToken();
        carryLedger = CuratorCarryLedger(
            carryFactory.deployCarry(address(this), address(pairedAsset), address(this), bytes32("carry"))
        );
        ledger =
            PendingUserYieldLedger(carryFactory.deployPending(address(this), address(carryLedger), bytes32("pending")));
    }

    function _set(address user, uint256 userShares, uint256 totalShares) internal {
        carryLedger.recordShareChange(user, _shares[user], userShares, _totalShares, totalShares);
        _shares[user] = userShares;
        _totalShares = totalShares;
    }

    function _fund(bytes32 key, uint256 amount, uint64 from, uint64 to) internal returns (uint256 lotId) {
        (lotId,) = ledger.fundLot(key, amount, from, to);
    }

    function _warpToUnlock(uint256 lotId) internal {
        PendingUserYieldLedger.Lot memory facts = ledger.lot(lotId);
        vm.warp(facts.unlockAt);
    }

    function _assertConserved() internal view {
        (uint256 funded, uint256 pending, uint256 matured, uint256 consumed, uint256 claimed, bool conserved) =
            ledger.conservation();
        assertTrue(conserved);
        assertEq(funded, pending + matured + consumed + claimed);
    }

    function test_DeterministicCloneInitializationAndMutationsAreVaultBound() public {
        assertEq(address(ledger), carryFactory.predictPending(bytes32("pending")));
        assertEq(implementation.implementationSelf(), address(implementation));
        assertEq(ledger.implementationSelf(), address(implementation));
        assertEq(ledger.factory(), address(carryFactory));
        assertEq(ledger.vault(), address(this));
        assertEq(address(ledger.carryLedger()), address(carryLedger));
        assertEq(address(ledger).code.length, 45, "not an EIP-1167 runtime");

        vm.expectRevert(PendingUserYieldLedger.DirectImplementationCall.selector);
        implementation.initialize(address(this), address(carryLedger));
        vm.expectRevert(PendingUserYieldLedger.AlreadyInitialized.selector);
        ledger.initialize(address(this), address(carryLedger));

        address foreign = Clones.clone(address(implementation));
        vm.expectRevert(PendingUserYieldLedger.UnauthorizedFactory.selector);
        PendingUserYieldLedger(foreign).initialize(address(this), address(carryLedger));

        CounterfeitPendingYieldFactory counterfeit = new CounterfeitPendingYieldFactory(address(implementation));
        vm.expectRevert(
            abi.encodeWithSelector(
                PendingUserYieldLedger.CarryLedgerFactoryMismatch.selector, address(counterfeit), address(carryFactory)
            )
        );
        counterfeit.deployPending(address(this), address(carryLedger));

        vm.expectRevert(PendingUserYieldLedger.ZeroAddress.selector);
        carryFactory.deployPending(address(0), address(carryLedger), bytes32("zero-vault"));
        vm.expectRevert(PendingUserYieldLedger.ZeroAddress.selector);
        carryFactory.deployPending(address(this), address(0), bytes32("zero-carry"));
        vm.expectRevert(PendingUserYieldLedger.ZeroAddress.selector);
        carryFactory.deployPending(address(this), STRANGER, bytes32("eoa-carry"));
        CuratorCarryLedger wrongHistory = CuratorCarryLedger(
            carryFactory.deployCarry(STRANGER, address(pairedAsset), address(this), bytes32("wrong-carry"))
        );
        vm.expectRevert(
            abi.encodeWithSelector(PendingUserYieldLedger.CarryLedgerVaultMismatch.selector, address(this), STRANGER)
        );
        carryFactory.deployPending(address(this), address(wrongHistory), bytes32("wrong-pending"));

        _set(ALICE, 1, 1);
        vm.warp(START + 1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PendingUserYieldLedger.NotVault.selector, STRANGER));
        ledger.fundLot(bytes32("lot"), 1, START, START + 1);

        uint256 lotId = _fund(bytes32("lot"), 1, START, START + 1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PendingUserYieldLedger.NotVault.selector, STRANGER));
        ledger.consumePendingLot(lotId, 1, bytes32("use"));

        _warpToUnlock(lotId);
        ledger.checkpointMaturity(1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(PendingUserYieldLedger.NotVault.selector, STRANGER));
        ledger.claimMatured(ALICE, 1);
    }

    function test_FundingIsIdempotentAndConflictingReplayCannotMutateLot() public {
        _set(ALICE, 100, 100);
        vm.warp(START + 1 days);
        (uint256 first, bool created) = ledger.fundLot(bytes32("receipt-1"), 17, START, START + 1 days);
        assertTrue(created);
        (uint256 replay, bool replayCreated) = ledger.fundLot(bytes32("receipt-1"), 17, START, START + 1 days);
        assertEq(replay, first);
        assertFalse(replayCreated);
        assertEq(ledger.lotCount(), 1);
        assertEq(ledger.pendingNative(), 17);

        vm.expectRevert(abi.encodeWithSelector(PendingUserYieldLedger.SourceKeyConflict.selector, bytes32("receipt-1")));
        ledger.fundLot(bytes32("receipt-1"), 18, START, START + 1 days);
        assertEq(ledger.pendingNative(), 17);
        _assertConserved();
    }

    function test_ExactSevenDayBoundaryEndsBackstopAvailabilityWithoutCrank() public {
        _set(ALICE, 1, 1);
        vm.warp(START + 1);
        uint256 lotId = _fund(bytes32("exact-time"), 50, START, START + 1);
        PendingUserYieldLedger.Lot memory facts = ledger.lot(lotId);

        vm.warp(facts.unlockAt - 1);
        assertEq(ledger.backstopAvailable(lotId), 50);

        vm.warp(facts.unlockAt);
        assertEq(ledger.maturityCursor(), 0, "no checkpoint precondition");
        assertEq(ledger.backstopAvailable(lotId), 0, "timestamp alone ends availability");
        (uint256 beforeCheckpoint, uint256 claimCursor) = ledger.claimMatured(ALICE, 1);
        assertEq(beforeCheckpoint, 0, "claim processing remains explicitly checkpointed");
        assertEq(claimCursor, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                PendingUserYieldLedger.LotAlreadyMatured.selector, lotId, facts.unlockAt, facts.unlockAt
            )
        );
        ledger.consumePendingLot(lotId, 1, bytes32("too-late"));

        ledger.checkpointMaturity(1);
        assertEq(ledger.pendingNative(), 0);
        assertEq(ledger.maturedUnclaimedNative(), 50);
        _assertConserved();
    }

    function test_LateDepositorExcludedAndPreMaturityExitRetainsOriginalUnlockClaim() public {
        _set(ALICE, 100, 100);
        vm.warp(START + 1 days);
        _set(BOB, 100, 200);
        vm.warp(START + 2 days);
        uint256 lotId = _fund(bytes32("shared-interval"), 300, START, START + 2 days);
        PendingUserYieldLedger.Lot memory facts = ledger.lot(lotId);

        // Alice exits after the earning interval. The claim remains attached to
        // her historical share-time and cannot be accelerated by the exit.
        vm.warp(START + 3 days);
        _set(ALICE, 0, 100);
        (uint256 earlyAmount, uint256 earlyCursor) = ledger.claimMatured(ALICE, 1);
        assertEq(earlyAmount, 0);
        assertEq(earlyCursor, 0);

        // Carol enters after recognition and therefore owns no part of this lot.
        _set(CAROL, 100, 200);
        vm.warp(facts.unlockAt);
        ledger.checkpointMaturity(1);

        (uint256 aliceAmount,) = ledger.claimMatured(ALICE, 1);
        (uint256 bobAmount,) = ledger.claimMatured(BOB, 1);
        (uint256 carolAmount,) = ledger.claimMatured(CAROL, 1);
        assertEq(aliceAmount, 200, "exiter retains two days of historical ownership");
        assertEq(bobAmount, 100, "late depositor owns only post-deposit share-time");
        assertEq(carolAmount, 0, "post-recognition entrant owns no historical yield");
        assertEq(ledger.totalClaimedNative(), 300);

        PendingUserYieldLedger.ClaimRecord memory retained = ledger.claimRecord(lotId, ALICE);
        assertTrue(retained.processed);
        assertEq(retained.amountNative, 200);
        _assertConserved();
    }

    function test_RollingLotsUnlockIndependentlyWithNoGlobalCliff() public {
        _set(ALICE, 1, 1);
        vm.warp(START + 1 days);
        uint256 first = _fund(bytes32("rolling-1"), 10, START, START + 1 days);
        vm.warp(START + 4 days);
        uint256 second = _fund(bytes32("rolling-2"), 20, START + 1 days, START + 4 days);
        PendingUserYieldLedger.Lot memory firstFacts = ledger.lot(first);
        PendingUserYieldLedger.Lot memory secondFacts = ledger.lot(second);

        vm.warp(firstFacts.unlockAt);
        (uint256 cursor, uint256 matured) = ledger.checkpointMaturity(32);
        assertEq(cursor, 1);
        assertEq(matured, 10);
        assertEq(ledger.pendingNative(), 20);
        assertEq(ledger.backstopAvailable(second), 20);

        vm.warp(secondFacts.unlockAt);
        (cursor, matured) = ledger.checkpointMaturity(32);
        assertEq(cursor, 2);
        assertEq(matured, 20);
        assertEq(ledger.pendingNative(), 0);
        assertEq(ledger.maturedUnclaimedNative(), 30);
        _assertConserved();
    }

    function test_PendingReductionIsProRataAndIdempotentWithoutChoosingLotOrder() public {
        _set(ALICE, 2, 2);
        _set(BOB, 1, 3);
        vm.warp(START + 10);
        uint256 lotId = _fund(bytes32("loss-cohort"), 100, START, START + 10);
        assertTrue(ledger.consumePendingLot(lotId, 10, bytes32("incident-1")));
        assertFalse(ledger.consumePendingLot(lotId, 10, bytes32("incident-1")));

        vm.expectRevert(
            abi.encodeWithSelector(PendingUserYieldLedger.ConsumptionKeyConflict.selector, bytes32("incident-1"))
        );
        ledger.consumePendingLot(lotId, 11, bytes32("incident-1"));
        assertEq(ledger.pendingNative(), 90);
        assertEq(ledger.totalPendingConsumedNative(), 10);

        _warpToUnlock(lotId);
        ledger.checkpointMaturity(1);
        (uint256 aliceAmount,) = ledger.claimMatured(ALICE, 1);
        (uint256 bobAmount,) = ledger.claimMatured(BOB, 1);
        assertEq(aliceAmount, 60);
        assertEq(bobAmount, 30);
        _assertConserved();
    }

    function test_MaturityAndUserClaimCursorsAreBoundedAndIdempotent() public {
        _set(ALICE, 1, 1);
        vm.warp(START + 1);
        for (uint256 i; i < 40; ++i) {
            _fund(bytes32(i + 1), 1, START, START + 1);
        }
        _warpToUnlock(0);

        vm.expectRevert(abi.encodeWithSelector(PendingUserYieldLedger.InvalidPageSize.selector, 0));
        ledger.checkpointMaturity(0);
        vm.expectRevert(abi.encodeWithSelector(PendingUserYieldLedger.InvalidPageSize.selector, 33));
        ledger.checkpointMaturity(33);

        (uint256 cursor, uint256 matured) = ledger.checkpointMaturity(17);
        assertEq(cursor, 17);
        assertEq(matured, 17);
        (cursor, matured) = ledger.checkpointMaturity(17);
        assertEq(cursor, 34);
        assertEq(matured, 17);
        (cursor, matured) = ledger.checkpointMaturity(17);
        assertEq(cursor, 40);
        assertEq(matured, 6);

        (uint256 claimed, uint256 userCursor) = ledger.claimMatured(ALICE, 13);
        assertEq(claimed, 13);
        assertEq(userCursor, 13);
        (claimed, userCursor) = ledger.claimMatured(ALICE, 32);
        assertEq(claimed, 27);
        assertEq(userCursor, 40);
        (claimed, userCursor) = ledger.claimMatured(ALICE, 32);
        assertEq(claimed, 0, "retry cannot recreate a consumed claim");
        assertEq(userCursor, 40);
        _assertConserved();
    }

    function test_FullUintNativeAmountUsesMulDivAndLeavesAllocationResidueUnassigned() public {
        _set(ALICE, 1, 1);
        _set(BOB, 6, 7);
        vm.warp(START + 1);
        uint256 lotId = _fund(bytes32("full-range"), type(uint256).max, START, START + 1);
        _warpToUnlock(lotId);
        ledger.checkpointMaturity(1);

        (uint256 alicePreview, uint256 aliceRemainder, uint256 denominator,) = ledger.previewLotClaim(lotId, ALICE);
        assertEq(alicePreview, Math.mulDiv(type(uint256).max, 1, 7));
        assertEq(aliceRemainder, mulmod(type(uint256).max, 1, 7));
        assertEq(denominator, 7);

        (uint256 aliceAmount,) = ledger.claimMatured(ALICE, 1);
        (uint256 bobAmount,) = ledger.claimMatured(BOB, 1);
        assertEq(aliceAmount, Math.mulDiv(type(uint256).max, 1, 7));
        assertEq(bobAmount, Math.mulDiv(type(uint256).max, 6, 7));
        assertEq(type(uint256).max - aliceAmount - bobAmount, 1);
        assertEq(ledger.maturedUnclaimedNative(), 1, "whole-native allocation residue stays unassigned");

        PendingUserYieldLedger.ClaimRecord memory aliceRecord = ledger.claimRecord(lotId, ALICE);
        PendingUserYieldLedger.ClaimRecord memory bobRecord = ledger.claimRecord(lotId, BOB);
        assertEq(aliceRecord.remainderNumerator, mulmod(type(uint256).max, 1, 7));
        assertEq(bobRecord.remainderNumerator, mulmod(type(uint256).max, 6, 7));
        assertEq(aliceRecord.remainderNumerator, 1);
        assertEq(bobRecord.remainderNumerator, 6);
        _assertConserved();
    }

    function test_ZeroSixAndEighteenDecimalNativeAtomShapesRemainExact() public {
        _set(ALICE, 1, 1);
        vm.warp(START + 1);
        uint256[3] memory nativeAmounts = [uint256(1), uint256(1e6 + 1), uint256(1e18 + 1)];
        for (uint256 i; i < nativeAmounts.length; ++i) {
            _fund(bytes32(i + 100), nativeAmounts[i], START, START + 1);
        }
        _warpToUnlock(0);
        ledger.checkpointMaturity(3);
        (uint256 claimed,) = ledger.claimMatured(ALICE, 3);
        assertEq(claimed, nativeAmounts[0] + nativeAmounts[1] + nativeAmounts[2]);
        assertEq(ledger.maturedUnclaimedNative(), 0);
        _assertConserved();
    }

    function test_InvalidAmountIntervalAndEmptyShareTimeRejectAtomically() public {
        vm.warp(START + 1);
        vm.expectRevert(PendingUserYieldLedger.InvalidAmount.selector);
        ledger.fundLot(bytes32("zero"), 0, START, START + 1);
        vm.expectRevert(
            abi.encodeWithSelector(PendingUserYieldLedger.InvalidInterval.selector, START + 1, START, block.timestamp)
        );
        ledger.fundLot(bytes32("reverse"), 1, START + 1, START);
        vm.expectRevert(abi.encodeWithSelector(PendingUserYieldLedger.EmptyShareTime.selector, START, START + 1));
        ledger.fundLot(bytes32("empty"), 1, START, START + 1);

        assertEq(ledger.lotCount(), 0);
        _assertConserved();
    }

    function testFuzz_ShareTimeAllocationAndWholeNativeConservation(
        uint256 amount,
        uint128 aliceShares,
        uint128 bobShares,
        uint32 secondsElapsed
    ) public {
        amount = bound(amount, 1, type(uint256).max);
        aliceShares = uint128(bound(aliceShares, 1, type(uint96).max));
        bobShares = uint128(bound(bobShares, 1, type(uint96).max));
        secondsElapsed = uint32(bound(secondsElapsed, 1, 30 days));
        uint256 totalShares = uint256(aliceShares) + uint256(bobShares);
        _set(ALICE, aliceShares, aliceShares);
        _set(BOB, bobShares, totalShares);
        vm.warp(uint256(START) + secondsElapsed);

        uint256 lotId = _fund(bytes32("fuzz"), amount, START, uint64(block.timestamp));
        _warpToUnlock(lotId);
        ledger.checkpointMaturity(1);
        (uint256 aliceAmount,) = ledger.claimMatured(ALICE, 1);
        (uint256 bobAmount,) = ledger.claimMatured(BOB, 1);

        assertEq(aliceAmount, Math.mulDiv(amount, aliceShares, totalShares));
        assertEq(bobAmount, Math.mulDiv(amount, bobShares, totalShares));
        assertLe(aliceAmount + bobAmount, amount);
        assertEq(ledger.maturedUnclaimedNative(), amount - aliceAmount - bobAmount);
        _assertConserved();
    }
}
