// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {IKeeperWorkRootLedger} from "../contracts/interfaces/IKeeperWorkRootLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {KeeperExecutionReserveLedger} from "../contracts/vaults/KeeperExecutionReserveLedger.sol";
import {KeeperWorkRootLedger} from "../contracts/vaults/KeeperWorkRootLedger.sol";

contract CompositionAsset {
    function decimals() external pure returns (uint8) {
        return 6;
    }
}

contract CompositionFactory {
    address public immutable carryLedgerImplementation;
    address public immutable keeperExecutionReserveLedgerImplementation;

    constructor() {
        carryLedgerImplementation = address(new CuratorCarryLedger());
        keeperExecutionReserveLedgerImplementation = address(new KeeperExecutionReserveLedger());
    }

    function deploy(address vault, address asset)
        external
        returns (CuratorCarryLedger carry, KeeperExecutionReserveLedger reserve)
    {
        carry = CuratorCarryLedger(Clones.cloneDeterministic(carryLedgerImplementation, bytes32("composition-carry")));
        ICuratorCarryLedger(address(carry)).initialize(vault, asset, vault);
        reserve = KeeperExecutionReserveLedger(
            Clones.cloneDeterministic(keeperExecutionReserveLedgerImplementation, bytes32("composition-reserve"))
        );
        reserve.initialize(vault, address(carry));
    }
}

