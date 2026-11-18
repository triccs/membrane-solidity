// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {ILenderYieldAllocationLedger} from "../contracts/interfaces/ILenderYieldAllocationLedger.sol";
import {LenderYieldAllocationLedger} from "../contracts/vaults/LenderYieldAllocationLedger.sol";

contract LenderYieldDerivationFactoryHarness {
    address public immutable lenderYieldAllocationLedgerImplementation;

    constructor(address implementation_) {
        lenderYieldAllocationLedgerImplementation = implementation_;
    }

    function deploy(address vault, address history, bytes32 salt)
        external
        returns (LenderYieldAllocationLedger ledger)
    {
        ledger = LenderYieldAllocationLedger(Clones.cloneDeterministic(lenderYieldAllocationLedgerImplementation, salt));
        ledger.initialize(vault, history);
    }
}

/// @notice Characterizes the current rich split accounting from the compact
///         facts proposed for the later storage refactor. The oracle never
///         stores a senior value or a per-installment split.
contract LenderYieldAllocationDerivationEquivalenceTest is Test {
    uint256 internal constant SCALE = 1e36;
    uint256 internal constant NO_LOT = type(uint256).max;
    bytes32 internal constant ASSET = bytes32("USDC");
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    struct CompactLiability {
        bytes32 liabilityKey;
        bytes32 trancheAsset;
        uint64 earningFrom;
        uint64 earningTo;
        uint256 totalDue;
        uint256 fundedNative;
    }

    struct FundingIdentity {
        address originVault;
        bytes32 settlementKey;
        bytes32 consumptionId;
        uint256 liabilityId;
    }

    struct CompactFunding {
        uint256 amountNative;
        uint256 cumulativeFundedAfter;
        uint256 firstLotId;
    }

    event LiabilityRecorded(
        uint256 indexed liabilityId,
        bytes32 indexed liabilityKey,
        bytes32 indexed trancheAsset,
        uint256 totalDue,
        uint256 juniorDue,
        uint256 seniorDue,
        uint64 earningFrom,
        uint64 earningTo
    );
    event FundingRecorded(
        uint256 indexed fundingId,
        uint256 indexed liabilityId,
        bytes32 indexed consumptionId,
        address originVault,
        bytes32 settlementKey,
        uint256 amountNative,
        uint256 juniorDelta,
        uint256 seniorDelta
    );
    event AllocationLotRecorded(
        uint256 indexed lotId,
        uint256 indexed liabilityId,
        uint256 indexed fundingId,
        bool junior,
        uint256 amountNative,
        uint256 totalShareSeconds,
        uint256 unallocatedNative,
        uint256 unallocatedFraction
    );
    event FundingReplay(uint256 indexed fundingId, bytes32 indexed consumptionId);

    SacrificeLedger internal history;
    LenderYieldAllocationLedger internal ledger;

    mapping(uint256 liabilityId => CompactLiability facts) internal compactLiabilities;
    mapping(uint256 fundingId => FundingIdentity facts) internal fundingIdentities;
    mapping(uint256 fundingId => CompactFunding facts) internal compactFundings;
    mapping(bytes32 consumptionId => uint256 fundingIdPlusOne) internal compactFundingIds;

    uint256 internal compactLiabilityCount;
    uint256 internal compactFundingCount;
    uint256 internal compactTotalLiabilityNative;
    uint256 internal compactTotalFundedNative;
    uint256 internal compactTotalJuniorDue;
    uint256 internal compactTotalJuniorFunded;
    uint256 internal compactLotCount;

    function setUp() public {
        vm.warp(100);
        history = new SacrificeLedger();
        history.initialize(address(this), address(1));
        LenderYieldAllocationLedger implementation = new LenderYieldAllocationLedger();
        LenderYieldDerivationFactoryHarness factory = new LenderYieldDerivationFactoryHarness(address(implementation));
        ledger = factory.deploy(address(this), address(history), bytes32("split-derivation"));
    }

    function test_ExhaustiveDueAndFundingResiduesMatchCompactDerivation() public {
        _setBoth(ALICE, 1);
        vm.warp(110);

        for (uint256 dueResidue; dueResidue < 5; ++dueResidue) {
            uint256 due = 10 + dueResidue;
            uint256 liabilityId = _recordLiability(keccak256(abi.encode("due-residue", dueResidue)), 100, 110, due);
            bytes32 settlementKey = keccak256(abi.encode("settlement", dueResidue));

            _recordFunding(
                liabilityId, settlementKey, keccak256(abi.encode("funding-residue", dueResidue, uint256(0))), 5
            );
            for (uint256 fundingResidue = 1; fundingResidue < 5; ++fundingResidue) {
                _recordFunding(
                    liabilityId, settlementKey, keccak256(abi.encode("funding-residue", dueResidue, fundingResidue)), 1
                );
            }
        }
    }

    function test_D1D2D4ExactFillAndZeroDeltaNoLotBehavior() public {
        _setBoth(ALICE, 1);
        vm.warp(110);

        uint256 d1 = _recordLiability(bytes32("d1"), 100, 110, 1);
        _recordFunding(d1, bytes32("d1-settlement"), bytes32("d1-funding"), 1);
        ILenderYieldAllocationLedger.FundingRecord memory d1Funding = ledger.fundingRecord(0);
        assertEq(d1Funding.juniorDelta, 0);
        assertEq(d1Funding.seniorDelta, 1);
        assertEq(d1Funding.juniorLotId, NO_LOT);
        assertEq(d1Funding.seniorLotId, 0);

        uint256 d2 = _recordLiability(bytes32("d2"), 100, 110, 2);
        _recordFunding(d2, bytes32("d2-settlement"), bytes32("d2-first"), 1);
        ILenderYieldAllocationLedger.FundingRecord memory d2First = ledger.fundingRecord(1);
        assertEq(d2First.juniorDelta, 0);
        assertEq(d2First.seniorDelta, 1);
        assertEq(d2First.juniorLotId, NO_LOT);
        assertEq(d2First.seniorLotId, 1);
        _recordFunding(d2, bytes32("d2-settlement"), bytes32("d2-second"), 1);
        ILenderYieldAllocationLedger.FundingRecord memory d2Second = ledger.fundingRecord(2);
        assertEq(d2Second.juniorDelta, 1);
        assertEq(d2Second.seniorDelta, 0);
        assertEq(d2Second.juniorLotId, 2);
        assertEq(d2Second.seniorLotId, NO_LOT);

        uint256 d4 = _recordLiability(bytes32("d4"), 100, 110, 4);
        _recordFunding(d4, bytes32("d4-settlement"), bytes32("d4-funding"), 4);
        _assertExactFill(d1);
        _assertExactFill(d2);
        _assertExactFill(d4);
    }

    function test_MultiLiabilityOneAndFourRejectsGlobalRerounding() public {
        _setBoth(ALICE, 1);
        vm.warp(110);

        uint256 one = _recordLiability(bytes32("global-one"), 100, 110, 1);
        uint256 four = _recordLiability(bytes32("global-four"), 100, 110, 4);
        assertEq(compactTotalLiabilityNative, 5);
        assertEq(compactTotalJuniorDue, 3);
        assertEq(ledger.totalJuniorDue(), 3);
        assertEq(ledger.totalSeniorDue(), 2);
        assertEq(Math.mulDiv(compactTotalLiabilityNative, 80, 100), 4, "counterexample collapsed");

        _recordFunding(one, bytes32("global-settlement-1"), bytes32("global-funding-1"), 1);
        _recordFunding(four, bytes32("global-settlement-4"), bytes32("global-funding-4"), 4);
        assertEq(ledger.totalJuniorFunded(), 3);
        assertEq(ledger.totalSeniorFunded(), 2);
        assertEq(Math.mulDiv(ledger.totalFundedNative(), 80, 100), 4, "funding counterexample collapsed");
    }

    function test_AsymmetricHistoriesReplaySeniorOnlyJuniorOnlyAndBothLotFunding() public {
        history.onVtSet(ALICE, ASSET, true, 2);
        history.onVtSet(ALICE, ASSET, false, 7);
        vm.warp(110);

        uint256 liabilityId = _recordLiability(bytes32("early-replay"), 100, 110, 11);
        bytes32 settlementKey = bytes32("early-replay-settlement");
        bytes32 seniorOnly = bytes32("replay-senior-only");
        bytes32 juniorOnly = bytes32("replay-junior-only");
        bytes32 bothLots = bytes32("replay-both-lots");
        _recordFunding(liabilityId, settlementKey, seniorOnly, 1);
        _recordFunding(liabilityId, settlementKey, juniorOnly, 4);
        _recordFunding(liabilityId, settlementKey, bothLots, 3);
        _recordFunding(liabilityId, settlementKey, bytes32("later-funding"), 3);

        assertEq(compactFundings[0].firstLotId, 0);
        assertEq(compactFundings[1].firstLotId, 1);
        assertEq(compactFundings[2].firstLotId, 2);
        assertEq(compactFundings[3].firstLotId, 4);

        _assertReplayAndEvent(seniorOnly, NO_LOT, 0, 0, 70);
        _assertReplayAndEvent(juniorOnly, 1, NO_LOT, 20, 0);
        _assertReplayAndEvent(bothLots, 2, 3, 20, 70);
    }

    /// @dev Frozen from /private/tmp/lender-allocation-before-abi.json,
    ///      SHA-256 6d93f633715456f1c5869b4ea980dab4797df35e920655f2ebedc37899ba82ba.
    function test_FrozenPreRefactorAbiSelectorsAndReturndataLayouts() public {
        _setBoth(ALICE, 1);
        vm.warp(101);

        bytes32 liabilityKey = bytes32("abi-liability");
        bytes32 settlementKey = bytes32("abi-settlement");
        bytes32 juniorOnly = bytes32("abi-junior-only");
        uint256 liabilityId = _recordLiability(liabilityKey, 100, 101, 11);
        _recordFunding(liabilityId, settlementKey, bytes32("abi-senior-only"), 1);
        _recordFunding(liabilityId, settlementKey, juniorOnly, 4);
        _recordFunding(liabilityId, settlementKey, bytes32("abi-both-lots"), 3);

        bytes4 liabilitySelector = bytes4(keccak256("liability(uint256)"));
        bytes4 fundingSelector = bytes4(keccak256("fundingRecord(uint256)"));
        bytes4 preflightSelector = bytes4(keccak256("preflightFunding(uint256,bytes32,bytes32,uint256)"));
        bytes4 lotSelector = bytes4(keccak256("allocationLot(uint256)"));
        bytes4 userSelector = bytes4(keccak256("userAccount(address)"));
        bytes4 conservationSelector = bytes4(keccak256("liabilityConservation()"));
        assertEq(liabilitySelector, ILenderYieldAllocationLedger.liability.selector);
        assertEq(fundingSelector, ILenderYieldAllocationLedger.fundingRecord.selector);
        assertEq(preflightSelector, ILenderYieldAllocationLedger.preflightFunding.selector);
        assertEq(lotSelector, ILenderYieldAllocationLedger.allocationLot.selector);
        assertEq(userSelector, ILenderYieldAllocationLedger.userAccount.selector);
        assertEq(conservationSelector, ILenderYieldAllocationLedger.liabilityConservation.selector);

        _assertFrozenReturn(
            abi.encodeWithSelector(liabilitySelector, liabilityId),
            abi.encode(liabilityKey, ASSET, uint64(100), uint64(101), uint256(11), 8, 3, 8, 6, 2)
        );
        _assertFrozenReturn(
            abi.encodeWithSelector(fundingSelector, uint256(2)),
            abi.encode(address(this), settlementKey, bytes32("abi-both-lots"), liabilityId, 3, 2, 1, 2, 3)
        );
        _assertFrozenReturn(
            abi.encodeWithSelector(preflightSelector, liabilityId, settlementKey, juniorOnly, uint256(4)),
            abi.encode(true, uint256(1), uint256(8), 6, 2, 4, 0, 1, 0)
        );

        ILenderYieldAllocationLedger.AllocationLot memory lot = _expectedLot(2, liabilityId, true, 2);
        _assertFrozenReturn(
            abi.encodeWithSelector(lotSelector, uint256(2)),
            abi.encode(
                lot.liabilityId,
                lot.fundingId,
                lot.trancheAsset,
                lot.junior,
                lot.earningFrom,
                lot.earningTo,
                lot.amountNative,
                lot.totalShareSeconds,
                lot.indexWhole,
                lot.indexFraction,
                lot.indexedNative,
                lot.indexedFraction,
                lot.unallocatedNative,
                lot.unallocatedFraction
            )
        );
        _assertFrozenReturn(
            abi.encodeWithSelector(conservationSelector), abi.encode(uint256(11), 8, 3, 8, 6, 3, 2, true)
        );
        ledger.materializeUser(ALICE, 32);
        _assertFrozenReturn(abi.encodeWithSelector(userSelector, ALICE), abi.encode(uint256(4), uint256(8), uint256(0)));
    }

    function test_DistributionAndMaterializationRemainFunctionsOfDerivedLotAmounts() public {
        _setBoth(ALICE, 1);
        vm.warp(101);

        uint256 liabilityId = _recordLiability(bytes32("distribution"), 100, 101, 13);
        bytes32 settlementKey = bytes32("distribution-settlement");
        _recordFunding(liabilityId, settlementKey, bytes32("distribution-1"), 1);
        _recordFunding(liabilityId, settlementKey, bytes32("distribution-2"), 4);
        _recordFunding(liabilityId, settlementKey, bytes32("distribution-3"), 3);
        _recordFunding(liabilityId, settlementKey, bytes32("distribution-4"), 5);
        _assertExactFill(liabilityId);

        uint256 lots = ledger.lotCount();
        (uint256 previewClaim, uint256 previewRemainder, uint256 previewCursor) = ledger.previewUser(ALICE, 32);
        assertEq(previewClaim, 13);
        assertEq(previewRemainder, 0);
        assertEq(previewCursor, lots);
        (uint256 newlyClaimable, uint256 cursor) = ledger.materializeUser(ALICE, 32);
        assertEq(newlyClaimable, 13);
        assertEq(cursor, lots);
        ILenderYieldAllocationLedger.UserAccount memory account = ledger.userAccount(ALICE);
        assertEq(account.cursor, lots);
        assertEq(account.claimableNative, 13);
        assertEq(account.remainderScaled, 0);
        assertEq(_distributionConservationHash(), keccak256(abi.encode(uint256(13), 13, 0, 0, 0, 13, 0, true, true)));
    }

    function test_FractionalResidueLotFieldsMatchIndependentArithmetic() public {
        _setBoth(ALICE, 1);
        _setBoth(BOB, 2);
        vm.warp(101);

        uint256 liabilityId = _recordLiability(bytes32("fractional-lot"), 100, 101, 5);
        _recordFunding(liabilityId, bytes32("fractional-settlement"), bytes32("fractional-funding"), 1);

        ILenderYieldAllocationLedger.AllocationLot memory lot = ledger.allocationLot(0);
        assertEq(lot.amountNative, 1);
        assertEq(lot.totalShareSeconds, 3);
        assertEq(lot.indexWhole, 0);
        assertEq(lot.indexFraction, (SCALE - 1) / 3);
        assertEq(lot.indexedNative, 0);
        assertEq(lot.indexedFraction, SCALE - 1);
        assertEq(lot.unallocatedNative, 0);
        assertEq(lot.unallocatedFraction, 1);
    }

    function test_MaxSafeMulDivAndClearedMaxLifetimeBlockerRemainUnchanged() public {
        _setBoth(ALICE, 1);
        vm.warp(101);

        uint256 maximum = type(uint256).max;
        uint256 expectedJunior = Math.mulDiv(maximum, 80, 100);
        assertEq(expectedJunior, maximum / 5 * 4 + Math.mulDiv(maximum % 5, 4, 5));

        uint256 liabilityId = _recordLiability(bytes32("maximum"), 100, 101, maximum);
        _recordFunding(liabilityId, bytes32("maximum-settlement"), bytes32("maximum-funding"), maximum);
        _assertExactFill(liabilityId);
        assertEq(ledger.totalJuniorDue(), expectedJunior);
        assertEq(ledger.totalSeniorDue(), maximum - expectedJunior);

        bytes32 beforeState = _completeSnapshot();
        vm.expectRevert(stdError.arithmeticError);
        ledger.recordLiability(bytes32("after-cleared-maximum"), ASSET, 100, 101, 1);
        assertEq(_completeSnapshot(), beforeState, "cleared lifetime maximum stopped blocking");
    }

    function test_OverfundAndConflictsRollbackEveryObservableField() public {
        _setBoth(ALICE, 1);
        vm.warp(110);

        bytes32 liabilityKey = bytes32("rollback-liability");
        uint256 liabilityId = _recordLiability(liabilityKey, 100, 110, 10);
        bytes32 settlementKey = bytes32("rollback-settlement");
        bytes32 consumptionId = bytes32("rollback-consumption");
        _recordFunding(liabilityId, settlementKey, consumptionId, 4);
        bytes32 beforeState = _completeSnapshot();

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.Overfunding.selector, 7, 6));
        ledger.recordFunding(liabilityId, settlementKey, bytes32("rollback-overfund"), 7);
        assertEq(_completeSnapshot(), beforeState, "overfund mutated state");

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.ConsumptionConflict.selector, consumptionId));
        ledger.recordFunding(liabilityId, settlementKey, consumptionId, 3);
        assertEq(_completeSnapshot(), beforeState, "funding conflict mutated state");

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.LiabilityKeyConflict.selector, liabilityKey));
        ledger.recordLiability(liabilityKey, ASSET, 100, 110, 11);
        assertEq(_completeSnapshot(), beforeState, "liability conflict mutated state");
    }

    function testFuzz_RandomThreeToThirtyTwoPartitionsMatchEveryCompactPrefix(
        bytes32 seed,
        uint128 dueSeed,
        uint8 partitionSeed
    ) public {
        uint256 partitionCount = bound(uint256(partitionSeed), 3, 32);
        uint256 due = bound(uint256(dueSeed), partitionCount, type(uint128).max);
        _setBoth(ALICE, 1);
        vm.warp(101);

        uint256 liabilityId = _recordLiability(bytes32("partitioned-fuzz"), 100, 101, due);
        bytes32 settlementKey = bytes32("partitioned-fuzz-settlement");
        uint256 remaining = due;
        for (uint256 i; i < partitionCount; ++i) {
            uint256 remainingParts = partitionCount - i;
            uint256 amount;
            if (remainingParts == 1) {
                amount = remaining;
            } else {
                uint256 maximumPart = remaining - (remainingParts - 1);
                amount = uint256(keccak256(abi.encode(seed, i))) % maximumPart + 1;
            }
            _recordFunding(
                liabilityId, settlementKey, keccak256(abi.encode("partitioned-fuzz-consumption", seed, i)), amount
            );
            remaining -= amount;
        }

        assertEq(remaining, 0);
        _assertExactFill(liabilityId);
    }

    function _assertFrozenReturn(bytes memory callData, bytes memory expected) internal view {
        (bool ok, bytes memory actual) = address(ledger).staticcall(callData);
        assertTrue(ok);
        assertEq(actual.length, expected.length);
        assertEq(keccak256(actual), keccak256(expected));
    }

    function _setBoth(address user, uint256 shares) internal {
        history.onVtSet(user, ASSET, true, shares);
        history.onVtSet(user, ASSET, false, shares);
    }

    function _recordLiability(bytes32 liabilityKey, uint64 earningFrom, uint64 earningTo, uint256 totalDue)
        internal
        returns (uint256 liabilityId)
    {
        liabilityId = compactLiabilityCount;
        uint256 juniorDue = _junior(totalDue);
        uint256 seniorDue = totalDue - juniorDue;
        vm.expectEmit(true, true, true, true, address(ledger));
        emit LiabilityRecorded(liabilityId, liabilityKey, ASSET, totalDue, juniorDue, seniorDue, earningFrom, earningTo);
        (uint256 actualId, bool created) = ledger.recordLiability(liabilityKey, ASSET, earningFrom, earningTo, totalDue);
        assertEq(actualId, liabilityId);
        assertTrue(created);

        compactLiabilities[liabilityId] = CompactLiability({
            liabilityKey: liabilityKey,
            trancheAsset: ASSET,
            earningFrom: earningFrom,
            earningTo: earningTo,
            totalDue: totalDue,
            fundedNative: 0
        });
        compactLiabilityCount += 1;
        compactTotalLiabilityNative += totalDue;
        compactTotalJuniorDue += juniorDue;
        _assertLiability(liabilityId);
        _assertLiabilityTotals();
    }

    function _expectAllocationLotEvent(
        uint256 lotId,
        uint256 fundingId,
        uint256 liabilityId,
        bool junior,
        uint256 amountNative
    ) internal {
        ILenderYieldAllocationLedger.AllocationLot memory expected =
            _expectedLot(fundingId, liabilityId, junior, amountNative);
        vm.expectEmit(true, true, true, true, address(ledger));
        emit AllocationLotRecorded(
            lotId,
            liabilityId,
            fundingId,
            junior,
            amountNative,
            expected.totalShareSeconds,
            expected.unallocatedNative,
            expected.unallocatedFraction
        );
    }

    function _recordFunding(uint256 liabilityId, bytes32 settlementKey, bytes32 consumptionId, uint256 amountNative)
        internal
        returns (uint256 fundingId)
    {
        ILenderYieldAllocationLedger.FundingPreview memory expected = _expectedFreshFunding(liabilityId, amountNative);
        _assertPreviewEqual(ledger.preflightFunding(liabilityId, settlementKey, consumptionId, amountNative), expected);

        fundingId = compactFundingCount;
        uint256 firstLotId = compactLotCount;
        uint256 nextLotId = firstLotId;
        if (expected.juniorDelta != 0) {
            _expectAllocationLotEvent(nextLotId, fundingId, liabilityId, true, expected.juniorDelta);
            nextLotId += 1;
        }
        if (expected.seniorDelta != 0) {
            _expectAllocationLotEvent(nextLotId, fundingId, liabilityId, false, expected.seniorDelta);
            nextLotId += 1;
        }
        vm.expectEmit(true, true, true, true, address(ledger));
        emit FundingRecorded(
            fundingId,
            liabilityId,
            consumptionId,
            address(this),
            settlementKey,
            amountNative,
            expected.juniorDelta,
            expected.seniorDelta
        );
        (uint256 actualId, bool applied) = ledger.recordFunding(liabilityId, settlementKey, consumptionId, amountNative);
        assertEq(actualId, fundingId);
        assertTrue(applied);

        fundingIdentities[fundingId] = FundingIdentity({
            originVault: address(this),
            settlementKey: settlementKey,
            consumptionId: consumptionId,
            liabilityId: liabilityId
        });
        compactFundings[fundingId] = CompactFunding({
            amountNative: amountNative, cumulativeFundedAfter: expected.cumulativeFundedAfter, firstLotId: firstLotId
        });
        compactFundingIds[consumptionId] = fundingId + 1;
        compactFundingCount += 1;
        compactLotCount = nextLotId;
        compactLiabilities[liabilityId].fundedNative = expected.cumulativeFundedAfter;
        compactTotalFundedNative += amountNative;
        compactTotalJuniorFunded += expected.juniorDelta;

        _assertFundingRecord(fundingId);
        _assertLiability(liabilityId);
        _assertLiabilityTotals();
    }

    function _expectedFreshFunding(uint256 liabilityId, uint256 amountNative)
        internal
        view
        returns (ILenderYieldAllocationLedger.FundingPreview memory expected)
    {
        CompactLiability storage facts = compactLiabilities[liabilityId];
        uint256 cumulative = facts.fundedNative + amountNative;
        uint256 juniorAfter = _junior(cumulative);
        uint256 juniorBefore = _junior(facts.fundedNative);
        expected.fundingId = compactFundingCount;
        expected.cumulativeFundedAfter = cumulative;
        expected.juniorFundedAfter = juniorAfter;
        expected.seniorFundedAfter = cumulative - juniorAfter;
        expected.juniorDelta = juniorAfter - juniorBefore;
        expected.seniorDelta = amountNative - expected.juniorDelta;
        if (expected.juniorDelta != 0) {
            expected.juniorShareSeconds =
                history.totalShareSeconds(facts.trancheAsset, true, facts.earningFrom, facts.earningTo);
        }
        if (expected.seniorDelta != 0) {
            expected.seniorShareSeconds =
                history.totalShareSeconds(facts.trancheAsset, false, facts.earningFrom, facts.earningTo);
        }
    }

    function _assertReplayAndEvent(
        bytes32 consumptionId,
        uint256 juniorLotId,
        uint256 seniorLotId,
        uint256 juniorShareSeconds,
        uint256 seniorShareSeconds
    ) internal {
        uint256 fundingId = compactFundingIds[consumptionId] - 1;
        ILenderYieldAllocationLedger.FundingRecord memory funding = ledger.fundingRecord(fundingId);
        assertEq(funding.juniorLotId, juniorLotId);
        assertEq(funding.seniorLotId, seniorLotId);
        ILenderYieldAllocationLedger.FundingPreview memory replay = _assertPreflightReplay(consumptionId);
        assertEq(replay.juniorShareSeconds, juniorShareSeconds);
        assertEq(replay.seniorShareSeconds, seniorShareSeconds);

        FundingIdentity storage identity = fundingIdentities[fundingId];
        CompactFunding storage compact = compactFundings[fundingId];
        bytes32 beforeState = _completeSnapshot();
        vm.expectEmit(true, true, false, true, address(ledger));
        emit FundingReplay(fundingId, consumptionId);
        (uint256 replayedId, bool applied) =
            ledger.recordFunding(identity.liabilityId, identity.settlementKey, consumptionId, compact.amountNative);
        assertEq(replayedId, fundingId);
        assertFalse(applied);
        assertEq(_completeSnapshot(), beforeState);
    }

    function _assertPreflightReplay(bytes32 consumptionId)
        internal
        view
        returns (ILenderYieldAllocationLedger.FundingPreview memory actual)
    {
        uint256 fundingId = compactFundingIds[consumptionId] - 1;
        FundingIdentity storage identity = fundingIdentities[fundingId];
        CompactFunding storage funding = compactFundings[fundingId];
        CompactLiability storage liabilityFacts = compactLiabilities[identity.liabilityId];
        (uint256 juniorDelta, uint256 seniorDelta) = _derivedFundingDeltas(fundingId);

        ILenderYieldAllocationLedger.FundingPreview memory expected;
        expected.replay = true;
        expected.fundingId = fundingId;
        expected.cumulativeFundedAfter = liabilityFacts.fundedNative;
        expected.juniorFundedAfter = _junior(liabilityFacts.fundedNative);
        expected.seniorFundedAfter = liabilityFacts.fundedNative - expected.juniorFundedAfter;
        expected.juniorDelta = juniorDelta;
        expected.seniorDelta = seniorDelta;
        if (juniorDelta != 0) {
            expected.juniorShareSeconds = history.totalShareSeconds(
                liabilityFacts.trancheAsset, true, liabilityFacts.earningFrom, liabilityFacts.earningTo
            );
        }
        if (seniorDelta != 0) {
            expected.seniorShareSeconds = history.totalShareSeconds(
                liabilityFacts.trancheAsset, false, liabilityFacts.earningFrom, liabilityFacts.earningTo
            );
        }

        actual = ledger.preflightFunding(
            identity.liabilityId, identity.settlementKey, identity.consumptionId, funding.amountNative
        );
        _assertPreviewEqual(actual, expected);
    }

    function _assertPreviewEqual(
        ILenderYieldAllocationLedger.FundingPreview memory actual,
        ILenderYieldAllocationLedger.FundingPreview memory expected
    ) internal pure {
        assertEq(keccak256(abi.encode(actual)), keccak256(abi.encode(expected)));
    }

    function _assertLiability(uint256 liabilityId) internal view {
        CompactLiability storage expected = compactLiabilities[liabilityId];
        ILenderYieldAllocationLedger.Liability memory actual = ledger.liability(liabilityId);
        uint256 juniorDue = _junior(expected.totalDue);
        uint256 juniorFunded = _junior(expected.fundedNative);
        assertEq(actual.liabilityKey, expected.liabilityKey);
        assertEq(actual.trancheAsset, expected.trancheAsset);
        assertEq(actual.earningFrom, expected.earningFrom);
        assertEq(actual.earningTo, expected.earningTo);
        assertEq(actual.totalDue, expected.totalDue);
        assertEq(actual.juniorDue, juniorDue);
        assertEq(actual.seniorDue, expected.totalDue - juniorDue);
        assertEq(actual.fundedNative, expected.fundedNative);
        assertEq(actual.juniorFunded, juniorFunded);
        assertEq(actual.seniorFunded, expected.fundedNative - juniorFunded);
    }

    function _assertFundingRecord(uint256 fundingId) internal view {
        FundingIdentity storage identity = fundingIdentities[fundingId];
        CompactFunding storage compact = compactFundings[fundingId];
        ILenderYieldAllocationLedger.FundingRecord memory actual = ledger.fundingRecord(fundingId);
        (uint256 juniorDelta, uint256 seniorDelta) = _derivedFundingDeltas(fundingId);
        uint256 lotStart = compact.firstLotId;
        uint256 juniorLotId = juniorDelta == 0 ? NO_LOT : lotStart;
        uint256 seniorLotId = seniorDelta == 0 ? NO_LOT : lotStart + (juniorDelta == 0 ? 0 : 1);

        assertEq(actual.originVault, identity.originVault);
        assertEq(actual.settlementKey, identity.settlementKey);
        assertEq(actual.consumptionId, identity.consumptionId);
        assertEq(actual.liabilityId, identity.liabilityId);
        assertEq(actual.amountNative, compact.amountNative);
        assertEq(actual.juniorDelta, juniorDelta);
        assertEq(actual.seniorDelta, seniorDelta);
        assertEq(actual.juniorLotId, juniorLotId);
        assertEq(actual.seniorLotId, seniorLotId);

        if (juniorDelta != 0) _assertAllocationLot(juniorLotId, fundingId, true, juniorDelta);
        if (seniorDelta != 0) _assertAllocationLot(seniorLotId, fundingId, false, seniorDelta);
        assertEq(ledger.lotCount(), compactLotCount);
    }

    function _assertAllocationLot(uint256 lotId, uint256 fundingId, bool junior, uint256 amountNative) internal view {
        FundingIdentity storage identity = fundingIdentities[fundingId];
        ILenderYieldAllocationLedger.AllocationLot memory actual = ledger.allocationLot(lotId);
        ILenderYieldAllocationLedger.AllocationLot memory expected =
            _expectedLot(fundingId, identity.liabilityId, junior, amountNative);
        assertEq(keccak256(abi.encode(actual)), keccak256(abi.encode(expected)));
    }

    function _expectedLot(uint256 fundingId, uint256 liabilityId, bool junior, uint256 amountNative)
        internal
        view
        returns (ILenderYieldAllocationLedger.AllocationLot memory expected)
    {
        CompactLiability storage liabilityFacts = compactLiabilities[liabilityId];
        uint256 totalSeconds = history.totalShareSeconds(
            liabilityFacts.trancheAsset, junior, liabilityFacts.earningFrom, liabilityFacts.earningTo
        );
        uint256 indexWhole = amountNative / totalSeconds;
        uint256 remainderNative = amountNative % totalSeconds;
        uint256 indexFraction = Math.mulDiv(remainderNative, SCALE, totalSeconds);
        uint256 indexedNative = amountNative - remainderNative;
        indexedNative += Math.mulDiv(indexFraction, totalSeconds, SCALE);
        uint256 indexedFraction = mulmod(indexFraction, totalSeconds, SCALE);
        uint256 unallocatedNative;
        uint256 unallocatedFraction;
        if (indexedFraction == 0) {
            unallocatedNative = amountNative - indexedNative;
        } else {
            unallocatedNative = amountNative - indexedNative - 1;
            unallocatedFraction = SCALE - indexedFraction;
        }
        expected = ILenderYieldAllocationLedger.AllocationLot({
            liabilityId: liabilityId,
            fundingId: fundingId,
            trancheAsset: liabilityFacts.trancheAsset,
            junior: junior,
            earningFrom: liabilityFacts.earningFrom,
            earningTo: liabilityFacts.earningTo,
            amountNative: amountNative,
            totalShareSeconds: totalSeconds,
            indexWhole: indexWhole,
            indexFraction: indexFraction,
            indexedNative: indexedNative,
            indexedFraction: indexedFraction,
            unallocatedNative: unallocatedNative,
            unallocatedFraction: unallocatedFraction
        });
    }

    function _assertLiabilityTotals() internal view {
        uint256 compactTotalSeniorDue = compactTotalLiabilityNative - compactTotalJuniorDue;
        uint256 compactTotalSeniorFunded = compactTotalFundedNative - compactTotalJuniorFunded;
        assertEq(ledger.liabilityCount(), compactLiabilityCount);
        assertEq(ledger.fundingCount(), compactFundingCount);
        assertEq(ledger.totalLiabilityNative(), compactTotalLiabilityNative);
        assertEq(ledger.totalFundedNative(), compactTotalFundedNative);
        assertEq(ledger.totalJuniorDue(), compactTotalJuniorDue);
        assertEq(ledger.totalSeniorDue(), compactTotalSeniorDue);
        assertEq(ledger.totalJuniorFunded(), compactTotalJuniorFunded);
        assertEq(ledger.totalSeniorFunded(), compactTotalSeniorFunded);

        (
            uint256 dueNative,
            uint256 fundedNative,
            uint256 outstandingNative,
            uint256 juniorDue,
            uint256 juniorFunded,
            uint256 seniorDue,
            uint256 seniorFunded,
            bool conserved
        ) = ledger.liabilityConservation();
        assertEq(dueNative, compactTotalLiabilityNative);
        assertEq(fundedNative, compactTotalFundedNative);
        assertEq(outstandingNative, compactTotalLiabilityNative - compactTotalFundedNative);
        assertEq(juniorDue, compactTotalJuniorDue);
        assertEq(juniorFunded, compactTotalJuniorFunded);
        assertEq(seniorDue, compactTotalSeniorDue);
        assertEq(seniorFunded, compactTotalSeniorFunded);
        assertTrue(conserved);
    }

    function _derivedFundingDeltas(uint256 fundingId) internal view returns (uint256 juniorDelta, uint256 seniorDelta) {
        CompactFunding storage facts = compactFundings[fundingId];
        uint256 priorPrefix = facts.cumulativeFundedAfter - facts.amountNative;
        juniorDelta = _junior(facts.cumulativeFundedAfter) - _junior(priorPrefix);
        seniorDelta = facts.amountNative - juniorDelta;
    }

    function _assertExactFill(uint256 liabilityId) internal view {
        CompactLiability storage facts = compactLiabilities[liabilityId];
        assertEq(facts.fundedNative, facts.totalDue);
        ILenderYieldAllocationLedger.Liability memory actual = ledger.liability(liabilityId);
        assertEq(actual.fundedNative, actual.totalDue);
        assertEq(actual.juniorFunded, actual.juniorDue);
        assertEq(actual.seniorFunded, actual.seniorDue);
    }

    function _completeSnapshot() internal view returns (bytes32 stateHash) {
        stateHash = keccak256(
            abi.encode(
                ledger.liabilityCount(),
                ledger.fundingCount(),
                ledger.lotCount(),
                ledger.totalLiabilityNative(),
                ledger.totalFundedNative(),
                ledger.totalJuniorDue(),
                ledger.totalSeniorDue(),
                ledger.totalJuniorFunded(),
                ledger.totalSeniorFunded(),
                ledger.totalIndexedNative(),
                ledger.totalIndexedFraction(),
                ledger.totalUnallocatedNative(),
                ledger.totalUnallocatedFraction(),
                ledger.totalMaterializedNative(),
                ledger.totalMaterializedFraction(),
                _liabilityConservationHash(),
                _distributionConservationHash(),
                ledger.userAccount(ALICE),
                _liabilityKeyHash(bytes32("after-cleared-maximum")),
                _fundingConsumptionHash(bytes32("rollback-overfund"))
            )
        );
        for (uint256 i; i < compactLiabilityCount; ++i) {
            CompactLiability storage facts = compactLiabilities[i];
            stateHash = keccak256(abi.encode(stateHash, ledger.liability(i), _liabilityKeyHash(facts.liabilityKey)));
        }
        for (uint256 i; i < compactFundingCount; ++i) {
            FundingIdentity storage identity = fundingIdentities[i];
            stateHash = keccak256(
                abi.encode(stateHash, ledger.fundingRecord(i), _fundingConsumptionHash(identity.consumptionId))
            );
        }
        uint256 lots = ledger.lotCount();
        for (uint256 i; i < lots; ++i) {
            stateHash = keccak256(abi.encode(stateHash, ledger.allocationLot(i)));
        }
    }

    function _liabilityConservationHash() internal view returns (bytes32) {
        (
            uint256 due,
            uint256 funded,
            uint256 outstanding,
            uint256 juniorDue,
            uint256 juniorFunded,
            uint256 seniorDue,
            uint256 seniorFunded,
            bool conserved
        ) = ledger.liabilityConservation();
        return
            keccak256(abi.encode(due, funded, outstanding, juniorDue, juniorFunded, seniorDue, seniorFunded, conserved));
    }

    function _liabilityKeyHash(bytes32 liabilityKey) internal view returns (bytes32) {
        (bool exists, uint256 liabilityId) = ledger.liabilityForKey(liabilityKey);
        return keccak256(abi.encode(exists, liabilityId));
    }

    function _fundingConsumptionHash(bytes32 consumptionId) internal view returns (bytes32) {
        (bool exists, uint256 fundingId, bytes32 factsHash) = ledger.fundingForConsumption(consumptionId);
        return keccak256(abi.encode(exists, fundingId, factsHash));
    }

    function _distributionConservationHash() internal view returns (bytes32) {
        (
            uint256 funded,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocated,
            uint256 unallocatedFraction,
            uint256 materialized,
            uint256 materializedFraction,
            bool conserved,
            bool materializedWithinIndexed
        ) = ledger.distributionConservation();
        return keccak256(
            abi.encode(
                funded,
                indexedNative,
                indexedFraction,
                unallocated,
                unallocatedFraction,
                materialized,
                materializedFraction,
                conserved,
                materializedWithinIndexed
            )
        );
    }

    function _junior(uint256 amount) internal pure returns (uint256) {
        return Math.mulDiv(amount, 80, 100);
    }
}
