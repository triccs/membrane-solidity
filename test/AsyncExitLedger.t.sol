// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {AsyncExitLedger} from "../contracts/vaults/AsyncExitLedger.sol";

contract AsyncExitLedgerTest is Test {
    AsyncExitLedger internal ledger;

    address internal constant VENUE = address(0xBEE1);
    address internal constant OTHER_VENUE = address(0xBEE2);
    address internal constant TERMINAL = address(0xA551);
    address internal constant INTERMEDIATE = address(0xA552);
    address internal constant BRIDGE = address(0xA553);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant STRANGER = address(0xBAD);
    bytes32 internal constant KEY_ONE = keccak256("request-one");
    bytes32 internal constant KEY_TWO = keccak256("request-two");

    function setUp() public {
        vm.warp(1000);
        ledger = new AsyncExitLedger(address(this));
    }

    function _cap(IAsyncExitLedger.Capability capability) internal pure returns (uint8) {
        return uint8(1 << uint8(capability));
    }

    function _params(uint8 capabilities) internal view returns (IAsyncExitLedger.OpenParams memory params) {
        params = IAsyncExitLedger.OpenParams({
            capabilities: capabilities,
            venue: VENUE,
            terminalAsset: TERMINAL,
            intermediateAsset: address(0),
            bridgeAsset: BRIDGE,
            beneficiary: ALICE,
            externalKey: KEY_ONE,
            retiredReceiptUnits: 80,
            reservedPrincipalBasis: 120,
            immediateTerminalReceipt: 20,
            bridgeAdvance: 17,
            staleAt: uint64(block.timestamp + 1 days)
        });
    }

    function _open(uint8 capabilities) internal returns (uint256) {
        return ledger.open(_params(capabilities));
    }

    function test_ConstructorAndAllMutationsAreVaultBound() public {
        vm.expectRevert(AsyncExitLedger.ZeroAddress.selector);
        new AsyncExitLedger(address(0));
        assertEq(ledger.vault(), address(this));

        IAsyncExitLedger.OpenParams memory params = _params(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM));
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.NotVault.selector, STRANGER));
        ledger.open(params);

        uint256 ticketId = ledger.open(params);
        bytes[8] memory calls = [
            abi.encodeCall(ledger.recordTerminalReceipt, (ticketId, 1)),
            abi.encodeCall(ledger.recordIntermediateReceipt, (ticketId, 1)),
            abi.encodeCall(ledger.recordIntermediateConversion, (ticketId, 1, 1)),
            abi.encodeCall(ledger.recordBridgeAdvance, (ticketId, 1)),
            abi.encodeCall(ledger.rekick, (ticketId, KEY_TWO, uint64(block.timestamp + 2 days))),
            abi.encodeCall(ledger.changeBeneficiary, (ticketId, BOB)),
            abi.encodeCall(ledger.cancel, (ticketId, 0)),
            abi.encodeCall(ledger.settle, (ticketId))
        ];
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(STRANGER);
            (bool ok, bytes memory ret) = address(ledger).call(calls[i]);
            assertFalse(ok);
            assertEq(bytes4(ret), AsyncExitLedger.NotVault.selector);
        }
    }

    function test_OpenRecordsEveryExactFactAndImmediateReceiptWithoutRecognition() public {
        uint8 capabilities = _cap(IAsyncExitLedger.Capability.REQUEST_CLAIM)
            | _cap(IAsyncExitLedger.Capability.COOLDOWN) | _cap(IAsyncExitLedger.Capability.PUSH);
        uint256 ticketId = _open(capabilities);
        assertEq(ticketId, 1);
        assertEq(ledger.ticketCount(), 1);
        assertTrue(ledger.externalKeyUsed(VENUE, KEY_ONE));

        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.capabilities, capabilities);
        assertEq(uint256(facts.state), uint256(IAsyncExitLedger.State.PARTIALLY_CLAIMED));
        assertEq(facts.venue, VENUE);
        assertEq(facts.terminalAsset, TERMINAL);
        assertEq(facts.intermediateAsset, address(0));
        assertEq(facts.bridgeAsset, BRIDGE);
        assertEq(facts.beneficiary, ALICE);
        assertEq(facts.externalKey, KEY_ONE);
        assertEq(facts.retiredReceiptUnits, 80);
        assertEq(facts.reservedPrincipalBasis, 120);
        assertEq(facts.immediateTerminalReceipt, 20);
        assertEq(facts.cumulativeTerminalReceipts, 20);
        assertEq(facts.cumulativeIntermediateReceipts, 0);
        assertEq(facts.bridgeAdvance, 17);
        assertEq(facts.restoredPrincipalBasis, 0);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 0);
        assertEq(facts.openedAt, 1000);
        assertEq(facts.lastProgressAt, 1000);
        assertEq(facts.staleAt, 1000 + 1 days);
        assertEq(facts.attempts, 1);

        IAsyncExitLedger.Conservation memory c = ledger.conservation(ticketId);
        assertEq(c.receiptPrincipal, 20);
        assertEq(c.pendingBasis, 100);
        assertEq(c.unrecognizedReceiptExcess, 0);
        assertEq(c.realizedYield, 0);
        assertEq(c.realizedLoss, 0);
    }

    function test_OpenRejectsMalformedFactsWithoutConsumingIdOrKey() public {
        IAsyncExitLedger.OpenParams memory params = _params(0);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.InvalidCapabilities.selector, uint8(0)));
        ledger.open(params);

        params = _params(uint8(1 << 7));
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.InvalidCapabilities.selector, uint8(1 << 7)));
        ledger.open(params);

        params = _params(_cap(IAsyncExitLedger.Capability.PUSH));
        params.intermediateAsset = TERMINAL;
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.InvalidIntermediateAsset.selector, TERMINAL));
        ledger.open(params);

        params.intermediateAsset = address(0);
        params.externalKey = bytes32(0);
        vm.expectRevert(AsyncExitLedger.InvalidExternalKey.selector);
        ledger.open(params);

        params.externalKey = KEY_ONE;
        params.bridgeAsset = address(0);
        vm.expectRevert(AsyncExitLedger.ZeroAddress.selector);
        ledger.open(params);

        params.bridgeAsset = BRIDGE;
        params.retiredReceiptUnits = 0;
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.BasisWithoutRetiredReceiptUnits.selector, uint256(120)));
        ledger.open(params);

        params.retiredReceiptUnits = 80;
        params.staleAt = uint64(block.timestamp);
        vm.expectRevert(
            abi.encodeWithSelector(
                AsyncExitLedger.InvalidStaleAt.selector, uint64(block.timestamp), uint64(block.timestamp)
            )
        );
        ledger.open(params);
        assertEq(ledger.ticketCount(), 0);
        assertFalse(ledger.externalKeyUsed(VENUE, KEY_ONE));
    }

    function test_ExternalKeysArePermanentPerVenueIncludingRekicks() public {
        IAsyncExitLedger.OpenParams memory auction = _params(
            _cap(IAsyncExitLedger.Capability.REQUEST_CLAIM) | _cap(IAsyncExitLedger.Capability.AUCTION_REKICK)
                | _cap(IAsyncExitLedger.Capability.PUSH)
        );
        uint256 first = ledger.open(auction);

        auction.beneficiary = BOB;
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.ExternalKeyAlreadyUsed.selector, VENUE, KEY_ONE));
        ledger.open(auction);

        auction.venue = OTHER_VENUE;
        uint256 second = ledger.open(auction);
        assertEq(second, 2, "same external key should be isolated by venue");

        vm.warp(1000 + 1 days);
        ledger.rekick(first, KEY_TWO, uint64(1000 + 2 days));
        assertTrue(ledger.externalKeyUsed(VENUE, KEY_ONE));
        assertTrue(ledger.externalKeyUsed(VENUE, KEY_TWO));

        vm.warp(1000 + 2 days);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.ExternalKeyAlreadyUsed.selector, VENUE, KEY_ONE));
        ledger.rekick(first, KEY_ONE, uint64(1000 + 3 days));
        IAsyncExitLedger.Ticket memory unchanged = ledger.ticket(first);
        assertEq(unchanged.externalKey, KEY_TWO);
        assertEq(unchanged.attempts, 2);
    }

    function test_PartialAndPushReceiptsRetireBasisButNeverRecognizeBeforeSettlement() public {
        IAsyncExitLedger.OpenParams memory params = _params(_cap(IAsyncExitLedger.Capability.PUSH));
        params.immediateTerminalReceipt = 0;
        uint256 ticketId = ledger.open(params);
        assertEq(uint256(ledger.status(ticketId)), uint256(IAsyncExitLedger.Status.PENDING));

        vm.warp(1100);
        ledger.recordTerminalReceipt(ticketId, 50);
        vm.warp(1200);
        ledger.recordTerminalReceipt(ticketId, 90);

        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.cumulativeTerminalReceipts, 140);
        assertEq(facts.lastProgressAt, 1200);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 0);
        IAsyncExitLedger.Conservation memory c = ledger.conservation(ticketId);
        assertEq(c.receiptPrincipal, 120);
        assertEq(c.pendingBasis, 0);
        assertEq(c.unrecognizedReceiptExcess, 20);
        assertEq(c.realizedYield, 0);
    }

    function test_ProfitableLossAndExactSettlementsAreMutuallyExclusive() public {
        IAsyncExitLedger.OpenParams memory params = _params(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM));
        params.reservedPrincipalBasis = 100;
        params.immediateTerminalReceipt = 0;
        uint256 profit = ledger.open(params);
        ledger.recordTerminalReceipt(profit, 130);
        (uint256 yield_, uint256 loss_) = ledger.settle(profit);
        assertEq(yield_, 30);
        assertEq(loss_, 0);
        _assertSettledConservation(profit, 100, 130, 30, 0);

        params.externalKey = KEY_TWO;
        uint256 loss = ledger.open(params);
        ledger.recordTerminalReceipt(loss, 70);
        (yield_, loss_) = ledger.settle(loss);
        assertEq(yield_, 0);
        assertEq(loss_, 30);
        _assertSettledConservation(loss, 100, 70, 0, 30);

        params.externalKey = keccak256("request-three");
        uint256 exact = ledger.open(params);
        ledger.recordTerminalReceipt(exact, 100);
        (yield_, loss_) = ledger.settle(exact);
        assertEq(yield_, 0);
        assertEq(loss_, 0);
        _assertSettledConservation(exact, 100, 100, 0, 0);
    }

    function test_CancellationUsesReturnedUnitsAndClassifiesFulfilledBasis() public {
        uint256 ticketId = _open(_cap(IAsyncExitLedger.Capability.CANCELLABLE));
        ledger.recordTerminalReceipt(ticketId, 25);
        (uint256 restored, uint256 yield_, uint256 loss_) = ledger.cancel(ticketId, 20);
        assertEq(restored, 30, "returned 20/80 units restore 20/80 basis");
        assertEq(yield_, 0);
        assertEq(loss_, 45, "45 receipts against 90 fulfilled basis");

        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(uint256(facts.state), uint256(IAsyncExitLedger.State.CANCELLED));
        assertEq(facts.returnedReceiptUnits, 20);
        assertEq(facts.restoredPrincipalBasis, 30);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 45);
        IAsyncExitLedger.Conservation memory c = ledger.conservation(ticketId);
        assertEq(c.receiptPrincipal, 45);
        assertEq(c.restoredBasis, 30);
        assertEq(c.fulfilledBasis, 90);
        assertEq(c.pendingBasis, 0);
        assertEq(c.unrecognizedReceiptExcess, 0);
        assertEq(c.realizedYield, 0);
        assertEq(c.realizedLoss, 45);
        assertEq(c.reservedPrincipalBasis, c.fulfilledBasis + c.restoredBasis);
        assertEq(c.fulfilledBasis + c.realizedYield, c.terminalReceipts + c.realizedLoss);

        IAsyncExitLedger.OpenParams memory wrongCapabilities = _params(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM));
        wrongCapabilities.externalKey = KEY_TWO;
        uint256 nonCancellable = ledger.open(wrongCapabilities);
        vm.expectRevert(
            abi.encodeWithSelector(
                AsyncExitLedger.CapabilityNotEnabled.selector, nonCancellable, IAsyncExitLedger.Capability.CANCELLABLE
            )
        );
        ledger.cancel(nonCancellable, 0);
    }

    function test_CancellationGainFeeFullReturnAndFloorRemainder() public {
        uint8 cancellable = _cap(IAsyncExitLedger.Capability.CANCELLABLE);
        IAsyncExitLedger.OpenParams memory params = _params(cancellable);
        params.reservedPrincipalBasis = 100;
        params.retiredReceiptUnits = 10;
        params.immediateTerminalReceipt = 75;
        uint256 gain = ledger.open(params);
        (uint256 restored, uint256 yield_, uint256 loss_) = ledger.cancel(gain, 4);
        assertEq(restored, 40);
        assertEq(yield_, 15);
        assertEq(loss_, 0);

        params.externalKey = KEY_TWO;
        params.immediateTerminalReceipt = 0;
        uint256 fee = ledger.open(params);
        (restored, yield_, loss_) = ledger.cancel(fee, 9);
        assertEq(restored, 90);
        assertEq(yield_, 0);
        assertEq(loss_, 10, "one lost receipt unit realizes its basis as loss");

        params.externalKey = keccak256("full-return");
        params.reservedPrincipalBasis = 101;
        uint256 fullReturn = ledger.open(params);
        (restored, yield_, loss_) = ledger.cancel(fullReturn, 10);
        assertEq(restored, 101, "full return assigns all pro-rata residue");
        assertEq(yield_, 0);
        assertEq(loss_, 0);

        params.externalKey = keccak256("floor-remainder");
        params.reservedPrincipalBasis = 10;
        params.retiredReceiptUnits = 3;
        uint256 floorCase = ledger.open(params);
        (restored, yield_, loss_) = ledger.cancel(floorCase, 1);
        assertEq(restored, 3, "partial return floors pro-rata basis");
        assertEq(loss_, 7, "remainder stays with fulfilled leg until full return");
        assertEq(yield_, 0);

        params.externalKey = keccak256("returned-over-retired");
        uint256 invalid = ledger.open(params);
        vm.expectRevert(
            abi.encodeWithSelector(AsyncExitLedger.ReturnedReceiptUnitsExceedRetired.selector, invalid, 4, 3)
        );
        ledger.cancel(invalid, 4);

        params.externalKey = keccak256("zero-retired");
        params.retiredReceiptUnits = 0;
        params.reservedPrincipalBasis = 0;
        uint256 zeroRetired = ledger.open(params);
        vm.expectRevert(
            abi.encodeWithSelector(AsyncExitLedger.ReturnedReceiptUnitsExceedRetired.selector, zeroRetired, 1, 0)
        );
        ledger.cancel(zeroRetired, 1);
    }

    function test_StaleBoundaryNoDeadlineAndRekickPreserveEveryValueFact() public {
        uint256 ticketId = _open(
            _cap(IAsyncExitLedger.Capability.AUCTION_REKICK) | _cap(IAsyncExitLedger.Capability.CANCELLABLE)
                | _cap(IAsyncExitLedger.Capability.PUSH)
        );
        vm.warp(1000 + 1 days - 1);
        assertEq(uint256(ledger.status(ticketId)), uint256(IAsyncExitLedger.Status.PARTIALLY_CLAIMED));
        vm.expectRevert(
            abi.encodeWithSelector(
                AsyncExitLedger.TicketNotStale.selector, ticketId, uint64(1000 + 1 days), uint64(1000 + 1 days - 1)
            )
        );
        ledger.rekick(ticketId, KEY_TWO, uint64(block.timestamp + 1 days));

        vm.warp(1000 + 1 days);
        assertEq(uint256(ledger.status(ticketId)), uint256(IAsyncExitLedger.Status.REKICKABLE));
        IAsyncExitLedger.Ticket memory before = ledger.ticket(ticketId);
        ledger.rekick(ticketId, KEY_TWO, 0);
        IAsyncExitLedger.Ticket memory after_ = ledger.ticket(ticketId);
        assertEq(after_.retiredReceiptUnits, before.retiredReceiptUnits);
        assertEq(after_.reservedPrincipalBasis, before.reservedPrincipalBasis);
        assertEq(after_.immediateTerminalReceipt, before.immediateTerminalReceipt);
        assertEq(after_.cumulativeTerminalReceipts, before.cumulativeTerminalReceipts);
        assertEq(after_.cumulativeIntermediateReceipts, before.cumulativeIntermediateReceipts);
        assertEq(after_.cumulativeIntermediateConsumed, before.cumulativeIntermediateConsumed);
        assertEq(after_.bridgeAdvance, before.bridgeAdvance);
        assertEq(after_.beneficiary, before.beneficiary);
        assertEq(after_.externalKey, KEY_TWO);
        assertEq(after_.attempts, 2);
        assertEq(after_.staleAt, 0);
        assertEq(uint256(ledger.status(ticketId)), uint256(IAsyncExitLedger.Status.PARTIALLY_CLAIMED));

        vm.warp(block.timestamp + 1000 days);
        assertEq(uint256(ledger.status(ticketId)), uint256(IAsyncExitLedger.Status.PARTIALLY_CLAIMED));
        vm.expectRevert(
            abi.encodeWithSelector(
                AsyncExitLedger.TicketNotStale.selector, ticketId, uint64(0), uint64(block.timestamp)
            )
        );
        ledger.rekick(ticketId, keccak256("never"), uint64(block.timestamp + 1));
        ledger.cancel(ticketId, 80);
        assertEq(uint256(ledger.status(ticketId)), uint256(IAsyncExitLedger.Status.CANCELLED));
    }

    function test_NonAuctionStalenessIsSoftAndNoDeadlineNeverStales() public {
        IAsyncExitLedger.OpenParams memory params =
            _params(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM) | _cap(IAsyncExitLedger.Capability.CANCELLABLE));
        params.immediateTerminalReceipt = 0;
        uint256 staleTicket = ledger.open(params);
        vm.warp(1000 + 1 days);
        assertEq(uint256(ledger.status(staleTicket)), uint256(IAsyncExitLedger.Status.STALE));
        ledger.settle(staleTicket);
        assertEq(uint256(ledger.status(staleTicket)), uint256(IAsyncExitLedger.Status.SETTLED));

        params.externalKey = KEY_TWO;
        params.staleAt = 0;
        uint256 noDeadline = ledger.open(params);
        vm.warp(1000 + 10_000 days);
        assertEq(uint256(ledger.status(noDeadline)), uint256(IAsyncExitLedger.Status.PENDING));
    }

    function test_IntermediatePartialConversionAndFinalityGate() public {
        IAsyncExitLedger.OpenParams memory params =
            _params(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM) | _cap(IAsyncExitLedger.Capability.CANCELLABLE));
        params.intermediateAsset = INTERMEDIATE;
        params.immediateTerminalReceipt = 0;
        uint256 ticketId = ledger.open(params);
        ledger.recordIntermediateReceipt(ticketId, 500);

        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.OutstandingIntermediate.selector, ticketId, 500));
        ledger.settle(ticketId);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.OutstandingIntermediate.selector, ticketId, 500));
        ledger.cancel(ticketId, 0);
        ledger.recordIntermediateConversion(ticketId, 200, 30);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.OutstandingIntermediate.selector, ticketId, 300));
        ledger.settle(ticketId);
        vm.expectRevert(
            abi.encodeWithSelector(
                AsyncExitLedger.IntermediateConsumptionExceedsOutstanding.selector, ticketId, 301, 300
            )
        );
        ledger.recordIntermediateConversion(ticketId, 301, 1);
        ledger.recordIntermediateConversion(ticketId, 300, 60);
        ledger.recordTerminalReceipt(ticketId, 5);
        ledger.settle(ticketId);

        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.cumulativeIntermediateReceipts, 500);
        assertEq(facts.cumulativeIntermediateConsumed, 500);
        assertEq(facts.cumulativeTerminalReceipts, 95);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 25);

        params.externalKey = KEY_TWO;
        params.intermediateAsset = address(0);
        uint256 absent = ledger.open(params);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.IntermediateAssetNotConfigured.selector, absent));
        ledger.recordIntermediateReceipt(absent, 1);
    }

    function test_BridgeAdvanceIncrementsRequireAssetAndRollbackOnOverflow() public {
        uint256 ticketId = _open(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM));
        vm.warp(1100);
        ledger.recordBridgeAdvance(ticketId, 5);
        ledger.changeBeneficiary(ticketId, BOB);
        ledger.recordBridgeAdvance(ticketId, 3);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.bridgeAsset, BRIDGE);
        assertEq(facts.bridgeAdvance, 25);
        assertEq(facts.beneficiary, BOB);
        assertEq(facts.lastProgressAt, 1000, "bridge funding is not venue progress");

        IAsyncExitLedger.OpenParams memory absent = _params(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM));
        absent.externalKey = KEY_TWO;
        absent.bridgeAsset = address(0);
        absent.bridgeAdvance = 0;
        uint256 absentTicket = ledger.open(absent);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.BridgeAssetNotConfigured.selector, absentTicket));
        ledger.recordBridgeAdvance(absentTicket, 1);

        vm.expectRevert(AsyncExitLedger.ZeroReceipt.selector);
        ledger.recordBridgeAdvance(ticketId, 0);
    }

    function test_BeneficiarySuccessionPreservesValueAndDoesNotCountAsProgress() public {
        uint256 ticketId = _open(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM));
        IAsyncExitLedger.Ticket memory before = ledger.ticket(ticketId);
        vm.warp(2000);
        ledger.changeBeneficiary(ticketId, BOB);
        IAsyncExitLedger.Ticket memory after_ = ledger.ticket(ticketId);
        assertEq(after_.beneficiary, BOB);
        assertEq(after_.lastProgressAt, before.lastProgressAt);
        assertEq(after_.retiredReceiptUnits, before.retiredReceiptUnits);
        assertEq(after_.reservedPrincipalBasis, before.reservedPrincipalBasis);
        assertEq(after_.cumulativeTerminalReceipts, before.cumulativeTerminalReceipts);
        assertEq(after_.bridgeAsset, before.bridgeAsset);
        assertEq(after_.bridgeAdvance, before.bridgeAdvance);

        vm.expectRevert(AsyncExitLedger.ZeroAddress.selector);
        ledger.changeBeneficiary(ticketId, address(0));
    }

    function test_TerminalStatesAreImmutable() public {
        uint256 settled = _open(_cap(IAsyncExitLedger.Capability.AUCTION_REKICK));
        ledger.settle(settled);
        _assertEveryMutationRejectsTerminal(settled, IAsyncExitLedger.State.SETTLED);

        IAsyncExitLedger.OpenParams memory params = _params(_cap(IAsyncExitLedger.Capability.CANCELLABLE));
        params.externalKey = KEY_TWO;
        uint256 cancelled = ledger.open(params);
        ledger.cancel(cancelled, 0);
        _assertEveryMutationRejectsTerminal(cancelled, IAsyncExitLedger.State.CANCELLED);
    }

    function test_MaxUint256FactsAndOverflowRollback() public {
        IAsyncExitLedger.OpenParams memory params = _params(_cap(IAsyncExitLedger.Capability.REQUEST_CLAIM));
        params.retiredReceiptUnits = type(uint256).max;
        params.reservedPrincipalBasis = type(uint256).max;
        params.immediateTerminalReceipt = type(uint256).max;
        params.bridgeAdvance = type(uint256).max;
        uint256 ticketId = ledger.open(params);

        IAsyncExitLedger.Conservation memory before = ledger.conservation(ticketId);
        assertEq(before.receiptPrincipal, type(uint256).max);
        assertEq(before.pendingBasis, 0);
        assertEq(before.unrecognizedReceiptExcess, 0);

        vm.expectRevert(stdError.arithmeticError);
        ledger.recordBridgeAdvance(ticketId, 1);
        IAsyncExitLedger.Ticket memory bridgeRollback = ledger.ticket(ticketId);
        assertEq(bridgeRollback.bridgeAdvance, type(uint256).max);
        assertEq(bridgeRollback.lastProgressAt, 1000, "bridge overflow changed progress timestamp");

        vm.expectRevert(stdError.arithmeticError);
        ledger.recordTerminalReceipt(ticketId, 1);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.cumulativeTerminalReceipts, type(uint256).max);
        assertEq(facts.lastProgressAt, 1000, "overflow changed progress timestamp");
        assertEq(uint256(facts.state), uint256(IAsyncExitLedger.State.PARTIALLY_CLAIMED));

        (uint256 yield_, uint256 loss_) = ledger.settle(ticketId);
        assertEq(yield_, 0);
        assertEq(loss_, 0);
    }

    function test_CancellationMulDivSupportsFullWidthNativeUnits() public {
        IAsyncExitLedger.OpenParams memory params = _params(_cap(IAsyncExitLedger.Capability.CANCELLABLE));
        params.retiredReceiptUnits = type(uint256).max;
        params.reservedPrincipalBasis = type(uint256).max;
        params.immediateTerminalReceipt = 0;
        uint256 ticketId = ledger.open(params);

        (uint256 restored, uint256 yield_, uint256 loss_) = ledger.cancel(ticketId, type(uint256).max - 1);
        assertEq(restored, type(uint256).max - 1);
        assertEq(yield_, 0);
        assertEq(loss_, 1);
    }

    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_ConservationAcrossPendingSettledAndCancelled(
        uint128 basis_,
        uint128 immediate_,
        uint128 later_,
        uint128 retiredUnits_,
        uint128 returnedSeed_,
        bool settle_
    ) public {
        uint256 basis = uint256(basis_);
        uint256 immediate = uint256(immediate_);
        uint256 later = uint256(later_);
        IAsyncExitLedger.OpenParams memory params =
            _params(settle_ ? _cap(IAsyncExitLedger.Capability.PUSH) : _cap(IAsyncExitLedger.Capability.CANCELLABLE));
        params.reservedPrincipalBasis = basis;
        params.immediateTerminalReceipt = immediate;
        params.retiredReceiptUnits = uint256(retiredUnits_);
        if (retiredUnits_ == 0) {
            basis = 0;
            params.reservedPrincipalBasis = 0;
        }
        uint256 ticketId = ledger.open(params);
        if (later != 0) ledger.recordTerminalReceipt(ticketId, later);

        uint256 receipts = immediate + later;
        IAsyncExitLedger.Conservation memory pending = ledger.conservation(ticketId);
        assertEq(pending.receiptPrincipal + pending.pendingBasis, basis);
        assertEq(pending.receiptPrincipal + pending.unrecognizedReceiptExcess, receipts);
        assertEq(pending.realizedYield, 0);
        assertEq(pending.realizedLoss, 0);

        if (settle_) {
            ledger.settle(ticketId);
            IAsyncExitLedger.Conservation memory final_ = ledger.conservation(ticketId);
            assertEq(final_.pendingBasis, 0);
            assertEq(final_.restoredBasis, 0);
            assertEq(final_.unrecognizedReceiptExcess, 0);
            assertEq(basis + final_.realizedYield, receipts + final_.realizedLoss);
            assertFalse(final_.realizedYield != 0 && final_.realizedLoss != 0);
        } else {
            uint256 returnedUnits = retiredUnits_ == 0 ? 0 : uint256(returnedSeed_) % (uint256(retiredUnits_) + 1);
            ledger.cancel(ticketId, returnedUnits);
            IAsyncExitLedger.Conservation memory final_ = ledger.conservation(ticketId);
            uint256 expectedRestored =
                returnedUnits == uint256(retiredUnits_) ? basis : basis * returnedUnits / uint256(retiredUnits_);
            assertEq(final_.restoredBasis, expectedRestored);
            assertEq(final_.fulfilledBasis + final_.restoredBasis, basis);
            assertEq(final_.fulfilledBasis + final_.realizedYield, receipts + final_.realizedLoss);
            assertEq(final_.unrecognizedReceiptExcess, 0);
            assertFalse(final_.realizedYield != 0 && final_.realizedLoss != 0);
        }
    }

    function _assertSettledConservation(
        uint256 ticketId,
        uint256 basis,
        uint256 receipts,
        uint256 yield_,
        uint256 loss_
    ) internal view {
        IAsyncExitLedger.Conservation memory c = ledger.conservation(ticketId);
        assertEq(uint256(c.state), uint256(IAsyncExitLedger.State.SETTLED));
        assertEq(uint256(c.status), uint256(IAsyncExitLedger.Status.SETTLED));
        assertEq(c.realizedYield, yield_);
        assertEq(c.realizedLoss, loss_);
        assertEq(c.pendingBasis, 0);
        assertEq(c.restoredBasis, 0);
        assertEq(c.unrecognizedReceiptExcess, 0);
        assertEq(basis + yield_, receipts + loss_);
        assertFalse(yield_ != 0 && loss_ != 0);
    }

    function _assertEveryMutationRejectsTerminal(uint256 ticketId, IAsyncExitLedger.State state) internal {
        bytes[8] memory calls = [
            abi.encodeCall(ledger.recordTerminalReceipt, (ticketId, 1)),
            abi.encodeCall(ledger.recordIntermediateReceipt, (ticketId, 1)),
            abi.encodeCall(ledger.recordIntermediateConversion, (ticketId, 1, 1)),
            abi.encodeCall(ledger.recordBridgeAdvance, (ticketId, 1)),
            abi.encodeCall(ledger.rekick, (ticketId, KEY_TWO, uint64(block.timestamp + 1 days))),
            abi.encodeCall(ledger.changeBeneficiary, (ticketId, BOB)),
            abi.encodeCall(ledger.cancel, (ticketId, 0)),
            abi.encodeCall(ledger.settle, (ticketId))
        ];
        bytes memory expected = abi.encodeWithSelector(AsyncExitLedger.TerminalTicket.selector, ticketId, state);
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = address(ledger).call(calls[i]);
            assertFalse(ok);
            assertEq(ret, expected);
        }
    }
}