/// @notice Test-only vault/coordinator. These calls assert journal composition, not
///         productive work, physical asset custody, source authentication, or a payout route.
contract KeeperCompositionVault {
    CuratorCarryLedger public carry;
    KeeperExecutionReserveLedger public reserve;
    KeeperWorkRootLedger public work;

    function initialize() external {
        require(address(reserve) == address(0), "already initialized");
        CompositionFactory factory = new CompositionFactory();
        (CuratorCarryLedger c, KeeperExecutionReserveLedger r) =
            factory.deploy(address(this), address(new CompositionAsset()));
        carry = c;
        reserve = r;
        work = new KeeperWorkRootLedger(address(this));
    }

    function curator(address who) external {
        carry.recordCurator(who);
    }

    function contribute(bytes32 id, address sponsor, uint256 tenure, uint256 amount) external returns (bool) {
        return reserve.recordContribution(id, sponsor, tenure, amount);
    }

    function createRoot(bytes32 id, uint256 ceiling, uint256[4] calldata maximums) external {
        work.createRoot(id, ceiling, maximums);
    }

    function fundBase(bytes32 credit, bytes32 root, IKeeperWorkRootLedger.Stage stage, uint256 amount) external {
        work.fundVoluntaryBase(credit, root, stage, 0, amount);
    }

    /// @dev Fixture choice: one action key maps to (root ID, action key) in the
    ///      reserve. This is deterministic test identity, not production policy.
    function reserveIds(bytes32 root, IKeeperWorkRootLedger.Stage stage)
        public
        view
        returns (bytes32 ticketId, bytes32 executionId)
    {
        ticketId = root;
        executionId = work.actionKey(root, stage, 0);
    }

    function lockFinalize(bytes32 root, uint256 finalAmount) external {
        _lockFinalize(root, finalAmount);
    }

    function _lockFinalize(bytes32 root, uint256 finalAmount) private {
        KeeperWorkRootLedger.Root memory r = work.root(root);
        require(r.stageMaximums[uint8(IKeeperWorkRootLedger.Stage.FINALIZE)] == finalAmount, "wrong final amount");
        (bytes32 ticket, bytes32 execution) = reserveIds(root, IKeeperWorkRootLedger.Stage.FINALIZE);
        reserve.lockBudget(ticket, execution, finalAmount);
        work.lockFinalize(root);
    }

    /// @dev Negative control: the two journals allow an underfunded cross-ledger
    ///      pair individually, so the coordinator must reject paid START.
    function underlockFinalizeForTest(bytes32 root, uint256 reservedAmount) external {
        (bytes32 ticket, bytes32 execution) = reserveIds(root, IKeeperWorkRootLedger.Stage.FINALIZE);
        reserve.lockBudget(ticket, execution, reservedAmount);
        work.lockFinalize(root);
    }

    function paidStart(bytes32 root, uint256 amount, uint256 quoteVersion) external returns (bool debited, bool paid) {
        return _paidStart(root, amount, quoteVersion);
    }

    function fundLockAndStart(
        bytes32 root,
        bytes32 contributionId,
        address sponsor,
        uint256 tenure,
        uint256 capital,
        uint256 finalAmount,
        uint256 startAmount
    ) external returns (bool debited, bool paid) {
        reserve.recordContribution(contributionId, sponsor, tenure, capital);
        _lockFinalize(root, finalAmount);
        return _paidStart(root, startAmount, 1);
    }

    function _paidStart(bytes32 root, uint256 amount, uint256 quoteVersion) private returns (bool debited, bool paid) {
        // The two FINALIZE facts must already be established before a START debit.
        KeeperWorkRootLedger.Root memory r = work.root(root);
        uint256 required = r.stageMaximums[uint8(IKeeperWorkRootLedger.Stage.FINALIZE)];
        require(required != 0 && r.lockedBase == required, "finalize work fact absent");
        (bytes32 finalTicket, bytes32 finalExecution) = reserveIds(root, IKeeperWorkRootLedger.Stage.FINALIZE);
        require(reserve.lockedBudget(finalTicket, finalExecution) == required, "finalize reserve absent");
        (bytes32 ticket, bytes32 execution) = reserveIds(root, IKeeperWorkRootLedger.Stage.START);
        reserve.lockBudget(ticket, execution, amount);
        debited = reserve.debitExecution(ticket, execution, amount);
        paid = work.recordPayment(root, IKeeperWorkRootLedger.Stage.START, 0, amount, 0, quoteVersion);
    }

    function paidFinalize(bytes32 root, uint256 amount, uint256 quoteVersion)
        external
        returns (bool debited, bool paid)
    {
        (bytes32 ticket, bytes32 execution) = reserveIds(root, IKeeperWorkRootLedger.Stage.FINALIZE);
        debited = reserve.debitExecution(ticket, execution, amount);
        paid = work.recordPayment(root, IKeeperWorkRootLedger.Stage.FINALIZE, 0, amount, 0, quoteVersion);
    }

    /// @dev Deliberately omits FINALIZE lock to test rollback after reserve debit.
    function attemptStartWithoutFinalize(bytes32 root, uint256 amount) external {
        work.fundVoluntaryBase(bytes32("failed-start-credit"), root, IKeeperWorkRootLedger.Stage.START, 0, amount);
        (bytes32 ticket, bytes32 execution) = reserveIds(root, IKeeperWorkRootLedger.Stage.START);
        reserve.lockBudget(ticket, execution, amount);
        reserve.debitExecution(ticket, execution, amount);
        work.recordPayment(root, IKeeperWorkRootLedger.Stage.START, 0, amount, 0, 1);
    }

    function zeroTerminal(bytes32 root) external returns (bool) {
        return work.recordPayment(root, IKeeperWorkRootLedger.Stage.FINALIZE, 0, 0, 0, 1);
    }

    /// @dev Test-only preexisting fact to force a late conflict in the normal
    ///      paidStart coordinator sequence after its reserve debit.
    function preRecordZeroStartForTest(bytes32 root) external {
        work.recordPayment(root, IKeeperWorkRootLedger.Stage.START, 0, 0, 0, 9);
    }

    /// @dev Caller supplies a source claim in this fixture. It authenticates no
    ///      real yield or transfer; one credit ID is applied to both journals.
    function sourceCredit(bytes32 lot, bytes32 credit, bytes32 root, uint256 amount, uint256 tenure)
        external
        returns (bool charged, bool contributed)
    {
        charged = work.fundSourceCredit(
            credit,
            lot,
            root,
            IKeeperWorkRootLedger.Stage.REKICK,
            1,
            amount,
            IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE
        );
        contributed = reserve.recordContribution(credit, address(this), tenure, amount);
        require(charged == contributed, "journal replay mismatch");
    }

    /// @dev Caller supplies a source claim; the fixture proves atomic journal composition only.
    function rootlessReserveContribution(bytes32 lot, bytes32 contribution, uint256 amount, uint256 tenure)
        external
        returns (bool charged, bool contributed)
    {
        charged = work.recordRootlessReserveContribution(contribution, lot, amount);
        contributed = reserve.recordContribution(contribution, address(this), tenure, amount);
        require(charged == contributed, "journal replay mismatch");
    }

    function keeperFirstCredit(bytes32 lot, bytes32 credit, bytes32 root, uint256 amount) external returns (bool) {
        return work.fundSourceCredit(
            credit,
            lot,
            root,
            IKeeperWorkRootLedger.Stage.REKICK,
            1,
            amount,
            IKeeperWorkRootLedger.SourceRoute.KEEPER_FIRST_ESCROW
        );
    }

    function directYieldCredit(bytes32 lot, bytes32 credit, bytes32 root, uint256 amount) external returns (bool) {
        return work.fundSourceCredit(
            credit,
            lot,
            root,
            IKeeperWorkRootLedger.Stage.REKICK,
            1,
            amount,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
    }

    function sourceLot(bytes32 lot, uint256 gross) external {
        work.recordSourceLot(lot, address(0x1234), bytes32("recognition"), gross, 100);
    }
}

contract KeeperWorkRootReserveCompositionTest is Test {
    KeeperCompositionVault internal vault;
    bytes32 internal constant ROOT = bytes32("root");
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    function setUp() public {
        vault = new KeeperCompositionVault();
        vault.initialize();
        vault.curator(ALICE);
        vault.createRoot(ROOT, 50, [uint256(30), 20, 0, 0]);
    }

    function _fundBothTenures() private {
        vault.contribute(bytes32("alice-capital"), ALICE, 0, 30);
        vault.curator(BOB);
        vault.contribute(bytes32("bob-capital"), BOB, 1, 20);
    }

    function _assertConserved(uint256 funded, uint256 available, uint256 spent) private view {
        (uint256 f, uint256 a, uint256 s, uint256 withdrawn, bool conserved) = vault.reserve().conservation();
        assertTrue(conserved);
        assertEq(f, funded);
        assertEq(a, available);
        assertEq(s, spent);
        assertEq(withdrawn, 0);
    }

    function test_FinalizeFactsPrecedeStartAndLockedBudgetSurvivesStartDebit() public {
        vault.fundBase(bytes32("start-base"), ROOT, IKeeperWorkRootLedger.Stage.START, 30);
        vault.fundBase(bytes32("final-base"), ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 20);
        (bytes32 finalTicket, bytes32 finalExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE);
        (bool debited, bool paid) = vault.fundLockAndStart(ROOT, bytes32("capital"), ALICE, 0, 50, 20, 30);
        assertTrue(debited && paid);
        assertEq(vault.work().root(ROOT).lockedBase, 20);
        assertEq(vault.reserve().lockedBudget(finalTicket, finalExecution), 20);
        assertEq(vault.reserve().totalLockedNative(), 20);
        assertEq(vault.reserve().availableNative(), 20);
        assertTrue(vault.work().action(ROOT, IKeeperWorkRootLedger.Stage.START, 0).paid);
        _assertConserved(50, 20, 30);
    }

    function test_FailedPaidStartRollsBackBothJournalsAtomically() public {
        vault.contribute(bytes32("capital"), ALICE, 0, 30);
        (bytes32 ticket, bytes32 execution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.START);
        vm.expectRevert(KeeperWorkRootLedger.FinalizeNotLocked.selector);
        vault.attemptStartWithoutFinalize(ROOT, 30);

        assertEq(vault.reserve().lockedBudget(ticket, execution), 0);
        assertEq(vault.reserve().totalLockedNative(), 0);
        (uint256 amount, bool processed) = vault.reserve().executionFacts(ticket, execution);
        assertEq(amount, 0);
        assertFalse(processed);
        assertEq(vault.work().creditFacts(bytes32("failed-start-credit")), bytes32(0));
        assertEq(vault.work().action(ROOT, IKeeperWorkRootLedger.Stage.START, 0).baseBudget, 0);
        assertFalse(vault.work().action(ROOT, IKeeperWorkRootLedger.Stage.START, 0).paid);
        _assertConserved(30, 30, 0);
    }

    function test_UnderfundedFinalizeReserveCannotAuthorizeStart() public {
        vault.contribute(bytes32("capital"), ALICE, 0, 50);
        vault.fundBase(bytes32("start-base"), ROOT, IKeeperWorkRootLedger.Stage.START, 30);
        vault.fundBase(bytes32("final-base"), ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 20);
        vault.underlockFinalizeForTest(ROOT, 19);
        (bytes32 finalTicket, bytes32 finalExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE);
        assertEq(vault.reserve().lockedBudget(finalTicket, finalExecution), 19);
        assertEq(vault.work().root(ROOT).lockedBase, 20);

        vm.expectRevert(abi.encodeWithSignature("Error(string)", "finalize reserve absent"));
        vault.paidStart(ROOT, 30, 1);
        (bytes32 startTicket, bytes32 startExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.START);
        (, bool processed) = vault.reserve().executionFacts(startTicket, startExecution);
        assertFalse(processed);
        assertEq(vault.reserve().totalLockedNative(), 19);
        _assertConserved(50, 50, 0);
    }

    function test_OvercommittedFinalizeReserveCannotAuthorizeStart() public {
        vault.contribute(bytes32("capital"), ALICE, 0, 51);
        vault.fundBase(bytes32("start-base"), ROOT, IKeeperWorkRootLedger.Stage.START, 30);
        vault.fundBase(bytes32("final-base"), ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 20);
        vault.underlockFinalizeForTest(ROOT, 21);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "finalize reserve absent"));
        vault.paidStart(ROOT, 30, 1);
        (bytes32 startTicket, bytes32 startExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.START);
        (, bool processed) = vault.reserve().executionFacts(startTicket, startExecution);
        assertFalse(processed);
        assertEq(vault.reserve().totalLockedNative(), 21);
        _assertConserved(51, 51, 0);
    }

    function test_NormalPaidStartRollsBackReserveDebitOnLateWorkFactConflict() public {
        vault.contribute(bytes32("capital"), ALICE, 0, 50);
        vault.fundBase(bytes32("start-base"), ROOT, IKeeperWorkRootLedger.Stage.START, 30);
        vault.fundBase(bytes32("final-base"), ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 20);
        vault.lockFinalize(ROOT, 20);
        vault.preRecordZeroStartForTest(ROOT);
        (bytes32 startTicket, bytes32 startExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.START);
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        vault.paidStart(ROOT, 30, 1);
        (uint256 amount, bool processed) = vault.reserve().executionFacts(startTicket, startExecution);
        assertEq(amount, 0);
        assertFalse(processed);
        assertEq(vault.reserve().lockedBudget(startTicket, startExecution), 0);
        assertEq(vault.reserve().totalLockedNative(), 20);
        assertEq(vault.work().action(ROOT, IKeeperWorkRootLedger.Stage.START, 0).baseSpent, 0);
        _assertConserved(50, 50, 0);
    }

    function test_StartAndFinalizePayOnceAndHistoricalTenureLossSurvivesDepletion() public {
        _fundBothTenures();
        vault.fundBase(bytes32("start-base"), ROOT, IKeeperWorkRootLedger.Stage.START, 30);
        vault.fundBase(bytes32("final-base"), ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 20);
        vault.lockFinalize(ROOT, 20);
        (bytes32 startTicket, bytes32 startExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.START);
        (bytes32 finalTicket, bytes32 finalExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE);

        (bool startDebit, bool startPay) = vault.paidStart(ROOT, 30, 1);
        assertTrue(startDebit && startPay);
        (uint256 startAmount, bool startProcessed) = vault.reserve().executionFacts(startTicket, startExecution);
        assertTrue(startProcessed);
        assertEq(startAmount, vault.work().action(ROOT, IKeeperWorkRootLedger.Stage.START, 0).baseSpent);
        (startDebit, startPay) = vault.paidStart(ROOT, 30, 1);
        assertFalse(startDebit || startPay);
        assertEq(vault.reserve().executionOwnerLoss(startTicket, startExecution, 0), 18);
        assertEq(vault.reserve().executionOwnerLoss(startTicket, startExecution, 1), 12);

        (bool finalDebit, bool finalPay) = vault.paidFinalize(ROOT, 20, 2);
        assertTrue(finalDebit && finalPay);
        (uint256 finalAmount, bool finalProcessed) = vault.reserve().executionFacts(finalTicket, finalExecution);
        assertTrue(finalProcessed);
        assertEq(finalAmount, vault.work().action(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0).baseSpent);
        (finalDebit, finalPay) = vault.paidFinalize(ROOT, 20, 2);
        assertFalse(finalDebit || finalPay);
        assertEq(vault.reserve().executionOwnerLoss(finalTicket, finalExecution, 0), 12);
        assertEq(vault.reserve().executionOwnerLoss(finalTicket, finalExecution, 1), 8);
        assertEq(vault.reserve().shareEpoch(), 1);
        assertEq(vault.reserve().tenureShares(0), 0);
        assertEq(vault.work().root(ROOT).lockedBase, 0);
        assertEq(vault.reserve().totalLockedNative(), 0);
        _assertConserved(50, 0, 50);
        vault.contribute(bytes32("successor-refill"), BOB, 1, 10);
        assertEq(vault.reserve().tenureShares(0), 0);
        assertEq(vault.reserve().executionOwnerLoss(startTicket, startExecution, 0), 18);
        assertEq(vault.reserve().executionOwnerLoss(finalTicket, finalExecution, 1), 8);
        _assertConserved(60, 10, 50);
    }

    function test_ChangedTenureRatioChangesBothStageLossShares() public {
        _fundBothTenures();
        vault.contribute(bytes32("bob-extra"), BOB, 1, 10);
        vault.fundBase(bytes32("start-base"), ROOT, IKeeperWorkRootLedger.Stage.START, 30);
        vault.fundBase(bytes32("final-base"), ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 20);
        vault.lockFinalize(ROOT, 20);
        (bytes32 startTicket, bytes32 startExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.START);
        (bytes32 finalTicket, bytes32 finalExecution) = vault.reserveIds(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE);
        vault.paidStart(ROOT, 30, 1);
        vault.paidFinalize(ROOT, 20, 2);
        assertEq(vault.reserve().executionOwnerLoss(startTicket, startExecution, 0), 15);
        assertEq(vault.reserve().executionOwnerLoss(startTicket, startExecution, 1), 15);
        assertEq(vault.reserve().executionOwnerLoss(finalTicket, finalExecution, 0), 10);
        assertEq(vault.reserve().executionOwnerLoss(finalTicket, finalExecution, 1), 10);
        _assertConserved(60, 10, 50);
    }

    function test_ZeroRewardTerminalTransitionNeedsNoReserveCapital() public {
        assertTrue(vault.zeroTerminal(ROOT));
        assertFalse(vault.zeroTerminal(ROOT));
        assertTrue(vault.work().action(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0).paid);
        _assertConserved(0, 0, 0);
    }

    function test_TestOnlySourceCreditChargesOneAllowanceAndOneContribution() public {
        bytes32 lot = bytes32("yield-lot");
        bytes32 root = bytes32("source-root");
        bytes32 credit = bytes32("source-credit");
        vault.createRoot(root, 20, [uint256(0), 0, 0, 20]);
        vault.sourceLot(lot, 400); // The ledger's existing 500-bps allowance is 20.
        (bool charged, bool contributed) = vault.sourceCredit(lot, credit, root, 20, 0);
        assertTrue(charged && contributed);
        (charged, contributed) = vault.sourceCredit(lot, credit, root, 20, 0);
        assertFalse(charged || contributed);
        bytes32 secondRoot = bytes32("second-source-root");
        vault.createRoot(secondRoot, 1, [uint256(0), 0, 0, 1]);
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        vault.sourceCredit(lot, bytes32("second-source-credit"), secondRoot, 1, 0);
        assertEq(vault.work().creditFacts(bytes32("second-source-credit")), bytes32(0));
        assertEq(vault.reserve().contributionFacts(bytes32("second-source-credit")), bytes32(0));
        assertEq(vault.work().root(secondRoot).feeCommitted, 0);
        assertEq(vault.work().sourceLot(lot).charged, 20);
        assertEq(vault.work().root(root).feeCommitted, 20);
        assertEq(vault.reserve().contributedInTenure(0), 20);
        _assertConserved(20, 20, 0);
    }

    function test_SourceCreditRollsBackFirstJournalWhenReserveRejectsTenure() public {
        bytes32 lot = bytes32("rollback-yield-lot");
        bytes32 root = bytes32("rollback-source-root");
        bytes32 credit = bytes32("rollback-source-credit");
        vault.createRoot(root, 20, [uint256(0), 0, 0, 20]);
        vault.sourceLot(lot, 400);
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.InvalidTenure.selector, 1));
        vault.sourceCredit(lot, credit, root, 10, 1);
        assertEq(vault.work().sourceLot(lot).charged, 0);
        assertEq(vault.work().root(root).feeCommitted, 0);
        assertEq(vault.work().creditFacts(credit), bytes32(0));
        assertEq(vault.reserve().contributionFacts(credit), bytes32(0));
        _assertConserved(0, 0, 0);
    }

    function test_KeeperFirstSourceDoesNotMintReserveSharesButReserveRouteDoes() public {
        bytes32 lot = bytes32("route-lot");
        bytes32 root = bytes32("route-root");
        vault.createRoot(root, 20, [uint256(0), 0, 0, 20]);
        vault.sourceLot(lot, 400);
        assertTrue(vault.keeperFirstCredit(lot, bytes32("keeper-first"), root, 7));
        assertEq(vault.reserve().totalShares(), 0);
        assertEq(vault.reserve().totalContributedNative(), 0);
        (bool charged, bool contributed) = vault.sourceCredit(lot, bytes32("curator-reserve"), root, 8, 0);
        assertTrue(charged && contributed);
        assertEq(vault.reserve().totalShares(), 8);
        assertEq(vault.reserve().contributedInTenure(0), 8);
        assertTrue(vault.directYieldCredit(lot, bytes32("direct-reward"), root, 5));
        assertEq(vault.reserve().totalShares(), 8);
        assertEq(vault.work().sourceLot(lot).charged, 20);
        assertEq(vault.work().root(root).feeCommitted, 20);
        assertEq(vault.work().sourceRouteTotal(lot, IKeeperWorkRootLedger.SourceRoute.KEEPER_FIRST_ESCROW), 7);
        assertEq(vault.work().sourceRouteTotal(lot, IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE), 8);
        assertEq(vault.work().sourceRouteTotal(lot, IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD), 5);
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        vault.keeperFirstCredit(lot, bytes32("extra"), root, 1);
        _assertConserved(8, 8, 0);
    }

    function test_RootlessPrefundingMintsOnceBeforeRootAndLaterLockUsesReserveAvailability() public {
        bytes32 lot = bytes32("prework-lot");
        bytes32 contribution = bytes32("prework-contribution");
        bytes32 futureRoot = bytes32("prework-root");
        vault.sourceLot(lot, 1000);
        (bool charged, bool contributed) = vault.rootlessReserveContribution(lot, contribution, 50, 0);
        assertTrue(charged && contributed);
        (charged, contributed) = vault.rootlessReserveContribution(lot, contribution, 50, 0);
        assertFalse(charged || contributed);
        assertEq(vault.work().sourceLot(lot).charged, 50);
        assertEq(vault.work().root(futureRoot).feeCommitted, 0);
        assertEq(vault.reserve().tenureShares(0), 50);
        assertEq(vault.reserve().contributedInTenure(0), 50);
        assertEq(vault.reserve().availableNative(), 50);
        assertEq(vault.work().sourceRouteTotal(lot, IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE), 50);

        // The stage facts below test available reserve capital, not source-to-job provenance transfer.
        vault.createRoot(futureRoot, 50, [uint256(30), 20, 0, 0]);
        vault.fundBase(bytes32("prework-start"), futureRoot, IKeeperWorkRootLedger.Stage.START, 30);
        vault.fundBase(bytes32("prework-final"), futureRoot, IKeeperWorkRootLedger.Stage.FINALIZE, 20);
        vault.lockFinalize(futureRoot, 20);
        (bool debited, bool paid) = vault.paidStart(futureRoot, 30, 1);
        assertTrue(debited && paid);
        assertEq(vault.work().root(futureRoot).feeCommitted, 0);
        assertEq(vault.reserve().availableNative(), 20);
        bytes32 laterRoot = bytes32("later-root");
        vault.createRoot(laterRoot, 1, [uint256(0), 1, 0, 0]);
        vault.fundBase(bytes32("later-final"), laterRoot, IKeeperWorkRootLedger.Stage.FINALIZE, 1);
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.InsufficientReserve.selector, 1, 0));
        vault.lockFinalize(laterRoot, 1);
        assertEq(vault.work().root(laterRoot).lockedBase, 0);
        _assertConserved(50, 20, 30);
    }

    function test_RootlessContributionRejectsInvalidTenureAndRollsBackLotCharge() public {
        bytes32 lot = bytes32("bad-tenure-lot");
        bytes32 contribution = bytes32("bad-tenure-contribution");
        vault.sourceLot(lot, 400);
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.InvalidTenure.selector, 1));
        vault.rootlessReserveContribution(lot, contribution, 10, 1);
        assertEq(vault.work().sourceLot(lot).charged, 0);
        assertEq(vault.work().creditFacts(contribution), bytes32(0));
        assertEq(vault.reserve().contributionFacts(contribution), bytes32(0));
        assertEq(vault.reserve().totalShares(), 0);
        _assertConserved(0, 0, 0);
    }

    function test_RootlessAndRootBoundRoutesCannotReuseContributionOrLotAllowance() public {
        bytes32 lot = bytes32("shared-lot");
        bytes32 root = bytes32("shared-root");
        bytes32 contribution = bytes32("shared-contribution");
        vault.sourceLot(lot, 400);
        vault.createRoot(root, 20, [uint256(0), 0, 0, 20]);
        vault.rootlessReserveContribution(lot, contribution, 12, 0);
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        vault.sourceCredit(lot, contribution, root, 12, 0);
        assertEq(vault.reserve().totalShares(), 12);
        vault.sourceCredit(lot, bytes32("bound-eight"), root, 8, 0);
        assertEq(vault.work().sourceRouteTotal(lot, IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE), 20);
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        vault.rootlessReserveContribution(lot, bytes32("rootless-over"), 1, 0);
        assertEq(vault.work().sourceLot(lot).charged, 20);
        assertEq(vault.work().root(root).feeCommitted, 8);
        assertEq(vault.reserve().totalShares(), 20);
        _assertConserved(20, 20, 0);
    }
}
