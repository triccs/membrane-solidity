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
import {IPushStreamingVenue} from "../interfaces/IPushStreamingVenue.sol";
import {IPushStreaming4626, PushStreaming4626Hash} from "../interfaces/IPushStreaming4626.sol";
import {AsyncExitLedger} from "./AsyncExitLedger.sol";

/// @notice Controller-scoped custody for one push-only streaming exit.
/// @dev Exactly one request is live. Native cumulativePaid is the sole receipt authority. Because ERC20 custody
///      cannot authenticate a transfer's sender, activation requires a direct immutable venue whose status counter
///      advances only for actual terminal-asset payments attributable to this wrapper's exact native request.
///      Ambient terminal-asset balances remain inert and never increase the amount forwarded by themselves.
contract PushStreaming4626 is ERC4626, ReentrancyGuard, IPushStreaming4626 {
    using SafeERC20 for IERC20;

    uint256 private constant _VIEW_GAS = 30_000;
    uint256 private constant _ACTION_GAS = 200_000;
    uint8 private constant _CAPABILITIES = 0x11; // REQUEST_CLAIM | PUSH
    bytes32 private constant _FINALITY_PROFILE_HASH = keccak256(
        "membrane.push-streaming.request(uint256):(uint256).status(address,uint256):(uint256,uint256,bool).v1"
    );
    bytes32 private constant _EXTERNAL_KEY_DOMAIN = keccak256("membrane.push-streaming.external-key.v1");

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
    error InvalidNativeRequestId(uint256 requestId);
    error NativeRequestAlreadyUsed(uint256 requestId);
    error NativeRequestNotOpened(uint256 requestId);
    error InvalidNativeTerminalState(uint256 remainingUnits, bool terminal);
    error NativeRemainingIncreased(uint256 beforeRemaining, uint256 afterRemaining);
    error NativeCumulativeDecreased(uint256 beforePaid, uint256 afterPaid);
    error InsufficientPhysicalReceipt(uint256 required, uint256 actual);
    error NoObjectiveProgress();
    error ExternalCallFailed(bytes4 selector);
    error MalformedReturn(bytes4 selector, uint256 length);
    error MalformedBool(bytes4 selector, uint256 value);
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

    uint256 public override activeTicketId;
    uint256 public override activeNativeRequestId;
    uint256 public override activeRemainingUnits;
    uint256 public override activeCumulativePaid;
    uint256 public override receiptIndex;
    uint256 public override stateIndex;
    uint256 public override inertTerminalBalance;
    mapping(uint256 requestId => bool used) public override nativeRequestUsed;

    struct NativeStatus {
        uint256 remainingUnits;
        uint256 cumulativePaid;
        bool terminal;
    }

    event ExitRequested(
        uint256 indexed ticketId,
        uint256 indexed nativeRequestId,
        uint256 retiredShares,
        uint256 reservedPrincipalBasis,
        uint256 remainingUnits,
        uint256 cumulativePaid,
        bool terminal
    );
    event ExitCheckpointed(
        uint256 indexed ticketId,
        uint256 indexed nativeRequestId,
        address indexed caller,
        uint256 stateIndex,
        uint256 receiptIndex,
        uint256 remainingUnits,
        uint256 receipt,
        bool terminal
    );

    constructor(
        bytes32 familyId_,
        uint64 familyVersion_,
        address controller_,
        address venue_,
        address terminalAsset_,
        uint8 capabilities_,
        bytes32 finalityProfileHash_
    ) ERC20("Membrane Push Streaming", "mPUSH") ERC4626(IERC20(terminalAsset_)) {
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
        configurationHash = PushStreaming4626Hash.configurationHash(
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
        returns (uint256 ticketId, uint256 nativeRequestId, uint256 immediateReceipt, bool terminal)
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
        uint256 childBefore = token.balanceOf(address(this));
        uint256 controllerBefore = token.balanceOf(controller);
        nativeRequestId = _callUint(
            venue, abi.encodeCall(IPushStreamingVenue.request, (shares)), IPushStreamingVenue.request.selector
        );
        if (nativeRequestId == 0) revert InvalidNativeRequestId(nativeRequestId);
        if (nativeRequestUsed[nativeRequestId]) revert NativeRequestAlreadyUsed(nativeRequestId);
        uint256 innerAfter = _checkedVenueBalance();
        uint256 retired = innerBefore >= innerAfter ? innerBefore - innerAfter : 0;
        if (retired != shares) revert InvalidInnerShareDelta(shares, retired);
        _requireUnchanged(controllerBefore, token.balanceOf(controller));

        NativeStatus memory opened = _checkedStatus(nativeRequestId);
        terminal = opened.terminal;
        if (terminal != (opened.remainingUnits == 0)) {
            revert InvalidNativeTerminalState(opened.remainingUnits, terminal);
        }
        if (opened.remainingUnits > shares) {
            revert NativeRequestNotOpened(nativeRequestId);
        }

        uint256 childAfter = token.balanceOf(address(this));
        immediateReceipt = opened.cumulativePaid;
        if (childAfter < childBefore + immediateReceipt) {
            revert InsufficientPhysicalReceipt(childBefore + immediateReceipt, childAfter);
        }
        uint256 nextInert = childAfter - immediateReceipt;

        IAsyncExitLedger.OpenParams memory params = IAsyncExitLedger.OpenParams({
            capabilities: capabilities,
            venue: venue,
            terminalAsset: terminalAsset,
            intermediateAsset: address(0),
            bridgeAsset: address(0),
            beneficiary: controller,
            externalKey: _requestKey(nativeRequestId),
            retiredReceiptUnits: shares,
            reservedPrincipalBasis: reservedPrincipalBasis,
            immediateTerminalReceipt: immediateReceipt,
            bridgeAdvance: 0,
            staleAt: 0
        });
        ticketId = IAsyncExitLedger(asyncExitLedger).open(params);

        _burn(controller, shares);
        nativeRequestUsed[nativeRequestId] = true;
        stateIndex += 1;
        if (immediateReceipt != 0) receiptIndex += 1;
        inertTerminalBalance = nextInert;
        if (terminal) {
            IAsyncExitLedger(asyncExitLedger).settle(ticketId);
        } else {
            activeTicketId = ticketId;
            activeNativeRequestId = nativeRequestId;
            activeRemainingUnits = opened.remainingUnits;
            activeCumulativePaid = opened.cumulativePaid;
        }
        if (immediateReceipt != 0) _sendExact(token, controller, immediateReceipt);
        _requireIncrease(controllerBefore, token.balanceOf(controller), immediateReceipt);
        uint256 innerAfterSend = _checkedVenueBalance();
        if (innerAfterSend != innerAfter) revert InvalidInnerShareDelta(innerAfter, innerAfterSend);
        emit ExitRequested(
            ticketId,
            nativeRequestId,
            shares,
            reservedPrincipalBasis,
            opened.remainingUnits,
            opened.cumulativePaid,
            terminal
        );
    }

    function checkpointExit()
        external
        override
        nonReentrant
        returns (uint256 ticketId, uint256 nativeRequestId, uint256 receipt, bool terminal)
    {
        ticketId = activeTicketId;
        if (ticketId == 0) revert NoActiveRequest();
        _requireRuntime();
        nativeRequestId = activeNativeRequestId;
        NativeStatus memory observed = _checkedStatus(nativeRequestId);
        if (observed.remainingUnits > activeRemainingUnits) {
            revert NativeRemainingIncreased(activeRemainingUnits, observed.remainingUnits);
        }
        if (observed.cumulativePaid < activeCumulativePaid) {
            revert NativeCumulativeDecreased(activeCumulativePaid, observed.cumulativePaid);
        }
        terminal = observed.terminal;
        if (terminal != (observed.remainingUnits == 0)) {
            revert InvalidNativeTerminalState(observed.remainingUnits, terminal);
        }

        IERC20 token = IERC20(terminalAsset);
        uint256 controllerBefore = token.balanceOf(controller);
        uint256 childBefore = token.balanceOf(address(this));
        uint256 innerBefore = _checkedVenueBalance();
        receipt = observed.cumulativePaid - activeCumulativePaid;
        uint256 requiredPhysical = inertTerminalBalance + receipt;
        if (childBefore < requiredPhysical) revert InsufficientPhysicalReceipt(requiredPhysical, childBefore);
        if (observed.remainingUnits == activeRemainingUnits && receipt == 0) revert NoObjectiveProgress();
        uint256 nextInert = childBefore - receipt;

        if (receipt != 0) IAsyncExitLedger(asyncExitLedger).recordTerminalReceipt(ticketId, receipt);
        uint256 nextStateIndex = stateIndex + 1;
        stateIndex = nextStateIndex;
        uint256 nextReceiptIndex = receiptIndex;
        if (receipt != 0) {
            nextReceiptIndex += 1;
            receiptIndex = nextReceiptIndex;
        }
        inertTerminalBalance = nextInert;
        if (terminal) {
            IAsyncExitLedger(asyncExitLedger).settle(ticketId);
            _clearActive();
        } else {
            activeRemainingUnits = observed.remainingUnits;
            activeCumulativePaid = observed.cumulativePaid;
        }
        if (receipt != 0) _sendExact(token, controller, receipt);
        _requireIncrease(controllerBefore, token.balanceOf(controller), receipt);
        uint256 innerAfter = _checkedVenueBalance();
        if (innerAfter != innerBefore) revert InvalidInnerShareDelta(innerBefore, innerAfter);
        emit ExitCheckpointed(
            ticketId,
            nativeRequestId,
            msg.sender,
            nextStateIndex,
            nextReceiptIndex,
            observed.remainingUnits,
            receipt,
            terminal
        );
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

    function _checkedStatus(uint256 requestId) private view returns (NativeStatus memory value) {
        bytes memory data = abi.encodeCall(IPushStreamingVenue.status, (address(this), requestId));
        address target = venue;
        bool ok;
        uint256 length;
        uint256 terminalWord;
        assembly ("memory-safe") {
            ok := staticcall(_VIEW_GAS, target, add(data, 32), mload(data), 0, 0)
            length := returndatasize()
            if and(ok, eq(length, 96)) {
                returndatacopy(value, 0, 96)
                terminalWord := mload(add(value, 64))
            }
        }
        if (!ok) revert ExternalCallFailed(IPushStreamingVenue.status.selector);
        if (length != 96) revert MalformedReturn(IPushStreamingVenue.status.selector, length);
        if (terminalWord > 1) revert MalformedBool(IPushStreamingVenue.status.selector, terminalWord);
        value.terminal = terminalWord == 1;
    }

    function _requestKey(uint256 requestId) private view returns (bytes32) {
        return keccak256(abi.encode(_EXTERNAL_KEY_DOMAIN, block.chainid, address(this), venue, requestId));
    }

    function _clearActive() private {
        activeTicketId = 0;
        activeNativeRequestId = 0;
        activeRemainingUnits = 0;
        activeCumulativePaid = 0;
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
