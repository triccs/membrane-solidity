// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {ICuratorYieldLiabilityLedger} from "../contracts/interfaces/ICuratorYieldLiabilityLedger.sol";
import {ILenderYieldAllocationLedger} from "../contracts/interfaces/ILenderYieldAllocationLedger.sol";
import {IPairedRevenueCreditLedger} from "../contracts/interfaces/IPairedRevenueCreditLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {CuratorYieldLiabilityLedger} from "../contracts/vaults/CuratorYieldLiabilityLedger.sol";
import {LenderYieldAllocationLedger} from "../contracts/vaults/LenderYieldAllocationLedger.sol";
import {PairedRevenueCreditLedger} from "../contracts/vaults/PairedRevenueCreditLedger.sol";
import {PendingUserYieldLedger} from "../contracts/vaults/PendingUserYieldLedger.sol";

contract CarryStage5NativeAsset is ERC20 {
    uint8 private immutable _nativeDecimals;

    constructor(uint8 nativeDecimals_) ERC20("Stage 5 test asset", "S5") {
        _nativeDecimals = nativeDecimals_;
    }

    function decimals() public view override returns (uint8) {
        return _nativeDecimals;
    }
}

/// @dev Test-only composition coordinator. It deliberately fixes a synthetic
///      tranche key and a one-journal-to-one-allocation identity only for these
///      properties. Neither choice selects the production tranche mapping or
///      the production funding aggregation/cardinality rule.
contract CarryStage5CompositionCoordinator {
    bytes32 public constant TEST_ONLY_TRANCHE_ASSET = bytes32("STAGE5_TEST_ONLY_TRANCHE");
    bytes32 private constant TEST_ONLY_LIABILITY_DOMAIN = keccak256("STAGE5_TEST_ONLY_LIABILITY");

    address public immutable carryLedgerImplementation;
    address public immutable pendingUserYieldLedgerImplementation;
    address public immutable yieldLiabilityLedgerImplementation;
    address public immutable pairedRevenueCreditLedgerImplementation;
    address public immutable lenderYieldAllocationLedgerImplementation;

    CarryStage5NativeAsset public asset;
    CuratorCarryLedger public carryLedger;
    PendingUserYieldLedger public pendingLedger;
    CuratorYieldLiabilityLedger public liabilityLedger;
    PairedRevenueCreditLedger public creditLedger;
    LenderYieldAllocationLedger public allocationLedger;
    SacrificeLedger public lenderHistory;
    bool public initialized;

    mapping(address user => uint256 shares) private _shares;
    uint256 private _totalShares;

    struct LiabilityPair {
        bool exists;
        uint256 allocationLiabilityId;
        bytes32 allocationLiabilityKey;
    }

    mapping(uint256 journalLiabilityId => LiabilityPair pair) private _liabilityPairs;
    mapping(uint256 allocationLiabilityId => uint256 journalLiabilityIdPlusOne) private _journalForAllocation;

    error AlreadyInitialized();
    error UnknownLiabilityPair(uint256 journalLiabilityId);
    error LiabilityPairConflict(uint256 journalLiabilityId, uint256 allocationLiabilityId);
    error FundingExceedsLiveDue(uint256 requestedNative, uint256 liveDueNative);
    error FreshFundingExpected();
    error ReplayMutatedState();
    error FundingSplitMismatch(uint256 amountNative, uint256 juniorDelta, uint256 seniorDelta);

    constructor(
        address carryImplementation_,
        address pendingImplementation_,
        address liabilityImplementation_,
        address creditImplementation_,
        address allocationImplementation_
    ) {
        carryLedgerImplementation = carryImplementation_;
        pendingUserYieldLedgerImplementation = pendingImplementation_;
        yieldLiabilityLedgerImplementation = liabilityImplementation_;
        pairedRevenueCreditLedgerImplementation = creditImplementation_;
        lenderYieldAllocationLedgerImplementation = allocationImplementation_;
    }

    function initializeSystem(CarryStage5NativeAsset asset_) external {
        if (initialized) revert AlreadyInitialized();
        initialized = true;
        asset = asset_;

        lenderHistory = new SacrificeLedger();
        lenderHistory.initialize(address(this), address(1));

        carryLedger = CuratorCarryLedger(Clones.clone(carryLedgerImplementation));
        carryLedger.initialize(address(this), address(asset_), address(this));

        pendingLedger = PendingUserYieldLedger(Clones.clone(pendingUserYieldLedgerImplementation));
        pendingLedger.initialize(address(this), address(carryLedger));

        liabilityLedger = CuratorYieldLiabilityLedger(Clones.clone(yieldLiabilityLedgerImplementation));
        liabilityLedger.initialize(address(this), address(carryLedger), address(this), address(asset_));

        creditLedger = PairedRevenueCreditLedger(Clones.clone(pairedRevenueCreditLedgerImplementation));
        creditLedger.initialize(address(this));

        allocationLedger = LenderYieldAllocationLedger(Clones.clone(lenderYieldAllocationLedgerImplementation));
        allocationLedger.initialize(address(this), address(lenderHistory));
    }

    function setShares(address user, uint256 sharesAfter) external {
        uint256 sharesBefore = _shares[user];
        uint256 totalAfter = sharesAfter >= sharesBefore
            ? _totalShares + (sharesAfter - sharesBefore)
            : _totalShares - (sharesBefore - sharesAfter);

        carryLedger.recordShareChange(user, sharesBefore, sharesAfter, _totalShares, totalAfter);
        lenderHistory.onVtSet(user, TEST_ONLY_TRANCHE_ASSET, true, sharesAfter);
        lenderHistory.onVtSet(user, TEST_ONLY_TRANCHE_ASSET, false, sharesAfter);
        _shares[user] = sharesAfter;
        _totalShares = totalAfter;
    }

    /// @dev Test-only independent lender histories. Pending-user ownership
    ///      continues to use `setShares`; these values exercise the allocator's
    ///      distinct junior and senior history lookups.
    function setTrancheShares(address user, uint256 juniorSharesAfter, uint256 seniorSharesAfter) external {
        lenderHistory.onVtSet(user, TEST_ONLY_TRANCHE_ASSET, true, juniorSharesAfter);
        lenderHistory.onVtSet(user, TEST_ONLY_TRANCHE_ASSET, false, seniorSharesAfter);
    }

    function recordLiability(bytes32 sourceKey, uint64 earningFrom, uint64 earningTo, uint256 amountNative)
        external
        returns (uint256 journalLiabilityId, uint256 allocationLiabilityId)
    {
        ICuratorYieldLiabilityLedger.RecognitionInput[] memory inputs =
            new ICuratorYieldLiabilityLedger.RecognitionInput[](1);
        inputs[0] = ICuratorYieldLiabilityLedger.RecognitionInput(sourceKey, amountNative);
        (journalLiabilityId,,) = liabilityLedger.recordRecognitions(liabilityLedger.liabilityCount() + 1, inputs, 1);

        bytes32 allocationKey = allocationKeyFor(journalLiabilityId, sourceKey);
        bool created;
        (allocationLiabilityId, created) = allocationLedger.recordLiability(
            allocationKey, TEST_ONLY_TRANCHE_ASSET, earningFrom, earningTo, amountNative
        );
        if (!created || _liabilityPairs[journalLiabilityId].exists || _journalForAllocation[allocationLiabilityId] != 0)
        {
            revert LiabilityPairConflict(journalLiabilityId, allocationLiabilityId);
        }

        _liabilityPairs[journalLiabilityId] = LiabilityPair(true, allocationLiabilityId, allocationKey);
        _journalForAllocation[allocationLiabilityId] = journalLiabilityId + 1;
    }

    function recordCredit(bytes32 settlementKey, uint256 amountNative) external returns (bool applied) {
        return creditLedger.recordCredit(address(this), settlementKey, amountNative);
    }

    function settle(uint256 journalLiabilityId, bytes32 settlementKey, bytes32 consumptionId, uint256 amountNative)
        external
        returns (uint256 fundingId, bool applied)
    {
        LiabilityPair memory pair = _liabilityPairs[journalLiabilityId];
        if (!pair.exists) revert UnknownLiabilityPair(journalLiabilityId);

        ILenderYieldAllocationLedger.FundingPreview memory preview =
            allocationLedger.preflightFunding(pair.allocationLiabilityId, settlementKey, consumptionId, amountNative);
        if (preview.replay) {
            bool creditApplied = creditLedger.consumeCredit(address(this), settlementKey, consumptionId, amountNative);
            (fundingId, applied) =
                allocationLedger.recordFunding(pair.allocationLiabilityId, settlementKey, consumptionId, amountNative);
            if (creditApplied || applied || !liabilityLedger.fundingSourceUsed(consumptionId)) {
                revert ReplayMutatedState();
            }
            return (fundingId, false);
        }

        uint256 liveDueBefore = liabilityLedger.lenderYieldDue();
        if (amountNative > liveDueBefore) revert FundingExceedsLiveDue(amountNative, liveDueBefore);
        if (!creditLedger.consumeCredit(address(this), settlementKey, consumptionId, amountNative)) {
            revert FreshFundingExpected();
        }

        ICuratorYieldLiabilityLedger.FundingInput[] memory fundingInputs =
            new ICuratorYieldLiabilityLedger.FundingInput[](1);
        fundingInputs[0] = ICuratorYieldLiabilityLedger.FundingInput(consumptionId, amountNative);
        liabilityLedger.recordFunding(liabilityLedger.fundingCount() + 1, fundingInputs, 1);

        (fundingId, applied) =
            allocationLedger.recordFunding(pair.allocationLiabilityId, settlementKey, consumptionId, amountNative);
        if (!applied) revert FreshFundingExpected();

        ILenderYieldAllocationLedger.FundingRecord memory funding = allocationLedger.fundingRecord(fundingId);
        if (funding.juniorDelta + funding.seniorDelta != amountNative) {
            revert FundingSplitMismatch(amountNative, funding.juniorDelta, funding.seniorDelta);
        }
        assert(liabilityLedger.lenderYieldDue() == liveDueBefore - amountNative);
    }

    function fundPending(bytes32 sourceKey, uint256 amountNative, uint64 earningFrom, uint64 earningTo)
        external
        returns (uint256 lotId, bool created)
    {
        return pendingLedger.fundLot(sourceKey, amountNative, earningFrom, earningTo);
    }

    function consumePending(uint256 lotId, uint256 amountNative, bytes32 consumptionKey)
        external
        returns (bool applied)
    {
        return pendingLedger.consumePendingLot(lotId, amountNative, consumptionKey);
    }

    /// @dev Fault injection for the live-due guard only. It deliberately does
    ///      not update the allocator, choose cancellation ordering, or model a
    ///      production cancellation path.
    function reduceLiveDueForGuardTest(bytes32 sourceKey, uint256 amountNative) external {
        ICuratorYieldLiabilityLedger.CancellationInput[] memory inputs =
            new ICuratorYieldLiabilityLedger.CancellationInput[](1);
        inputs[0] = ICuratorYieldLiabilityLedger.CancellationInput(sourceKey, amountNative);
        liabilityLedger.recordCancellations(liabilityLedger.cancellationCount() + 1, inputs, 1);
    }

    function checkpointPending(uint256 maxLots) external returns (uint256 nextCursor, uint256 maturedNative) {
        return pendingLedger.checkpointMaturity(maxLots);
    }

    function claimPending(address user, uint256 maxLots) external returns (uint256 amountNative, uint256 nextCursor) {
        return pendingLedger.claimMatured(user, maxLots);
    }

    function materializeLender(address user, uint256 maxLots)
        external
        returns (uint256 newlyClaimableNative, uint256 nextCursor)
    {
        return allocationLedger.materializeUser(user, maxLots);
    }

    function liabilityPair(uint256 journalLiabilityId)
        external
        view
        returns (bool exists, uint256 allocationLiabilityId, bytes32 allocationLiabilityKey)
    {
        LiabilityPair storage pair = _liabilityPairs[journalLiabilityId];
        return (pair.exists, pair.allocationLiabilityId, pair.allocationLiabilityKey);
    }

    function journalForAllocation(uint256 allocationLiabilityId)
        external
        view
        returns (bool exists, uint256 journalLiabilityId)
    {
        uint256 stored = _journalForAllocation[allocationLiabilityId];
        exists = stored != 0;
        if (exists) journalLiabilityId = stored - 1;
    }

    function allocationKeyFor(uint256 journalLiabilityId, bytes32 sourceKey) public view returns (bytes32) {
        return
            keccak256(abi.encode(TEST_ONLY_LIABILITY_DOMAIN, address(liabilityLedger), journalLiabilityId, sourceKey));
    }
}

