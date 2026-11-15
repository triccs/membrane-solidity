// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IIntermediateConverter} from "../contracts/interfaces/IIntermediateConverter.sol";
import {IIntermediateSettlement4626} from "../contracts/interfaces/IIntermediateSettlement4626.sol";
import {IIntermediateSettlementVenue} from "../contracts/interfaces/IIntermediateSettlementVenue.sol";
import {IntermediateSettlement4626} from "../contracts/vaults/IntermediateSettlement4626.sol";
import {ISTConverter, ISTToken, ISTVenue} from "./IntermediateSettlement4626Family.t.sol";

/// @notice Pre-edit equivalence proof for deriving `nativeTerminal` from retained lifecycle facts.
/// @dev Frozen production source SHA-256:
///      c6c5207b73c4fd92c2e97238167a3806eeb9c30ea804255b262f01afb6a670c0.
///      Frozen pre-edit ABI SHA-256:
///      4a9dd0e45b087b35724413a07f7fbc4ed8b897d3e048d307a46a7dcc6a5850d4.
contract IntermediateNativeTerminalDerivationEquivalenceTest is Test {
    bytes32 private constant FAMILY_ID = keccak256("intermediate-native-terminal-derivation-proof");
    uint64 private constant FAMILY_VERSION = 1;
    uint8 private constant CAPABILITIES = 0x01;
    bytes32 private constant FINALITY_PROFILE_HASH = keccak256(
        "membrane.intermediate-settlement.request(uint256):(uint256).claim(uint256,address).status(address,uint256):(uint256,bool).converter.inputAsset().outputAsset().convert(uint256,address):(uint256).native-terminal.all-outstanding.wrapper-only-native-progress.direct-immutable-fixed-policy.v1"
    );

    ISTToken private terminalAsset;
    ISTToken private intermediateAsset;
    ISTVenue private venue;
    ISTConverter private converter;
    IntermediateSettlement4626 private terminal;
    IAsyncExitLedger private ledger;

    function setUp() public {
        terminalAsset = new ISTToken("Terminal Asset", "TERMINAL");
        intermediateAsset = new ISTToken("Intermediate Asset", "INTER");
        venue = new ISTVenue(terminalAsset, intermediateAsset);
        converter = new ISTConverter(intermediateAsset, terminalAsset, 1, 1);
        terminal = new IntermediateSettlement4626(
            FAMILY_ID,
            FAMILY_VERSION,
            address(this),
            address(venue),
            address(converter),
            address(intermediateAsset),
            address(terminalAsset),
            CAPABILITIES,
            FINALITY_PROFILE_HASH
        );
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        terminalAsset.mint(address(this), 1_000_000e18);
        terminalAsset.approve(address(terminal), type(uint256).max);
    }

    function test_EquivalenceAcrossPartialNativeTerminalConversionAndClear() public {
        _assertEquivalent("no active request");
        _deposit(100e18);
        terminal.requestExit(30e18, 30e18);
        _assertEquivalent("opened nonterminal request");

        venue.configureClaim(10e18, false, false);
        terminal.claimIntermediate();
        assertEq(terminal.activeRemainingClaim(), 20e18);
        assertEq(terminal.activeOutstandingIntermediate(), 10e18);
        _assertEquivalent("first accumulated partial claim");

        terminal.claimIntermediate();
        assertEq(terminal.activeRemainingClaim(), 10e18);
        assertEq(terminal.activeOutstandingIntermediate(), 20e18);
        _assertEquivalent("second accumulated partial claim");

        terminal.claimIntermediate();
        assertEq(terminal.activeRemainingClaim(), 0);
        assertEq(terminal.activeOutstandingIntermediate(), 30e18);
        _assertEquivalent("native terminal with outstanding intermediate");

        terminal.convertIntermediate(30e18);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.activeRemainingClaim(), 0);
        _assertEquivalent("full conversion atomically cleared request");
    }

    function test_ImmediateTerminalZeroReceiptSettlesAndClearsInClaimCall() public {
        _deposit(40e18);
        (uint256 ticketId,,) = terminal.requestExit(40e18, 40e18);
        venue.configureClaim(40e18, true, false);

        (,,, bool nativeDone) = terminal.claimIntermediate();
        assertTrue(nativeDone, "venue reached objective native finality");
        assertEq(terminal.activeTicketId(), 0, "zero outstanding settles in the claim call");
        assertEq(terminal.activeRemainingClaim(), 0);
        assertEq(terminal.activeOutstandingIntermediate(), 0);
        assertEq(uint8(ledger.ticket(ticketId).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(ledger.ticket(ticketId).realizedLoss, 40e18, "zero receipt remains terminal loss");
        _assertEquivalent("same-call terminal zero-receipt clear");
    }

    function test_FailedClaimStatusAndRuntimeChecksPreserveEquivalence() public {
        _deposit(30e18);
        terminal.requestExit(30e18, 30e18);
        _assertEquivalent("pre-failure live request");

        venue.setClaimFault(1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ExternalCallFailed.selector, IIntermediateSettlementVenue.claim.selector
            )
        );
        terminal.claimIntermediate();
        venue.setClaimFault(0);
        _assertEquivalent("reverting claim rollback");

        venue.setStatusFault(1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ExternalCallFailed.selector, IIntermediateSettlementVenue.status.selector
            )
        );
        terminal.claimIntermediate();
        venue.setStatusFault(0);
        _assertEquivalent("reverting status rollback");

        bytes memory venueCode = address(venue).code;
        bytes32 expected = terminal.venueRuntimeCodehash();
        vm.etch(address(venue), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.VenueRuntimeChanged.selector, expected, address(venue).codehash
            )
        );
        terminal.claimIntermediate();
        vm.etch(address(venue), venueCode);
        _assertEquivalent("runtime mismatch rollback");
    }

    function test_FailedConversionPreservesNativeTerminalTruth() public {
        _deposit(20e18);
        terminal.requestExit(20e18, 20e18);
        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();
        _assertEquivalent("native terminal before conversion fault");

        converter.configureFault(1, 0, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ExternalCallFailed.selector, IIntermediateConverter.convert.selector
            )
        );
        terminal.convertIntermediate(20e18);
        assertEq(terminal.activeOutstandingIntermediate(), 20e18);
        _assertEquivalent("reverting conversion rollback");

        converter.configureFault(0, 0, 0);
        terminal.convertIntermediate(20e18);
        _assertEquivalent("successful conversion clear after retry");
    }

    function test_MultipleCyclesPreserveEquivalenceAndReplayState() public {
        _deposit(50e18);
        (uint256 firstTicket,, uint256 firstRequest) = terminal.requestExit(20e18, 20e18);
        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();
        _assertEquivalent("first cycle native terminal");
        terminal.convertIntermediate(20e18);
        _assertEquivalent("first cycle clear");

        _deposit(20e18);
        (uint256 secondTicket,, uint256 secondRequest) = terminal.requestExit(20e18, 20e18);
        assertGt(secondTicket, firstTicket);
        assertGt(secondRequest, firstRequest);
        _assertEquivalent("second cycle opened");
        venue.configureClaim(20e18, true, false);
        terminal.claimIntermediate();
        _assertEquivalent("second cycle zero-receipt clear");
        assertEq(uint8(ledger.ticket(firstTicket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(uint8(ledger.ticket(secondTicket).state), uint8(IAsyncExitLedger.State.SETTLED));
    }

    function test_NativeTerminalGetterSelectorAndRawReturnEncoding() public {
        bytes4 selector = bytes4(keccak256("nativeTerminal()"));
        assertEq(selector, IIntermediateSettlement4626.nativeTerminal.selector);
        _assertRawGetter(selector, false);

        _deposit(10e18);
        terminal.requestExit(10e18, 10e18);
        _assertRawGetter(selector, false);
        venue.configureClaim(10e18, false, false);
        terminal.claimIntermediate();
        _assertRawGetter(selector, true);
        terminal.convertIntermediate(10e18);
        _assertRawGetter(selector, false);
    }

    function test_CallbackCanReadGetterBeforeFinalConversionClearsState() public {
        _deposit(10e18);
        terminal.requestExit(10e18, 10e18);
        venue.configureClaim(10e18, false, false);
        terminal.claimIntermediate();
        _assertEquivalent("terminal before callback conversion");

        terminalAsset.setCallback(true, abi.encodeWithSelector(IIntermediateSettlement4626.nativeTerminal.selector));
        terminal.convertIntermediate(10e18);
        assertTrue(terminalAsset.callbackSucceeded(), "getter remains callback-readable before clear");
        bytes memory callbackReturnData = terminalAsset.callbackReturnData();
        assertEq(callbackReturnData.length, 32, "getter callback returns one ABI word");
        assertTrue(abi.decode(callbackReturnData, (bool)), "native terminal is true before clear");
        _assertEquivalent("cleared after callback-observable conversion");
    }

    function test_NegativeControlsCatchMissingTicketOutstandingOnlyAndInvertedModels() public {
        assertFalse(terminal.nativeTerminal());
        assertTrue(_missingTicketGuard(), "missing ticket guard is wrong when idle");

        _deposit(20e18);
        terminal.requestExit(20e18, 20e18);
        assertFalse(terminal.nativeTerminal());
        assertTrue(_outstandingOnly(), "outstanding-only is wrong on a newly opened request");
        assertTrue(_inverted(), "inverted remaining predicate is wrong before native finality");

        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();
        assertTrue(terminal.nativeTerminal());
        assertFalse(_outstandingOnly(), "outstanding-only is wrong at native finality");
        assertFalse(_inverted(), "inverted predicate is wrong at native finality");
    }

    function test_NegativeControlCatchesStaleTrueMirrorAfterAtomicClear() public {
        _deposit(10e18);
        terminal.requestExit(10e18, 10e18);
        venue.configureClaim(10e18, false, false);
        terminal.claimIntermediate();
        bool staleMirror = terminal.nativeTerminal();
        assertTrue(staleMirror);

        terminal.convertIntermediate(10e18);
        assertFalse(terminal.nativeTerminal());
        assertTrue(staleMirror, "negative control deliberately omits settlement clear");
        assertNotEq(staleMirror, _candidate(), "suite detects a stale stored true value");
    }

    function _deposit(uint256 amount) private {
        terminal.deposit(amount, address(this));
    }

    function _candidate() private view returns (bool) {
        return terminal.activeTicketId() != 0 && terminal.activeRemainingClaim() == 0;
    }

    function _missingTicketGuard() private view returns (bool) {
        return terminal.activeRemainingClaim() == 0;
    }

    function _outstandingOnly() private view returns (bool) {
        return terminal.activeTicketId() != 0 && terminal.activeOutstandingIntermediate() == 0;
    }

    function _inverted() private view returns (bool) {
        return terminal.activeTicketId() != 0 && terminal.activeRemainingClaim() != 0;
    }

    function _assertEquivalent(string memory stage) private view {
        assertEq(terminal.nativeTerminal(), _candidate(), stage);
    }

    function _assertRawGetter(bytes4 selector, bool expected) private view {
        (bool ok, bytes memory data) = address(terminal).staticcall(abi.encodeWithSelector(selector));
        assertTrue(ok, "raw nativeTerminal getter call");
        assertEq(data.length, 32, "raw nativeTerminal return width");
        assertEq(abi.decode(data, (bool)), expected, "raw nativeTerminal return value");
    }
}
