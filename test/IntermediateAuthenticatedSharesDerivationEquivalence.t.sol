// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IIntermediateConverter} from "../contracts/interfaces/IIntermediateConverter.sol";
import {IIntermediateSettlementVenue} from "../contracts/interfaces/IIntermediateSettlementVenue.sol";
import {IIntermediateSettlement4626} from "../contracts/interfaces/IIntermediateSettlement4626.sol";
import {IntermediateSettlement4626} from "../contracts/vaults/IntermediateSettlement4626.sol";
import {
    IntermediateSettlement4626Factory,
    IntermediateSettlement4626InitCodeStore
} from "../contracts/vaults/IntermediateSettlement4626Factory.sol";

contract ISTToken is ERC20 {
    bool public taxed;
    bool public senderSurcharge;
    bool public stickyAllowance;
    bool public ignoreZeroApprove;
    bool public callbackActive;
    bool private _insideCallback;
    bytes public callbackData;
    bool public callbackSucceeded;
    bytes public callbackReturnData;
    bytes4 public callbackRevertSelector;

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function confiscate(address from, uint256 amount) external {
        _burn(from, amount);
    }

    function setTaxed(bool value) external {
        taxed = value;
    }

    function setSenderSurcharge(bool value) external {
        senderSurcharge = value;
    }

    function setStickyAllowance(bool sticky, bool ignoreZero) external {
        stickyAllowance = sticky;
        ignoreZeroApprove = ignoreZero;
    }

    function setCallback(bool active, bytes calldata data) external {
        callbackActive = active;
        callbackData = data;
        callbackSucceeded = false;
        delete callbackReturnData;
        callbackRevertSelector = bytes4(0);
    }

    function approve(address spender, uint256 value) public override returns (bool) {
        if (ignoreZeroApprove && value == 0) return true;
        return super.approve(spender, value);
    }

    function _spendAllowance(address owner, address spender, uint256 value) internal override {
        if (!stickyAllowance) super._spendAllowance(owner, spender, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (senderSurcharge && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value);
            super._update(from, address(0), 1);
        } else if (taxed && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, value);
        }
        if (callbackActive && !_insideCallback && from != address(0) && from.code.length != 0) {
            _insideCallback = true;
            bytes memory data = callbackData;
            (bool ok, bytes memory returned) = from.call(data);
            callbackSucceeded = ok;
            callbackReturnData = returned;
            if (!ok && returned.length >= 4) {
                bytes4 selector;
                assembly ("memory-safe") {
                    selector := mload(add(returned, 0x20))
                }
                callbackRevertSelector = selector;
            }
            _insideCallback = false;
        }
    }
}

