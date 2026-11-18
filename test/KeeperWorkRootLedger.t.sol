// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IKeeperWorkRootLedger} from "../contracts/interfaces/IKeeperWorkRootLedger.sol";
import {KeeperWorkRootLedger} from "../contracts/vaults/KeeperWorkRootLedger.sol";

/// @notice Authorized tests of the dormant, no-custody K2 fact ledger.
contract KeeperWorkRootLedgerTest is Test {
    event SourceCreditRouted(
        bytes32 indexed creditId,
        bytes32 indexed lotId,
        bytes32 indexed rootId,
        bytes32 actionId,
        uint256 amount,
        IKeeperWorkRootLedger.SourceRoute route
    );
    event RootlessReserveContributionRecorded(
        bytes32 indexed contributionId,
        bytes32 indexed lotId,
        bytes32 indexed rootId,
        bytes32 actionId,
        uint256 amount,
        IKeeperWorkRootLedger.SourceRoute route
    );
    KeeperWorkRootLedger internal ledger;
    bytes32 internal constant ROOT = bytes32("protocol-demand-1");
    bytes32 internal constant LOT = bytes32("realized-yield-1");
    address internal constant VENUE = address(0x1234);

    function setUp() public {
        ledger = new KeeperWorkRootLedger(address(this));
        uint256[4] memory maximums = [uint256(30), 20, 5, 10];
        ledger.createRoot(ROOT, 50, maximums);
        ledger.recordSourceLot(LOT, VENUE, bytes32("recognition-1"), 1000, 100);
    }

    function _fundFinal() internal {
        ledger.fundSourceCredit(
            bytes32("final-credit"),
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.FINALIZE,
            0,
            20,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
        ledger.lockFinalize(ROOT);
    }

    function test_SourceLotCumulativeAllowanceAcrossStagesAndRoots() public {
        _fundFinal();
        ledger.fundSourceCredit(
            bytes32("start-credit"),
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.START,
            0,
            30,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
        assertEq(ledger.sourceLot(LOT).charged, 50);
        assertEq(ledger.root(ROOT).feeCommitted, 50);

        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        ledger.fundSourceCredit(
            bytes32("too-much"),
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.REKICK,
            1,
            1,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
        uint256[4] memory maximums = [uint256(1), 1, 1, 1];
        ledger.createRoot(bytes32("another-root"), 1, maximums);
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        ledger.fundSourceCredit(
            bytes32("another-credit"),
            LOT,
            bytes32("another-root"),
            IKeeperWorkRootLedger.Stage.REKICK,
            1,
            1,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
    }

    function test_PaidStartRequiresFullFinalizeLockAndProgressCannotSpendIt() public {
        ledger.fundVoluntaryBase(bytes32("start"), ROOT, IKeeperWorkRootLedger.Stage.START, 0, 30);
        vm.expectRevert(KeeperWorkRootLedger.FinalizeNotLocked.selector);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.START, 0, 1, 0, 0);
        ledger.fundVoluntaryBase(bytes32("partial-final"), ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0, 19);
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        ledger.lockFinalize(ROOT);
        ledger.fundVoluntaryBase(bytes32("last-final"), ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0, 1);
        ledger.lockFinalize(ROOT);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.START, 0, 30, 0, 7);
        ledger.fundVoluntaryBase(bytes32("progress"), ROOT, IKeeperWorkRootLedger.Stage.PROGRESS, 1, 5);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.PROGRESS, 1, 5, 0, 8);
        assertEq(ledger.root(ROOT).lockedBase, 20);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0, 20, 0, 9);
        assertEq(ledger.root(ROOT).lockedBase, 0);
    }

    function test_ZeroRewardFinalizeNeedsNoFundingOrLock() public {
        assertTrue(ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.START, 0, 0, 0, 1));
        assertTrue(ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0, 0, 0, 2));
        assertFalse(ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0, 0, 0, 2));
        assertEq(ledger.root(ROOT).lockedBase, 0);
    }

    function test_ZeroRewardFinalizeReleasesExistingFactLock() public {
        _fundFinal();
        ledger.fundVoluntaryBase(bytes32("paid-start"), ROOT, IKeeperWorkRootLedger.Stage.START, 0, 1);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.START, 0, 1, 0, 1);
        assertEq(ledger.root(ROOT).lockedBase, 20);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0, 0, 0, 2);
        assertEq(ledger.root(ROOT).lockedBase, 0);
    }

    function test_ActionIdentityIgnoresQuoteVersionAndRekickIndexIsDistinct() public {
        _fundFinal();
        ledger.fundVoluntaryBase(bytes32("start"), ROOT, IKeeperWorkRootLedger.Stage.START, 0, 10);
        assertTrue(ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.START, 0, 10, 0, 1));
        assertFalse(ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.START, 0, 10, 0, 1));
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.START, 0, 10, 0, 2);
        ledger.fundVoluntaryBase(bytes32("rekick-1"), ROOT, IKeeperWorkRootLedger.Stage.REKICK, 1, 10);
        ledger.fundVoluntaryBase(bytes32("rekick-2"), ROOT, IKeeperWorkRootLedger.Stage.REKICK, 2, 10);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.REKICK, 1, 10, 0, 3);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.REKICK, 2, 10, 0, 4);
        assertTrue(
            ledger.actionKey(ROOT, IKeeperWorkRootLedger.Stage.REKICK, 1)
                != ledger.actionKey(ROOT, IKeeperWorkRootLedger.Stage.REKICK, 2)
        );
    }

    function test_SupplementSeparateFromFrozenBaseAndCannotResetPaidKey() public {
        _fundFinal();
        ledger.fundVoluntaryBase(bytes32("base"), ROOT, IKeeperWorkRootLedger.Stage.START, 0, 30);
        ledger.fundSupplement(bytes32("supplement"), ROOT, IKeeperWorkRootLedger.Stage.START, 0, 100);
        assertEq(ledger.root(ROOT).stageMaximums[0], 30);
        assertEq(ledger.root(ROOT).feeCeiling, 50);
        ledger.recordPayment(ROOT, IKeeperWorkRootLedger.Stage.START, 0, 30, 100, 1);
        vm.expectRevert(KeeperWorkRootLedger.AlreadyPaid.selector);
        ledger.fundSupplement(bytes32("late"), ROOT, IKeeperWorkRootLedger.Stage.START, 0, 1);
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        ledger.createRoot(ROOT, 51, [uint256(30), 20, 5, 10]);
    }

    function test_SourceRecognitionAndCreditCannotBeReopened() public {
        assertFalse(ledger.recordSourceLot(LOT, VENUE, bytes32("recognition-1"), 1000, 100));
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        ledger.recordSourceLot(bytes32("duplicate"), VENUE, bytes32("recognition-1"), 1000, 100);
        ledger.fundSourceCredit(
            bytes32("credit"),
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.REKICK,
            1,
            5,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
        assertFalse(
            ledger.fundSourceCredit(
                bytes32("credit"),
                LOT,
                ROOT,
                IKeeperWorkRootLedger.Stage.REKICK,
                1,
                5,
                IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
            )
        );
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        ledger.fundSourceCredit(
            bytes32("credit"),
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.REKICK,
            2,
            5,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
        assertEq(ledger.sourceLot(LOT).charged, 5);
    }

    function test_OnlyBoundVaultMayMutate() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(KeeperWorkRootLedger.OnlyVault.selector);
        ledger.fundSupplement(bytes32("foreign"), ROOT, IKeeperWorkRootLedger.Stage.START, 0, 1);
    }

    function test_SourceRoutesShareLotAllowanceAndRootCeilingWithExactReplay() public {
        IKeeperWorkRootLedger.SourceRoute keeper = IKeeperWorkRootLedger.SourceRoute.KEEPER_FIRST_ESCROW;
        IKeeperWorkRootLedger.SourceRoute reserve = IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE;
        IKeeperWorkRootLedger.SourceRoute direct = IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD;
        vm.expectEmit(true, true, true, true, address(ledger));
        emit SourceCreditRouted(
            bytes32("keeper"), LOT, ROOT, ledger.actionKey(ROOT, IKeeperWorkRootLedger.Stage.START, 0), 15, keeper
        );
        assertTrue(
            ledger.fundSourceCredit(bytes32("keeper"), LOT, ROOT, IKeeperWorkRootLedger.Stage.START, 0, 15, keeper)
        );
        assertTrue(
            ledger.fundSourceCredit(bytes32("reserve"), LOT, ROOT, IKeeperWorkRootLedger.Stage.FINALIZE, 0, 20, reserve)
        );
        assertTrue(
            ledger.fundSourceCredit(bytes32("direct"), LOT, ROOT, IKeeperWorkRootLedger.Stage.REKICK, 1, 10, direct)
        );
        assertFalse(
            ledger.fundSourceCredit(bytes32("keeper"), LOT, ROOT, IKeeperWorkRootLedger.Stage.START, 0, 15, keeper)
        );
        assertEq(ledger.sourceRouteTotal(LOT, keeper), 15);
        assertEq(ledger.sourceRouteTotal(LOT, reserve), 20);
        assertEq(ledger.sourceRouteTotal(LOT, direct), 10);
        assertEq(ledger.rootRouteTotal(ROOT, keeper), 15);
        assertEq(ledger.rootRouteTotal(ROOT, reserve), 20);
        assertEq(ledger.rootRouteTotal(ROOT, direct), 10);
        assertEq(ledger.sourceLot(LOT).charged, 45);
        assertEq(ledger.root(ROOT).feeCommitted, 45);
        KeeperWorkRootLedger.SourceCredit memory fact = ledger.sourceCredit(bytes32("keeper"));
        assertTrue(fact.exists);
        assertEq(fact.lotId, LOT);
        assertEq(fact.rootId, ROOT);
        assertEq(fact.actionId, ledger.actionKey(ROOT, IKeeperWorkRootLedger.Stage.START, 0));
        assertEq(fact.amount, 15);
        assertEq(uint8(fact.route), uint8(keeper));
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        ledger.fundSourceCredit(bytes32("keeper"), LOT, ROOT, IKeeperWorkRootLedger.Stage.START, 0, 15, reserve);
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        ledger.fundSourceCredit(bytes32("overflow"), LOT, ROOT, IKeeperWorkRootLedger.Stage.START, 0, 6, keeper);
        uint256[4] memory maximums = [uint256(10), 10, 10, 10];
        bytes32 other = bytes32("other-route-root");
        ledger.createRoot(other, 10, maximums);
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        ledger.fundSourceCredit(bytes32("other-overflow"), LOT, other, IKeeperWorkRootLedger.Stage.START, 0, 6, reserve);
        assertTrue(
            ledger.fundSourceCredit(bytes32("last"), LOT, other, IKeeperWorkRootLedger.Stage.START, 0, 5, reserve)
        );
        assertEq(ledger.sourceLot(LOT).charged, 50);
        assertEq(ledger.rootRouteTotal(other, reserve), 5);
    }

    function test_SourceRoutesCannotBypassRootCeilingWithSecondLot() public {
        bytes32 secondLot = bytes32("second-lot");
        ledger.recordSourceLot(secondLot, VENUE, bytes32("second-recognition"), 1000, 101);
        ledger.fundSourceCredit(
            bytes32("first-lot"),
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.START,
            0,
            25,
            IKeeperWorkRootLedger.SourceRoute.KEEPER_FIRST_ESCROW
        );
        ledger.fundSourceCredit(
            bytes32("second-lot-credit"),
            secondLot,
            ROOT,
            IKeeperWorkRootLedger.Stage.FINALIZE,
            0,
            20,
            IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE
        );
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        ledger.fundSourceCredit(
            bytes32("ceiling-overflow"),
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.REKICK,
            1,
            6,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
        assertEq(ledger.root(ROOT).feeCommitted, 45);
    }

    function test_RootlessReserveContributionChargesLotWithoutRootOrStageBudget() public {
        bytes32 credit = bytes32("pre-work-reserve");
        bytes32 missingRoot = bytes32("future-root");
        vm.expectEmit(true, true, true, true, address(ledger));
        emit RootlessReserveContributionRecorded(
            credit, LOT, bytes32(0), bytes32(0), 21, IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE
        );
        assertTrue(ledger.recordRootlessReserveContribution(credit, LOT, 21));
        assertFalse(ledger.recordRootlessReserveContribution(credit, LOT, 21));
        assertEq(ledger.sourceLot(LOT).charged, 21);
        assertEq(ledger.sourceRouteTotal(LOT, IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE), 21);
        assertEq(ledger.root(ROOT).feeCommitted, 0);
        assertEq(ledger.root(missingRoot).feeCommitted, 0);
        assertEq(ledger.rootRouteTotal(ROOT, IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE), 0);
        assertEq(ledger.action(ROOT, IKeeperWorkRootLedger.Stage.START, 0).baseBudget, 0);
        KeeperWorkRootLedger.RootlessReserveContribution memory fact = ledger.rootlessReserveContribution(credit);
        assertTrue(fact.exists);
        assertEq(fact.lotId, LOT);
        assertEq(fact.rootId, bytes32(0));
        assertEq(fact.actionId, bytes32(0));
        assertEq(fact.amount, 21);
        assertEq(uint8(fact.route), uint8(IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE));

        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        ledger.recordRootlessReserveContribution(credit, LOT, 22);
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        ledger.fundSourceCredit(
            credit,
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.START,
            0,
            21,
            IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE
        );
        ledger.fundSourceCredit(
            bytes32("bound-first"),
            LOT,
            ROOT,
            IKeeperWorkRootLedger.Stage.START,
            0,
            1,
            IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE
        );
        vm.expectRevert(KeeperWorkRootLedger.FactConflict.selector);
        ledger.recordRootlessReserveContribution(bytes32("bound-first"), LOT, 1);
        assertEq(ledger.sourceRouteTotal(LOT, IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE), 22);
    }

    function test_RootlessAndBoundCreditsShareFlooredLotAllowance() public {
        bytes32 smallLot = bytes32("small-lot");
        ledger.recordSourceLot(smallLot, VENUE, bytes32("small-recognition"), 399, 101);
        assertEq(ledger.sourceLot(smallLot).allowance, 19);
        ledger.recordRootlessReserveContribution(bytes32("prework"), smallLot, 12);
        ledger.fundSourceCredit(
            bytes32("root-bound"),
            smallLot,
            ROOT,
            IKeeperWorkRootLedger.Stage.START,
            0,
            7,
            IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE
        );
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        ledger.recordRootlessReserveContribution(bytes32("over-rootless"), smallLot, 1);
        vm.expectRevert(KeeperWorkRootLedger.BudgetExceeded.selector);
        ledger.fundSourceCredit(
            bytes32("over-bound"),
            smallLot,
            ROOT,
            IKeeperWorkRootLedger.Stage.REKICK,
            1,
            1,
            IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
        );
        assertEq(ledger.sourceLot(smallLot).charged, 19);
        assertEq(ledger.sourceRouteTotal(smallLot, IKeeperWorkRootLedger.SourceRoute.CURATOR_RESERVE), 19);
        assertEq(ledger.root(ROOT).feeCommitted, 7);
    }

    function testFuzz_SourceAllowanceNeverExceedsFivePercent(uint96 gross, uint96 first, uint96 second) public {
        gross = uint96(bound(gross, 20, type(uint96).max));
        uint256 allowance = uint256(gross) * 500 / 10_000;
        uint256 a = bound(first, 0, allowance);
        uint256 b = bound(second, 0, allowance - a);
        uint256[4] memory maximums = [allowance, allowance, allowance, allowance];
        bytes32 rootId = bytes32("fuzz-root");
        bytes32 lotId = bytes32("fuzz-lot");
        ledger.createRoot(rootId, allowance, maximums);
        ledger.recordSourceLot(lotId, VENUE, bytes32("fuzz-recognition"), gross, 101);
        if (a != 0) {
            ledger.fundSourceCredit(
                bytes32("fuzz-a"),
                lotId,
                rootId,
                IKeeperWorkRootLedger.Stage.START,
                0,
                a,
                IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
            );
        }
        if (b != 0) {
            ledger.fundSourceCredit(
                bytes32("fuzz-b"),
                lotId,
                rootId,
                IKeeperWorkRootLedger.Stage.REKICK,
                1,
                b,
                IKeeperWorkRootLedger.SourceRoute.DIRECT_YIELD_REWARD
            );
        }
        assertEq(ledger.sourceLot(lotId).charged, a + b);
        assertLe(ledger.sourceLot(lotId).charged, allowance);
        assertEq(ledger.root(rootId).feeCommitted, a + b);
    }
}
