// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IAsyncExitLedger} from "../interfaces/IAsyncExitLedger.sol";
import {IExternalVenue4626} from "../interfaces/IExternalVenue4626.sol";
import {IIntermediateConverter} from "../interfaces/IIntermediateConverter.sol";
import {IIntermediateSettlementVenue} from "../interfaces/IIntermediateSettlementVenue.sol";
import {
    IIntermediateSettlement4626,
    IntermediateSettlement4626Hash
} from "../interfaces/IIntermediateSettlement4626.sol";
import {AsyncExitLedger} from "./AsyncExitLedger.sol";

/// @notice Controller-scoped custody for a pull-streaming exit paid through an intermediate asset.
/// @dev Native finality and intermediate exhaustion are independent facts; both are required to settle.
/// @dev This dormant V1 admits only a canonical direct, immutable, fixed-policy converter. Address and
///      runtime codehash binding alone do not prove that property for proxies or storage-configured converters.
contract IntermediateSettlement4626 is ERC4626, ReentrancyGuard, IIntermediateSettlement4626 {
    using SafeERC20 for IERC20;

    uint256 private constant _VIEW_GAS = 30_000;
    uint256 private constant _ACTION_GAS = 200_000;
    uint8 private constant _CAPABILITIES = 0x01; // REQUEST_CLAIM
    bytes32 private constant _FINALITY_PROFILE_HASH = keccak256(
        "membrane.intermediate-settlement.request(uint256):(uint256).claim(uint256,address).status(address,uint256):(uint256,bool).converter.inputAsset().outputAsset().convert(uint256,address):(uint256).native-terminal.all-outstanding.wrapper-only-native-progress.direct-immutable-fixed-policy.v1"
    );
    bytes32 private constant _EXTERNAL_KEY_DOMAIN = keccak256("membrane.intermediate-settlement.external-key.v1");

    error ZeroFamilyId();
    error ZeroFamilyVersion();
    error ZeroController();
    error ZeroAsset();
    error IdenticalAssets(address asset);
    error InvalidCapabilities(uint8 capabilities);
    error InvalidFinalityProfileHash(bytes32 finalityProfileHash);
    error AddressHasNoCode(address target);
    error VenueAssetReadFailed(address venue);
    error VenueAssetMismatch(address expected, address actual);
    error ConverterAssetReadFailed(address converter, bytes4 selector);
    error ConverterAssetMismatch(bytes4 selector, address expected, address actual);
    error VenueRuntimeChanged(bytes32 expected, bytes32 actual);
    error ConverterRuntimeChanged(bytes32 expected, bytes32 actual);
    error UnauthorizedController(address caller);
    error InvalidReceiver(address receiver);
    error SharesNotTransferable();
    error UnsupportedOperation();
    error ZeroAssets();
    error ZeroShares();
    error ZeroIntermediateUnits();
    error IssuanceClosed();
    error ActiveRequest(uint256 ticketId);
    error NoActiveRequest();
    error NativeRequestAlreadyUsed(uint256 requestId);
    error NativeRequestNotOpened(uint256 requestId, uint256 remainingClaim, bool terminal);
    error NativeRequestChanged(
        uint256 expectedRemaining, uint256 actualRemaining, bool expectedTerminal, bool actualTerminal
    );
    error InvalidNativeTerminalState(uint256 remainingClaim, bool terminal);
    error NativeRemainingIncreased(uint256 beforeRemaining, uint256 afterRemaining);
    error NativeAlreadyTerminal(uint256 requestId);
    error NoObjectiveProgress();
    error IntermediateExceedsOutstanding(uint256 requested, uint256 outstanding);
    error NativeNotTerminal(uint256 requestId, uint256 remainingClaim);
    error IntermediateMustConsumeAll(uint256 requested, uint256 outstanding);
    error ExternalCallFailed(bytes4 selector);
    error MalformedReturn(bytes4 selector, uint256 length);
    error MalformedBool(bytes4 selector, uint256 value);
    error AuthenticatedValueUnavailable();
    error ShareInvariantMismatch(uint256 supply, uint256 authenticated);
    error InvalidAssetDelta(address asset, uint256 expected, uint256 actual);
    error InvalidAssetDirection(address asset, uint256 beforeBalance, uint256 afterBalance);
    error InvalidInnerShareDelta(uint256 expected, uint256 actual);
    error InsufficientAuthenticatedBacking(uint256 physical, uint256 authenticated);
    error ConverterReturnMismatch(uint256 returnedOutput, uint256 measuredOutput);
    error LingeringConverterAllowance(uint256 allowance);

    address public immutable override factory;
    bytes32 public immutable override familyId;
    uint64 public immutable override familyVersion;
    address public immutable override controller;
    address public immutable override venue;
    address public immutable override converter;
    address public immutable override terminalAsset;
    address public immutable override intermediateAsset;
    address public immutable override asyncExitLedger;
    uint8 public immutable override capabilities;
    bytes32 public immutable override finalityProfileHash;
    bytes32 public immutable override configurationHash;
    bytes32 public immutable override venueRuntimeCodehash;
    bytes32 public immutable override converterRuntimeCodehash;

    uint256 public override requestEpoch;
    uint256 public override activeTicketId;
    bytes32 public override activeExternalKey;
    uint256 public override activeRequestId;
    uint256 public override activeRemainingClaim;
    uint256 public override activeOutstandingIntermediate;
    uint256 public override progressIndex;
    mapping(uint256 requestId => bool used) public override nativeRequestUsed;

    function authenticatedInnerShares() public view override returns (uint256) {
        return totalSupply();
    }

    event ExitRequested(
        uint256 indexed ticketId,
        bytes32 indexed externalKey,
        uint256 indexed requestId,
        uint256 epoch,
        uint256 retiredShares,
        uint256 reservedPrincipalBasis,
        uint256 remainingClaim
    );
    event IntermediateClaimed(
        uint256 indexed ticketId,
        uint256 indexed requestId,
        address indexed caller,
        uint256 progressIndex,
        uint256 remainingClaim,
        uint256 intermediateReceipt,
        bool terminal,
        bool settled
    );
    event IntermediateConverted(
        uint256 indexed ticketId,
        address indexed caller,
        uint256 unitsConsumed,
        uint256 terminalReceipt,
        uint256 outstandingIntermediate,
        bool settled
    );

    constructor(
        bytes32 familyId_,
        uint64 familyVersion_,
        address controller_,
        address venue_,
        address converter_,
        address intermediateAsset_,
        address terminalAsset_,
        uint8 capabilities_,
        bytes32 finalityProfileHash_
    ) ERC20("Membrane Intermediate Settlement", "mINTER") ERC4626(IERC20(terminalAsset_)) {
        if (familyId_ == bytes32(0)) revert ZeroFamilyId();
        if (familyVersion_ == 0) revert ZeroFamilyVersion();
        if (controller_ == address(0)) revert ZeroController();
        if (intermediateAsset_ == address(0) || terminalAsset_ == address(0)) revert ZeroAsset();
        if (intermediateAsset_ == terminalAsset_) revert IdenticalAssets(intermediateAsset_);
        if (capabilities_ != _CAPABILITIES) revert InvalidCapabilities(capabilities_);
        if (finalityProfileHash_ != _FINALITY_PROFILE_HASH) {
            revert InvalidFinalityProfileHash(finalityProfileHash_);
        }
        _requireDeployed(controller_);
        _requireDeployed(venue_);
        _requireDeployed(converter_);
        _requireDeployed(intermediateAsset_);
        _requireDeployed(terminalAsset_);

        address venueAsset = _checkedAddress0(venue_, IExternalVenue4626.asset.selector, true);
        if (venueAsset != terminalAsset_) revert VenueAssetMismatch(terminalAsset_, venueAsset);
        address converterInput = _checkedAddress0(converter_, IIntermediateConverter.inputAsset.selector, false);
        if (converterInput != intermediateAsset_) {
            revert ConverterAssetMismatch(
                IIntermediateConverter.inputAsset.selector, intermediateAsset_, converterInput
            );
        }
        address converterOutput = _checkedAddress0(converter_, IIntermediateConverter.outputAsset.selector, false);
        if (converterOutput != terminalAsset_) {
            revert ConverterAssetMismatch(IIntermediateConverter.outputAsset.selector, terminalAsset_, converterOutput);
        }

        factory = msg.sender;
        familyId = familyId_;
        familyVersion = familyVersion_;
        controller = controller_;
        venue = venue_;
        converter = converter_;
        intermediateAsset = intermediateAsset_;
        terminalAsset = terminalAsset_;
        capabilities = capabilities_;
        finalityProfileHash = finalityProfileHash_;
        configurationHash = IntermediateSettlement4626Hash.configurationHash(
            familyId_,
            familyVersion_,
            controller_,
            venue_,
            converter_,
            terminalAsset_,
            intermediateAsset_,
            capabilities_,
            finalityProfileHash_
        );
        venueRuntimeCodehash = venue_.codehash;
        converterRuntimeCodehash = converter_.codehash;
        asyncExitLedger = address(new AsyncExitLedger(address(this)));
    }

    function bridgeAsset() external pure override returns (address) {
        return address(0);
    }

    function nativeTerminal() public view override returns (bool) {
        return activeTicketId != 0 && activeRemainingClaim == 0;
    }

    function binding() external view override returns (Binding memory value) {
        value = Binding({
            factory: factory,
            familyId: familyId,
            familyVersion: familyVersion,
            controller: controller,
            venue: venue,
            converter: converter,
            terminalAsset: terminalAsset,
            intermediateAsset: intermediateAsset,
            bridgeAsset: address(0),
            asyncExitLedger: asyncExitLedger,
            capabilities: capabilities,
            finalityProfileHash: finalityProfileHash,
            configurationHash: configurationHash,
            venueRuntimeCodehash: venueRuntimeCodehash,
            converterRuntimeCodehash: converterRuntimeCodehash
        });
    }

    function conforms(Binding calldata expected) external view override returns (bool) {
        return expected.factory == factory && expected.familyId == familyId && expected.familyVersion == familyVersion
            && expected.controller == controller && expected.venue == venue && expected.converter == converter
            && expected.terminalAsset == terminalAsset && expected.intermediateAsset == intermediateAsset
            && expected.bridgeAsset == address(0) && expected.asyncExitLedger == asyncExitLedger
            && expected.capabilities == capabilities && expected.finalityProfileHash == finalityProfileHash
            && expected.configurationHash == configurationHash && expected.venueRuntimeCodehash == venueRuntimeCodehash
            && expected.converterRuntimeCodehash == converterRuntimeCodehash;
    }

    function totalAssets() public view override(ERC4626, IERC4626) returns (uint256) {
        _requireViewInvariant();
        uint256 authenticated = totalSupply();
        if (authenticated == 0) return 0;
        (bool ok, uint256 value) = _boundedUint1(venue, IExternalVenue4626.previewRedeem.selector, authenticated);
        if (!ok) revert AuthenticatedValueUnavailable();
        return value;
    }

    function convertToShares(uint256 assets) public view override(ERC4626, IERC4626) returns (uint256) {
        _requireViewInvariant();
        (bool ok, uint256 shares) = _boundedUint1(venue, IExternalVenue4626.convertToShares.selector, assets);
        if (!ok) revert AuthenticatedValueUnavailable();
        return shares;
    }

    function convertToAssets(uint256 shares) public view override(ERC4626, IERC4626) returns (uint256) {
        if (shares == 0) return 0;
        _requireViewInvariant();
        (bool ok, uint256 value) = _boundedUint1(venue, IExternalVenue4626.previewRedeem.selector, shares);
        if (!ok) revert AuthenticatedValueUnavailable();
        return value;
    }

    function maxDeposit(address receiver) public view override(ERC4626, IERC4626) returns (uint256) {
        if (receiver != controller || !_runtimeMatches()) return 0;
        uint256 activeShares = totalSupply();
        (bool balanceOk, uint256 physical) =
            _boundedUint1(venue, IExternalVenue4626.balanceOf.selector, uint256(uint160(address(this))));
        if (!balanceOk || physical < activeShares) return 0;
        (bool ok, uint256 cap) =
            _boundedUint1(venue, IExternalVenue4626.maxDeposit.selector, uint256(uint160(address(this))));
        return ok ? cap : 0;
    }

    function maxMint(address) public pure override(ERC4626, IERC4626) returns (uint256) {
        return 0;
    }

    function maxWithdraw(address) public pure override(ERC4626, IERC4626) returns (uint256) {
        return 0;
    }

    function maxRedeem(address) public pure override(ERC4626, IERC4626) returns (uint256) {
        return 0;
    }

    function previewDeposit(uint256 assets) public view override(ERC4626, IERC4626) returns (uint256) {
        if (maxDeposit(controller) < assets) return 0;
        (bool ok, uint256 shares) = _boundedUint1(venue, IExternalVenue4626.previewDeposit.selector, assets);
        if (!ok) revert AuthenticatedValueUnavailable();
        return shares;
    }

    function previewMint(uint256) public pure override(ERC4626, IERC4626) returns (uint256) {
        return type(uint256).max;
    }

    function previewWithdraw(uint256) public pure override(ERC4626, IERC4626) returns (uint256) {
        return type(uint256).max;
    }

    function previewRedeem(uint256 shares) public view override(ERC4626, IERC4626) returns (uint256) {
        return convertToAssets(shares);
    }

    function deposit(uint256 assets, address receiver)
        public
        override(ERC4626, IERC4626)
        nonReentrant
        returns (uint256 shares)
    {
        _requireController();
        if (receiver != controller) revert InvalidReceiver(receiver);
        if (assets == 0) revert ZeroAssets();
        _requireRuntime();
        if (maxDeposit(receiver) < assets) revert IssuanceClosed();

        IERC20 token = IERC20(terminalAsset);
        uint256 controllerBefore = token.balanceOf(controller);
        uint256 childBefore = token.balanceOf(address(this));
        token.safeTransferFrom(controller, address(this), assets);
        uint256 childFunded = token.balanceOf(address(this));
        _requireDecrease(token, controllerBefore, token.balanceOf(controller), assets);
        _requireIncrease(token, childBefore, childFunded, assets);

        uint256 activeShares = totalSupply();
        uint256 innerBefore = _checkedVenueBalance();
        if (innerBefore < activeShares) {
            revert InsufficientAuthenticatedBacking(innerBefore, activeShares);
        }
        token.forceApprove(venue, assets);
        _callUint(
            venue,
            abi.encodeCall(IExternalVenue4626.deposit, (assets, address(this))),
            IExternalVenue4626.deposit.selector
        );
        token.forceApprove(venue, 0);
        _requireDecrease(token, childFunded, token.balanceOf(address(this)), assets);
        uint256 innerAfter = _checkedVenueBalance();
        if (innerAfter <= innerBefore) revert InvalidInnerShareDelta(type(uint256).max, 0);
        shares = innerAfter - innerBefore;
        _mint(controller, shares);
        emit Deposit(controller, controller, assets, shares);
    }

    function mint(uint256, address) public override(ERC4626, IERC4626) nonReentrant returns (uint256) {
        revert UnsupportedOperation();
    }

    function withdraw(uint256, address, address) public override(ERC4626, IERC4626) nonReentrant returns (uint256) {
        revert UnsupportedOperation();
    }

    function redeem(uint256, address, address) public override(ERC4626, IERC4626) nonReentrant returns (uint256) {
        revert UnsupportedOperation();
    }

    function requestExit(uint256 shares, uint256 reservedPrincipalBasis)
        external
        override
        nonReentrant
        returns (uint256 ticketId, bytes32 externalKey, uint256 requestId)
    {
        _requireController();
        if (shares == 0) revert ZeroShares();
        if (activeTicketId != 0) revert ActiveRequest(activeTicketId);
        _requireRuntime();
        if (shares > balanceOf(controller)) revert ERC4626ExceededMaxRedeem(controller, shares, balanceOf(controller));

        uint256 activeShares = totalSupply();
        uint256 innerBefore = _checkedVenueBalance();
        if (innerBefore < activeShares) {
            revert InsufficientAuthenticatedBacking(innerBefore, activeShares);
        }
        IERC20 terminalToken = IERC20(terminalAsset);
        IERC20 intermediateToken = IERC20(intermediateAsset);
        uint256 childTerminalBefore = terminalToken.balanceOf(address(this));
        uint256 childIntermediateBefore = intermediateToken.balanceOf(address(this));
        uint256 controllerTerminalBefore = terminalToken.balanceOf(controller);
        uint256 controllerIntermediateBefore = intermediateToken.balanceOf(controller);
        requestId = _callUint(
            venue,
            abi.encodeCall(IIntermediateSettlementVenue.request, (shares)),
            IIntermediateSettlementVenue.request.selector
        );
        if (nativeRequestUsed[requestId]) revert NativeRequestAlreadyUsed(requestId);
        uint256 innerAfter = _checkedVenueBalance();
        uint256 retired = innerBefore >= innerAfter ? innerBefore - innerAfter : 0;
        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);
        _requireUnchanged(terminalToken, childTerminalBefore, terminalToken.balanceOf(address(this)));
        _requireUnchanged(intermediateToken, childIntermediateBefore, intermediateToken.balanceOf(address(this)));
        _requireUnchanged(terminalToken, controllerTerminalBefore, terminalToken.balanceOf(controller));
        _requireUnchanged(intermediateToken, controllerIntermediateBefore, intermediateToken.balanceOf(controller));

        (uint256 remainingClaim, bool terminal) = _checkedStatus(requestId);
        if (remainingClaim == 0 || terminal) revert NativeRequestNotOpened(requestId, remainingClaim, terminal);

        uint256 epoch = ++requestEpoch;
        externalKey = keccak256(abi.encode(_EXTERNAL_KEY_DOMAIN, block.chainid, address(this), venue, requestId, epoch));
        IAsyncExitLedger.OpenParams memory params = IAsyncExitLedger.OpenParams({
            capabilities: capabilities,
            venue: venue,
            terminalAsset: terminalAsset,
            intermediateAsset: intermediateAsset,
            bridgeAsset: address(0),
            beneficiary: controller,
            externalKey: externalKey,
            retiredReceiptUnits: shares,
            reservedPrincipalBasis: reservedPrincipalBasis,
            immediateTerminalReceipt: 0,
            bridgeAdvance: 0,
            staleAt: 0
        });
        ticketId = IAsyncExitLedger(asyncExitLedger).open(params);

        _burn(controller, shares);
        nativeRequestUsed[requestId] = true;
        activeTicketId = ticketId;
        activeExternalKey = externalKey;
        activeRequestId = requestId;
        activeRemainingClaim = remainingClaim;
        emit ExitRequested(ticketId, externalKey, requestId, epoch, shares, reservedPrincipalBasis, remainingClaim);
    }

    function claimIntermediate()
        external
        override
        nonReentrant
        returns (uint256 ticketId, uint256 requestId, uint256 intermediateReceipt, bool terminal)
    {
        ticketId = activeTicketId;
        if (ticketId == 0) revert NoActiveRequest();
        _requireRuntime();
        requestId = activeRequestId;
        if (nativeTerminal()) revert NativeAlreadyTerminal(requestId);
        uint256 expectedRemaining = activeRemainingClaim;
        (uint256 beforeRemaining, bool beforeTerminal) = _checkedStatus(requestId);
        if (beforeRemaining != expectedRemaining || beforeTerminal) {
            revert NativeRequestChanged(expectedRemaining, beforeRemaining, false, beforeTerminal);
        }

        IERC20 intermediateToken = IERC20(intermediateAsset);
        IERC20 terminalToken = IERC20(terminalAsset);
        uint256 childBefore = intermediateToken.balanceOf(address(this));
        uint256 controllerIntermediateBefore = intermediateToken.balanceOf(controller);
        uint256 childTerminalBefore = terminalToken.balanceOf(address(this));
        uint256 controllerTerminalBefore = terminalToken.balanceOf(controller);
        uint256 innerBefore = _checkedVenueBalance();
        _callVoid(
            venue,
            abi.encodeCall(IIntermediateSettlementVenue.claim, (requestId, address(this))),
            IIntermediateSettlementVenue.claim.selector
        );
        (uint256 afterRemaining, bool afterTerminal) = _checkedStatus(requestId);
        if (afterTerminal != (afterRemaining == 0)) {
            revert InvalidNativeTerminalState(afterRemaining, afterTerminal);
        }
        if (afterRemaining > beforeRemaining) revert NativeRemainingIncreased(beforeRemaining, afterRemaining);
        if (afterRemaining == beforeRemaining) revert NoObjectiveProgress();
        uint256 innerAfter = _checkedVenueBalance();
        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);
        uint256 childAfter = intermediateToken.balanceOf(address(this));
        if (childAfter < childBefore) {
            revert InvalidAssetDirection(intermediateAsset, childBefore, childAfter);
        }
        intermediateReceipt = childAfter - childBefore;
        _requireUnchanged(intermediateToken, controllerIntermediateBefore, intermediateToken.balanceOf(controller));
        _requireUnchanged(terminalToken, childTerminalBefore, terminalToken.balanceOf(address(this)));
        _requireUnchanged(terminalToken, controllerTerminalBefore, terminalToken.balanceOf(controller));

        if (intermediateReceipt != 0) {
            IAsyncExitLedger(asyncExitLedger).recordIntermediateReceipt(ticketId, intermediateReceipt);
            activeOutstandingIntermediate += intermediateReceipt;
        }
        uint256 nextProgressIndex = progressIndex + 1;
        progressIndex = nextProgressIndex;
        terminal = afterTerminal;
        activeRemainingClaim = afterRemaining;
        bool settled;
        if (terminal && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);
        emit IntermediateClaimed(
            ticketId, requestId, msg.sender, nextProgressIndex, afterRemaining, intermediateReceipt, terminal, settled
        );
    }

    function convertIntermediate(uint256 units)
        external
        override
        nonReentrant
        returns (uint256 ticketId, uint256 unitsConsumed, uint256 terminalReceipt, bool settled)
    {
        ticketId = activeTicketId;
        if (ticketId == 0) revert NoActiveRequest();
        if (units == 0) revert ZeroIntermediateUnits();
        uint256 outstanding = activeOutstandingIntermediate;
        if (!nativeTerminal()) revert NativeNotTerminal(activeRequestId, activeRemainingClaim);
        if (units != outstanding) revert IntermediateMustConsumeAll(units, outstanding);
        _requireRuntime();
        _requireConverterBinding();
        _requireNativeStateUnchanged();

        IERC20 input = IERC20(intermediateAsset);
        IERC20 output = IERC20(terminalAsset);
        uint256 inputBefore = input.balanceOf(address(this));
        uint256 outputBefore = output.balanceOf(address(this));
        uint256 controllerInputBefore = input.balanceOf(controller);
        uint256 controllerBefore = output.balanceOf(controller);
        uint256 innerBefore = _checkedVenueBalance();
        input.forceApprove(converter, units);
        uint256 returnedOutput = _callUint(
            converter,
            abi.encodeCall(IIntermediateConverter.convert, (units, address(this))),
            IIntermediateConverter.convert.selector
        );
        input.forceApprove(converter, 0);
        uint256 allowanceAfter = input.allowance(address(this), converter);
        if (allowanceAfter != 0) revert LingeringConverterAllowance(allowanceAfter);
        uint256 inputAfter = input.balanceOf(address(this));
        _requireDecrease(input, inputBefore, inputAfter, units);
        uint256 outputAfter = output.balanceOf(address(this));
        if (outputAfter < outputBefore) revert InvalidAssetDirection(terminalAsset, outputBefore, outputAfter);
        terminalReceipt = outputAfter - outputBefore;
        if (returnedOutput != terminalReceipt) revert ConverterReturnMismatch(returnedOutput, terminalReceipt);
        uint256 innerAfter = _checkedVenueBalance();
        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);
        _requireNativeStateUnchanged();

        unitsConsumed = units;
        IAsyncExitLedger(asyncExitLedger).recordIntermediateConversion(ticketId, units, terminalReceipt);
        activeOutstandingIntermediate = outstanding - units;
        if (terminalReceipt != 0) _sendExact(output, controller, terminalReceipt);
        _requireUnchanged(input, controllerInputBefore, input.balanceOf(controller));
        _requireIncrease(output, controllerBefore, output.balanceOf(controller), terminalReceipt);
        if (nativeTerminal() && activeOutstandingIntermediate == 0) settled = _settleAndClear(ticketId);
        emit IntermediateConverted(ticketId, msg.sender, units, terminalReceipt, outstanding - units, settled);
    }

    function approve(address, uint256) public pure override(ERC20, IERC20) returns (bool) {
        revert SharesNotTransferable();
    }

    function transferFrom(address, address, uint256) public pure override(ERC20, IERC20) returns (bool) {
        revert SharesNotTransferable();
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
        super._update(from, to, value);
    }

    function _settleAndClear(uint256 ticketId) private returns (bool settled) {
        IAsyncExitLedger(asyncExitLedger).settle(ticketId);
        activeTicketId = 0;
        activeExternalKey = bytes32(0);
        activeRequestId = 0;
        activeRemainingClaim = 0;
        activeOutstandingIntermediate = 0;
        settled = true;
    }

    function _requireNativeStateUnchanged() private view {
        (uint256 remaining, bool terminal) = _checkedStatus(activeRequestId);
        if (terminal != (remaining == 0)) revert InvalidNativeTerminalState(remaining, terminal);
        bool expectedTerminal = nativeTerminal();
        if (remaining != activeRemainingClaim || terminal != expectedTerminal) {
            revert NativeRequestChanged(activeRemainingClaim, remaining, expectedTerminal, terminal);
        }
    }

    function _requireController() private view {
        if (msg.sender != controller) revert UnauthorizedController(msg.sender);
    }

    function _requireViewInvariant() private view {
        if (!_runtimeMatches()) revert AuthenticatedValueUnavailable();
        uint256 activeShares = totalSupply();
        uint256 physical = _checkedVenueBalance();
        if (physical < activeShares) {
            revert InsufficientAuthenticatedBacking(physical, activeShares);
        }
    }

    function _runtimeMatches() private view returns (bool) {
        return venue.codehash == venueRuntimeCodehash && converter.codehash == converterRuntimeCodehash;
    }

    function _requireRuntime() private view {
        bytes32 actualVenue = venue.codehash;
        if (actualVenue != venueRuntimeCodehash) revert VenueRuntimeChanged(venueRuntimeCodehash, actualVenue);
        bytes32 actualConverter = converter.codehash;
        if (actualConverter != converterRuntimeCodehash) {
            revert ConverterRuntimeChanged(converterRuntimeCodehash, actualConverter);
        }
    }

    function _requireConverterBinding() private view {
        address currentInput = _checkedAddress0(converter, IIntermediateConverter.inputAsset.selector, false);
        if (currentInput != intermediateAsset) {
            revert ConverterAssetMismatch(IIntermediateConverter.inputAsset.selector, intermediateAsset, currentInput);
        }
        address currentOutput = _checkedAddress0(converter, IIntermediateConverter.outputAsset.selector, false);
        if (currentOutput != terminalAsset) {
            revert ConverterAssetMismatch(IIntermediateConverter.outputAsset.selector, terminalAsset, currentOutput);
        }
    }

    function _checkedVenueBalance() private view returns (uint256 balance) {
        (bool ok, uint256 value) =
            _boundedUint1(venue, IExternalVenue4626.balanceOf.selector, uint256(uint160(address(this))));
        if (!ok) revert AuthenticatedValueUnavailable();
        return value;
    }

    function _checkedStatus(uint256 requestId) private view returns (uint256 remainingClaim, bool terminal) {
        bytes memory data = abi.encodeCall(IIntermediateSettlementVenue.status, (address(this), requestId));
        address target = venue;
        bool ok;
        uint256 length;
        uint256 terminalWord;
        assembly ("memory-safe") {
            ok := staticcall(_VIEW_GAS, target, add(data, 32), mload(data), 0, 0)
            length := returndatasize()
            if and(ok, eq(length, 64)) {
                returndatacopy(0, 0, 64)
                remainingClaim := mload(0)
                terminalWord := mload(32)
            }
        }
        if (!ok) revert ExternalCallFailed(IIntermediateSettlementVenue.status.selector);
        if (length != 64) revert MalformedReturn(IIntermediateSettlementVenue.status.selector, length);
        if (terminalWord > 1) revert MalformedBool(IIntermediateSettlementVenue.status.selector, terminalWord);
        terminal = terminalWord == 1;
    }

    function _checkedAddress0(address target, bytes4 selector, bool venueRead) private view returns (address value) {
        (bool ok, uint256 word) = _boundedUint0(target, selector);
        if (!ok || word > type(uint160).max) {
            if (venueRead) revert VenueAssetReadFailed(target);
            revert ConverterAssetReadFailed(target, selector);
        }
        value = address(uint160(word));
    }

    function _callUint(address target, bytes memory data, bytes4 selector) private returns (uint256 value) {
        bool ok;
        uint256 length;
        assembly ("memory-safe") {
            ok := call(_ACTION_GAS, target, 0, add(data, 32), mload(data), 0, 0)
            length := returndatasize()
            if and(ok, eq(length, 32)) {
                returndatacopy(0, 0, 32)
                value := mload(0)
            }
        }
        if (!ok) revert ExternalCallFailed(selector);
        if (length != 32) revert MalformedReturn(selector, length);
    }

    function _callVoid(address target, bytes memory data, bytes4 selector) private {
        bool ok;
        uint256 length;
        assembly ("memory-safe") {
            ok := call(_ACTION_GAS, target, 0, add(data, 32), mload(data), 0, 0)
            length := returndatasize()
        }
        if (!ok) revert ExternalCallFailed(selector);
        if (length != 0) revert MalformedReturn(selector, length);
    }

    function _boundedUint0(address target, bytes4 selector) private view returns (bool ok, uint256 value) {
        bytes memory data = abi.encodeWithSelector(selector);
        return _boundedUint(target, data);
    }

    function _boundedUint1(address target, bytes4 selector, uint256 arg) private view returns (bool ok, uint256 value) {
        bytes memory data = abi.encodeWithSelector(selector, arg);
        return _boundedUint(target, data);
    }

    function _boundedUint(address target, bytes memory data) private view returns (bool ok, uint256 value) {
        uint256 length;
        assembly ("memory-safe") {
            ok := staticcall(_VIEW_GAS, target, add(data, 32), mload(data), 0, 0)
            length := returndatasize()
            if and(ok, eq(length, 32)) {
                returndatacopy(0, 0, 32)
                value := mload(0)
            }
        }
        ok = ok && length == 32;
    }

    function _requireIncrease(IERC20 token, uint256 beforeBalance, uint256 afterBalance, uint256 expected)
        private
        view
    {
        if (afterBalance < beforeBalance) {
            revert InvalidAssetDirection(address(token), beforeBalance, afterBalance);
        }
        uint256 actual = afterBalance - beforeBalance;
        if (actual != expected) revert InvalidAssetDelta(address(token), expected, actual);
    }

    function _requireDecrease(IERC20 token, uint256 beforeBalance, uint256 afterBalance, uint256 expected)
        private
        view
    {
        if (afterBalance > beforeBalance) {
            revert InvalidAssetDirection(address(token), beforeBalance, afterBalance);
        }
        uint256 actual = beforeBalance - afterBalance;
        if (actual != expected) revert InvalidAssetDelta(address(token), expected, actual);
    }

    function _requireUnchanged(IERC20 token, uint256 beforeBalance, uint256 afterBalance) private view {
        if (afterBalance != beforeBalance) {
            uint256 actual = afterBalance > beforeBalance ? afterBalance - beforeBalance : beforeBalance - afterBalance;
            revert InvalidAssetDelta(address(token), 0, actual);
        }
    }

    function _sendExact(IERC20 token, address receiver, uint256 amount) private {
        uint256 childBefore = token.balanceOf(address(this));
        uint256 receiverBefore = token.balanceOf(receiver);
        token.safeTransfer(receiver, amount);
        _requireDecrease(token, childBefore, token.balanceOf(address(this)), amount);
        _requireIncrease(token, receiverBefore, token.balanceOf(receiver), amount);
    }

    function _requireDeployed(address target) private view {
        if (target.code.length == 0) revert AddressHasNoCode(target);
    }
}