contract CarryStage5CompositionInvariantTest is Test {
    uint256 internal constant ALLOCATION_SCALE = 1e36;
    uint64 internal constant START = 1 days;
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    CuratorCarryLedger internal carryImplementation;
    PendingUserYieldLedger internal pendingImplementation;
    CuratorYieldLiabilityLedger internal liabilityImplementation;
    PairedRevenueCreditLedger internal creditImplementation;
    LenderYieldAllocationLedger internal allocationImplementation;

    function setUp() public {
        carryImplementation = new CuratorCarryLedger();
        pendingImplementation = new PendingUserYieldLedger();
        liabilityImplementation = new CuratorYieldLiabilityLedger();
        creditImplementation = new PairedRevenueCreditLedger();
        allocationImplementation = new LenderYieldAllocationLedger();
    }

    function _deploy(uint8 decimals_)
        internal
        returns (CarryStage5CompositionCoordinator coordinator, CarryStage5NativeAsset asset)
    {
        asset = new CarryStage5NativeAsset(decimals_);
        coordinator = new CarryStage5CompositionCoordinator(
            address(carryImplementation),
            address(pendingImplementation),
            address(liabilityImplementation),
            address(creditImplementation),
            address(allocationImplementation)
        );
        coordinator.initializeSystem(asset);
    }

    function _seedTwoUsers(CarryStage5CompositionCoordinator coordinator, uint256 aliceShares, uint256 bobShares)
        internal
    {
        coordinator.setShares(ALICE, aliceShares);
        coordinator.setShares(BOB, bobShares);
    }

    function _recordLiability(CarryStage5CompositionCoordinator coordinator, bytes32 sourceKey, uint256 amountNative)
        internal
        returns (uint256 journalLiabilityId, uint256 allocationLiabilityId)
    {
        return coordinator.recordLiability(sourceKey, START, uint64(block.timestamp), amountNative);
    }

    function _addScaled(uint256 aWhole, uint256 aFraction, uint256 bWhole, uint256 bFraction)
        internal
        pure
        returns (uint256 whole, uint256 fraction)
    {
        whole = aWhole + bWhole;
        fraction = aFraction + bFraction;
        if (fraction >= ALLOCATION_SCALE) {
            fraction -= ALLOCATION_SCALE;
            whole += 1;
        }
    }

    function test_OneToOneLiabilityFundingAndHistoricalClaimsComposeExactly() public {
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, 3, 1);
        coordinator.setTrancheShares(ALICE, 3, 1);
        coordinator.setTrancheShares(BOB, 1, 3);
        vm.warp(START + 10);

        bytes32 sourceKey = keccak256("one-to-one-liability");
        (uint256 journalId, uint256 allocationId) = _recordLiability(coordinator, sourceKey, 13);
        (bool pairExists, uint256 pairedAllocationId, bytes32 allocationKey) = coordinator.liabilityPair(journalId);
        (bool reverseExists, uint256 pairedJournalId) = coordinator.journalForAllocation(allocationId);
        assertTrue(pairExists && reverseExists);
        assertEq(journalId, 1);
        assertEq(allocationId, 0);
        assertEq(pairedAllocationId, allocationId);
        assertEq(pairedJournalId, journalId);
        assertEq(allocationKey, coordinator.allocationKeyFor(journalId, sourceKey));
        assertEq(coordinator.liabilityLedger().liabilityCount(), 1);
        assertEq(coordinator.allocationLedger().liabilityCount(), 1);

        bytes32 settlement = keccak256("paired-credit");
        assertTrue(coordinator.recordCredit(settlement, 13));
        coordinator.settle(journalId, settlement, keccak256("funding-a"), 5);
        assertEq(coordinator.liabilityLedger().lenderYieldDue(), 8);
        coordinator.settle(journalId, settlement, keccak256("funding-b"), 8);

        CuratorYieldLiabilityLedger liability = coordinator.liabilityLedger();
        PairedRevenueCreditLedger credit = coordinator.creditLedger();
        LenderYieldAllocationLedger allocation = coordinator.allocationLedger();
        ILenderYieldAllocationLedger.Liability memory allocationFacts = allocation.liability(allocationId);
        (, uint256 creditOutstanding) = credit.creditOf(address(coordinator), settlement);
        assertEq(liability.lenderYieldDue(), 0);
        assertEq(liability.fundingCount(), 2);
        assertEq(credit.totalConsumedNative(), 13);
        assertEq(creditOutstanding, 0);
        assertEq(allocationFacts.fundedNative, 13);
        assertEq(allocationFacts.juniorFunded + allocationFacts.seniorFunded, allocationFacts.fundedNative);

        coordinator.materializeLender(ALICE, 32);
        coordinator.materializeLender(BOB, 32);
        ILenderYieldAllocationLedger.UserAccount memory alice = allocation.userAccount(ALICE);
        ILenderYieldAllocationLedger.UserAccount memory bob = allocation.userAccount(BOB);
        assertEq(alice.claimableNative, 8, "junior and senior histories were conflated for Alice");
        assertEq(alice.remainderScaled, 25 * 1e34);
        assertEq(bob.claimableNative, 4, "junior and senior histories were conflated for Bob");
        assertEq(bob.remainderScaled, 75 * 1e34);
        _assertHistoricalClaimsPlusResidueEqualFunded(allocation, ALICE, BOB, 13);
    }

    function testFuzz_MultipleLiabilitiesKeepExactForwardAndReverseIdentity(uint8 countSeed) public {
        uint256 count = bound(uint256(countSeed), 2, 6);
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, 1, 1);
        vm.warp(START + 1);

        for (uint256 i; i < count; ++i) {
            bytes32 sourceKey = keccak256(abi.encode("bijection-source", i));
            (uint256 journalId, uint256 allocationId) = _recordLiability(coordinator, sourceKey, i + 1);
            (bool forwardExists, uint256 forwardAllocation, bytes32 allocationKey) =
                coordinator.liabilityPair(journalId);
            (bool reverseExists, uint256 reverseJournal) = coordinator.journalForAllocation(allocationId);
            assertTrue(forwardExists && reverseExists);
            assertEq(journalId, i + 1);
            assertEq(allocationId, i);
            assertEq(forwardAllocation, allocationId);
            assertEq(reverseJournal, journalId);
            assertEq(allocationKey, coordinator.allocationKeyFor(journalId, sourceKey));
        }
        assertEq(coordinator.liabilityLedger().liabilityCount(), count);
        assertEq(coordinator.allocationLedger().liabilityCount(), count);
    }

    function test_NoSupplyPreflightFailsBeforeCreditOrLiabilityConsumption() public {
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        vm.warp(START + 10);
        (uint256 journalId,) = _recordLiability(coordinator, keccak256("empty-history-liability"), 5);
        bytes32 settlement = keccak256("empty-history-credit");
        bytes32 consumption = keccak256("empty-history-consumption");
        // Deliberately underfund credit as well as leaving history empty. If
        // credit consumption moved before preflight, InsufficientCredit would
        // surface instead of the exact EmptyHistory error below.
        coordinator.recordCredit(settlement, 4);

        vm.expectRevert(
            abi.encodeWithSelector(
                LenderYieldAllocationLedger.EmptyHistory.selector,
                coordinator.TEST_ONLY_TRANCHE_ASSET(),
                true,
                uint256(START),
                block.timestamp
            )
        );
        coordinator.settle(journalId, settlement, consumption, 5);

        (, uint256 outstanding) = coordinator.creditLedger().creditOf(address(coordinator), settlement);
        assertEq(outstanding, 4);
        assertEq(coordinator.creditLedger().totalConsumedNative(), 0);
        assertEq(coordinator.creditLedger().consumptionFacts(consumption), bytes32(0));
        assertEq(coordinator.liabilityLedger().lenderYieldDue(), 5);
        assertEq(coordinator.liabilityLedger().fundingCount(), 0);
        assertEq(coordinator.allocationLedger().fundingCount(), 0);
        assertEq(coordinator.allocationLedger().lotCount(), 0);
    }

    function test_LiveDueGuardFailureCanRetrySameSettlementAndConsumptionIdentity() public {
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, 1, 1);
        vm.warp(START + 1);
        (uint256 journalId, uint256 allocationId) =
            _recordLiability(coordinator, keccak256("retry-after-live-due-failure"), 5);
        bytes32 settlement = keccak256("retry-after-live-due-credit");
        bytes32 consumption = keccak256("retry-after-live-due-consumption");
        coordinator.recordCredit(settlement, 5);
        // Test-only fault injection cancels one unit from the journal without
        // changing the allocator. The global live-due guard then blocks a
        // five-unit settlement before either credit or funding source is used.
        coordinator.reduceLiveDueForGuardTest(keccak256("retry-live-due-cancellation"), 1);

        vm.expectRevert(abi.encodeWithSelector(CarryStage5CompositionCoordinator.FundingExceedsLiveDue.selector, 5, 4));
        coordinator.settle(journalId, settlement, consumption, 5);

        CuratorYieldLiabilityLedger liability = coordinator.liabilityLedger();
        PairedRevenueCreditLedger credit = coordinator.creditLedger();
        LenderYieldAllocationLedger allocation = coordinator.allocationLedger();
        (, uint256 outstandingAfterFailure) = credit.creditOf(address(coordinator), settlement);
        assertEq(outstandingAfterFailure, 5);
        assertEq(credit.totalConsumedNative(), 0);
        assertEq(credit.consumptionFacts(consumption), bytes32(0));
        assertFalse(liability.fundingSourceUsed(consumption));
        assertEq(liability.lenderYieldDue(), 4);
        assertEq(liability.cancellationCount(), 1);
        assertEq(liability.fundingCount(), 0);
        ILenderYieldAllocationLedger.Liability memory originalLiability = allocation.liability(allocationId);
        assertEq(originalLiability.totalDue, 5);
        assertEq(originalLiability.fundedNative, 0);
        assertEq(allocation.fundingCount(), 0);
        assertEq(allocation.lotCount(), 0);

        // A separate recognition restores global live due. The original
        // allocation and settlement identities remain unchanged for the retry.
        (uint256 restorationJournalId,) = _recordLiability(coordinator, keccak256("retry-live-due-restoration"), 1);
        assertEq(restorationJournalId, 2);
        assertEq(liability.lenderYieldDue(), 5);
        assertEq(liability.liabilityCount(), 2);
        (uint256 fundingId, bool applied) = coordinator.settle(journalId, settlement, consumption, 5);
        assertTrue(applied);
        (, uint256 outstandingAfterRetry) = credit.creditOf(address(coordinator), settlement);
        ILenderYieldAllocationLedger.Liability memory fundedLiability = allocation.liability(allocationId);
        assertEq(outstandingAfterRetry, 0);
        assertEq(credit.totalConsumedNative(), 5);
        assertNotEq(credit.consumptionFacts(consumption), bytes32(0));
        assertTrue(liability.fundingSourceUsed(consumption));
        assertEq(liability.lenderYieldDue(), 0);
        assertEq(liability.cancellationCount(), 1);
        assertEq(liability.fundingCount(), 1);
        assertEq(fundedLiability.fundedNative, 5);
        assertEq(allocation.fundingCount(), 1);
        assertEq(allocation.lotCount(), 2);

        (uint256 replayFundingId, bool replayApplied) = coordinator.settle(journalId, settlement, consumption, 5);
        assertFalse(replayApplied);
        assertEq(replayFundingId, fundingId);
        (, uint256 outstandingAfterReplay) = credit.creditOf(address(coordinator), settlement);
        assertEq(outstandingAfterReplay, 0);
        assertEq(credit.totalConsumedNative(), 5);
        assertEq(liability.lenderYieldDue(), 0);
        assertEq(liability.cancellationCount(), 1);
        assertEq(liability.fundingCount(), 1);
        assertEq(allocation.liability(allocationId).fundedNative, 5);
        assertEq(allocation.fundingCount(), 1);
        assertEq(allocation.lotCount(), 2);
    }

    function test_FundingAboveMappedLiveLiabilityFailsBeforeCreditConsumption() public {
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, 1, 1);
        vm.warp(START + 1);
        (uint256 journalId,) = _recordLiability(coordinator, keccak256("bounded-live-liability"), 5);
        coordinator.reduceLiveDueForGuardTest(keccak256("fault-injected-live-due-reduction"), 3);
        bytes32 settlement = keccak256("overfunding-credit");
        bytes32 consumption = keccak256("overfunding-consumption");
        coordinator.recordCredit(settlement, 3);

        vm.expectRevert(abi.encodeWithSelector(CarryStage5CompositionCoordinator.FundingExceedsLiveDue.selector, 3, 2));
        coordinator.settle(journalId, settlement, consumption, 3);

        (, uint256 outstanding) = coordinator.creditLedger().creditOf(address(coordinator), settlement);
        assertEq(outstanding, 3);
        assertEq(coordinator.creditLedger().totalConsumedNative(), 0);
        assertEq(coordinator.liabilityLedger().lenderYieldDue(), 2);
        assertEq(coordinator.liabilityLedger().fundingCount(), 0);
        assertEq(coordinator.allocationLedger().fundingCount(), 0);
    }

    function test_ExhaustedSourceCreditCannotFundASecondLiability() public {
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, 1, 1);
        vm.warp(START + 1);
        (uint256 firstJournal,) = _recordLiability(coordinator, keccak256("first-credit-target"), 5);
        (uint256 secondJournal, uint256 secondAllocation) =
            _recordLiability(coordinator, keccak256("second-credit-target"), 5);
        bytes32 settlement = keccak256("single-source-credit");
        coordinator.recordCredit(settlement, 5);
        coordinator.settle(firstJournal, settlement, keccak256("first-credit-consumption"), 5);

        vm.expectRevert(abi.encodeWithSelector(PairedRevenueCreditLedger.InsufficientCredit.selector, 5, 0));
        coordinator.settle(secondJournal, settlement, keccak256("second-credit-consumption"), 5);

        assertEq(coordinator.creditLedger().totalConsumedNative(), 5);
        assertEq(coordinator.creditLedger().totalOutstandingNative(), 0);
        assertEq(coordinator.liabilityLedger().lenderYieldDue(), 5);
        assertEq(coordinator.liabilityLedger().fundingCount(), 1);
        assertEq(coordinator.allocationLedger().liability(secondAllocation).fundedNative, 0);
        assertEq(coordinator.allocationLedger().fundingCount(), 1);
    }

    function test_RollingPendingUserYieldCohortsConserveAcrossIndependentUnlocks() public {
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, 3, 1);

        vm.warp(START + 1 days);
        (uint256 firstLot,) = coordinator.fundPending(keccak256("pending-first"), 11, START, START + 1 days);
        coordinator.setShares(ALICE, 1);
        coordinator.setShares(BOB, 3);

        vm.warp(START + 2 days);
        (uint256 secondLot,) = coordinator.fundPending(keccak256("pending-second"), 13, START + 1 days, START + 2 days);
        PendingUserYieldLedger pending = coordinator.pendingLedger();
        PendingUserYieldLedger.Lot memory first = pending.lot(firstLot);
        PendingUserYieldLedger.Lot memory second = pending.lot(secondLot);
        assertLt(first.unlockAt, second.unlockAt);

        assertTrue(coordinator.consumePending(firstLot, 3, keccak256("first-backstop-use")));
        vm.warp(first.unlockAt);
        (, uint256 firstMatured) = coordinator.checkpointPending(32);
        assertEq(firstMatured, 8);
        assertEq(pending.maturityCursor(), 1);
        assertEq(pending.pendingNative(), 13, "newer cohort remains pending");

        (uint256 aliceFirst,) = coordinator.claimPending(ALICE, 1);
        (uint256 bobFirst,) = coordinator.claimPending(BOB, 1);
        assertEq(aliceFirst, 6);
        assertEq(bobFirst, 2);

        vm.warp(second.unlockAt);
        (, uint256 secondMatured) = coordinator.checkpointPending(32);
        assertEq(secondMatured, 13);
        (uint256 aliceSecond,) = coordinator.claimPending(ALICE, 32);
        (uint256 bobSecond,) = coordinator.claimPending(BOB, 32);
        assertEq(aliceSecond, 3);
        assertEq(bobSecond, 9);
        assertEq(pending.maturedUnclaimedNative(), 1, "whole-native cohort residue stays neutral");

        (uint256 funded, uint256 stillPending, uint256 matured, uint256 consumed, uint256 claimed, bool conserved) =
            pending.conservation();
        assertTrue(conserved);
        assertEq(funded, 24);
        assertEq(stillPending, 0);
        assertEq(matured, 1);
        assertEq(consumed, 3);
        assertEq(claimed, 20);
        assertEq(funded, stillPending + matured + consumed + claimed);
    }

    function test_NegativeControl_PerFragmentRoundingWouldBreakCanonicalFundingSplit() public {
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, 1, 1);
        vm.warp(START + 1);
        (uint256 journalId, uint256 allocationId) =
            _recordLiability(coordinator, keccak256("rounding-negative-control"), 5);
        bytes32 settlement = keccak256("rounding-negative-control-credit");
        coordinator.recordCredit(settlement, 5);

        uint256 mutantJunior;
        uint256 mutantSenior;
        for (uint256 i; i < 5; ++i) {
            coordinator.settle(journalId, settlement, keccak256(abi.encode("rounding-piece", i)), 1);
            uint256 mutantJuniorDelta = (uint256(1) * 80) / 100;
            mutantJunior += mutantJuniorDelta;
            mutantSenior += 1 - mutantJuniorDelta;
        }

        ILenderYieldAllocationLedger.Liability memory facts = coordinator.allocationLedger().liability(allocationId);
        assertEq(facts.juniorFunded, 4);
        assertEq(facts.seniorFunded, 1);
        assertTrue(
            mutantJunior != facts.juniorFunded || mutantSenior != facts.seniorFunded,
            "per-fragment rounding mutant must be detected"
        );
    }

    /// @dev Proves that supported metadata does not alter small opaque raw-unit
    ///      facts. It does not claim lifetime-counter liveness near uint256
    ///      limits; the characterization tests below expose that boundary.
    function testFuzz_AllSupportedNativeDecimalsKeepSmallExactCompositionUnits(
        uint8 decimalsSeed,
        uint96 dueSeed,
        uint96 fundingSeed
    ) public {
        uint8 decimals_ = uint8(bound(uint256(decimalsSeed), 0, 77));
        uint256 due = bound(uint256(dueSeed), 1, type(uint96).max);
        uint256 funding = bound(uint256(fundingSeed), 1, due);
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator, CarryStage5NativeAsset asset) = _deploy(decimals_);
        _seedTwoUsers(coordinator, 1, 1);
        vm.warp(START + 1);

        (uint256 journalId, uint256 allocationId) = _recordLiability(coordinator, keccak256("decimal-liability"), due);
        bytes32 settlement = keccak256("decimal-credit");
        bytes32 consumption = keccak256("decimal-consumption");
        coordinator.recordCredit(settlement, funding);
        uint256 liveDueBefore = coordinator.liabilityLedger().lenderYieldDue();
        coordinator.settle(journalId, settlement, consumption, funding);

        ILenderYieldAllocationLedger.Liability memory facts = coordinator.allocationLedger().liability(allocationId);
        assertEq(asset.decimals(), decimals_);
        assertEq(coordinator.carryLedger().assetDecimals(), decimals_);
        assertEq(coordinator.liabilityLedger().liabilityAsset(), address(asset));
        assertEq(liveDueBefore, due);
        assertLe(funding, liveDueBefore);
        assertEq(coordinator.liabilityLedger().lenderYieldDue(), due - funding);
        assertEq(coordinator.creditLedger().totalConsumedNative(), funding);
        assertEq(facts.fundedNative, funding);
        assertEq(facts.juniorFunded + facts.seniorFunded, funding);
    }

    /// @dev Characterizes the remaining all-decimal liveness boundary. At d77,
    ///      one valid raw amount can approach uint256 while representing only
    ///      about one whole token. Economically cleared cycles still leave
    ///      lifetime analytics totals saturated in three dormant ledgers.
    function test_D77LifetimeTotalsBlockLaterValidCycles_Characterization() public {
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(77);
        coordinator.setShares(ALICE, 1);
        vm.warp(START + 1);

        (uint256 journalId, uint256 allocationId) =
            _recordLiability(coordinator, keccak256("d77-max-liability"), type(uint256).max);
        bytes32 firstSettlement = keccak256("d77-max-credit");
        coordinator.recordCredit(firstSettlement, type(uint256).max);
        coordinator.settle(journalId, firstSettlement, keccak256("d77-max-consumption"), type(uint256).max);
        assertEq(coordinator.liabilityLedger().lenderYieldDue(), 0, "live OP1 liability did not clear");
        assertEq(coordinator.creditLedger().totalOutstandingNative(), 0, "paired credit did not clear");
        ILenderYieldAllocationLedger.Liability memory cleared = coordinator.allocationLedger().liability(allocationId);
        assertEq(cleared.totalDue, type(uint256).max);
        assertEq(cleared.fundedNative, type(uint256).max, "allocator liability did not clear");
        assertEq(coordinator.allocationLedger().totalLiabilityNative(), type(uint256).max);
        assertEq(coordinator.allocationLedger().totalFundedNative(), type(uint256).max);

        bytes32 nextSettlement = keccak256("d77-next-credit");
        vm.expectRevert(stdError.arithmeticError);
        coordinator.recordCredit(nextSettlement, 1);
        (IPairedRevenueCreditLedger.Credit memory failedCredit, uint256 failedOutstanding) =
            coordinator.creditLedger().creditOf(address(coordinator), nextSettlement);
        assertEq(failedCredit.creditedNative, 0, "failed credit identity persisted");
        assertEq(failedCredit.consumedNative, 0);
        assertEq(failedOutstanding, 0);
        assertEq(coordinator.creditLedger().totalCreditedNative(), type(uint256).max);
        assertEq(coordinator.creditLedger().totalConsumedNative(), type(uint256).max);
        assertEq(coordinator.creditLedger().totalOutstandingNative(), 0);

        bytes32 nextLiabilitySource = keccak256("d77-next-liability");
        vm.expectRevert(stdError.arithmeticError);
        _recordLiability(coordinator, nextLiabilitySource, 1);
        assertEq(coordinator.liabilityLedger().liabilityCount(), 1, "failed journal liability persisted");
        assertEq(coordinator.liabilityLedger().lenderYieldDue(), 0, "failed journal amount persisted");
        assertFalse(
            coordinator.liabilityLedger().recognitionSourceUsed(nextLiabilitySource), "failed journal source persisted"
        );
        assertEq(coordinator.allocationLedger().liabilityCount(), 1, "failed allocation liability persisted");
        (bool failedAllocationExists,) =
            coordinator.allocationLedger().liabilityForKey(coordinator.allocationKeyFor(2, nextLiabilitySource));
        assertFalse(failedAllocationExists, "failed allocation key persisted");
        (bool failedPairExists,,) = coordinator.liabilityPair(2);
        assertFalse(failedPairExists, "failed liability pair persisted");

        (uint256 pendingLot,) =
            coordinator.fundPending(keccak256("d77-max-pending"), type(uint256).max, START, START + 1);
        PendingUserYieldLedger.Lot memory facts = coordinator.pendingLedger().lot(pendingLot);
        vm.warp(facts.unlockAt);
        coordinator.checkpointPending(1);
        (uint256 claimed,) = coordinator.claimPending(ALICE, 1);
        assertEq(claimed, type(uint256).max);
        assertEq(coordinator.pendingLedger().pendingNative(), 0);
        assertEq(coordinator.pendingLedger().maturedUnclaimedNative(), 0);

        bytes32 nextPendingSource = keccak256("d77-next-pending");
        vm.expectRevert(stdError.arithmeticError);
        coordinator.fundPending(nextPendingSource, 1, START + 1, facts.unlockAt);
        assertEq(coordinator.pendingLedger().lotCount(), 1, "failed pending lot persisted");
        (bool failedPendingExists,) = coordinator.pendingLedger().sourceLot(nextPendingSource);
        assertFalse(failedPendingExists, "failed pending source persisted");
        assertEq(coordinator.pendingLedger().totalFundedNative(), type(uint256).max);
        assertEq(coordinator.pendingLedger().pendingNative(), 0);
        assertEq(coordinator.pendingLedger().maturedUnclaimedNative(), 0);
        assertEq(coordinator.pendingLedger().totalPendingConsumedNative(), 0);
        assertEq(coordinator.pendingLedger().totalClaimedNative(), type(uint256).max);
    }

    function testFuzz_ReplayCannotDoubleConsumeCreditLiabilityOrAllocation(uint96 dueSeed, uint96 fundingSeed) public {
        uint256 due = bound(uint256(dueSeed), 1, type(uint96).max);
        uint256 funding = bound(uint256(fundingSeed), 1, due);
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, 1, 1);
        vm.warp(START + 1);
        (uint256 journalId,) = _recordLiability(coordinator, keccak256("replay-liability"), due);
        bytes32 settlement = keccak256("replay-credit");
        bytes32 consumption = keccak256("replay-consumption");
        coordinator.recordCredit(settlement, funding);
        (uint256 fundingId, bool applied) = coordinator.settle(journalId, settlement, consumption, funding);
        assertTrue(applied);

        CuratorYieldLiabilityLedger liability = coordinator.liabilityLedger();
        PairedRevenueCreditLedger credit = coordinator.creditLedger();
        LenderYieldAllocationLedger allocation = coordinator.allocationLedger();
        uint256 liveDue = liability.lenderYieldDue();
        uint256 liabilityFundingCount = liability.fundingCount();
        uint256 creditConsumed = credit.totalConsumedNative();
        uint256 creditOutstanding = credit.totalOutstandingNative();
        uint256 allocationFundingCount = allocation.fundingCount();
        uint256 allocationFunded = allocation.totalFundedNative();
        uint256 allocationLots = allocation.lotCount();

        (uint256 replayedFundingId, bool replayApplied) =
            coordinator.settle(journalId, settlement, consumption, funding);
        assertFalse(replayApplied);
        assertEq(replayedFundingId, fundingId);
        assertEq(liability.lenderYieldDue(), liveDue);
        assertEq(liability.fundingCount(), liabilityFundingCount);
        assertEq(credit.totalConsumedNative(), creditConsumed);
        assertEq(credit.totalOutstandingNative(), creditOutstanding);
        assertEq(allocation.fundingCount(), allocationFundingCount);
        assertEq(allocation.totalFundedNative(), allocationFunded);
        assertEq(allocation.lotCount(), allocationLots);
    }

    function testFuzz_RoundingPartitionsAndHistoricalClaimsPreserveComposition(
        uint96 dueSeed,
        uint96 firstSeed,
        uint64 aliceSharesSeed,
        uint64 bobSharesSeed
    ) public {
        uint256 due = bound(uint256(dueSeed), 1, type(uint96).max);
        uint256 firstFunding = bound(uint256(firstSeed), 1, due);
        uint256 aliceShares = bound(uint256(aliceSharesSeed), 1, type(uint64).max);
        uint256 bobShares = bound(uint256(bobSharesSeed), 1, type(uint64).max);
        vm.warp(START);
        (CarryStage5CompositionCoordinator coordinator,) = _deploy(6);
        _seedTwoUsers(coordinator, aliceShares, bobShares);
        vm.warp(START + 1);

        (uint256 oneShotJournal, uint256 oneShotAllocation) =
            _recordLiability(coordinator, keccak256("partition-one-shot"), due);
        (uint256 partitionedJournal, uint256 partitionedAllocation) =
            _recordLiability(coordinator, keccak256("partition-many"), due);

        bytes32 oneShotSettlement = keccak256("partition-one-shot-credit");
        coordinator.recordCredit(oneShotSettlement, due);
        coordinator.settle(oneShotJournal, oneShotSettlement, keccak256("partition-one-shot-use"), due);

        bytes32 partitionedSettlement = keccak256("partition-many-credit");
        coordinator.recordCredit(partitionedSettlement, due);
        coordinator.settle(partitionedJournal, partitionedSettlement, keccak256("partition-first-use"), firstFunding);
        if (firstFunding < due) {
            coordinator.settle(
                partitionedJournal, partitionedSettlement, keccak256("partition-second-use"), due - firstFunding
            );
        }

        LenderYieldAllocationLedger allocation = coordinator.allocationLedger();
        ILenderYieldAllocationLedger.Liability memory oneShot = allocation.liability(oneShotAllocation);
        ILenderYieldAllocationLedger.Liability memory partitioned = allocation.liability(partitionedAllocation);
        assertEq(oneShot.juniorFunded + oneShot.seniorFunded, due);
        assertEq(partitioned.juniorFunded + partitioned.seniorFunded, due);
        assertEq(partitioned.juniorFunded, oneShot.juniorFunded);
        assertEq(partitioned.seniorFunded, oneShot.seniorFunded);
        assertEq(coordinator.liabilityLedger().lenderYieldDue(), 0);
        assertEq(coordinator.creditLedger().totalConsumedNative(), due * 2);

        coordinator.materializeLender(ALICE, 32);
        coordinator.materializeLender(BOB, 32);
        _assertHistoricalClaimsPlusResidueEqualFunded(allocation, ALICE, BOB, due * 2);
    }

    function _assertHistoricalClaimsPlusResidueEqualFunded(
        LenderYieldAllocationLedger allocation,
        address firstUser,
        address secondUser,
        uint256 expectedFunded
    ) internal view {
        ILenderYieldAllocationLedger.UserAccount memory first = allocation.userAccount(firstUser);
        ILenderYieldAllocationLedger.UserAccount memory second = allocation.userAccount(secondUser);
        (uint256 claimsWhole, uint256 claimsFraction) =
            _addScaled(first.claimableNative, first.remainderScaled, second.claimableNative, second.remainderScaled);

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
        ) = allocation.distributionConservation();
        assertTrue(conserved && materializedWithinIndexed);
        assertEq(funded, expectedFunded);
        assertEq(claimsWhole, materializedNative);
        assertEq(claimsFraction, materializedFraction);
        assertEq(materializedNative, indexedNative);
        assertEq(materializedFraction, indexedFraction);

        (uint256 composedWhole, uint256 composedFraction) =
            _addScaled(claimsWhole, claimsFraction, unallocatedNative, unallocatedFraction);
        assertEq(composedWhole, funded);
        assertEq(composedFraction, 0);
    }
}
