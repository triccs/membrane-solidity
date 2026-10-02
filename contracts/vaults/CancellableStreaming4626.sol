// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IAsyncExitLedger} from "../interfaces/IAsyncExitLedger.sol";
import {ICancellableStreaming4626, CancellableStreaming4626Hash} from "../interfaces/ICancellableStreaming4626.sol";
import {ICancellableStreamingVenue} from "../interfaces/ICancellableStreamingVenue.sol";
import {IExternalVenue4626} from "../interfaces/IExternalVenue4626.sol";
import {AsyncExitLedger} from "./AsyncExitLedger.sol";

/// @notice Controller-scoped custody for one cancellable pull-streaming exit.
/// @dev Cancellation restores only the venue shares objectively returned by the fixed native profile.
contract CancellableStreaming4626 is ERC4626, ReentrancyGuard, ICancellableStreaming4626 {
    using SafeERC20 for IERC20;

    uint256 private constant _VIEW_GAS = 30_000;
    uint256 private constant _ACTION_GAS = 200_000;
    uint8 private constant _CAPABILITIES = 0x05; // REQUEST_CLAIM | CANCELLABLE
    bytes32 private constant _FINALITY_PROFILE_HASH = keccak256(
        "membrane.cancellable-streaming.request(uint256):(uint256).claim(uint256,address).cancel(uint256).status(address,uint256):(uint256,uint8).remaining-is-retired-shares.v1"
    );
    bytes32 private constant _EXTERNAL_KEY_DOMAIN = keccak256("membrane.cancellable-streaming.external-key.v1");

    error ZeroFamilyId();
    error ZeroFamilyVersion();
    error ZeroController();
    error InvalidCapabilities(uint8 capabilities);
    error InvalidFinalityProfileHash(bytes32 finalityProfileHash);
    error AddressHasNoCode(address target);
    error VenueAssetReadFailed(address venue);
    error VenueAssetMismatch(address expected, address actual);
    error VenueRuntimeChanged(bytes32 expected, bytes32 actual);
    error UnauthorizedController(address caller);
    error InvalidReceiver(address receiver);
    error SharesNotTransferable();
    error UnsupportedOperation();
    error ZeroAssets();
    error ZeroShares();
    error IssuanceClosed();
    error ActiveRequest(uint256 ticketId);
    error NoActiveRequest();
    error NativeRequestAlreadyUsed(uint256 requestId);
    error NativeRequestNotOpened(uint256 requestId, uint256 remainingReceiptUnits, uint8 state);
    error NativeRequestChanged(uint256 expectedRemaining, uint256 actualRemaining, uint8 state);
    error InvalidNativeProgressState(uint256 remainingReceiptUnits, uint8 state);
    error InvalidNativeCancellationState(uint256 remainingReceiptUnits, uint8 state);
    error NativeRemainingIncreased(uint256 beforeRemaining, uint256 afterRemaining);
    error NoObjectiveProgress();
    error ExternalCallFailed(bytes4 selector);
    error MalformedReturn(bytes4 selector, uint256 length);
    error MalformedState(bytes4 selector, uint256 value);
    error AuthenticatedValueUnavailable();
    error ShareInvariantMismatch(uint256 supply, uint256 authenticated);
    error InvalidTerminalAssetDelta(uint256 expected, uint256 actual);
    error InvalidTerminalAssetDirection(uint256 beforeBalance, uint256 afterBalance);
    error InvalidInnerShareDelta(uint256 expected, uint256 actual);
    error InsufficientAuthenticatedBacking(uint256 physical, uint256 authenticated);

    address public immutable override factory;
    bytes32 public immutable override familyId;
    uint64 public immutable override familyVersion;
    address public immutable override controller;
    address public immutable override venue;
    address public immutable override terminalAsset;
    address public immutable override asyncExitLedger;
    uint8 public immutable override capabilities;
    bytes32 public immutable override finalityProfileHash;
    bytes32 public immutable override configurationHash;
    bytes32 public immutable override venueRuntimeCodehash;

    uint256 public override requestEpoch;
    uint256 public override activeTicketId;
    bytes32 public override activeExternalKey;
    uint256 public override activeRequestId;
    uint256 public override activeRemainingReceiptUnits;
    uint256 public override progressIndex;
    mapping(uint256 requestId => bool used) public override nativeRequestUsed;

    event ExitRequested(
        uint256 indexed ticketId,
        bytes32 indexed externalKey,
        uint256 indexed requestId,
        uint256 epoch,
        uint256 retiredShares,
        uint256 reservedPrincipalBasis
    );
    event ExitProgressed(
        uint256 indexed ticketId,
        uint256 indexed requestId,
        address indexed caller,
        uint256 progressIndex,
        uint256 remainingReceiptUnits,
        uint256 terminalReceipt,
        bool terminal
    );
    event ExitCancelled(
        uint256 indexed ticketId, uint256 indexed requestId, address indexed controller, uint256 returnedShares
    );

    constructor(
        bytes32 familyId_,
        uint64 familyVersion_,
        address controller_,
        address venue_,
        address terminalAsset_,
        uint8 capabilities_,
        bytes32 finalityProfileHash_
    ) ERC20("Membrane Cancellable Streaming", "mCSTREAM") ERC4626(IERC20(terminalAsset_)) {
        if (familyId_ == bytes32(0)) revert ZeroFamilyId();
        if (familyVersion_ == 0) revert ZeroFamilyVersion();
        if (controller_ == address(0)) revert ZeroController();
        if (capabilities_ != _CAPABILITIES) revert InvalidCapabilities(capabilities_);
        if (finalityProfileHash_ != _FINALITY_PROFILE_HASH) {
            revert InvalidFinalityProfileHash(finalityProfileHash_);
        }
        _requireDeployed(controller_);
        _requireDeployed(venue_);
        _requireDeployed(terminalAsset_);
        (bool assetOk, uint256 assetWord) = _boundedUint0(venue_, IExternalVenue4626.asset.selector);
        if (!assetOk || assetWord > type(uint160).max) revert VenueAssetReadFailed(venue_);
        address actualAsset = address(uint160(assetWord));
        if (actualAsset != terminalAsset_) revert VenueAssetMismatch(terminalAsset_, actualAsset);

        factory = msg.sender;
        familyId = familyId_;
        familyVersion = familyVersion_;
        controller = controller_;
        venue = venue_;
        terminalAsset = terminalAsset_;
        capabilities = capabilities_;
        finalityProfileHash = finalityProfileHash_;
        configurationHash = CancellableStreaming4626Hash.configurationHash(
            familyId_, familyVersion_, controller_, venue_, terminalAsset_, capabilities_, finalityProfileHash_
        );
        venueRuntimeCodehash = venue_.codehash;
        asyncExitLedger = address(new AsyncExitLedger(address(this)));
    }

    function intermediateAsset() external pure override returns (address) {
        return address(0);
    }

    function bridgeAsset() external pure override returns (address) {
        return address(0);
    }

    function binding() external view override returns (Binding memory value) {
        value = Binding({
            factory: factory,
            familyId: familyId,
            familyVersion: familyVersion,
            controller: controller,
            venue: venue,
            terminalAsset: terminalAsset,
            intermediateAsset: address(0),
            bridgeAsset: address(0),
            asyncExitLedger: asyncExitLedger,
            capabilities: capabilities,
            finalityProfileHash: finalityProfileHash,
            configurationHash: configurationHash,
            venueRuntimeCodehash: venueRuntimeCodehash
        });
    }

    function conforms(Binding calldata expected) external view override returns (bool) {
        return expected.factory == factory && expected.familyId == familyId && expected.familyVersion == familyVersion
            && expected.controller == controller && expected.venue == venue && expected.terminalAsset == terminalAsset
            && expected.intermediateAsset == address(0) && expected.bridgeAsset == address(0)
            && expected.asyncExitLedger == asyncExitLedger && expected.capabilities == capabilities
            && expected.finalityProfileHash == finalityProfileHash && expected.configurationHash == configurationHash
            && expected.venueRuntimeCodehash == venueRuntimeCodehash;
    }

    function authenticatedInnerShares() public view override returns (uint256) {
        return totalSupply();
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
        _requireDecrease(controllerBefore, token.balanceOf(controller), assets);
        _requireIncrease(childBefore, childFunded, assets);

        uint256 innerBefore = _checkedVenueBalance();
        uint256 activeShares = totalSupply();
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
        _requireDecrease(childFunded, token.balanceOf(address(this)), assets);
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

        uint256 innerBefore = _checkedVenueBalance();
        uint256 activeShares = totalSupply();
        if (innerBefore < activeShares) {
            revert InsufficientAuthenticatedBacking(innerBefore, activeShares);
        }
        IERC20 token = IERC20(terminalAsset);
        uint256 childAssetsBefore = token.balanceOf(address(this));
        uint256 controllerAssetsBefore = token.balanceOf(controller);
        requestId = _callUint(
            venue,
            abi.encodeCall(ICancellableStreamingVenue.request, (shares)),
            ICancellableStreamingVenue.request.selector
        );
        if (nativeRequestUsed[requestId]) revert NativeRequestAlreadyUsed(requestId);
        uint256 innerAfter = _checkedVenueBalance();
        uint256 retired = innerBefore >= innerAfter ? innerBefore - innerAfter : 0;
        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);
        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));
        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));

        (uint256 remaining, ICancellableStreamingVenue.State state) = _checkedStatus(requestId);
        if (state != ICancellableStreamingVenue.State.ACTIVE || remaining != shares) {
            revert NativeRequestNotOpened(requestId, remaining, uint8(state));
        }

        uint256 epoch = ++requestEpoch;
        externalKey = keccak256(abi.encode(_EXTERNAL_KEY_DOMAIN, block.chainid, address(this), venue, requestId, epoch));
        IAsyncExitLedger.OpenParams memory params = IAsyncExitLedger.OpenParams({
            capabilities: capabilities,
            venue: venue,
            terminalAsset: terminalAsset,
            intermediateAsset: address(0),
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
        activeRemainingReceiptUnits = shares;
        emit ExitRequested(ticketId, externalKey, requestId, epoch, shares, reservedPrincipalBasis);
    }

    function progressExit()
        external
        override
        nonReentrant
        returns (uint256 ticketId, uint256 requestId, uint256 terminalReceipt, bool terminal)
    {
        ticketId = activeTicketId;
        if (ticketId == 0) revert NoActiveRequest();
        _requireRuntime();
        requestId = activeRequestId;
        uint256 expectedRemaining = activeRemainingReceiptUnits;
        (uint256 beforeRemaining, ICancellableStreamingVenue.State beforeState) = _checkedStatus(requestId);
        if (beforeRemaining != expectedRemaining || beforeState != ICancellableStreamingVenue.State.ACTIVE) {
            revert NativeRequestChanged(expectedRemaining, beforeRemaining, uint8(beforeState));
        }

        IERC20 token = IERC20(terminalAsset);
        uint256 controllerBefore = token.balanceOf(controller);
        uint256 childBefore = token.balanceOf(address(this));
        uint256 innerBefore = _checkedVenueBalance();
        _callVoid(
            venue,
            abi.encodeCall(ICancellableStreamingVenue.claim, (requestId, address(this))),
            ICancellableStreamingVenue.claim.selector
        );
        (uint256 afterRemaining, ICancellableStreamingVenue.State afterState) = _checkedStatus(requestId);
        bool validActive = afterState == ICancellableStreamingVenue.State.ACTIVE && afterRemaining != 0;
        terminal = afterState == ICancellableStreamingVenue.State.SETTLED && afterRemaining == 0;
        if (!validActive && !terminal) revert InvalidNativeProgressState(afterRemaining, uint8(afterState));
        if (afterRemaining >= beforeRemaining) {
            if (afterRemaining > beforeRemaining) revert NativeRemainingIncreased(beforeRemaining, afterRemaining);
            revert NoObjectiveProgress();
        }
        uint256 innerAfter = _checkedVenueBalance();
        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);
        uint256 childAfterClaim = token.balanceOf(address(this));
        if (childAfterClaim < childBefore) revert InvalidTerminalAssetDirection(childBefore, childAfterClaim);
        terminalReceipt = childAfterClaim - childBefore;

        if (terminalReceipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, terminalReceipt);
        uint256 nextProgressIndex = progressIndex + 1;
        progressIndex = nextProgressIndex;
        activeRemainingReceiptUnits = afterRemaining;
        if (terminal) {
            IAsyncExitLedger(asyncExitLedger).settle(ticketId);
            _clearActive();
        }
        if (terminalReceipt != 0) _sendExact(token, controller, terminalReceipt);
        _requireIncrease(controllerBefore, token.balanceOf(controller), terminalReceipt);
        emit ExitProgressed(
            ticketId, requestId, msg.sender, nextProgressIndex, afterRemaining, terminalReceipt, terminal
        );
    }

    function cancelExit()
        external
        override
        nonReentrant
        returns (uint256 ticketId, uint256 requestId, uint256 returnedShares)
    {
        _requireController();
        ticketId = activeTicketId;
        if (ticketId == 0) revert NoActiveRequest();
        _requireRuntime();
        requestId = activeRequestId;
        uint256 expectedRemaining = activeRemainingReceiptUnits;
        (uint256 beforeRemaining, ICancellableStreamingVenue.State beforeState) = _checkedStatus(requestId);
        if (beforeRemaining != expectedRemaining || beforeState != ICancellableStreamingVenue.State.ACTIVE) {
            revert NativeRequestChanged(expectedRemaining, beforeRemaining, uint8(beforeState));
        }

        IERC20 token = IERC20(terminalAsset);
        uint256 childAssetsBefore = token.balanceOf(address(this));
        uint256 controllerAssetsBefore = token.balanceOf(controller);
        uint256 innerBefore = _checkedVenueBalance();
        _callVoid(
            venue,
            abi.encodeCall(ICancellableStreamingVenue.cancel, (requestId)),
            ICancellableStreamingVenue.cancel.selector
        );
        (uint256 afterRemaining, ICancellableStreamingVenue.State afterState) = _checkedStatus(requestId);
        if (afterRemaining != 0 || afterState != ICancellableStreamingVenue.State.CANCELLED) {
            revert InvalidNativeCancellationState(afterRemaining, uint8(afterState));
        }
        _requireUnchanged(childAssetsBefore, token.balanceOf(address(this)));
        _requireUnchanged(controllerAssetsBefore, token.balanceOf(controller));
        uint256 innerAfter = _checkedVenueBalance();
        if (innerAfter < innerBefore) revert InvalidInnerShareDelta(expectedRemaining, 0);
        returnedShares = innerAfter - innerBefore;
        if (returnedShares != expectedRemaining) revert InvalidInnerShareDelta(expectedRemaining, returnedShares);

        IAsyncExitLedger(asyncExitLedger).cancel(ticketId, returnedShares);
        _mint(controller, returnedShares);
        _clearActive();
        emit ExitCancelled(ticketId, requestId, controller, returnedShares);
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

    function _clearActive() private {
        activeTicketId = 0;
        activeExternalKey = bytes32(0);
        activeRequestId = 0;
        activeRemainingReceiptUnits = 0;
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
        return venue.codehash == venueRuntimeCodehash;
    }

    function _requireRuntime() private view {
        bytes32 actual = venue.codehash;
        if (actual != venueRuntimeCodehash) revert VenueRuntimeChanged(venueRuntimeCodehash, actual);
    }

    function _checkedVenueBalance() private view returns (uint256 balance) {
        (bool ok, uint256 value) =
            _boundedUint1(venue, IExternalVenue4626.balanceOf.selector, uint256(uint160(address(this))));
        if (!ok) revert AuthenticatedValueUnavailable();
        return value;
    }

    function _checkedStatus(uint256 requestId)
        private
        view
        returns (uint256 remainingReceiptUnits, ICancellableStreamingVenue.State state)
    {
        bytes memory data = abi.encodeCall(ICancellableStreamingVenue.status, (address(this), requestId));
        address target = venue;
        bool ok;
        uint256 length;
        uint256 stateWord;
        assembly ("memory-safe") {
            ok := staticcall(_VIEW_GAS, target, add(data, 32), mload(data), 0, 0)
            length := returndatasize()
            if and(ok, eq(length, 64)) {
                returndatacopy(0, 0, 64)
                remainingReceiptUnits := mload(0)
                stateWord := mload(32)
            }
        }
        if (!ok) revert ExternalCallFailed(ICancellableStreamingVenue.status.selector);
        if (length != 64) revert MalformedReturn(ICancellableStreamingVenue.status.selector, length);
        if (stateWord > uint8(ICancellableStreamingVenue.State.CANCELLED)) {
            revert MalformedState(ICancellableStreamingVenue.status.selector, stateWord);
        }
        state = ICancellableStreamingVenue.State(stateWord);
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

    function _requireIncrease(uint256 beforeBalance, uint256 afterBalance, uint256 expected) private pure {
        if (afterBalance < beforeBalance) revert InvalidTerminalAssetDirection(beforeBalance, afterBalance);
        uint256 actual = afterBalance - beforeBalance;
        if (actual != expected) revert InvalidTerminalAssetDelta(expected, actual);
    }

    function _requireDecrease(uint256 beforeBalance, uint256 afterBalance, uint256 expected) private pure {
        if (afterBalance > beforeBalance) revert InvalidTerminalAssetDirection(beforeBalance, afterBalance);
        uint256 actual = beforeBalance - afterBalance;
        if (actual != expected) revert InvalidTerminalAssetDelta(expected, actual);
    }

    function _requireUnchanged(uint256 beforeBalance, uint256 afterBalance) private pure {
        if (afterBalance != beforeBalance) {
            uint256 actual = afterBalance > beforeBalance ? afterBalance - beforeBalance : beforeBalance - afterBalance;
            revert InvalidTerminalAssetDelta(0, actual);
        }
    }

    function _sendExact(IERC20 token, address receiver, uint256 amount) private {
        uint256 childBefore = token.balanceOf(address(this));
        uint256 receiverBefore = token.balanceOf(receiver);
        token.safeTransfer(receiver, amount);
        _requireDecrease(childBefore, token.balanceOf(address(this)), amount);
        _requireIncrease(receiverBefore, token.balanceOf(receiver), amount);
    }

    function _requireDeployed(address target) private view {
        if (target.code.length == 0) revert AddressHasNoCode(target);
    }
}