contract ISTVenue is ERC4626, IIntermediateSettlementVenue {
    struct RequestState {
        uint256 remaining;
        bool forcedTerminal;
    }

    ISTToken public immutable intermediate;
    mapping(address account => mapping(uint256 requestId => RequestState)) public requests;
    uint256 public nextRequestId = 1;
    uint256 public totalPendingReserve;
    uint256 public claimStep;
    uint256 public requestCalls;
    uint256 public claimCalls;
    uint8 public statusFault;
    uint8 public claimFault;
    bool public requestMalformed;
    bool public immediateIntermediate;
    bool public immediateTerminal;
    bool public zeroPayout;
    bool public noNativeProgress;
    bool public burnActiveSharesOnClaim;
    bool public increaseRemainingAfterClaim;
    bool public forceTerminalStatus;
    bool public forceTerminalAfterClaim;
    bool public forceNonTerminalStatus;
    bool public balanceFault;
    bool public attemptReentry;
    bool public reentryBlocked;
    bytes4 public reentrySelector;
    uint8 public postStatusFault;
    uint256 public shortBy;
    bool public zeroDepositShares;
    uint256 public requestShortBy;
    uint8 public requestBalanceMutation;
    uint8 public claimBalanceMutation;
    address public balanceMutationTarget;
    address public callbackTarget;
    bytes public requestCallbackData;
    bytes public claimCallbackData;

    constructor(IERC20 terminal_, ISTToken intermediate_) ERC20("Intermediate Venue", "ISTVENUE") ERC4626(terminal_) {
        intermediate = intermediate_;
    }

    function deposit(uint256 assets, address receiver) public override returns (uint256 shares) {
        if (!zeroDepositShares) return super.deposit(assets, receiver);
        IERC20(asset()).transferFrom(msg.sender, address(this), assets);
        return 0;
    }

    function request(uint256 shares) external returns (uint256 requestId) {
        ++requestCalls;
        if (attemptReentry) _attemptReentry(false);
        requestId = nextRequestId++;
        uint256 claimUnits = previewRedeem(shares);
        uint256 retired = requestShortBy >= shares ? 0 : shares - requestShortBy;
        if (retired != 0) _burn(msg.sender, retired);
        if (callbackTarget != address(0) && requestCallbackData.length != 0) {
            (bool ok,) = callbackTarget.call(requestCallbackData);
            require(ok, "request callback");
        }
        requests[msg.sender][requestId].remaining = claimUnits;
        totalPendingReserve += claimUnits;
        if (immediateIntermediate) intermediate.mint(msg.sender, 1);
        if (immediateTerminal) ISTToken(asset()).mint(msg.sender, 1);
        if (requestBalanceMutation == 1) ISTToken(asset()).mint(balanceMutationTarget, 1);
        if (requestBalanceMutation == 2) intermediate.mint(balanceMutationTarget, 1);
        if (requestMalformed) {
            assembly ("memory-safe") {
                mstore8(0, 1)
                return(0, 1)
            }
        }
    }

    function claim(uint256 requestId, address receiver) external {
        ++claimCalls;
        if (attemptReentry) _attemptReentry(false);
        if (claimFault == 1) revert("claim fault");
        if (claimFault == 2) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        if (claimFault == 3) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        if (claimFault == 4) {
            assembly ("memory-safe") {
                return(0, 4096)
            }
        }
        RequestState storage state = requests[msg.sender][requestId];
        uint256 remaining = state.remaining;
        uint256 amount = claimStep == 0 || claimStep > remaining ? remaining : claimStep;
        if (!noNativeProgress) {
            state.remaining = remaining - amount;
            totalPendingReserve -= amount;
            ISTToken(asset()).confiscate(address(this), amount);
        }
        if (increaseRemainingAfterClaim) state.remaining = remaining + 1;
        if (forceTerminalAfterClaim) state.forcedTerminal = true;
        if (burnActiveSharesOnClaim) _burn(msg.sender, balanceOf(msg.sender));
        uint256 payout = zeroPayout ? 0 : amount;
        if (shortBy >= payout) payout = 0;
        else payout -= shortBy;
        if (payout != 0) intermediate.mint(receiver, payout);
        if (claimBalanceMutation == 1) intermediate.confiscate(receiver, 1);
        if (claimBalanceMutation == 2) ISTToken(asset()).mint(receiver, 1);
        if (claimBalanceMutation == 3) intermediate.mint(balanceMutationTarget, 1);
        if (claimBalanceMutation == 4) ISTToken(asset()).mint(balanceMutationTarget, 1);
        if (callbackTarget != address(0) && claimCallbackData.length != 0) {
            (bool ok,) = callbackTarget.call(claimCallbackData);
            require(ok, "claim callback");
        }
        if (postStatusFault != 0) statusFault = postStatusFault;
    }

    function status(address account, uint256 requestId) external view returns (uint256 remainingClaim, bool terminal) {
        if (statusFault == 1) revert("status fault");
        if (statusFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        RequestState storage state = requests[account][requestId];
        remainingClaim = state.remaining;
        terminal = state.forcedTerminal || forceTerminalStatus || remainingClaim == 0;
        if (forceNonTerminalStatus) terminal = false;
        if (statusFault == 3) {
            assembly ("memory-safe") {
                mstore(0, remainingClaim)
                return(0, 32)
            }
        }
        if (statusFault == 4) {
            assembly ("memory-safe") {
                mstore(0, remainingClaim)
                mstore(32, 2)
                return(0, 64)
            }
        }
    }

    function configureClaim(uint256 step, bool zero, bool noProgress) external {
        claimStep = step;
        zeroPayout = zero;
        noNativeProgress = noProgress;
    }

    function setRequestFaults(bool malformed, bool intermediateReceipt, bool terminalReceipt) external {
        requestMalformed = malformed;
        immediateIntermediate = intermediateReceipt;
        immediateTerminal = terminalReceipt;
    }

    function setClaimFault(uint8 value) external {
        claimFault = value;
    }

    function setStatusFault(uint8 value) external {
        statusFault = value;
    }

    function setPostStatusFault(uint8 value) external {
        postStatusFault = value;
    }

    function setTerminalFaults(bool forceBefore, bool forceAfter, bool forceNonterminal) external {
        forceTerminalStatus = forceBefore;
        forceTerminalAfterClaim = forceAfter;
        forceNonTerminalStatus = forceNonterminal;
    }

    function setMutationFaults(bool increaseRemaining, bool burnShares) external {
        increaseRemainingAfterClaim = increaseRemaining;
        burnActiveSharesOnClaim = burnShares;
    }

    function setAttemptReentry(bool value) external {
        attemptReentry = value;
    }

    function setBalanceFault(bool value) external {
        balanceFault = value;
    }

    function setShortBy(uint256 value) external {
        shortBy = value;
    }

    function setDepositFaults(bool zeroShares, uint256 requestShort) external {
        zeroDepositShares = zeroShares;
        requestShortBy = requestShort;
    }

    function setBalanceMutation(uint8 requestMode, uint8 claimMode, address target) external {
        requestBalanceMutation = requestMode;
        claimBalanceMutation = claimMode;
        balanceMutationTarget = target;
    }

    function setCallbacks(address target, bytes calldata requestData, bytes calldata claimData) external {
        callbackTarget = target;
        requestCallbackData = requestData;
        claimCallbackData = claimData;
    }

    function setNextRequestId(uint256 value) external {
        nextRequestId = value;
    }

    function distort(address account, uint256 requestId, uint256 remaining, bool terminal) external {
        requests[account][requestId] = RequestState({remaining: remaining, forcedTerminal: terminal});
    }

    function donateShares(address account, uint256 shares) external {
        _mint(account, shares);
    }

    function confiscateShares(address account, uint256 shares) external {
        _burn(account, shares);
    }

    function balanceOf(address account) public view override(ERC20, IERC20) returns (uint256) {
        if (balanceFault) revert("balance fault");
        return super.balanceOf(account);
    }

    function totalAssets() public view override returns (uint256) {
        return IERC20(asset()).balanceOf(address(this)) - totalPendingReserve;
    }

    function _attemptReentry(bool convert) private {
        bytes memory data = convert
            ? abi.encodeCall(IntermediateSettlement4626.convertIntermediate, (1))
            : abi.encodeCall(IntermediateSettlement4626.claimIntermediate, ());
        (bool ok, bytes memory returned) = msg.sender.call(data);
        reentryBlocked = !ok;
        if (!ok && returned.length >= 4) {
            bytes4 selector;
            assembly ("memory-safe") {
                selector := mload(add(returned, 0x20))
            }
            reentrySelector = selector;
        }
    }
}

contract ISTConverter is IIntermediateConverter {
    ISTToken public immutable input;
    ISTToken public immutable output;
    uint256 public immutable numerator;
    uint256 public immutable denominator;
    uint8 public fault;
    uint256 public shortConsume;
    uint256 public wrongReturnExtra;
    bool public zeroOutput;
    bool public mintInputBack;
    bool public attemptReentry;
    bool public reentryBlocked;
    bytes4 public reentrySelector;
    ISTVenue public mutationVenue;
    bool public mutateVenueShares;
    bool public mutateNativeStatus;
    address public inputMutationTarget;
    address public reportedInputOverride;
    address public reportedOutputOverride;
    bool public restoreNativeStatus;
    uint256 public restoredRemaining;
    bool public restoredTerminal;
    bool public burnChildOutput;
    address public directOutputTarget;
    uint256 public directOutputAmount;

    constructor(ISTToken input_, ISTToken output_, uint256 numerator_, uint256 denominator_) {
        input = input_;
        output = output_;
        numerator = numerator_;
        denominator = denominator_;
    }

    function inputAsset() external view returns (address) {
        return reportedInputOverride == address(0) ? address(input) : reportedInputOverride;
    }

    function outputAsset() external view returns (address) {
        return reportedOutputOverride == address(0) ? address(output) : reportedOutputOverride;
    }

    function convert(uint256 inputUnits, address receiver) external returns (uint256 outputUnits) {
        if (attemptReentry) {
            (bool ok, bytes memory returned) =
                msg.sender.call(abi.encodeCall(IntermediateSettlement4626.convertIntermediate, (1)));
            reentryBlocked = !ok;
            if (!ok && returned.length >= 4) {
                bytes4 selector;
                assembly ("memory-safe") {
                    selector := mload(add(returned, 0x20))
                }
                reentrySelector = selector;
            }
        }
        if (fault == 1) revert("convert fault");
        if (fault == 2) {
            assembly ("memory-safe") {
                mstore8(0, 1)
                return(0, 1)
            }
        }
        if (fault == 3) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        uint256 consumed = shortConsume >= inputUnits ? 0 : inputUnits - shortConsume;
        if (consumed != 0) input.transferFrom(msg.sender, address(this), consumed);
        if (mintInputBack && consumed != 0) input.mint(msg.sender, 1);
        if (inputMutationTarget != address(0)) input.mint(inputMutationTarget, 1);
        if (mutateVenueShares) mutationVenue.confiscateShares(msg.sender, mutationVenue.balanceOf(msg.sender));
        if (mutateNativeStatus) mutationVenue.distort(msg.sender, 1, 1, false);
        if (restoreNativeStatus) mutationVenue.distort(msg.sender, 1, restoredRemaining, restoredTerminal);
        if (burnChildOutput) output.confiscate(msg.sender, 1);
        if (directOutputAmount != 0) output.mint(directOutputTarget, directOutputAmount);
        outputUnits = zeroOutput ? 0 : consumed * numerator / denominator;
        if (outputUnits != 0) output.mint(receiver, outputUnits);
        outputUnits += wrongReturnExtra;
    }

    function configureFault(uint8 fault_, uint256 shortConsume_, uint256 wrongReturnExtra_) external {
        fault = fault_;
        shortConsume = shortConsume_;
        wrongReturnExtra = wrongReturnExtra_;
    }

    function setZeroOutput(bool value) external {
        zeroOutput = value;
    }

    function setMintInputBack(bool value) external {
        mintInputBack = value;
    }

    function setAttemptReentry(bool value) external {
        attemptReentry = value;
    }

    function configureVenueMutation(ISTVenue venue_, bool shares, bool statusMutation) external {
        mutationVenue = venue_;
        mutateVenueShares = shares;
        mutateNativeStatus = statusMutation;
    }

    function setInputMutationTarget(address target) external {
        inputMutationTarget = target;
    }

    function setReportedAssets(address input_, address output_) external {
        reportedInputOverride = input_;
        reportedOutputOverride = output_;
    }

    function configureNativeRestore(ISTVenue venue_, bool enabled, uint256 remaining, bool terminal_) external {
        mutationVenue = venue_;
        restoreNativeStatus = enabled;
        restoredRemaining = remaining;
        restoredTerminal = terminal_;
    }

    function configureOutputMutation(bool burnChild, address directTarget, uint256 directAmount) external {
        burnChildOutput = burnChild;
        directOutputTarget = directTarget;
        directOutputAmount = directAmount;
    }
}

contract ISTRawDeployer {
    function deploy(
        bytes32 familyId,
        uint64 familyVersion,
        address controller,
        address venue,
        address converter,
        address intermediateAsset,
        address terminalAsset,
        uint8 capabilities,
        bytes32 finalityProfileHash
    ) external returns (address) {
        return address(
            new IntermediateSettlement4626(
                familyId,
                familyVersion,
                controller,
                venue,
                converter,
                intermediateAsset,
                terminalAsset,
                capabilities,
                finalityProfileHash
            )
        );
    }
}

contract IntermediateAuthenticatedSharesDerivationEquivalenceTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("intermediate-settlement-test");
    bytes32 internal constant EXTERNAL_KEY_DOMAIN = keccak256("membrane.intermediate-settlement.external-key.v1");
    uint64 internal constant FAMILY_VERSION = 1;
    bytes4 internal constant REENTRANCY_SELECTOR = bytes4(keccak256("ReentrancyGuardReentrantCall()"));
    address internal constant ALICE = address(0xA11CE);
    address internal constant KEEPER = address(0xB0B);
    uint256 internal constant REQUEST_GAS_CEILING = 700_000;
    uint256 internal constant CLAIM_GAS_CEILING = 450_000;
    uint256 internal constant CONVERT_GAS_CEILING = 450_000;
    bytes32 internal constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 internal constant DEPOSIT_TOPIC = keccak256("Deposit(address,address,uint256,uint256)");
    bytes32 internal constant TICKET_OPENED_TOPIC = keccak256(
        "TicketOpened(uint256,address,bytes32,uint8,address,address,address,address,uint256,uint256,uint256,uint256,uint64)"
    );
    bytes32 internal constant INTERMEDIATE_RECEIPT_TOPIC =
        keccak256("IntermediateReceiptRecorded(uint256,address,uint256,uint256)");
    bytes32 internal constant INTERMEDIATE_CONVERSION_TOPIC =
        keccak256("IntermediateConversionRecorded(uint256,address,uint256,uint256,uint256,uint256)");
    bytes32 internal constant TICKET_SETTLED_TOPIC = keccak256("TicketSettled(uint256,uint256,uint256)");
    bytes32 internal constant EXIT_REQUESTED_TOPIC =
        keccak256("ExitRequested(uint256,bytes32,uint256,uint256,uint256,uint256,uint256)");
    bytes32 internal constant INTERMEDIATE_CLAIMED_TOPIC =
        keccak256("IntermediateClaimed(uint256,uint256,address,uint256,uint256,uint256,bool,bool)");
    bytes32 internal constant INTERMEDIATE_CONVERTED_TOPIC =
        keccak256("IntermediateConverted(uint256,address,uint256,uint256,uint256,bool)");
    uint256 internal constant TOTAL_SUPPLY_SLOT = 2;
    uint256 internal constant REQUEST_EPOCH_SLOT = 5;
    uint256 internal constant ACTIVE_TICKET_SLOT = 6;
    uint256 internal constant ACTIVE_EXTERNAL_KEY_SLOT = 7;
    uint256 internal constant ACTIVE_REQUEST_ID_SLOT = 8;
    uint256 internal constant ACTIVE_REMAINING_SLOT = 9;
    uint256 internal constant ACTIVE_OUTSTANDING_SLOT = 10;
    uint256 internal constant PROGRESS_INDEX_SLOT = 11;
    uint256 internal constant REQUEST_USED_SLOT = 12;
    uint8 internal constant OP_SSTORE = 0x55;
    uint8 internal constant OP_LOG3 = 0xa3;
    uint8 internal constant OP_LOG4 = 0xa4;

    ISTToken internal terminalAsset;
    ISTToken internal intermediateAsset;
    ISTVenue internal venue;
    ISTConverter internal converter;
    IntermediateSettlement4626Factory internal factory;
    IntermediateSettlement4626 internal terminal;
    IAsyncExitLedger internal ledger;

    mapping(uint8 phase => bytes32 factsHash) internal callbackFactsHashes;

    struct ConversionSnapshot {
        uint256 childInput;
        uint256 childOutput;
        uint256 controllerInput;
        uint256 controllerOutput;
        uint256 converterInput;
        uint256 converterOutput;
        uint256 allowance;
        uint256 outstanding;
        uint256 activeTicket;
        uint256 remaining;
        bool nativeDone;
        uint256 ledgerConsumed;
        uint256 ledgerTerminal;
        uint256 venueShares;
        uint256 venueReserve;
    }

    function setUp() public {
        terminalAsset = new ISTToken("Terminal Asset", "TERMINAL");
        intermediateAsset = new ISTToken("Intermediate Asset", "INTER");
        venue = new ISTVenue(terminalAsset, intermediateAsset);
        converter = new ISTConverter(intermediateAsset, terminalAsset, 1, 1);
        factory = _newFactory(FAMILY_ID, FAMILY_VERSION);
        terminal = IntermediateSettlement4626(
            factory.createTerminal(
                address(this), address(venue), address(converter), address(intermediateAsset), address(terminalAsset)
            )
        );
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        terminalAsset.mint(address(this), 1_000_000e18);
        terminalAsset.approve(address(terminal), type(uint256).max);
    }

    function callbackConfiscateVenueShare(address venue_, address child, uint256 shares) external {
        require(msg.sender == address(terminalAsset), "token only");
        _captureCallback(0, child, venue_);
        ISTVenue(venue_).confiscateShares(child, shares);
    }

    function captureVenueCallback(uint8 phase, address child, address venue_) external {
        require(msg.sender == venue_, "venue only");
        _captureCallback(phase, child, venue_);
    }

    function captureTokenCallback(uint8 phase, address child, address venue_) external {
        require(msg.sender == address(terminalAsset), "token only");
        _captureCallback(phase, child, venue_);
    }

    function _captureCallback(uint8 phase, address child, address venue_) private {
        IntermediateSettlement4626 observed = IntermediateSettlement4626(child);
        callbackFactsHashes[phase] = _callbackFactsHash(
            observed.authenticatedInnerShares(),
            observed.totalSupply(),
            ISTVenue(venue_).balanceOf(child),
            observed.activeTicketId(),
            observed.activeRemainingClaim(),
            observed.activeOutstandingIntermediate(),
            observed.progressIndex()
        );
    }

    function _callbackFactsHash(
        uint256 authenticated,
        uint256 supply,
        uint256 physical,
        uint256 ticket,
        uint256 remaining,
        uint256 outstanding,
        uint256 progress
    ) private pure returns (bytes32) {
        return keccak256(abi.encode(authenticated, supply, physical, ticket, remaining, outstanding, progress));
    }

    function test_IndependentMeasuredGhostTracksNonOneToOnePendingConversionAndRepeatedCycle() public {
        uint256 ghostActive;
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 firstMinted = terminal.deposit(100e18, address(this));
        uint256 measured = venue.balanceOf(address(terminal)) - beforePhysical;
        assertEq(firstMinted, measured);
        ghostActive += measured;

        terminalAsset.mint(address(venue), 100e18);
        beforePhysical = venue.balanceOf(address(terminal));
        uint256 secondMinted = terminal.deposit(100e18, address(this));
        measured = venue.balanceOf(address(terminal)) - beforePhysical;
        assertEq(secondMinted, measured);
        assertEq(secondMinted, 50e18);
        ghostActive += measured;
        _assertRawAuthenticatedGetter(ghostActive);

        terminalAsset.setCallback(
            true, abi.encodeCall(this.captureTokenCallback, (uint8(3), address(terminal), address(venue)))
        );
        beforePhysical = venue.balanceOf(address(terminal));
        uint256 callbackMinted = terminal.deposit(2e18, address(this));
        measured = venue.balanceOf(address(terminal)) - beforePhysical;
        terminalAsset.setCallback(false, bytes(""));
        assertEq(callbackMinted, measured);
        assertEq(callbackFactsHashes[3], _callbackFactsHash(ghostActive, ghostActive, beforePhysical, 0, 0, 0, 0));
        ghostActive += measured;
        _assertRawAuthenticatedGetter(ghostActive);

        uint256 requestedShares = 60e18;
        uint256 reservedBasis = 55e18;
        venue.setCallbacks(
            address(this),
            abi.encodeCall(this.captureVenueCallback, (uint8(1), address(terminal), address(venue))),
            bytes("")
        );
        beforePhysical = venue.balanceOf(address(terminal));
        (uint256 ticketId, bytes32 externalKey, uint256 requestId) =
            terminal.requestExit(requestedShares, reservedBasis);
        uint256 measuredRetired = beforePhysical - venue.balanceOf(address(terminal));
        assertEq(measuredRetired, requestedShares);
        ghostActive -= measuredRetired;
        _assertRawAuthenticatedGetter(ghostActive);
        bytes32 expectedKey = keccak256(
            abi.encode(EXTERNAL_KEY_DOMAIN, block.chainid, address(terminal), address(venue), requestId, uint256(1))
        );
        assertEq(externalKey, expectedKey);
        assertEq(terminal.activeExternalKey(), expectedKey);
        assertEq(
            callbackFactsHashes[1],
            _callbackFactsHash(ghostActive + measuredRetired, ghostActive + measuredRetired, ghostActive, 0, 0, 0, 0)
        );

        (uint256 ghostRemaining, bool nativeDone) = venue.requests(address(terminal), requestId);
        assertFalse(nativeDone);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.beneficiary, address(this));
        assertEq(facts.externalKey, externalKey);
        assertEq(facts.retiredReceiptUnits, measuredRetired);
        assertEq(facts.reservedPrincipalBasis, reservedBasis);
        assertEq(terminal.activeRemainingClaim(), ghostRemaining);

        beforePhysical = venue.balanceOf(address(terminal));
        uint256 liveMinted = terminal.deposit(40e18, address(this));
        measured = venue.balanceOf(address(terminal)) - beforePhysical;
        assertEq(liveMinted, measured);
        ghostActive += measured;
        _assertRawAuthenticatedGetter(ghostActive);

        venue.configureClaim(ghostRemaining / 2, false, false);
        venue.setCallbacks(
            address(this),
            bytes(""),
            abi.encodeCall(this.captureVenueCallback, (uint8(2), address(terminal), address(venue)))
        );
        uint256 childIntermediateBefore = intermediateAsset.balanceOf(address(terminal));
        (, uint256 observedRequest, uint256 firstReceipt, bool firstTerminal) = terminal.claimIntermediate();
        uint256 measuredReceipt = intermediateAsset.balanceOf(address(terminal)) - childIntermediateBefore;
        assertEq(observedRequest, requestId);
        assertEq(firstReceipt, measuredReceipt);
        assertFalse(firstTerminal);
        (ghostRemaining,) = venue.requests(address(terminal), requestId);
        assertEq(terminal.activeRemainingClaim(), ghostRemaining);
        uint256 ghostOutstanding = measuredReceipt;
        assertEq(terminal.activeOutstandingIntermediate(), ghostOutstanding);
        assertEq(
            callbackFactsHashes[2],
            _callbackFactsHash(
                ghostActive,
                ghostActive,
                venue.balanceOf(address(terminal)),
                ticketId,
                ghostRemaining + measuredReceipt,
                0,
                0
            )
        );
        _assertRawAuthenticatedGetter(ghostActive);

        venue.configureClaim(ghostRemaining, false, false);
        childIntermediateBefore = intermediateAsset.balanceOf(address(terminal));
        (,, uint256 secondReceipt, bool secondTerminal) = terminal.claimIntermediate();
        measuredReceipt = intermediateAsset.balanceOf(address(terminal)) - childIntermediateBefore;
        assertEq(secondReceipt, measuredReceipt);
        assertTrue(secondTerminal);
        ghostOutstanding += measuredReceipt;
        assertEq(terminal.activeRemainingClaim(), 0);
        assertEq(terminal.activeOutstandingIntermediate(), ghostOutstanding);
        _assertRawAuthenticatedGetter(ghostActive);

        uint256 controllerBefore = terminalAsset.balanceOf(address(this));
        (uint256 convertedTicket, uint256 consumed, uint256 returnedReceipt, bool settled) =
            terminal.convertIntermediate(ghostOutstanding);
        uint256 measuredTerminal = terminalAsset.balanceOf(address(this)) - controllerBefore;
        assertEq(convertedTicket, ticketId);
        assertEq(consumed, ghostOutstanding);
        assertEq(returnedReceipt, measuredTerminal);
        assertTrue(settled);
        facts = ledger.ticket(ticketId);
        assertEq(facts.cumulativeIntermediateReceipts, ghostOutstanding);
        assertEq(facts.cumulativeIntermediateConsumed, ghostOutstanding);
        assertEq(facts.cumulativeTerminalReceipts, measuredTerminal);
        assertEq(terminal.activeTicketId(), 0);
        _assertRawAuthenticatedGetter(ghostActive);

        beforePhysical = venue.balanceOf(address(terminal));
        uint256 cycleMinted = terminal.deposit(20e18, address(this));
        measured = venue.balanceOf(address(terminal)) - beforePhysical;
        assertEq(cycleMinted, measured);
        ghostActive += measured;
        beforePhysical = venue.balanceOf(address(terminal));
        terminal.requestExit(cycleMinted, 20e18);
        ghostActive -= beforePhysical - venue.balanceOf(address(terminal));
        _assertRawAuthenticatedGetter(ghostActive);
    }

    function test_DepositRequestAndAuthenticatedViewGuardsHaveIndependentWitnesses() public {
        _deposit(50e18);
        uint256 authenticatedBefore = terminal.authenticatedInnerShares();
        venue.donateShares(address(terminal), 11e18);
        uint256 physicalBefore = venue.balanceOf(address(terminal));
        uint256 minted = terminal.deposit(10e18, address(this));
        uint256 measured = venue.balanceOf(address(terminal)) - physicalBefore;
        assertEq(minted, measured);
        assertEq(terminal.authenticatedInnerShares(), authenticatedBefore + measured);
        assertLt(terminal.authenticatedInnerShares(), venue.balanceOf(address(terminal)));

        (ISTVenue callbackVenue, IntermediateSettlement4626 callbackChild,) = _freshFamily();
        terminalAsset.approve(address(callbackChild), type(uint256).max);
        callbackChild.deposit(20e18, address(this));
        terminalAsset.setCallback(
            true,
            abi.encodeCall(
                this.callbackConfiscateVenueShare, (address(callbackVenue), address(callbackChild), uint256(1e18))
            )
        );
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.InsufficientAuthenticatedBacking.selector, 19e18, 20e18)
        );
        callbackChild.deposit(1e18, address(this));
        terminalAsset.setCallback(false, bytes(""));
        assertEq(callbackVenue.balanceOf(address(callbackChild)), 20e18);

        (ISTVenue zeroVenue, IntermediateSettlement4626 zeroChild,) = _freshFamily();
        terminalAsset.approve(address(zeroChild), type(uint256).max);
        zeroVenue.setDepositFaults(true, 0);
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.InvalidInnerShareDelta.selector, type(uint256).max, 0)
        );
        zeroChild.deposit(1e18, address(this));
        assertEq(terminalAsset.balanceOf(address(zeroChild)), 0);

        (ISTVenue shortVenue, IntermediateSettlement4626 shortChild,) = _freshFamily();
        terminalAsset.approve(address(shortChild), type(uint256).max);
        shortChild.deposit(20e18, address(this));
        shortVenue.setDepositFaults(false, 1e18);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.InvalidInnerShareDelta.selector, 10e18, 9e18));
        shortChild.requestExit(10e18, 10e18);

        (ISTVenue lossVenue, IntermediateSettlement4626 lossChild,) = _freshFamily();
        terminalAsset.approve(address(lossChild), type(uint256).max);
        lossChild.deposit(20e18, address(this));
        lossVenue.confiscateShares(address(lossChild), 1e18);
        assertEq(lossChild.maxDeposit(address(this)), 0);
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.InsufficientAuthenticatedBacking.selector, 19e18, 20e18)
        );
        lossChild.totalAssets();
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.InsufficientAuthenticatedBacking.selector, 19e18, 20e18)
        );
        lossChild.requestExit(10e18, 10e18);

        (ISTVenue openingVenue, IntermediateSettlement4626 openingChild,) = _freshFamily();
        terminalAsset.approve(address(openingChild), type(uint256).max);
        openingChild.deposit(20e18, address(this));
        openingVenue.setTerminalFaults(true, false, false);
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.NativeRequestNotOpened.selector, 1, 10e18, true)
        );
        openingChild.requestExit(10e18, 10e18);
    }

    function test_RequestAndClaimBalanceProvenanceAndProgressGuardsAreIndependent() public {
        (ISTVenue childTerminalVenue, IntermediateSettlement4626 childTerminal,) = _freshFamily();
        terminalAsset.approve(address(childTerminal), type(uint256).max);
        childTerminal.deposit(20e18, address(this));
        childTerminalVenue.setRequestFaults(false, false, true);
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        childTerminal.requestExit(10e18, 10e18);

        (ISTVenue controllerTerminalVenue, IntermediateSettlement4626 controllerTerminal,) = _freshFamily();
        terminalAsset.approve(address(controllerTerminal), type(uint256).max);
        controllerTerminal.deposit(20e18, address(this));
        controllerTerminalVenue.setBalanceMutation(1, 0, address(this));
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        controllerTerminal.requestExit(10e18, 10e18);

        (ISTVenue controllerIntermediateVenue, IntermediateSettlement4626 controllerIntermediate,) = _freshFamily();
        terminalAsset.approve(address(controllerIntermediate), type(uint256).max);
        controllerIntermediate.deposit(20e18, address(this));
        controllerIntermediateVenue.setBalanceMutation(2, 0, address(this));
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        controllerIntermediate.requestExit(10e18, 10e18);

        _deposit(40e18);
        terminal.requestExit(20e18, 20e18);
        venue.distort(address(terminal), 1, 21e18, false);
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.NativeRequestChanged.selector, 20e18, 21e18, false, false)
        );
        terminal.claimIntermediate();
        assertEq(venue.claimCalls(), 0);
        venue.distort(address(terminal), 1, 20e18, false);

        venue.configureClaim(5e18, false, false);
        venue.setMutationFaults(true, false);
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.NativeRemainingIncreased.selector, 20e18, 20e18 + 1)
        );
        terminal.claimIntermediate();
        assertEq(venue.claimCalls(), 0);
        venue.setMutationFaults(false, false);

        intermediateAsset.mint(address(terminal), 1);
        venue.configureClaim(5e18, true, false);
        venue.setBalanceMutation(0, 1, address(0));
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.InvalidAssetDirection.selector, address(intermediateAsset), 1, 0
            )
        );
        terminal.claimIntermediate();
        venue.setBalanceMutation(0, 0, address(0));
        venue.configureClaim(5e18, false, false);
        terminal.claimIntermediate();
        assertEq(terminal.progressIndex(), 1);

        (ISTVenue claimChildTerminalVenue, IntermediateSettlement4626 claimChildTerminal,) = _freshFamily();
        terminalAsset.approve(address(claimChildTerminal), type(uint256).max);
        claimChildTerminal.deposit(20e18, address(this));
        claimChildTerminal.requestExit(10e18, 10e18);
        claimChildTerminalVenue.configureClaim(5e18, false, false);
        claimChildTerminalVenue.setBalanceMutation(0, 2, address(0));
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        claimChildTerminal.claimIntermediate();

        (ISTVenue claimControllerIntermediateVenue, IntermediateSettlement4626 claimControllerIntermediate,) =
            _freshFamily();
        terminalAsset.approve(address(claimControllerIntermediate), type(uint256).max);
        claimControllerIntermediate.deposit(20e18, address(this));
        claimControllerIntermediate.requestExit(10e18, 10e18);
        claimControllerIntermediateVenue.configureClaim(5e18, false, false);
        claimControllerIntermediateVenue.setBalanceMutation(0, 3, address(this));
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        claimControllerIntermediate.claimIntermediate();

        (ISTVenue claimControllerTerminalVenue, IntermediateSettlement4626 claimControllerTerminal,) = _freshFamily();
        terminalAsset.approve(address(claimControllerTerminal), type(uint256).max);
        claimControllerTerminal.deposit(20e18, address(this));
        claimControllerTerminal.requestExit(10e18, 10e18);
        claimControllerTerminalVenue.configureClaim(5e18, false, false);
        claimControllerTerminalVenue.setBalanceMutation(0, 4, address(this));
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        claimControllerTerminal.claimIntermediate();
    }

    function test_ConverterExactDeliveryBindingNativePrestateAndRuntimeErrorsAreIndependent() public {
        _deposit(40e18);
        terminal.requestExit(20e18, 20e18);
        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();

        converter.setReportedAssets(address(terminalAsset), address(0));
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ConverterAssetMismatch.selector,
                IIntermediateConverter.inputAsset.selector,
                address(intermediateAsset),
                address(terminalAsset)
            )
        );
        terminal.convertIntermediate(20e18);
        converter.setReportedAssets(address(0), address(0));

        venue.distort(address(terminal), 1, 1, false);
        converter.configureNativeRestore(venue, true, 0, true);
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.NativeRequestChanged.selector, 0, 1, true, false)
        );
        terminal.convertIntermediate(20e18);
        converter.configureNativeRestore(venue, false, 0, false);
        venue.distort(address(terminal), 1, 0, true);

        terminalAsset.mint(address(terminal), 1);
        converter.setZeroOutput(true);
        converter.configureOutputMutation(true, address(0), 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.InvalidAssetDirection.selector, address(terminalAsset), 1, 0
            )
        );
        terminal.convertIntermediate(20e18);
        converter.setZeroOutput(false);
        converter.configureOutputMutation(false, address(this), 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.InvalidAssetDelta.selector, address(terminalAsset), 20e18, 20e18 + 1
            )
        );
        terminal.convertIntermediate(20e18);

        terminalAsset.setTaxed(true);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.InvalidAssetDelta.selector, address(terminalAsset), 20e18, 20e18 - 1
            )
        );
        terminal.convertIntermediate(20e18);
        terminalAsset.setTaxed(false);
        converter.configureOutputMutation(false, address(0), 0);

        terminalAsset.mint(address(terminal), 1);
        terminalAsset.setSenderSurcharge(true);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.InvalidAssetDelta.selector, address(terminalAsset), 20e18, 20e18 + 1
            )
        );
        terminal.convertIntermediate(20e18);
        terminalAsset.setSenderSurcharge(false);

        bytes32 expectedConverter = terminal.converterRuntimeCodehash();
        vm.etch(address(converter), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ConverterRuntimeChanged.selector, expectedConverter, keccak256(hex"00")
            )
        );
        terminal.convertIntermediate(20e18);

        (ISTVenue claimVenue, IntermediateSettlement4626 claimChild,) = _freshFamily();
        terminalAsset.approve(address(claimChild), type(uint256).max);
        claimChild.deposit(20e18, address(this));
        claimChild.requestExit(10e18, 10e18);
        bytes32 expectedVenue = claimChild.venueRuntimeCodehash();
        vm.etch(address(claimVenue), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.VenueRuntimeChanged.selector, expectedVenue, keccak256(hex"00")
            )
        );
        claimChild.claimIntermediate();

        (, IntermediateSettlement4626 maxDepositChild, ISTConverter maxDepositConverter) = _freshFamily();
        vm.etch(address(maxDepositConverter), hex"00");
        assertEq(maxDepositChild.maxDeposit(address(this)), 0);

        (ISTVenue depositVenue, IntermediateSettlement4626 depositChild,) = _freshFamily();
        terminalAsset.approve(address(depositChild), type(uint256).max);
        expectedVenue = depositChild.venueRuntimeCodehash();
        vm.etch(address(depositVenue), hex"00");
        assertEq(depositChild.maxDeposit(address(this)), 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.VenueRuntimeChanged.selector, expectedVenue, keccak256(hex"00")
            )
        );
        depositChild.deposit(1e18, address(this));
    }

    function test_EventAndInstructionOrderForDepositRequestClaimAndConversion() public {
        if (!vm.envOr("INTERMEDIATE_AUTH_ORDER_TRACE", false)) return;

        vm.recordLogs();
        vm.startDebugTraceRecording();
        terminal.deposit(100e18, address(this));
        Vm.DebugStep[] memory depositTrace = vm.stopAndReturnDebugTraceRecording();
        _assertRightsTrace(depositTrace, OP_LOG3, "deposit");
        _assertNoSlotWrite(depositTrace, REQUEST_EPOCH_SLOT, "deposit former mirror slot");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertLt(
            _findLog(logs, address(venue), TRANSFER_TOPIC, 0), _findLog(logs, address(terminal), TRANSFER_TOPIC, 0)
        );
        assertLt(
            _findLog(logs, address(terminal), TRANSFER_TOPIC, 0), _findLog(logs, address(terminal), DEPOSIT_TOPIC, 0)
        );

        vm.recordLogs();
        vm.startDebugTraceRecording();
        (uint256 ticketId,, uint256 requestId) = terminal.requestExit(60e18, 55e18);
        Vm.DebugStep[] memory requestTrace = vm.stopAndReturnDebugTraceRecording();
        _assertRightsTrace(requestTrace, OP_LOG4, "request");
        _assertRequestStateBeforeAnnouncement(requestTrace, requestId, 1);
        logs = vm.getRecordedLogs();
        assertLt(
            _findLog(logs, address(venue), TRANSFER_TOPIC, 0), _findLog(logs, address(ledger), TICKET_OPENED_TOPIC, 0)
        );
        assertLt(
            _findLog(logs, address(ledger), TICKET_OPENED_TOPIC, 0),
            _findLog(logs, address(terminal), TRANSFER_TOPIC, 0)
        );
        assertLt(
            _findLog(logs, address(terminal), TRANSFER_TOPIC, 0),
            _findLog(logs, address(terminal), EXIT_REQUESTED_TOPIC, 0)
        );

        venue.configureClaim(60e18, false, false);
        vm.recordLogs();
        vm.startDebugTraceRecording();
        terminal.claimIntermediate();
        Vm.DebugStep[] memory claimTrace = vm.stopAndReturnDebugTraceRecording();
        _assertNoRightsWrite(claimTrace, "claim");
        _assertClaimStateBeforeAnnouncement(claimTrace, address(terminal), true);
        logs = vm.getRecordedLogs();
        assertLt(
            _findLog(logs, address(intermediateAsset), TRANSFER_TOPIC, 0),
            _findLog(logs, address(ledger), INTERMEDIATE_RECEIPT_TOPIC, 0)
        );
        assertLt(
            _findLog(logs, address(ledger), INTERMEDIATE_RECEIPT_TOPIC, 0),
            _findLog(logs, address(terminal), INTERMEDIATE_CLAIMED_TOPIC, 0)
        );

        vm.recordLogs();
        vm.startDebugTraceRecording();
        terminal.convertIntermediate(terminal.activeOutstandingIntermediate());
        Vm.DebugStep[] memory convertTrace = vm.stopAndReturnDebugTraceRecording();
        _assertNoRightsWrite(convertTrace, "convert");
        _assertConversionClearBeforeAnnouncement(convertTrace);
        logs = vm.getRecordedLogs();
        assertLt(
            _findLog(logs, address(ledger), INTERMEDIATE_CONVERSION_TOPIC, 0),
            _findLog(logs, address(terminalAsset), TRANSFER_TOPIC, 1)
        );
        assertLt(
            _findLog(logs, address(terminalAsset), TRANSFER_TOPIC, 1),
            _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0)
        );
        assertLt(
            _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0),
            _findLog(logs, address(terminal), INTERMEDIATE_CONVERTED_TOPIC, 0)
        );
        assertEq(uint8(ledger.ticket(ticketId).state), uint8(IAsyncExitLedger.State.SETTLED));

        (ISTVenue zeroVenue, IntermediateSettlement4626 zeroChild,) = _freshFamily();
        terminalAsset.approve(address(zeroChild), type(uint256).max);
        zeroChild.deposit(10e18, address(this));
        zeroChild.requestExit(10e18, 10e18);
        zeroVenue.configureClaim(10e18, true, false);
        IAsyncExitLedger zeroLedger = IAsyncExitLedger(zeroChild.asyncExitLedger());
        vm.recordLogs();
        vm.startDebugTraceRecording();
        zeroChild.claimIntermediate();
        Vm.DebugStep[] memory zeroClaimTrace = vm.stopAndReturnDebugTraceRecording();
        _assertClaimStateBeforeAnnouncement(zeroClaimTrace, address(zeroChild), false);
        uint256 zeroAnnouncement =
            _findLastTraceOpcode(zeroClaimTrace, address(zeroChild), OP_LOG4, "zero claim announcement");
        _assertSlotWriteBeforeAt(
            zeroClaimTrace, address(zeroChild), ACTIVE_TICKET_SLOT, zeroAnnouncement, "zero claim ticket clear"
        );
        _assertSlotWriteBeforeAt(
            zeroClaimTrace, address(zeroChild), ACTIVE_EXTERNAL_KEY_SLOT, zeroAnnouncement, "zero claim key clear"
        );
        _assertSlotWriteBeforeAt(
            zeroClaimTrace, address(zeroChild), ACTIVE_REQUEST_ID_SLOT, zeroAnnouncement, "zero claim request clear"
        );
        logs = vm.getRecordedLogs();
        assertLt(
            _findLog(logs, address(zeroLedger), TICKET_SETTLED_TOPIC, 0),
            _findLog(logs, address(zeroChild), INTERMEDIATE_CLAIMED_TOPIC, 0)
        );
        assertEq(zeroChild.activeTicketId(), 0);
        assertEq(zeroChild.activeRemainingClaim(), 0);
        assertEq(zeroChild.activeOutstandingIntermediate(), 0);
    }

    function test_Create2ProvenancePredictionBindingAndLookalikes() public {
        ISTVenue secondVenue = new ISTVenue(terminalAsset, intermediateAsset);
        address predicted = factory.predictTerminal(
            address(this), address(secondVenue), address(converter), address(intermediateAsset), address(terminalAsset)
        );
        address child = factory.createTerminal(
            address(this), address(secondVenue), address(converter), address(intermediateAsset), address(terminalAsset)
        );
        bytes32 hash = factory.configurationHash(
            address(this), address(secondVenue), address(converter), address(intermediateAsset), address(terminalAsset)
        );
        assertEq(child, predicted);
        assertEq(factory.terminalFor(hash), child);
        assertEq(factory.terminalRuntimeCodehash(child), child.codehash);
        assertTrue(factory.isFactoryTerminal(child));
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626Factory.TerminalAlreadyExists.selector, hash, child)
        );
        factory.createTerminal(
            address(this), address(secondVenue), address(converter), address(intermediateAsset), address(terminalAsset)
        );

        IIntermediateSettlement4626.Binding memory facts = IntermediateSettlement4626(child).binding();
        assertEq(IAsyncExitLedger(facts.asyncExitLedger).vault(), child);
        assertEq(facts.venueRuntimeCodehash, address(secondVenue).codehash);
        assertEq(facts.converterRuntimeCodehash, address(converter).codehash);
        assertTrue(IntermediateSettlement4626(child).conforms(facts));

        IntermediateSettlement4626Factory foreign = _newFactory(FAMILY_ID, FAMILY_VERSION);
        address foreignChild = foreign.createTerminal(
            address(this), address(venue), address(converter), address(intermediateAsset), address(terminalAsset)
        );
        ISTRawDeployer raw = new ISTRawDeployer();
        address lookalike = raw.deploy(
            FAMILY_ID,
            FAMILY_VERSION,
            address(this),
            address(venue),
            address(converter),
            address(intermediateAsset),
            address(terminalAsset),
            factory.capabilities(),
            factory.finalityProfileHash()
        );
        assertFalse(factory.isFactoryTerminal(foreignChild));
        assertFalse(factory.isFactoryTerminal(lookalike));
    }

    function test_ExactAbisCapabilitiesAndAssetBindingsArePinned() public view {
        assertEq(IIntermediateSettlementVenue.request.selector, bytes4(keccak256("request(uint256)")));
        assertEq(IIntermediateSettlementVenue.claim.selector, bytes4(keccak256("claim(uint256,address)")));
        assertEq(IIntermediateSettlementVenue.status.selector, bytes4(keccak256("status(address,uint256)")));
        assertEq(IIntermediateConverter.inputAsset.selector, bytes4(keccak256("inputAsset()")));
        assertEq(IIntermediateConverter.outputAsset.selector, bytes4(keccak256("outputAsset()")));
        assertEq(IIntermediateConverter.convert.selector, bytes4(keccak256("convert(uint256,address)")));
        assertEq(terminal.capabilities(), 0x01);
        assertEq(terminal.bridgeAsset(), address(0));
        assertEq(terminal.intermediateAsset(), address(intermediateAsset));
        assertEq(terminal.terminalAsset(), address(terminalAsset));
        assertEq(converter.numerator(), 1);
        assertEq(converter.denominator(), 1);
        assertEq(
            terminal.finalityProfileHash(),
            keccak256(
                "membrane.intermediate-settlement.request(uint256):(uint256).claim(uint256,address).status(address,uint256):(uint256,bool).converter.inputAsset().outputAsset().convert(uint256,address):(uint256).native-terminal.all-outstanding.wrapper-only-native-progress.direct-immutable-fixed-policy.v1"
            )
        );
    }

    function test_ConstructorRejectsWrongConverterAssetsAndIdenticalAssets() public {
        ISTRawDeployer raw = new ISTRawDeployer();
        ISTConverter wrong = new ISTConverter(terminalAsset, intermediateAsset, 1, 1);
        uint8 caps = factory.capabilities();
        bytes32 profile = factory.finalityProfileHash();
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ConverterAssetMismatch.selector,
                IIntermediateConverter.inputAsset.selector,
                address(intermediateAsset),
                address(terminalAsset)
            )
        );
        raw.deploy(
            FAMILY_ID,
            FAMILY_VERSION,
            address(this),
            address(venue),
            address(wrong),
            address(intermediateAsset),
            address(terminalAsset),
            caps,
            profile
        );

        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.IdenticalAssets.selector, address(terminalAsset))
        );
        raw.deploy(
            FAMILY_ID,
            FAMILY_VERSION,
            address(this),
            address(venue),
            address(wrong),
            address(terminalAsset),
            address(terminalAsset),
            caps,
            profile
        );
    }

    function test_ControllerOnlyNontransferabilityExactRetirementAndOneLiveTicket() public {
        terminalAsset.mint(ALICE, 10e18);
        vm.startPrank(ALICE);
        terminalAsset.approve(address(terminal), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(1e18, ALICE);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1e18, 1e18);
        vm.stopPrank();

        _deposit(100e18);
        vm.expectRevert(IntermediateSettlement4626.SharesNotTransferable.selector);
        terminal.transfer(ALICE, 1);
        vm.expectRevert(IntermediateSettlement4626.SharesNotTransferable.selector);
        terminal.approve(ALICE, 1);

        (uint256 ticketId,, uint256 requestId) = terminal.requestExit(40e18, 35e18);
        assertEq(venue.balanceOf(address(terminal)), 60e18);
        assertEq(terminal.totalSupply(), 60e18);
        assertEq(terminal.authenticatedInnerShares(), 60e18);
        assertEq(terminal.activeTicketId(), ticketId);
        assertEq(terminal.activeRequestId(), requestId);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.intermediateAsset, address(intermediateAsset));
        assertEq(facts.retiredReceiptUnits, 40e18);
        assertEq(facts.reservedPrincipalBasis, 35e18);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.ActiveRequest.selector, ticketId));
        terminal.requestExit(1, 1);
    }

    function test_StartLeavesEveryAssetBalanceUnchangedAndRejectsImmediateWork() public {
        _deposit(30e18);
        uint256 childTerminal = terminalAsset.balanceOf(address(terminal));
        uint256 childIntermediate = intermediateAsset.balanceOf(address(terminal));
        uint256 controllerTerminal = terminalAsset.balanceOf(address(this));
        uint256 controllerIntermediate = intermediateAsset.balanceOf(address(this));
        terminal.requestExit(10e18, 10e18);
        assertEq(terminalAsset.balanceOf(address(terminal)), childTerminal);
        assertEq(intermediateAsset.balanceOf(address(terminal)), childIntermediate);
        assertEq(terminalAsset.balanceOf(address(this)), controllerTerminal);
        assertEq(intermediateAsset.balanceOf(address(this)), controllerIntermediate);

        (ISTVenue second, IntermediateSettlement4626 secondChild,) = _freshFamily();
        terminalAsset.approve(address(secondChild), type(uint256).max);
        secondChild.deposit(10e18, address(this));
        second.setRequestFaults(false, true, false);
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        secondChild.requestExit(10e18, 10e18);
        assertEq(second.balanceOf(address(secondChild)), 10e18);
    }

    function test_PartialClaimsRequireFinalityThenOneAggregateConversionSettlesExactlyOnce() public {
        _deposit(100e18);
        terminal.requestExit(60e18, 55e18);
        venue.configureClaim(20e18, false, false);

        vm.prank(KEEPER);
        (,,, bool nativeDone) = terminal.claimIntermediate();
        assertFalse(nativeDone);
        assertEq(terminal.activeOutstandingIntermediate(), 20e18);
        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.NativeNotTerminal.selector, 1, 40e18));
        terminal.convertIntermediate(20e18);

        terminal.claimIntermediate();
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.NativeNotTerminal.selector, 1, 20e18));
        terminal.convertIntermediate(40e18);
        (,,, nativeDone) = terminal.claimIntermediate();
        assertTrue(nativeDone);
        assertEq(terminal.activeTicketId(), 1);
        assertTrue(terminal.nativeTerminal());
        assertEq(terminal.activeOutstandingIntermediate(), 60e18);

        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.IntermediateMustConsumeAll.selector, 20e18, 60e18)
        );
        terminal.convertIntermediate(20e18);
        (,,, bool settled) = terminal.convertIntermediate(60e18);
        assertTrue(settled);
        assertEq(terminal.activeTicketId(), 0);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(facts.cumulativeIntermediateReceipts, 60e18);
        assertEq(facts.cumulativeIntermediateConsumed, 60e18);
        assertEq(facts.cumulativeTerminalReceipts, 60e18);
        assertEq(facts.realizedYield, 5e18);
        assertEq(facts.realizedLoss, 0);
        vm.expectRevert(IntermediateSettlement4626.NoActiveRequest.selector);
        terminal.convertIntermediate(1);
    }

    function test_ZeroIntermediateAndZeroTerminalOutputAreObjectiveLossProgress() public {
        _deposit(80e18);
        terminal.requestExit(40e18, 40e18);
        venue.configureClaim(20e18, true, false);
        terminal.claimIntermediate();
        (,,, bool terminalState) = terminal.claimIntermediate();
        assertTrue(terminalState);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(ledger.ticket(1).realizedLoss, 40e18);

        _deposit(40e18);
        terminal.requestExit(20e18, 20e18);
        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();
        converter.setZeroOutput(true);
        (,,, bool settled) = terminal.convertIntermediate(20e18);
        assertTrue(settled);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(2);
        assertEq(facts.cumulativeTerminalReceipts, 0);
        assertEq(facts.realizedLoss, 20e18);
    }

    function test_FixedPolicyGainLossAndSplitFlooringAttackIsRejected() public {
        (ISTVenue gainVenue, IntermediateSettlement4626 gainChild,) = _freshFamilyWithRate(2, 1);
        terminalAsset.approve(address(gainChild), type(uint256).max);
        gainChild.deposit(20e18, address(this));
        gainChild.requestExit(10e18, 10e18);
        gainVenue.configureClaim(10e18, false, false);
        gainChild.claimIntermediate();
        gainChild.convertIntermediate(10e18);
        assertEq(IAsyncExitLedger(gainChild.asyncExitLedger()).ticket(1).realizedYield, 10e18);

        (ISTVenue lossVenue, IntermediateSettlement4626 lossChild,) = _freshFamilyWithRate(1, 2);
        terminalAsset.approve(address(lossChild), type(uint256).max);
        lossChild.deposit(4, address(this));
        lossChild.requestExit(2, 2);
        lossVenue.configureClaim(2, false, false);
        lossChild.claimIntermediate();
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.IntermediateMustConsumeAll.selector, 1, 2));
        lossChild.convertIntermediate(1);
        assertEq(lossChild.activeOutstandingIntermediate(), 2);
        (,,, bool settled) = lossChild.convertIntermediate(2);
        assertTrue(settled);
        IAsyncExitLedger.Ticket memory lossFacts = IAsyncExitLedger(lossChild.asyncExitLedger()).ticket(1);
        assertEq(lossFacts.cumulativeTerminalReceipts, 1);
        assertEq(lossFacts.realizedLoss, 1);
    }

    function test_DonationsAreInert() public {
        _deposit(50e18);
        terminalAsset.mint(address(terminal), 7e18);
        intermediateAsset.mint(address(terminal), 9e18);
        venue.donateShares(address(terminal), 11e18);
        assertEq(terminal.totalAssets(), venue.previewRedeem(50e18));
        terminal.requestExit(20e18, 20e18);
        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();
        terminal.convertIntermediate(terminal.activeOutstandingIntermediate());
        assertEq(terminalAsset.balanceOf(address(terminal)), 7e18);
        assertEq(intermediateAsset.balanceOf(address(terminal)), 9e18);
        assertEq(terminal.authenticatedInnerShares(), 30e18);
    }

    function test_ActiveNavAndLiveDepositPricingIgnorePendingReserveAcrossEveryStage() public {
        _deposit(100e18);
        assertEq(terminal.totalAssets(), 100e18);
        terminal.requestExit(60e18, 60e18);
        assertEq(venue.totalPendingReserve(), 60e18);
        assertEq(terminal.totalAssets(), 40e18);
        assertEq(terminal.convertToAssets(40e18), 40e18);

        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();
        assertEq(venue.totalPendingReserve(), 40e18);
        assertEq(terminal.totalAssets(), 40e18);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.NativeNotTerminal.selector, 1, 40e18));
        terminal.convertIntermediate(20e18);
        assertEq(terminal.totalAssets(), 40e18);

        uint256 minted = terminal.deposit(20e18, address(this));
        assertEq(minted, 20e18);
        assertEq(terminal.totalSupply(), 60e18);
        assertEq(terminal.totalAssets(), 60e18);

        terminal.claimIntermediate();
        assertEq(venue.totalPendingReserve(), 20e18);
        assertEq(terminal.totalAssets(), 60e18);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.NativeNotTerminal.selector, 1, 20e18));
        terminal.convertIntermediate(40e18);
        terminal.claimIntermediate();
        assertTrue(terminal.nativeTerminal());
        assertEq(venue.totalPendingReserve(), 0);
        assertEq(terminal.totalAssets(), 60e18);
        terminal.convertIntermediate(60e18);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.totalAssets(), 60e18);
        assertEq(terminal.convertToAssets(60e18), 60e18);
    }

    function test_StatusContradictionsNoProgressAndMalformedCallsRollbackAtomically() public {
        _deposit(30e18);
        terminal.requestExit(30e18, 30e18);
        venue.configureClaim(10e18, false, true);
        uint256 intermediateBefore = intermediateAsset.balanceOf(address(terminal));
        vm.expectRevert(IntermediateSettlement4626.NoObjectiveProgress.selector);
        terminal.claimIntermediate();
        _assertLiveRollback(30e18, 0, intermediateBefore);

        venue.configureClaim(10e18, false, false);
        venue.setTerminalFaults(false, true, false);
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.InvalidNativeTerminalState.selector, 20e18, true)
        );
        terminal.claimIntermediate();
        venue.setTerminalFaults(false, false, false);
        _assertLiveRollback(30e18, 0, intermediateBefore);

        venue.setStatusFault(4);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.MalformedBool.selector, IIntermediateSettlementVenue.status.selector, 2
            )
        );
        terminal.claimIntermediate();
        venue.setStatusFault(0);

        venue.setClaimFault(2);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.MalformedReturn.selector, IIntermediateSettlementVenue.claim.selector, 32
            )
        );
        terminal.claimIntermediate();
        venue.setClaimFault(3);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ExternalCallFailed.selector, IIntermediateSettlementVenue.claim.selector
            )
        );
        terminal.claimIntermediate{gas: 500_000}();
        venue.setClaimFault(0);
        _assertLiveRollback(30e18, 0, intermediateBefore);
    }

    function test_ConverterShortConsumptionWrongReturnMalformedGasRebaseAndAllowanceRollback() public {
        _deposit(40e18);
        terminal.requestExit(40e18, 40e18);
        venue.configureClaim(40e18, false, false);
        terminal.claimIntermediate();
        ConversionSnapshot memory before_ = _conversionSnapshot();

        converter.configureFault(0, 1, 0);
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        terminal.convertIntermediate(40e18);
        _assertConversionRollback(before_);

        converter.configureFault(0, 0, 1);
        vm.expectPartialRevert(IntermediateSettlement4626.ConverterReturnMismatch.selector);
        terminal.convertIntermediate(40e18);
        _assertConversionRollback(before_);

        converter.configureFault(2, 0, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.MalformedReturn.selector, IIntermediateConverter.convert.selector, 1
            )
        );
        terminal.convertIntermediate(40e18);
        _assertConversionRollback(before_);
        converter.configureFault(3, 0, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ExternalCallFailed.selector, IIntermediateConverter.convert.selector
            )
        );
        terminal.convertIntermediate{gas: 500_000}(40e18);
        _assertConversionRollback(before_);

        converter.configureFault(0, 0, 0);
        converter.setMintInputBack(true);
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        terminal.convertIntermediate(40e18);
        converter.setMintInputBack(false);
        _assertConversionRollback(before_);

        converter.setInputMutationTarget(address(this));
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        terminal.convertIntermediate(40e18);
        converter.setInputMutationTarget(address(0));
        _assertConversionRollback(before_);

        intermediateAsset.setStickyAllowance(true, true);
        vm.expectPartialRevert(IntermediateSettlement4626.LingeringConverterAllowance.selector);
        terminal.convertIntermediate(40e18);
        intermediateAsset.setStickyAllowance(false, false);
        assertEq(intermediateAsset.allowance(address(terminal), address(converter)), 0);
        _assertConversionRollback(before_);
    }

    function test_ConverterCannotMutateVenueSharesOrNativeStatus() public {
        _deposit(100e18);
        terminal.requestExit(40e18, 40e18);
        venue.configureClaim(40e18, false, false);
        terminal.claimIntermediate();
        ConversionSnapshot memory before_ = _conversionSnapshot();

        converter.configureVenueMutation(venue, true, false);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.InvalidInnerShareDelta.selector, 60e18, 0));
        terminal.convertIntermediate(40e18);
        _assertConversionRollback(before_);

        converter.configureVenueMutation(venue, false, true);
        vm.expectRevert(
            abi.encodeWithSelector(IntermediateSettlement4626.NativeRequestChanged.selector, 0, 1, true, false)
        );
        terminal.convertIntermediate(40e18);
        _assertConversionRollback(before_);

        converter.configureVenueMutation(venue, false, false);
        terminal.convertIntermediate(40e18);
    }

    function test_ActiveShareMutationRollsBackAndPreexistingLossCannotBlockRecovery() public {
        _deposit(100e18);
        terminal.requestExit(40e18, 40e18);
        venue.configureClaim(40e18, false, false);
        venue.setMutationFaults(false, true);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.InvalidInnerShareDelta.selector, 60e18, 0));
        terminal.claimIntermediate();
        assertEq(venue.balanceOf(address(terminal)), 60e18);

        venue.setMutationFaults(false, false);
        venue.confiscateShares(address(terminal), 60e18);
        terminal.claimIntermediate();
        terminal.convertIntermediate(40e18);
        assertEq(uint8(ledger.ticket(1).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(terminal.authenticatedInnerShares(), 60e18);
        assertEq(venue.balanceOf(address(terminal)), 0);
    }

    function test_TaxedForwardingAndExecutableVenueConverterReentryRollback() public {
        venue.setAttemptReentry(true);
        _deposit(30e18);
        terminal.requestExit(30e18, 30e18);
        assertTrue(venue.reentryBlocked());
        assertEq(venue.reentrySelector(), REENTRANCY_SELECTOR);
        venue.configureClaim(30e18, false, false);
        terminal.claimIntermediate();
        assertTrue(venue.reentryBlocked());
        assertEq(venue.reentrySelector(), REENTRANCY_SELECTOR);

        converter.setAttemptReentry(true);
        terminalAsset.setTaxed(true);
        vm.expectPartialRevert(IntermediateSettlement4626.InvalidAssetDelta.selector);
        terminal.convertIntermediate(30e18);
        assertEq(terminal.activeOutstandingIntermediate(), 30e18);
        assertEq(ledger.ticket(1).cumulativeIntermediateConsumed, 0);
        terminalAsset.setTaxed(false);
        terminalAsset.setCallback(true, abi.encodeCall(IntermediateSettlement4626.claimIntermediate, ()));
        terminal.convertIntermediate(30e18);
        assertTrue(converter.reentryBlocked());
        assertEq(converter.reentrySelector(), REENTRANCY_SELECTOR);
        assertFalse(terminalAsset.callbackSucceeded());
        assertEq(terminalAsset.callbackRevertSelector(), REENTRANCY_SELECTOR);
    }

    function test_RequestReplayAndRuntimeCodehashMutationCloseExecution() public {
        _deposit(40e18);
        terminal.requestExit(20e18, 20e18);
        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();
        terminal.convertIntermediate(20e18);
        _deposit(20e18);
        venue.setNextRequestId(1);
        vm.expectRevert(abi.encodeWithSelector(IntermediateSettlement4626.NativeRequestAlreadyUsed.selector, 1));
        terminal.requestExit(20e18, 20e18);

        bytes32 expectedConverter = terminal.converterRuntimeCodehash();
        vm.etch(address(converter), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ConverterRuntimeChanged.selector,
                expectedConverter,
                address(converter).codehash
            )
        );
        terminal.requestExit(1, 1);
    }

    function test_VenueRuntimeAndInitcodeStoreMutationCloseTheirSurfaces() public {
        bytes32 expectedVenue = terminal.venueRuntimeCodehash();
        vm.etch(address(venue), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.VenueRuntimeChanged.selector, expectedVenue, address(venue).codehash
            )
        );
        terminal.requestExit(1, 1);

        address tail = factory.initCodeStoreTail();
        vm.etch(tail, hex"00");
        vm.expectPartialRevert(IntermediateSettlement4626Factory.InvalidInitCodeStore.selector);
        factory.predictTerminal(
            address(this), address(venue), address(converter), address(intermediateAsset), address(terminalAsset)
        );
    }

    function test_RequestAndOpeningStatusMalformedOrGasGriefedRollBack() public {
        _deposit(20e18);
        venue.setRequestFaults(true, false, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.MalformedReturn.selector, IIntermediateSettlementVenue.request.selector, 1
            )
        );
        terminal.requestExit(10e18, 10e18);
        assertEq(venue.balanceOf(address(terminal)), 20e18);
        assertEq(terminal.totalSupply(), 20e18);

        venue.setRequestFaults(false, false, false);
        venue.setStatusFault(2);
        vm.expectRevert(
            abi.encodeWithSelector(
                IntermediateSettlement4626.ExternalCallFailed.selector, IIntermediateSettlementVenue.status.selector
            )
        );
        terminal.requestExit{gas: 500_000}(10e18, 10e18);
        assertEq(venue.balanceOf(address(terminal)), 20e18);
        assertEq(terminal.activeTicketId(), 0);
    }

    function testFuzz_FullWidthBasisConservation(uint256 basis, uint96 rawShares, bool zeroOutput) public {
        uint256 shares = bound(uint256(rawShares), 1, 1e30);
        terminalAsset.mint(address(this), shares);
        _deposit(shares);
        terminal.requestExit(shares, basis);
        venue.configureClaim(shares, false, false);
        terminal.claimIntermediate();
        converter.setZeroOutput(zeroOutput);
        terminal.convertIntermediate(shares);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        uint256 receipts = zeroOutput ? 0 : shares;
        assertEq(facts.cumulativeTerminalReceipts, receipts);
        if (receipts >= basis) {
            assertEq(facts.realizedYield, receipts - basis);
            assertEq(facts.realizedLoss, 0);
        } else {
            assertEq(facts.realizedYield, 0);
            assertEq(facts.realizedLoss, basis - receipts);
        }
    }

    function testFuzz_ClaimPartitionEquivalentWithOneAggregateConversion(uint96 rawShares, uint96 rawClaim) public {
        uint256 shares = bound(uint256(rawShares), 2, 1e24);
        uint256 minimumPart = (shares + 31) / 32;
        uint256 claimPart = bound(uint256(rawClaim), minimumPart, shares);
        _deposit(shares);
        terminal.requestExit(shares, shares);
        venue.configureClaim(claimPart, false, false);
        while (!terminal.nativeTerminal()) terminal.claimIntermediate();
        terminal.convertIntermediate(shares);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(facts.cumulativeIntermediateReceipts, shares);
        assertEq(facts.cumulativeIntermediateConsumed, shares);
        assertEq(facts.cumulativeTerminalReceipts, shares);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 0);
    }

    function test_GasAndBytecodeInitcodeLimits() public {
        assertLt(address(terminal).code.length, 24_576);
        assertLt(address(factory).code.length, 24_576);
        assertLt(factory.childCreationCodeLength() + 9 * 32, 49_152);
        bytes memory headCode = factory.initCodeStore().code;
        bytes memory tailCode = factory.initCodeStoreTail().code;
        assertLt(headCode.length, 24_576);
        assertLt(tailCode.length, 24_576);
        assertEq(uint8(headCode[0]), 0);
        assertEq(uint8(tailCode[0]), 0);
        assertEq(headCode.length, factory.initCodeStorePayloadLength() + 1);
        assertEq(tailCode.length, factory.initCodeStoreTailPayloadLength() + 1);
        assertEq(factory.initCodeStore().codehash, factory.initCodeStoreCodehash());
        assertEq(factory.initCodeStoreTail().codehash, factory.initCodeStoreTailCodehash());
        bytes memory reconstructed =
            bytes.concat(_slice(headCode, 1, headCode.length - 1), _slice(tailCode, 1, tailCode.length - 1));
        assertEq(reconstructed.length, factory.childCreationCodeLength());
        assertEq(keccak256(reconstructed), factory.childCreationCodeHash());
        assertEq(keccak256(reconstructed), keccak256(type(IntermediateSettlement4626).creationCode));

        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(terminalAsset));
        uint256 beforeGas = gasleft();
        _deposit(100e18);
        uint256 depositGas = beforeGas - gasleft();
        emit log_named_uint("Intermediate settlement cold deposit gas", depositGas);

        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        beforeGas = gasleft();
        terminal.requestExit(100e18, 100e18);
        uint256 requestGas = beforeGas - gasleft();
        emit log_named_uint("Intermediate settlement cold request gas", requestGas);
        assertLt(requestGas, REQUEST_GAS_CEILING);

        venue.configureClaim(50e18, false, false);
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        beforeGas = gasleft();
        terminal.claimIntermediate();
        uint256 claimGas = beforeGas - gasleft();
        emit log_named_uint("Intermediate settlement cold claim gas", claimGas);
        assertLt(claimGas, CLAIM_GAS_CEILING);

        terminal.claimIntermediate();

        vm.cool(address(terminal));
        vm.cool(address(converter));
        vm.cool(address(ledger));
        beforeGas = gasleft();
        terminal.convertIntermediate(100e18);
        uint256 convertGas = beforeGas - gasleft();
        emit log_named_uint("Intermediate settlement cold conversion gas", convertGas);
        assertLt(convertGas, CONVERT_GAS_CEILING);
    }

    function _assertRawAuthenticatedGetter(uint256 expected) private view {
        (bool ok, bytes memory returned) = address(terminal)
            .staticcall(abi.encodeWithSelector(IIntermediateSettlement4626.authenticatedInnerShares.selector));
        assertTrue(ok);
        assertEq(returned.length, 32);
        assertEq(abi.decode(returned, (uint256)), expected);
        assertEq(terminal.totalSupply(), expected);
        assertEq(terminal.balanceOf(address(this)), expected);
    }

    function _findLog(Vm.Log[] memory logs, address emitter, bytes32 topic0, uint256 occurrence)
        private
        pure
        returns (uint256 index)
    {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic0) {
                if (seen == occurrence) return i;
                ++seen;
            }
        }
        revert("expected log not found");
    }

    function _assertRightsTrace(Vm.DebugStep[] memory trace, uint8 announcementOpcode, string memory context)
        private
        view
    {
        uint256 supplyWrite = type(uint256).max;
        uint256 transferLog = type(uint256).max;
        uint256 announcement = type(uint256).max;
        uint256 supplyWrites;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length != 0 && step.stack[0] == TOTAL_SUPPLY_SLOT) {
                ++supplyWrites;
                supplyWrite = i;
            }
            if (step.opcode == OP_LOG3) {
                if (transferLog == type(uint256).max) transferLog = i;
                else if (announcementOpcode == OP_LOG3) announcement = i;
            }
            if (announcementOpcode == OP_LOG4 && step.opcode == OP_LOG4) announcement = i;
        }
        assertEq(supplyWrites, 1, string.concat(context, " supply writes"));
        assertNotEq(transferLog, type(uint256).max, string.concat(context, " Transfer"));
        assertNotEq(announcement, type(uint256).max, string.concat(context, " announcement"));
        assertLt(supplyWrite, transferLog, string.concat(context, " supply before Transfer"));
        assertLt(transferLog, announcement, string.concat(context, " Transfer before announcement"));
    }

    function _assertNoRightsWrite(Vm.DebugStep[] memory trace, string memory context) private view {
        uint256 supplyWrites;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal) || step.opcode != OP_SSTORE || step.stack.length == 0) continue;
            if (step.stack[0] == TOTAL_SUPPLY_SLOT) ++supplyWrites;
        }
        assertEq(supplyWrites, 0, string.concat(context, " supply writes"));
    }

    function _assertNoSlotWrite(Vm.DebugStep[] memory trace, uint256 slot, string memory context) private view {
        uint256 writes;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (
                step.contractAddr == address(terminal) && step.opcode == OP_SSTORE && step.stack.length != 0
                    && step.stack[0] == slot
            ) ++writes;
        }
        assertEq(writes, 0, context);
    }

    function _assertRequestStateBeforeAnnouncement(
        Vm.DebugStep[] memory trace,
        uint256 requestId,
        uint256 expectedEpoch
    ) private view {
        uint256 announcement = _findLastTraceOpcode(trace, address(terminal), OP_LOG4, "request announcement");
        uint256 epochWrite = type(uint256).max;
        uint256 epochWrites;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (
                step.contractAddr == address(terminal) && step.opcode == OP_SSTORE && step.stack.length != 0
                    && step.stack[0] == REQUEST_EPOCH_SLOT
            ) {
                ++epochWrites;
                epochWrite = i;
            }
        }
        assertEq(epochWrites, 1, "request shifted slot-5 writes");
        assertLt(epochWrite, announcement, "request epoch before announcement");
        assertEq(terminal.requestEpoch(), expectedEpoch, "request epoch persisted");
        _assertSlotWriteBefore(trace, _mappingSlot(requestId, REQUEST_USED_SLOT), announcement, "request replay");
        _assertSlotWriteBefore(trace, ACTIVE_TICKET_SLOT, announcement, "request ticket");
        _assertSlotWriteBefore(trace, ACTIVE_EXTERNAL_KEY_SLOT, announcement, "request key");
        _assertSlotWriteBefore(trace, ACTIVE_REQUEST_ID_SLOT, announcement, "request id");
        _assertSlotWriteBefore(trace, ACTIVE_REMAINING_SLOT, announcement, "request remaining");
    }

    function _assertConversionClearBeforeAnnouncement(Vm.DebugStep[] memory trace) private view {
        uint256 announcement = _findLastTraceOpcode(trace, address(terminal), OP_LOG3, "conversion announcement");
        _assertSlotWriteBefore(trace, ACTIVE_TICKET_SLOT, announcement, "conversion ticket clear");
        _assertSlotWriteBefore(trace, ACTIVE_EXTERNAL_KEY_SLOT, announcement, "conversion key clear");
        _assertSlotWriteBefore(trace, ACTIVE_REQUEST_ID_SLOT, announcement, "conversion request clear");
        _assertSlotWriteBefore(trace, ACTIVE_OUTSTANDING_SLOT, announcement, "conversion outstanding clear");
    }

    function _assertClaimStateBeforeAnnouncement(Vm.DebugStep[] memory trace, address child, bool requireOutstanding)
        private
        view
    {
        uint256 announcement = _findLastTraceOpcode(trace, child, OP_LOG4, "claim announcement");
        _assertSlotWriteBeforeAt(trace, child, PROGRESS_INDEX_SLOT, announcement, "claim progress commit");
        _assertSlotWriteBeforeAt(trace, child, ACTIVE_REMAINING_SLOT, announcement, "claim remaining commit");
        if (requireOutstanding) {
            _assertSlotWriteBeforeAt(trace, child, ACTIVE_OUTSTANDING_SLOT, announcement, "claim outstanding commit");
        }
    }

    function _findLastTraceOpcode(Vm.DebugStep[] memory trace, address emitter, uint8 opcode, string memory context)
        private
        pure
        returns (uint256 index)
    {
        index = type(uint256).max;
        for (uint256 i; i < trace.length; ++i) {
            if (trace[i].contractAddr == emitter && trace[i].opcode == opcode) index = i;
        }
        assertNotEq(index, type(uint256).max, context);
    }

    function _assertSlotWriteBefore(Vm.DebugStep[] memory trace, uint256 slot, uint256 boundary, string memory context)
        private
        view
    {
        _assertSlotWriteBeforeAt(trace, address(terminal), slot, boundary, context);
    }

    function _assertSlotWriteBeforeAt(
        Vm.DebugStep[] memory trace,
        address child,
        uint256 slot,
        uint256 boundary,
        string memory context
    ) private pure {
        uint256 writeIndex = type(uint256).max;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (
                step.contractAddr == child && step.opcode == OP_SSTORE && step.stack.length != 0
                    && step.stack[0] == slot
            ) writeIndex = i;
        }
        assertNotEq(writeIndex, type(uint256).max, string.concat(context, " write"));
        assertLt(writeIndex, boundary, string.concat(context, " before boundary"));
    }

    function _mappingSlot(uint256 key, uint256 slot) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(key, slot)));
    }

    function _newFactory(bytes32 familyId, uint64 version) private returns (IntermediateSettlement4626Factory created) {
        bytes memory code = type(IntermediateSettlement4626).creationCode;
        uint256 split = code.length / 2;
        bytes memory head = _slice(code, 0, split);
        bytes memory tail = _slice(code, split, code.length - split);
        IntermediateSettlement4626InitCodeStore headStore = new IntermediateSettlement4626InitCodeStore(head);
        IntermediateSettlement4626InitCodeStore tailStore = new IntermediateSettlement4626InitCodeStore(tail);
        created = new IntermediateSettlement4626Factory(familyId, version, address(headStore), address(tailStore));
    }

    function _freshFamily()
        private
        returns (ISTVenue freshVenue, IntermediateSettlement4626 child, ISTConverter freshConverter)
    {
        return _freshFamilyWithRate(1, 1);
    }

    function _freshFamilyWithRate(uint256 numerator, uint256 denominator)
        private
        returns (ISTVenue freshVenue, IntermediateSettlement4626 child, ISTConverter freshConverter)
    {
        freshVenue = new ISTVenue(terminalAsset, intermediateAsset);
        freshConverter = new ISTConverter(intermediateAsset, terminalAsset, numerator, denominator);
        child = IntermediateSettlement4626(
            factory.createTerminal(
                address(this),
                address(freshVenue),
                address(freshConverter),
                address(intermediateAsset),
                address(terminalAsset)
            )
        );
    }

    function _slice(bytes memory source, uint256 start, uint256 length) private pure returns (bytes memory result) {
        result = new bytes(length);
        assembly ("memory-safe") {
            let sourceCursor := add(add(source, 0x20), start)
            let resultCursor := add(result, 0x20)
            let end := add(resultCursor, length)
            for {} lt(resultCursor, end) {
                resultCursor := add(resultCursor, 0x20)
                sourceCursor := add(sourceCursor, 0x20)
            } { mstore(resultCursor, mload(sourceCursor)) }
        }
    }

    function _deposit(uint256 amount) private {
        terminal.deposit(amount, address(this));
    }

    function _assertLiveRollback(uint256 remaining, uint256 outstanding, uint256 intermediateBalance) private view {
        (uint256 nativeRemaining,) = venue.requests(address(terminal), 1);
        assertEq(nativeRemaining, remaining);
        assertEq(terminal.activeRemainingClaim(), remaining);
        assertEq(terminal.activeOutstandingIntermediate(), outstanding);
        assertEq(intermediateAsset.balanceOf(address(terminal)), intermediateBalance);
        assertEq(terminal.progressIndex(), 0);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(facts.cumulativeIntermediateReceipts, 0);
        assertEq(facts.cumulativeIntermediateConsumed, 0);
        assertEq(facts.cumulativeTerminalReceipts, 0);
    }

    function _conversionSnapshot() private view returns (ConversionSnapshot memory before_) {
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        before_ = ConversionSnapshot({
            childInput: intermediateAsset.balanceOf(address(terminal)),
            childOutput: terminalAsset.balanceOf(address(terminal)),
            controllerInput: intermediateAsset.balanceOf(address(this)),
            controllerOutput: terminalAsset.balanceOf(address(this)),
            converterInput: intermediateAsset.balanceOf(address(converter)),
            converterOutput: terminalAsset.balanceOf(address(converter)),
            allowance: intermediateAsset.allowance(address(terminal), address(converter)),
            outstanding: terminal.activeOutstandingIntermediate(),
            activeTicket: terminal.activeTicketId(),
            remaining: terminal.activeRemainingClaim(),
            nativeDone: terminal.nativeTerminal(),
            ledgerConsumed: facts.cumulativeIntermediateConsumed,
            ledgerTerminal: facts.cumulativeTerminalReceipts,
            venueShares: venue.balanceOf(address(terminal)),
            venueReserve: venue.totalPendingReserve()
        });
    }

    function _assertConversionRollback(ConversionSnapshot memory before_) private view {
        assertEq(intermediateAsset.balanceOf(address(terminal)), before_.childInput);
        assertEq(terminalAsset.balanceOf(address(terminal)), before_.childOutput);
        assertEq(intermediateAsset.balanceOf(address(this)), before_.controllerInput);
        assertEq(terminalAsset.balanceOf(address(this)), before_.controllerOutput);
        assertEq(intermediateAsset.balanceOf(address(converter)), before_.converterInput);
        assertEq(terminalAsset.balanceOf(address(converter)), before_.converterOutput);
        assertEq(intermediateAsset.allowance(address(terminal), address(converter)), before_.allowance);
        assertEq(terminal.activeOutstandingIntermediate(), before_.outstanding);
        assertEq(terminal.activeTicketId(), before_.activeTicket);
        assertEq(terminal.activeRemainingClaim(), before_.remaining);
        assertEq(terminal.nativeTerminal(), before_.nativeDone);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(facts.cumulativeIntermediateConsumed, before_.ledgerConsumed);
        assertEq(facts.cumulativeTerminalReceipts, before_.ledgerTerminal);
        assertEq(venue.balanceOf(address(terminal)), before_.venueShares);
        assertEq(venue.totalPendingReserve(), before_.venueReserve);
    }
}
