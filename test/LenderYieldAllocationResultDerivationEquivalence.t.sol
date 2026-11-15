// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {stdError} from "forge-std/StdError.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {ILenderYieldAllocationLedger} from "../contracts/interfaces/ILenderYieldAllocationLedger.sol";
import {LenderYieldAllocationLedger} from "../contracts/vaults/LenderYieldAllocationLedger.sol";

contract AllocationResultFactoryHarness {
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

contract AllocationResultVaultHarness {
    LenderYieldAllocationLedger public ledger;

    function bind(LenderYieldAllocationLedger ledger_) external {
        require(address(ledger) == address(0));
        ledger = ledger_;
    }

    function recordLiability(
        bytes32 liabilityKey,
        bytes32 trancheAsset,
        uint64 earningFrom,
        uint64 earningTo,
        uint256 totalDue
    ) external returns (uint256 liabilityId, bool created) {
        return ledger.recordLiability(liabilityKey, trancheAsset, earningFrom, earningTo, totalDue);
    }

    function recordFunding(uint256 liabilityId, bytes32 settlementKey, bytes32 consumptionId, uint256 amountNative)
        external
        returns (uint256 fundingId, bool applied)
    {
        return ledger.recordFunding(liabilityId, settlementKey, consumptionId, amountNative);
    }

    function materialize(address user, uint256 maxLots)
        external
        returns (uint256 newlyClaimableNative, uint256 nextCursor)
    {
        return ledger.materializeUser(user, maxLots);
    }
}

/// @notice Pre-production equivalence proof for removing the four stored lot-result
///         mirrors and the stored funding-record origin. Public rich results are
///         reconstructed only from the retained lot basis and immutable vault binding.
contract LenderYieldAllocationResultDerivationEquivalenceTest is Test {
    uint256 internal constant SCALE = 1e36;
    uint256 internal constant NO_LOT = type(uint256).max;
    bytes32 internal constant ASSET = bytes32("USDC");
    bytes32 internal constant EXACT_ASSET = bytes32("EXACT");
    bytes32 internal constant FRACTION_ASSET = bytes32("FRACTION");
    bytes32 internal constant JUNIOR_ONLY_ASSET = bytes32("JUNIOR-ONLY");
    bytes32 internal constant RAW_ASSET = bytes32("RAW-DISCRIMINATOR");
    bytes32 internal constant WHOLE_RESIDUE_ASSET = bytes32("WHOLE");
    bytes32 internal constant ZERO_BRANCH_ASSET = bytes32("ZERO-BRANCH");
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    // Frozen from /private/tmp/lender-allocation-before-abi.json, SHA-256
    // 6d93f633715456f1c5869b4ea980dab4797df35e920655f2ebedc37899ba82ba.
    bytes4 internal constant ALLOCATION_LOT_SELECTOR = 0xb4283ddc;
    bytes4 internal constant FUNDING_RECORD_SELECTOR = 0x4da5538b;
    bytes4 internal constant PREFLIGHT_FUNDING_SELECTOR = 0xf51c8678;
    bytes32 internal constant ALLOCATION_LOT_RECORDED_TOPIC =
        0x4a639d941a1174773cf4691f9edaf4bd1237b6d383385a087eb815d4a4279345;
    bytes32 internal constant FUNDING_RECORDED_TOPIC =
        0xab34e9ca2e7886813a278579d08088ffc7533e3dafa1a6d812b7fc91a644929e;
    bytes32 internal constant FUNDING_REPLAY_TOPIC = 0xe4fdf3faf4bdd390b1b13c66e334a0587a3f8ee2d39cb0632dc1f2dac9f296dc;

    struct ResultFields {
        uint256 indexedNative;
        uint256 indexedFraction;
        uint256 unallocatedNative;
        uint256 unallocatedFraction;
    }

    struct RetainedLot {
        uint256 liabilityId;
        uint256 fundingId;
        bytes32 trancheAsset;
        bool junior;
        uint64 earningFrom;
        uint64 earningTo;
        uint256 amountNative;
        uint256 totalShareSeconds;
        uint256 indexWhole;
        uint256 indexFraction;
    }

    struct ExpectedPage {
        uint256 claimable;
        uint256 remainder;
        uint256 cursor;
    }

    SacrificeLedger internal history;
    AllocationResultFactoryHarness internal factory;
    AllocationResultVaultHarness internal vaultA;
    AllocationResultVaultHarness internal vaultB;
    LenderYieldAllocationLedger internal ledgerA;
    LenderYieldAllocationLedger internal ledgerB;

    function setUp() public {
        vm.warp(100);
        history = new SacrificeLedger();
        history.initialize(address(this), address(1));
        LenderYieldAllocationLedger implementation = new LenderYieldAllocationLedger();
        factory = new AllocationResultFactoryHarness(address(implementation));
        (vaultA, ledgerA) = _deploy(bytes32("result-a"));
        (vaultB, ledgerB) = _deploy(bytes32("result-b"));
    }

    function test_FrozenSelectorsAndExactRawReturndata() public {
        history.onVtSet(ALICE, FRACTION_ASSET, false, 1);
        history.onVtSet(BOB, FRACTION_ASSET, false, 2);
        vm.warp(101);

        bytes32 settlementKey = bytes32("raw-settlement");
        bytes32 consumptionId = bytes32("raw-consumption");
        uint256 liabilityId = _liability(vaultA, bytes32("raw-liability"), FRACTION_ASSET, 1);
        _fundAndAssertEvents(vaultA, ledgerA, liabilityId, settlementKey, consumptionId, 1);

        assertEq(ALLOCATION_LOT_SELECTOR, bytes4(keccak256("allocationLot(uint256)")));
        assertEq(FUNDING_RECORD_SELECTOR, bytes4(keccak256("fundingRecord(uint256)")));
        assertEq(PREFLIGHT_FUNDING_SELECTOR, bytes4(keccak256("preflightFunding(uint256,bytes32,bytes32,uint256)")));

        uint256 indexFraction = (SCALE - 1) / 3;
        _assertRawReturn(
            ledgerA,
            abi.encodeWithSelector(ALLOCATION_LOT_SELECTOR, uint256(0)),
            abi.encode(
                uint256(0),
                uint256(0),
                FRACTION_ASSET,
                false,
                uint64(100),
                uint64(101),
                uint256(1),
                uint256(3),
                uint256(0),
                indexFraction,
                uint256(0),
                SCALE - 1,
                uint256(0),
                uint256(1)
            )
        );
        _assertRawReturn(
            ledgerA,
            abi.encodeWithSelector(FUNDING_RECORD_SELECTOR, uint256(0)),
            abi.encode(
                address(vaultA),
                settlementKey,
                consumptionId,
                uint256(0),
                uint256(1),
                uint256(0),
                uint256(1),
                NO_LOT,
                uint256(0)
            )
        );
        _assertRawReturn(
            ledgerA,
            abi.encodeWithSelector(PREFLIGHT_FUNDING_SELECTOR, uint256(0), settlementKey, consumptionId, uint256(1)),
            abi.encode(true, uint256(0), uint256(1), uint256(0), uint256(1), uint256(0), uint256(1), 0, 3)
        );
    }

    function test_FrozenRawReturndataDiscriminatesEveryTupleWord() public {
        uint256 totalSeconds = 3_000_000_000_000_000_000_000_000_000_000_000_007;
        uint256 lotAmount = 51_000_000_000_000_000_000_000_000_000_000_000_131;
        uint256 totalDue = 63_750_000_000_000_000_000_000_000_000_000_000_164;
        uint256 seniorAmount = 12_750_000_000_000_000_000_000_000_000_000_000_033;
        _setBoth(ALICE, EXACT_ASSET, 1);
        history.onVtSet(ALICE, RAW_ASSET, true, totalSeconds);
        history.onVtSet(ALICE, RAW_ASSET, false, 19);
        vm.warp(101);

        uint256 seedLiability = _liability(vaultA, bytes32("raw-seed-0"), EXACT_ASSET, 5);
        for (uint256 i; i < 5; ++i) {
            _fundAndAssertEvents(
                vaultA,
                ledgerA,
                seedLiability,
                bytes32("raw-seed-settlement"),
                keccak256(abi.encode("raw-seed-use", i)),
                1
            );
        }
        _liability(vaultA, bytes32("raw-seed-1"), EXACT_ASSET, 1);
        _liability(vaultA, bytes32("raw-seed-2"), EXACT_ASSET, 1);
        _liability(vaultA, bytes32("raw-seed-3"), EXACT_ASSET, 1);

        bytes32 settlementKey = bytes32("raw-distinct-settlement");
        bytes32 consumptionId = bytes32("raw-distinct-consumption");
        uint256 liabilityId = _liability(vaultA, bytes32("raw-distinct-liability"), RAW_ASSET, totalDue);
        assertEq(liabilityId, 4);
        uint256 fundingId = _fundAndAssertEvents(vaultA, ledgerA, liabilityId, settlementKey, consumptionId, totalDue);
        assertEq(fundingId, 5);

        bytes32[] memory lotWords = new bytes32[](14);
        lotWords[0] = bytes32(uint256(4));
        lotWords[1] = bytes32(uint256(5));
        lotWords[2] = RAW_ASSET;
        lotWords[3] = bytes32(uint256(1));
        lotWords[4] = bytes32(uint256(100));
        lotWords[5] = bytes32(uint256(101));
        lotWords[6] = bytes32(lotAmount);
        lotWords[7] = bytes32(totalSeconds);
        lotWords[8] = bytes32(uint256(17));
        lotWords[9] = bytes32(uint256(3));
        lotWords[10] = bytes32(uint256(51_000_000_000_000_000_000_000_000_000_000_000_128));
        lotWords[11] = bytes32(uint256(21));
        lotWords[12] = bytes32(uint256(2));
        lotWords[13] = bytes32(uint256(999_999_999_999_999_999_999_999_999_999_999_979));
        _assertPairwiseDistinct(lotWords);

        bytes32[] memory fundingWords = new bytes32[](9);
        fundingWords[0] = bytes32(uint256(uint160(address(vaultA))));
        fundingWords[1] = settlementKey;
        fundingWords[2] = consumptionId;
        fundingWords[3] = bytes32(uint256(4));
        fundingWords[4] = bytes32(totalDue);
        fundingWords[5] = bytes32(lotAmount);
        fundingWords[6] = bytes32(seniorAmount);
        fundingWords[7] = bytes32(uint256(5));
        fundingWords[8] = bytes32(uint256(6));
        _assertPairwiseDistinct(fundingWords);

        // Every one of these 14 ABI words is distinct. A tuple-field swap changes the bytes.
        _assertRawReturn(
            ledgerA,
            abi.encodeWithSelector(ALLOCATION_LOT_SELECTOR, uint256(5)),
            abi.encode(
                uint256(4),
                uint256(5),
                RAW_ASSET,
                true,
                uint64(100),
                uint64(101),
                lotAmount,
                totalSeconds,
                uint256(17),
                uint256(3),
                uint256(51_000_000_000_000_000_000_000_000_000_000_000_128),
                uint256(21),
                uint256(2),
                uint256(999_999_999_999_999_999_999_999_999_999_999_979)
            )
        );
        // All nine funding-record words are likewise pairwise distinct.
        _assertRawReturn(
            ledgerA,
            abi.encodeWithSelector(FUNDING_RECORD_SELECTOR, uint256(5)),
            abi.encode(
                address(vaultA),
                settlementKey,
                consumptionId,
                uint256(4),
                totalDue,
                lotAmount,
                seniorAmount,
                uint256(5),
                uint256(6)
            )
        );
    }

    function test_InvalidRichRecordIdsRevertBeforeExpansion() public {
        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.FundingNotFound.selector, uint256(0)));
        ledgerA.fundingRecord(0);
        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.LotNotFound.selector, uint256(0)));
        ledgerA.allocationLot(0);
    }

    function test_LiveZeroBranchUsesDerivedIndexedFraction() public {
        history.onVtSet(ALICE, ZERO_BRANCH_ASSET, false, SCALE);
        vm.warp(101);
        uint256 liabilityId = _liability(vaultA, bytes32("zero-branch-liability"), ZERO_BRANCH_ASSET, 1);
        _fundAndAssertEvents(
            vaultA, ledgerA, liabilityId, bytes32("zero-branch-settlement"), bytes32("zero-branch-consumption"), 1
        );

        ILenderYieldAllocationLedger.AllocationLot memory lot = ledgerA.allocationLot(0);
        assertEq(lot.amountNative, 1);
        assertEq(lot.totalShareSeconds, SCALE);
        assertEq(lot.indexWhole, 0);
        assertEq(lot.indexFraction, 1, "retained fraction must select the wrong branch in the negative control");
        assertEq(lot.indexedNative, 1);
        assertEq(lot.indexedFraction, 0, "derived fraction must select the canonical zero branch");
        assertEq(lot.unallocatedNative, 0);
        assertEq(lot.unallocatedFraction, 0);

        _assertRawReturn(
            ledgerA,
            abi.encodeWithSelector(ALLOCATION_LOT_SELECTOR, uint256(0)),
            abi.encode(
                uint256(0),
                uint256(0),
                ZERO_BRANCH_ASSET,
                false,
                uint64(100),
                uint64(101),
                uint256(1),
                SCALE,
                uint256(0),
                uint256(1),
                uint256(1),
                uint256(0),
                uint256(0),
                uint256(0)
            )
        );
    }

    function test_SeniorJuniorBothLotAndResidueShapesMatchCompactExpansion() public {
        history.onVtSet(ALICE, FRACTION_ASSET, false, 1);
        history.onVtSet(BOB, FRACTION_ASSET, false, 2);
        history.onVtSet(ALICE, WHOLE_RESIDUE_ASSET, true, 5 * SCALE);
        history.onVtSet(ALICE, WHOLE_RESIDUE_ASSET, false, 1);
        history.onVtSet(ALICE, EXACT_ASSET, true, 5);
        history.onVtSet(ALICE, EXACT_ASSET, false, 5);
        vm.warp(101);

        uint256 fractionLiability = _liability(vaultA, bytes32("fraction-liability"), FRACTION_ASSET, 1);
        _fundAndAssertEvents(
            vaultA, ledgerA, fractionLiability, bytes32("fraction-settlement"), bytes32("fraction-use"), 1
        );
        ResultFields memory fractional = _results(ledgerA.allocationLot(0));
        assertEq(fractional.indexedFraction, SCALE - 1);
        assertEq(fractional.unallocatedNative, 0);
        assertEq(fractional.unallocatedFraction, 1);

        uint256 wholeLiability = _liability(vaultA, bytes32("whole-liability"), WHOLE_RESIDUE_ASSET, 5);
        _fundAndAssertEvents(vaultA, ledgerA, wholeLiability, bytes32("whole-settlement"), bytes32("whole-senior"), 1);
        _fundAndAssertEvents(vaultA, ledgerA, wholeLiability, bytes32("whole-settlement"), bytes32("whole-junior"), 4);
        ILenderYieldAllocationLedger.AllocationLot memory wholeResidue = ledgerA.allocationLot(2);
        assertTrue(wholeResidue.junior, "second installment must be junior-only");
        assertEq(wholeResidue.indexFraction, 0);
        assertEq(wholeResidue.indexedNative, 0);
        assertEq(wholeResidue.unallocatedNative, 4);
        assertEq(wholeResidue.unallocatedFraction, 0);

        uint256 exactLiability = _liability(vaultA, bytes32("exact-liability"), EXACT_ASSET, 50);
        _fundAndAssertEvents(vaultA, ledgerA, exactLiability, bytes32("exact-settlement"), bytes32("exact-use"), 50);
        ILenderYieldAllocationLedger.FundingRecord memory both = ledgerA.fundingRecord(3);
        assertTrue(both.juniorLotId != NO_LOT && both.seniorLotId != NO_LOT, "funding must append both lots");
        _assertExactLot(ledgerA.allocationLot(both.juniorLotId));
        _assertExactLot(ledgerA.allocationLot(both.seniorLotId));
        _assertAggregateResultMirrors(ledgerA);
    }

    function test_TwoVaultsDeriveOriginAndFundingHashFromTheirOwnBinding() public {
        _setBoth(ALICE, ASSET, 1);
        vm.warp(101);

        bytes32 liabilityKey = bytes32("same-liability");
        bytes32 settlementKey = bytes32("same-settlement");
        bytes32 consumptionId = bytes32("same-consumption");
        uint256 liabilityA = _liability(vaultA, liabilityKey, ASSET, 5);
        uint256 liabilityB = _liability(vaultB, liabilityKey, ASSET, 5);
        _fundAndAssertEvents(vaultA, ledgerA, liabilityA, settlementKey, consumptionId, 5);
        _fundAndAssertEvents(vaultB, ledgerB, liabilityB, settlementKey, consumptionId, 5);

        ILenderYieldAllocationLedger.FundingRecord memory recordA = ledgerA.fundingRecord(0);
        ILenderYieldAllocationLedger.FundingRecord memory recordB = ledgerB.fundingRecord(0);
        assertEq(recordA.originVault, ledgerA.vault());
        assertEq(recordB.originVault, ledgerB.vault());
        assertEq(recordA.originVault, address(vaultA));
        assertEq(recordB.originVault, address(vaultB));

        (bool existsA, uint256 fundingA, bytes32 hashA) = ledgerA.fundingForConsumption(consumptionId);
        (bool existsB, uint256 fundingB, bytes32 hashB) = ledgerB.fundingForConsumption(consumptionId);
        assertTrue(existsA && existsB);
        assertEq(fundingA, 0);
        assertEq(fundingB, 0);
        assertEq(hashA, keccak256(abi.encode(address(vaultA), settlementKey, uint256(0), uint256(5))));
        assertEq(hashB, keccak256(abi.encode(address(vaultB), settlementKey, uint256(0), uint256(5))));
        assertTrue(hashA != hashB, "vault term must domain-separate otherwise identical funding facts");
    }

    function test_EmptyHistoryAndFailedCallsRollbackBeforeMutation() public {
        _setBoth(ALICE, EXACT_ASSET, 1);
        history.onVtSet(ALICE, JUNIOR_ONLY_ASSET, true, 1);
        vm.warp(101);
        uint256 liabilityId = _liability(vaultA, bytes32("empty-history"), ASSET, 5);
        bytes32 beforeState = _observableStateHash(ledgerA, ALICE);

        vm.expectRevert(
            abi.encodeWithSelector(LenderYieldAllocationLedger.EmptyHistory.selector, ASSET, true, 100, 101)
        );
        ledgerA.preflightFunding(liabilityId, bytes32("empty-settlement"), bytes32("empty-preflight"), 5);
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState);

        vm.expectRevert(
            abi.encodeWithSelector(LenderYieldAllocationLedger.EmptyHistory.selector, ASSET, true, 100, 101)
        );
        vaultA.recordFunding(liabilityId, bytes32("empty-settlement"), bytes32("empty-record"), 5);
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState);

        uint256 seniorEmptyLiability = _liability(vaultA, bytes32("senior-empty"), JUNIOR_ONLY_ASSET, 5);
        beforeState = _observableStateHash(ledgerA, ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                LenderYieldAllocationLedger.EmptyHistory.selector, JUNIOR_ONLY_ASSET, false, 100, 101
            )
        );
        ledgerA.preflightFunding(
            seniorEmptyLiability, bytes32("senior-empty-settlement"), bytes32("senior-empty-preflight"), 5
        );
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState);

        vm.expectRevert(
            abi.encodeWithSelector(
                LenderYieldAllocationLedger.EmptyHistory.selector, JUNIOR_ONLY_ASSET, false, 100, 101
            )
        );
        vaultA.recordFunding(
            seniorEmptyLiability, bytes32("senior-empty-settlement"), bytes32("senior-empty-record"), 5
        );
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState);

        uint256 rollbackLiability = _liability(vaultA, bytes32("rollback"), EXACT_ASSET, 10);
        _fundAndAssertEvents(
            vaultA, ledgerA, rollbackLiability, bytes32("rollback-settlement"), bytes32("rollback-use"), 4
        );
        beforeState = _observableStateHash(ledgerA, ALICE);

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.Overfunding.selector, 7, 6));
        vaultA.recordFunding(rollbackLiability, bytes32("rollback-settlement"), bytes32("rollback-overfund"), 7);
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState);

        vm.expectRevert(
            abi.encodeWithSelector(LenderYieldAllocationLedger.ConsumptionConflict.selector, bytes32("rollback-use"))
        );
        vaultA.recordFunding(rollbackLiability, bytes32("rollback-settlement"), bytes32("rollback-use"), 3);
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState);

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.InvalidPageSize.selector, 0));
        vaultA.materialize(ALICE, 0);
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState);

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.InvalidPageSize.selector, 33));
        ledgerA.previewUser(ALICE, 33);
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState);
    }

    function test_ReplayAggregatesAndPagedMaterializationRemainExact() public {
        _setBoth(ALICE, ASSET, 1);
        _setBoth(BOB, ASSET, 2);
        vm.warp(101);

        uint256 liabilityA = _liability(vaultA, bytes32("paging-a"), ASSET, 34);
        uint256 liabilityB = _liability(vaultB, bytes32("paging-b"), ASSET, 34);
        bytes32 settlementKey = bytes32("paging-settlement");
        for (uint256 i; i < 34; ++i) {
            bytes32 consumptionId = keccak256(abi.encode("paging", i));
            _fundAndAssertEvents(vaultA, ledgerA, liabilityA, settlementKey, consumptionId, 1);
            _fundAndAssertEvents(vaultB, ledgerB, liabilityB, settlementKey, consumptionId, 1);
        }
        _assertAggregateResultMirrors(ledgerA);

        bytes32 replayConsumption = keccak256(abi.encode("paging", uint256(2)));
        bytes32 beforeReplay = _observableStateHash(ledgerA, ALICE);
        ILenderYieldAllocationLedger.FundingPreview memory replayPreview =
            ledgerA.preflightFunding(liabilityA, settlementKey, replayConsumption, 1);
        assertTrue(replayPreview.replay);
        assertEq(replayPreview.fundingId, 2);
        assertEq(replayPreview.cumulativeFundedAfter, 34);
        assertEq(replayPreview.juniorFundedAfter, 27);
        assertEq(replayPreview.seniorFundedAfter, 7);
        assertEq(replayPreview.juniorDelta, 1);
        assertEq(replayPreview.seniorDelta, 0);
        assertEq(replayPreview.juniorShareSeconds, 3);
        assertEq(replayPreview.seniorShareSeconds, 0);
        _assertRawReturn(
            ledgerA,
            abi.encodeWithSelector(
                PREFLIGHT_FUNDING_SELECTOR, liabilityA, settlementKey, replayConsumption, uint256(1)
            ),
            abi.encode(true, uint256(2), uint256(34), uint256(27), uint256(7), uint256(1), uint256(0), 3, 0)
        );
        assertEq(_observableStateHash(ledgerA, ALICE), beforeReplay, "preflight replay mutated current state");
        vm.recordLogs();
        (uint256 replayedId, bool applied) = vaultA.recordFunding(liabilityA, settlementKey, replayConsumption, 1);
        Vm.Log[] memory replayLogs = vm.getRecordedLogs();
        assertEq(replayedId, 2);
        assertFalse(applied);
        assertEq(replayLogs.length, 1);
        _assertReplayLog(replayLogs[0], ledgerA, 2, replayConsumption);
        assertEq(_observableStateHash(ledgerA, ALICE), beforeReplay);

        assertEq(ledgerA.lotCount(), 34);
        while (ledgerA.userAccount(ALICE).cursor < ledgerA.lotCount()) {
            _assertPreviewAndMaterializePage(vaultA, ledgerA, ALICE, 32);
        }
        while (ledgerB.userAccount(ALICE).cursor < ledgerB.lotCount()) {
            _assertPreviewAndMaterializePage(vaultB, ledgerB, ALICE, 7);
        }
        assertEq(keccak256(abi.encode(ledgerA.userAccount(ALICE))), keccak256(abi.encode(ledgerB.userAccount(ALICE))));
        assertEq(_distributionHash(ledgerA), _distributionHash(ledgerB));
    }

    function test_LifetimeIndexAndMaterializationSaturationRegressionIsUnchanged() public {
        _setBoth(ALICE, EXACT_ASSET, 1);
        vm.warp(101);
        uint256 maximum = type(uint256).max;
        uint256 liabilityId = _liability(vaultA, bytes32("maximum"), EXACT_ASSET, maximum);
        _fundAndAssertEvents(
            vaultA, ledgerA, liabilityId, bytes32("maximum-settlement"), bytes32("maximum-use"), maximum
        );
        _assertAggregateResultMirrors(ledgerA);

        (uint256 newlyClaimable, uint256 cursor) = vaultA.materialize(ALICE, 32);
        assertEq(newlyClaimable, maximum);
        assertEq(cursor, 2);
        assertEq(ledgerA.totalFundedNative(), maximum);
        assertEq(ledgerA.totalIndexedNative(), maximum);
        assertEq(ledgerA.totalIndexedFraction(), 0);
        assertEq(ledgerA.totalUnallocatedNative(), 0);
        assertEq(ledgerA.totalUnallocatedFraction(), 0);
        assertEq(ledgerA.totalMaterializedNative(), maximum);
        assertEq(ledgerA.totalMaterializedFraction(), 0);

        bytes32 beforeState = _observableStateHash(ledgerA, ALICE);
        vm.expectRevert(stdError.arithmeticError);
        vaultA.recordLiability(bytes32("after-maximum"), EXACT_ASSET, 100, 101, 1);
        assertEq(_observableStateHash(ledgerA, ALICE), beforeState, "lifetime saturation semantics moved");
    }

    function test_FixedZeroAndFullWidthBoundaryMatrix() public pure {
        uint256 maximum = type(uint256).max;
        uint256[7] memory values = [uint256(0), uint256(1), SCALE - 1, SCALE, SCALE + 1, maximum - 1, maximum];
        for (uint256 amountIndex; amountIndex < values.length; ++amountIndex) {
            for (uint256 denominatorIndex = 1; denominatorIndex < values.length; ++denominatorIndex) {
                _assertPureEquivalence(values[amountIndex], values[denominatorIndex]);
            }
        }
    }

    function test_DerivationDetectorRejectsPlausibleWrongVariants() public {
        (, uint256 indexFraction, ResultFields memory correct) = _legacyMath(2, 3);
        assertTrue(correct.indexedNative != 2 - (2 % 3), "detector missed the dropped fractional whole");
        assertTrue(correct.indexedFraction != 0, "detector missed the missing mulmod");

        (, indexFraction, correct) = _legacyMath(1, 3);
        assertTrue(correct.unallocatedNative != 1 - correct.indexedNative, "detector missed the fractional borrow");
        assertTrue(correct.unallocatedFraction != correct.indexedFraction, "detector missed the wrong complement");

        ResultFields memory zeroBranch = _deriveResult(4, 5 * SCALE, 0);
        ResultFields memory invertedZeroBranch = ResultFields({
            indexedNative: zeroBranch.indexedNative,
            indexedFraction: zeroBranch.indexedFraction,
            unallocatedNative: 4 - zeroBranch.indexedNative - 1,
            unallocatedFraction: SCALE
        });
        assertTrue(
            keccak256(abi.encode(zeroBranch)) != keccak256(abi.encode(invertedZeroBranch)),
            "detector missed the inverted zero-fraction branch"
        );

        uint256 maximum = type(uint256).max;
        ResultFields memory safeFullWidth = _deriveResult(maximum - 1, maximum, SCALE - 1);
        assertTrue(safeFullWidth.indexedFraction < SCALE);
        _assertPureEquivalence(maximum - 1, maximum);
        vm.expectRevert(stdError.arithmeticError);
        this.unsafeDirectProduct(SCALE - 1, maximum);

        bytes32 settlementKey = bytes32("negative-origin");
        bytes32 correctHash = keccak256(abi.encode(address(vaultA), settlementKey, uint256(0), uint256(1)));
        bytes32 substitutedHash = keccak256(abi.encode(address(vaultB), settlementKey, uint256(0), uint256(1)));
        assertTrue(correctHash != substitutedHash, "detector missed substituted vault identity");
    }

    function unsafeDirectProduct(uint256 indexFraction, uint256 totalSeconds) external pure returns (uint256) {
        return indexFraction * totalSeconds;
    }

    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_FullWidthResultDerivationMatchesStoredRichLots(uint256 amountNative, uint256 totalSeconds)
        public
    {
        if (amountNative == 0) amountNative = 1;
        if (totalSeconds == 0) totalSeconds = 1;
        _setBoth(ALICE, ASSET, totalSeconds);
        vm.warp(101);

        uint256 liabilityId = _liability(vaultA, bytes32("full-width"), ASSET, amountNative);
        _fundAndAssertEvents(
            vaultA, ledgerA, liabilityId, bytes32("full-width-settlement"), bytes32("full-width-use"), amountNative
        );
        _assertAggregateResultMirrors(ledgerA);
        _assertPureEquivalence(amountNative, totalSeconds);
    }

    function _deploy(bytes32 salt)
        internal
        returns (AllocationResultVaultHarness vault, LenderYieldAllocationLedger ledger)
    {
        vault = new AllocationResultVaultHarness();
        ledger = factory.deploy(address(vault), address(history), salt);
        vault.bind(ledger);
    }

    function _setBoth(address user, bytes32 asset, uint256 shares) internal {
        history.onVtSet(user, asset, true, shares);
        history.onVtSet(user, asset, false, shares);
    }

    function _liability(
        AllocationResultVaultHarness vault,
        bytes32 liabilityKey,
        bytes32 trancheAsset,
        uint256 totalDue
    ) internal returns (uint256 liabilityId) {
        (liabilityId,) = vault.recordLiability(liabilityKey, trancheAsset, 100, 101, totalDue);
    }

    function _fundAndAssertEvents(
        AllocationResultVaultHarness vault,
        LenderYieldAllocationLedger ledger,
        uint256 liabilityId,
        bytes32 settlementKey,
        bytes32 consumptionId,
        uint256 amountNative
    ) internal returns (uint256 fundingId) {
        ILenderYieldAllocationLedger.Liability memory liability = ledger.liability(liabilityId);
        uint256 juniorBefore = Math.mulDiv(liability.fundedNative, 80, 100);
        uint256 cumulative = liability.fundedNative + amountNative;
        uint256 juniorDelta = Math.mulDiv(cumulative, 80, 100) - juniorBefore;
        uint256 seniorDelta = amountNative - juniorDelta;
        fundingId = ledger.fundingCount();
        uint256 firstLotId = ledger.lotCount();

        vm.recordLogs();
        (uint256 actualId, bool applied) = vault.recordFunding(liabilityId, settlementKey, consumptionId, amountNative);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(actualId, fundingId);
        assertTrue(applied);

        uint256 logIndex;
        uint256 nextLotId = firstLotId;
        uint256 juniorLotId = NO_LOT;
        uint256 seniorLotId = NO_LOT;
        if (juniorDelta != 0) {
            juniorLotId = nextLotId++;
            _assertAllocationLog(logs[logIndex++], ledger, juniorLotId, liabilityId, fundingId, true, juniorDelta);
            _assertRichLot(ledger, juniorLotId, liabilityId, fundingId, true, juniorDelta);
        }
        if (seniorDelta != 0) {
            seniorLotId = nextLotId++;
            _assertAllocationLog(logs[logIndex++], ledger, seniorLotId, liabilityId, fundingId, false, seniorDelta);
            _assertRichLot(ledger, seniorLotId, liabilityId, fundingId, false, seniorDelta);
        }
        _assertFundingLog(
            logs[logIndex++],
            ledger,
            fundingId,
            liabilityId,
            consumptionId,
            settlementKey,
            amountNative,
            juniorDelta,
            seniorDelta
        );
        assertEq(logIndex, logs.length, "unexpected event count or order");

        ILenderYieldAllocationLedger.FundingRecord memory actual = ledger.fundingRecord(fundingId);
        ILenderYieldAllocationLedger.FundingRecord memory expected = ILenderYieldAllocationLedger.FundingRecord({
            originVault: ledger.vault(),
            settlementKey: settlementKey,
            consumptionId: consumptionId,
            liabilityId: liabilityId,
            amountNative: amountNative,
            juniorDelta: juniorDelta,
            seniorDelta: seniorDelta,
            juniorLotId: juniorLotId,
            seniorLotId: seniorLotId
        });
        assertEq(keccak256(abi.encode(actual)), keccak256(abi.encode(expected)), "rich funding record drift");

        (bool exists, uint256 indexedFundingId, bytes32 factsHash) = ledger.fundingForConsumption(consumptionId);
        assertTrue(exists);
        assertEq(indexedFundingId, fundingId);
        assertEq(
            factsHash,
            keccak256(abi.encode(ledger.vault(), settlementKey, liabilityId, amountNative)),
            "funding hash lost vault identity"
        );
    }

    function _assertRichLot(
        LenderYieldAllocationLedger ledger,
        uint256 lotId,
        uint256 liabilityId,
        uint256 fundingId,
        bool junior,
        uint256 amountNative
    ) internal view {
        ILenderYieldAllocationLedger.Liability memory liability = ledger.liability(liabilityId);
        ILenderYieldAllocationLedger.AllocationLot memory actual = ledger.allocationLot(lotId);
        uint256 recordedDenominator =
            history.totalShareSeconds(liability.trancheAsset, junior, liability.earningFrom, liability.earningTo);
        RetainedLot memory compact = RetainedLot({
            liabilityId: liabilityId,
            fundingId: fundingId,
            trancheAsset: liability.trancheAsset,
            junior: junior,
            earningFrom: liability.earningFrom,
            earningTo: liability.earningTo,
            amountNative: amountNative,
            totalShareSeconds: actual.totalShareSeconds,
            indexWhole: actual.indexWhole,
            indexFraction: actual.indexFraction
        });
        assertEq(compact.totalShareSeconds, recordedDenominator, "recorded denominator drift");
        assertEq(compact.indexWhole, amountNative / recordedDenominator, "retained whole index drift");
        assertEq(
            compact.indexFraction,
            Math.mulDiv(amountNative % recordedDenominator, SCALE, recordedDenominator),
            "retained fractional index drift"
        );
        ILenderYieldAllocationLedger.AllocationLot memory expected = _expand(compact);
        assertEq(keccak256(abi.encode(actual)), keccak256(abi.encode(expected)), "full rich lot drift");
    }

    function _expand(RetainedLot memory compact)
        internal
        pure
        returns (ILenderYieldAllocationLedger.AllocationLot memory rich)
    {
        ResultFields memory result =
            _deriveResult(compact.amountNative, compact.totalShareSeconds, compact.indexFraction);
        rich = ILenderYieldAllocationLedger.AllocationLot({
            liabilityId: compact.liabilityId,
            fundingId: compact.fundingId,
            trancheAsset: compact.trancheAsset,
            junior: compact.junior,
            earningFrom: compact.earningFrom,
            earningTo: compact.earningTo,
            amountNative: compact.amountNative,
            totalShareSeconds: compact.totalShareSeconds,
            indexWhole: compact.indexWhole,
            indexFraction: compact.indexFraction,
            indexedNative: result.indexedNative,
            indexedFraction: result.indexedFraction,
            unallocatedNative: result.unallocatedNative,
            unallocatedFraction: result.unallocatedFraction
        });
    }

    function _deriveResult(uint256 amountNative, uint256 totalSeconds, uint256 indexFraction)
        internal
        pure
        returns (ResultFields memory result)
    {
        uint256 remainderNative = amountNative % totalSeconds;
        result.indexedNative = amountNative - remainderNative + Math.mulDiv(indexFraction, totalSeconds, SCALE);
        result.indexedFraction = mulmod(indexFraction, totalSeconds, SCALE);
        if (result.indexedFraction == 0) {
            result.unallocatedNative = amountNative - result.indexedNative;
        } else {
            result.unallocatedNative = amountNative - result.indexedNative - 1;
            result.unallocatedFraction = SCALE - result.indexedFraction;
        }
    }

    function _legacyMath(uint256 amountNative, uint256 totalSeconds)
        internal
        pure
        returns (uint256 indexWhole, uint256 indexFraction, ResultFields memory result)
    {
        indexWhole = amountNative / totalSeconds;
        uint256 remainderNative = amountNative % totalSeconds;
        indexFraction = Math.mulDiv(remainderNative, SCALE, totalSeconds);
        result.indexedNative = amountNative - remainderNative;
        result.indexedNative += Math.mulDiv(indexFraction, totalSeconds, SCALE);
        result.indexedFraction = mulmod(indexFraction, totalSeconds, SCALE);
        if (result.indexedFraction == 0) {
            result.unallocatedNative = amountNative - result.indexedNative;
        } else {
            result.unallocatedNative = amountNative - result.indexedNative - 1;
            result.unallocatedFraction = SCALE - result.indexedFraction;
        }
    }

    function _assertPureEquivalence(uint256 amountNative, uint256 totalSeconds) internal pure {
        (uint256 indexWhole, uint256 indexFraction, ResultFields memory legacy) =
            _legacyMath(amountNative, totalSeconds);
        ResultFields memory derived = _deriveResult(amountNative, totalSeconds, indexFraction);
        assertEq(indexWhole, amountNative / totalSeconds);
        assertEq(keccak256(abi.encode(derived)), keccak256(abi.encode(legacy)));

        uint256 fractionSum = derived.indexedFraction + derived.unallocatedFraction;
        uint256 carry;
        if (fractionSum >= SCALE) {
            fractionSum -= SCALE;
            carry = 1;
        }
        assertEq(derived.indexedNative + derived.unallocatedNative + carry, amountNative);
        assertEq(fractionSum, 0);
    }

    function _assertExactLot(ILenderYieldAllocationLedger.AllocationLot memory lot) internal pure {
        assertEq(lot.amountNative % lot.totalShareSeconds, 0);
        assertEq(lot.indexFraction, 0);
        assertEq(lot.indexedNative, lot.amountNative);
        assertEq(lot.indexedFraction, 0);
        assertEq(lot.unallocatedNative, 0);
        assertEq(lot.unallocatedFraction, 0);
    }

    function _results(ILenderYieldAllocationLedger.AllocationLot memory lot)
        internal
        pure
        returns (ResultFields memory result)
    {
        result = ResultFields({
            indexedNative: lot.indexedNative,
            indexedFraction: lot.indexedFraction,
            unallocatedNative: lot.unallocatedNative,
            unallocatedFraction: lot.unallocatedFraction
        });
    }

    function _assertAllocationLog(
        Vm.Log memory entry,
        LenderYieldAllocationLedger ledger,
        uint256 lotId,
        uint256 liabilityId,
        uint256 fundingId,
        bool junior,
        uint256 amountNative
    ) internal view {
        ILenderYieldAllocationLedger.AllocationLot memory lot = ledger.allocationLot(lotId);
        assertEq(entry.emitter, address(ledger));
        assertEq(entry.topics.length, 4);
        assertEq(entry.topics[0], ALLOCATION_LOT_RECORDED_TOPIC);
        assertEq(entry.topics[1], bytes32(lotId));
        assertEq(entry.topics[2], bytes32(liabilityId));
        assertEq(entry.topics[3], bytes32(fundingId));
        assertEq(
            entry.data,
            abi.encode(junior, amountNative, lot.totalShareSeconds, lot.unallocatedNative, lot.unallocatedFraction)
        );
    }

    function _assertFundingLog(
        Vm.Log memory entry,
        LenderYieldAllocationLedger ledger,
        uint256 fundingId,
        uint256 liabilityId,
        bytes32 consumptionId,
        bytes32 settlementKey,
        uint256 amountNative,
        uint256 juniorDelta,
        uint256 seniorDelta
    ) internal view {
        assertEq(entry.emitter, address(ledger));
        assertEq(entry.topics.length, 4);
        assertEq(entry.topics[0], FUNDING_RECORDED_TOPIC);
        assertEq(entry.topics[1], bytes32(fundingId));
        assertEq(entry.topics[2], bytes32(liabilityId));
        assertEq(entry.topics[3], consumptionId);
        assertEq(entry.data, abi.encode(ledger.vault(), settlementKey, amountNative, juniorDelta, seniorDelta));
    }

    function _assertReplayLog(
        Vm.Log memory entry,
        LenderYieldAllocationLedger ledger,
        uint256 fundingId,
        bytes32 consumptionId
    ) internal pure {
        assertEq(entry.emitter, address(ledger));
        assertEq(entry.topics.length, 3);
        assertEq(entry.topics[0], FUNDING_REPLAY_TOPIC);
        assertEq(entry.topics[1], bytes32(fundingId));
        assertEq(entry.topics[2], consumptionId);
        assertEq(entry.data.length, 0);
    }

    function _assertAggregateResultMirrors(LenderYieldAllocationLedger ledger) internal view {
        uint256 indexedNative;
        uint256 indexedFraction;
        uint256 unallocatedNative;
        uint256 unallocatedFraction;
        uint256 lots = ledger.lotCount();
        for (uint256 lotId; lotId < lots; ++lotId) {
            ILenderYieldAllocationLedger.AllocationLot memory lot = ledger.allocationLot(lotId);
            ResultFields memory result = _deriveResult(lot.amountNative, lot.totalShareSeconds, lot.indexFraction);
            (indexedNative, indexedFraction) =
                _addSplit(indexedNative, indexedFraction, result.indexedNative, result.indexedFraction);
            (unallocatedNative, unallocatedFraction) =
                _addSplit(unallocatedNative, unallocatedFraction, result.unallocatedNative, result.unallocatedFraction);
        }
        assertEq(ledger.totalIndexedNative(), indexedNative);
        assertEq(ledger.totalIndexedFraction(), indexedFraction);
        assertEq(ledger.totalUnallocatedNative(), unallocatedNative);
        assertEq(ledger.totalUnallocatedFraction(), unallocatedFraction);
    }

    function _addSplit(uint256 aWhole, uint256 aFraction, uint256 bWhole, uint256 bFraction)
        internal
        pure
        returns (uint256 whole, uint256 fraction)
    {
        whole = aWhole + bWhole;
        fraction = aFraction + bFraction;
        if (fraction >= SCALE) {
            fraction -= SCALE;
            whole += 1;
        }
    }

    function _assertPreviewAndMaterializePage(
        AllocationResultVaultHarness vault,
        LenderYieldAllocationLedger ledger,
        address user,
        uint256 maxLots
    ) internal {
        ILenderYieldAllocationLedger.UserAccount memory beforeAccount = ledger.userAccount(user);
        ExpectedPage memory expected = _simulatePage(ledger, user, maxLots);
        (uint256 previewClaimable, uint256 previewRemainder, uint256 previewCursor) = ledger.previewUser(user, maxLots);
        assertEq(previewClaimable, expected.claimable);
        assertEq(previewRemainder, expected.remainder);
        assertEq(previewCursor, expected.cursor);

        (uint256 newlyClaimable, uint256 materializedCursor) = vault.materialize(user, maxLots);
        assertEq(newlyClaimable, expected.claimable - beforeAccount.claimableNative);
        assertEq(materializedCursor, expected.cursor);
        ILenderYieldAllocationLedger.UserAccount memory afterAccount = ledger.userAccount(user);
        assertEq(afterAccount.claimableNative, expected.claimable);
        assertEq(afterAccount.remainderScaled, expected.remainder);
        assertEq(afterAccount.cursor, expected.cursor);
    }

    function _simulatePage(LenderYieldAllocationLedger ledger, address user, uint256 maxLots)
        internal
        view
        returns (ExpectedPage memory expected)
    {
        ILenderYieldAllocationLedger.UserAccount memory account = ledger.userAccount(user);
        expected = ExpectedPage({
            claimable: account.claimableNative, remainder: account.remainderScaled, cursor: account.cursor
        });
        uint256 end = expected.cursor + maxLots;
        if (end > ledger.lotCount()) end = ledger.lotCount();
        while (expected.cursor < end) {
            ILenderYieldAllocationLedger.AllocationLot memory lot = ledger.allocationLot(expected.cursor);
            uint256 userSeconds =
                history.userShareSeconds(user, lot.trancheAsset, lot.junior, lot.earningFrom, lot.earningTo);
            uint256 whole = Math.mulDiv(userSeconds, lot.indexWhole, 1);
            whole += Math.mulDiv(userSeconds, lot.indexFraction, SCALE);
            uint256 fraction = mulmod(userSeconds, lot.indexFraction, SCALE);
            uint256 combined = expected.remainder + fraction;
            if (combined >= SCALE) {
                combined -= SCALE;
                whole += 1;
            }
            expected.claimable += whole;
            expected.remainder = combined;
            expected.cursor += 1;
        }
    }

    function _assertRawReturn(LenderYieldAllocationLedger ledger, bytes memory callData, bytes memory expected)
        internal
        view
    {
        (bool ok, bytes memory actual) = address(ledger).staticcall(callData);
        assertTrue(ok);
        assertEq(actual, expected);
    }

    function _assertPairwiseDistinct(bytes32[] memory words) internal pure {
        for (uint256 i; i < words.length; ++i) {
            for (uint256 j = i + 1; j < words.length; ++j) {
                assertTrue(words[i] != words[j], "raw ABI vector contains duplicate words");
            }
        }
    }

    function _observableStateHash(LenderYieldAllocationLedger ledger, address user)
        internal
        view
        returns (bytes32 stateHash)
    {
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
                ledger.totalSeniorFunded()
            )
        );
        stateHash = keccak256(
            abi.encode(
                stateHash,
                ledger.totalIndexedNative(),
                ledger.totalIndexedFraction(),
                ledger.totalUnallocatedNative(),
                ledger.totalUnallocatedFraction(),
                ledger.totalMaterializedNative(),
                ledger.totalMaterializedFraction(),
                ledger.userAccount(user),
                _distributionHash(ledger)
            )
        );
        for (uint256 liabilityId; liabilityId < ledger.liabilityCount(); ++liabilityId) {
            stateHash = keccak256(abi.encode(stateHash, ledger.liability(liabilityId)));
        }
        for (uint256 fundingId; fundingId < ledger.fundingCount(); ++fundingId) {
            ILenderYieldAllocationLedger.FundingRecord memory funding = ledger.fundingRecord(fundingId);
            (bool exists, uint256 indexedId, bytes32 factsHash) = ledger.fundingForConsumption(funding.consumptionId);
            stateHash = keccak256(abi.encode(stateHash, funding, exists, indexedId, factsHash));
        }
        for (uint256 lotId; lotId < ledger.lotCount(); ++lotId) {
            stateHash = keccak256(abi.encode(stateHash, ledger.allocationLot(lotId)));
        }
    }

    function _distributionHash(LenderYieldAllocationLedger ledger) internal view returns (bytes32) {
        (
            uint256 funded,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocatedNative,
            uint256 unallocatedFraction,
            uint256 materializedNative,
            uint256 materializedFraction,
            bool conserved,
            bool materializedWithinIndexed
        ) = ledger.distributionConservation();
        return keccak256(
            abi.encode(
                funded,
                indexedNative,
                indexedFraction,
                unallocatedNative,
                unallocatedFraction,
                materializedNative,
                materializedFraction,
                conserved,
                materializedWithinIndexed
            )
        );
    }
}
