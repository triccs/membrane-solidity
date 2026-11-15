// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IExternalVenue4626} from "../interfaces/IExternalVenue4626.sol";
import {ISynchronousTerminal4626, SynchronousTerminal4626Hash} from "../interfaces/ISynchronousTerminal4626.sol";

/// @notice Nontransferable ERC-4626 shares over one constructor-bound terminal ERC-4626 venue.
/// @dev Only measured inner shares are authenticated. Direct terminal-token and inner-share donations are inert.
contract SynchronousTerminal4626 is ERC4626, ReentrancyGuard, ISynchronousTerminal4626 {
    using SafeERC20 for IERC20;

    uint256 private constant _VIEW_GAS = 30_000;
    uint8 private constant _CAPABILITIES = 1;
    bytes32 private constant _FINALITY_PROFILE_HASH = keccak256("membrane.synchronous-terminal.same-call.v1");

    error ZeroFamilyId();
    error ZeroFamilyVersion();
    error InvalidCapabilities(uint8 capabilities);
    error InvalidFinalityProfileHash(bytes32 finalityProfileHash);
    error AddressHasNoCode(address target);
    error VenueAssetReadFailed(address venue);
    error VenueAssetMismatch(address expected, address actual);
    error SharesNotTransferable();
    error UnsupportedOperation();
    error InvalidReceiver(address receiver);
    error UnauthorizedOwner(address caller, address owner);
    error ZeroAssets();
    error ZeroShares();
    error IssuanceClosed();
    error AuthenticatedValueUnavailable();
    error ShareInvariantMismatch(uint256 supply, uint256 authenticated);
    error InvalidTerminalAssetDelta(uint256 expected, uint256 actual);
    error InvalidInnerShareDelta(uint256 expectedMaximum, uint256 actual);
    error InsufficientAuthenticatedBacking(uint256 physical, uint256 authenticated);

    address public immutable override factory;
    bytes32 public immutable override familyId;
    uint64 public immutable override familyVersion;
    address public immutable override venue;
    address public immutable override terminalAsset;
    uint8 public immutable override capabilities;
    bytes32 public immutable override finalityProfileHash;
    bytes32 public immutable override configurationHash;

    constructor(
        bytes32 familyId_,
        uint64 familyVersion_,
        address venue_,
        address terminalAsset_,
        uint8 capabilities_,
        bytes32 finalityProfileHash_
    ) ERC20("Membrane Synchronous Terminal", "mSYNC") ERC4626(IERC20(terminalAsset_)) {
        if (familyId_ == bytes32(0)) revert ZeroFamilyId();
        if (familyVersion_ == 0) revert ZeroFamilyVersion();
        if (capabilities_ != _CAPABILITIES) revert InvalidCapabilities(capabilities_);
        if (finalityProfileHash_ != _FINALITY_PROFILE_HASH) {
            revert InvalidFinalityProfileHash(finalityProfileHash_);
        }
        _requireDeployed(venue_);
        _requireDeployed(terminalAsset_);
        (bool assetOk, uint256 venueAssetWord) = _boundedUint0(venue_, IExternalVenue4626.asset.selector);
        if (!assetOk || venueAssetWord > type(uint160).max) revert VenueAssetReadFailed(venue_);
        address venueAsset = address(uint160(venueAssetWord));
        if (venueAsset != terminalAsset_) revert VenueAssetMismatch(terminalAsset_, venueAsset);

        factory = msg.sender;
        familyId = familyId_;
        familyVersion = familyVersion_;
        venue = venue_;
        terminalAsset = terminalAsset_;
        capabilities = capabilities_;
        finalityProfileHash = finalityProfileHash_;
        configurationHash = SynchronousTerminal4626Hash.configurationHash(
            familyId_, familyVersion_, venue_, terminalAsset_, capabilities_, finalityProfileHash_
        );
    }

    function intermediateAsset() external pure override returns (address) {
        return address(0);
    }

    function bridgeAsset() external pure override returns (address) {
        return address(0);
    }

    function authenticatedInnerShares() public view override returns (uint256) {
        return totalSupply();
    }

    function binding() external view override returns (Binding memory value) {
        value = Binding({
            factory: factory,
            familyId: familyId,
            familyVersion: familyVersion,
            venue: venue,
            terminalAsset: terminalAsset,
            intermediateAsset: address(0),
            bridgeAsset: address(0),
            capabilities: capabilities,
            finalityProfileHash: finalityProfileHash,
            configurationHash: configurationHash
        });
    }

    function conforms(Binding calldata expected) external view override returns (bool) {
        return expected.factory == factory && expected.familyId == familyId && expected.familyVersion == familyVersion
            && expected.venue == venue && expected.terminalAsset == terminalAsset
            && expected.intermediateAsset == address(0) && expected.bridgeAsset == address(0)
            && expected.capabilities == capabilities && expected.finalityProfileHash == finalityProfileHash
            && expected.configurationHash == configurationHash;
    }

    function totalAssets() public view override(ERC4626, IERC4626) returns (uint256) {
        (bool ok, uint256 value) = _authenticatedValue();
        if (!ok) revert AuthenticatedValueUnavailable();
        return value;
    }

    function convertToShares(uint256 assets) public view override(ERC4626, IERC4626) returns (uint256) {
        (bool ok, uint256 shares) = _boundedUint1(venue, IExternalVenue4626.convertToShares.selector, assets);
        if (!ok) revert AuthenticatedValueUnavailable();
        return shares;
    }

    function convertToAssets(uint256 shares) public view override(ERC4626, IERC4626) returns (uint256) {
        if (shares == 0) return 0;
        uint256 authenticated = totalSupply();
        (bool physicalOk, uint256 physical) = _venueBalance();
        if (!physicalOk || physical < authenticated) revert AuthenticatedValueUnavailable();
        (bool previewOk, uint256 value) = _boundedUint1(venue, IExternalVenue4626.previewRedeem.selector, shares);
        if (!previewOk) revert AuthenticatedValueUnavailable();
        return value;
    }

    function maxDeposit(address receiver) public view override(ERC4626, IERC4626) returns (uint256) {
        (bool quoteOk, bool issuanceOpen, uint256 cap) = _depositLimit(receiver);
        return quoteOk && issuanceOpen ? cap : 0;
    }

    function maxMint(address) public pure override(ERC4626, IERC4626) returns (uint256) {
        return 0;
    }

    function maxWithdraw(address owner) public view override(ERC4626, IERC4626) returns (uint256) {
        uint256 authenticated = totalSupply();
        if (authenticated == 0) return 0;
        (bool physicalOk, uint256 physical) = _venueBalance();
        if (!physicalOk || physical < authenticated) return 0;
        uint256 ownerInner = balanceOf(owner);
        if (ownerInner == 0) return 0;
        (bool previewOk, uint256 ownerValue) =
            _boundedUint1(venue, IExternalVenue4626.previewRedeem.selector, ownerInner);
        if (!previewOk) return 0;
        (bool liquidOk, uint256 liquid) =
            _boundedUint1(venue, IExternalVenue4626.maxWithdraw.selector, uint256(uint160(address(this))));
        if (!liquidOk) return 0;
        return ownerValue < liquid ? ownerValue : liquid;
    }

    function maxRedeem(address owner) public view override(ERC4626, IERC4626) returns (uint256) {
        uint256 authenticated = totalSupply();
        (bool physicalOk, uint256 physical) = _venueBalance();
        return physicalOk && physical >= authenticated ? balanceOf(owner) : 0;
    }

    function previewDeposit(uint256 assets) public view override(ERC4626, IERC4626) returns (uint256) {
        (bool quoteOk, bool issuanceOpen, uint256 cap) = _depositLimit(address(this));
        if (!quoteOk) revert AuthenticatedValueUnavailable();
        if (!issuanceOpen || assets > cap) return 0;
        (bool previewOk, uint256 shares) = _boundedUint1(venue, IExternalVenue4626.previewDeposit.selector, assets);
        if (!previewOk) revert AuthenticatedValueUnavailable();
        return shares;
    }

    function previewMint(uint256) public pure override(ERC4626, IERC4626) returns (uint256) {
        return type(uint256).max;
    }

    function previewWithdraw(uint256 assets) public view override(ERC4626, IERC4626) returns (uint256) {
        uint256 authenticated = totalSupply();
        (bool physicalOk, uint256 physical) = _venueBalance();
        if (!physicalOk || physical < authenticated) revert AuthenticatedValueUnavailable();
        (bool previewOk, uint256 shares) = _boundedUint1(venue, IExternalVenue4626.previewWithdraw.selector, assets);
        if (!previewOk) revert AuthenticatedValueUnavailable();
        return shares;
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
        if (assets == 0) revert ZeroAssets();
        if (receiver == address(0)) revert InvalidReceiver(receiver);
        uint256 cap = maxDeposit(receiver);
        if (cap < assets) revert IssuanceClosed();

        IERC20 token = IERC20(terminalAsset);
        uint256 callerBefore = token.balanceOf(msg.sender);
        uint256 childBefore = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), assets);
        uint256 callerAfter = token.balanceOf(msg.sender);
        uint256 childAfterIn = token.balanceOf(address(this));
        _requireDecrease(callerBefore, callerAfter, assets);
        _requireIncrease(childBefore, childAfterIn, assets);

        (bool balanceOk, uint256 innerBefore) = _venueBalance();
        uint256 authenticated = totalSupply();
        if (!balanceOk || innerBefore < authenticated) {
            revert InsufficientAuthenticatedBacking(innerBefore, authenticated);
        }
        token.forceApprove(venue, assets);
        IExternalVenue4626(venue).deposit(assets, address(this));
        token.forceApprove(venue, 0);
        uint256 childAfterVenue = token.balanceOf(address(this));
        _requireDecrease(childAfterIn, childAfterVenue, assets);
        (balanceOk, innerBefore) = _measureInnerIncrease(innerBefore);
        if (!balanceOk) revert InvalidInnerShareDelta(type(uint256).max, 0);

        shares = innerBefore;
        _mint(receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function mint(uint256, address) public override(ERC4626, IERC4626) nonReentrant returns (uint256) {
        revert UnsupportedOperation();
    }

    function withdraw(uint256 assets, address receiver, address owner)
        public
        override(ERC4626, IERC4626)
        nonReentrant
        returns (uint256 shares)
    {
        if (assets == 0) revert ZeroAssets();
        _requireExitParties(receiver, owner);
        uint256 max = maxWithdraw(owner);
        if (assets > max) revert ERC4626ExceededMaxWithdraw(owner, assets, max);

        uint256 authenticatedBefore = totalSupply();
        (bool balanceOk, uint256 innerBefore) = _venueBalance();
        if (!balanceOk || innerBefore < authenticatedBefore) {
            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedBefore);
        }
        IERC20 token = IERC20(terminalAsset);
        uint256 childBefore = token.balanceOf(address(this));
        IExternalVenue4626(venue).withdraw(assets, address(this), address(this));
        uint256 childAfterVenue = token.balanceOf(address(this));
        _requireIncrease(childBefore, childAfterVenue, assets);
        uint256 innerBurned = _measureInnerDecrease(innerBefore, authenticatedBefore);
        shares = innerBurned;
        if (shares == 0 || balanceOf(owner) < shares) revert ZeroShares();

        _burn(owner, shares);
        _sendExact(token, receiver, assets);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function redeem(uint256 shares, address receiver, address owner)
        public
        override(ERC4626, IERC4626)
        nonReentrant
        returns (uint256 assets)
    {
        if (shares == 0) revert ZeroShares();
        _requireExitParties(receiver, owner);
        uint256 ownerBalance = balanceOf(owner);
        if (shares > ownerBalance) revert ERC4626ExceededMaxRedeem(owner, shares, ownerBalance);

        uint256 authenticatedBefore = totalSupply();
        (bool balanceOk, uint256 innerBefore) = _venueBalance();
        if (!balanceOk || innerBefore < authenticatedBefore) {
            revert InsufficientAuthenticatedBacking(innerBefore, authenticatedBefore);
        }
        uint256 innerToRetire = shares;

        IERC20 token = IERC20(terminalAsset);
        uint256 childBefore = token.balanceOf(address(this));
        IExternalVenue4626(venue).redeem(innerToRetire, address(this), address(this));
        uint256 childAfterVenue = token.balanceOf(address(this));
        if (childAfterVenue < childBefore) revert InvalidTerminalAssetDelta(0, childBefore - childAfterVenue);
        assets = childAfterVenue - childBefore;
        uint256 innerBurned = _measureInnerDecrease(innerBefore, authenticatedBefore);
        if (innerBurned != innerToRetire) revert InvalidInnerShareDelta(innerToRetire, innerBurned);

        _burn(owner, shares);
        if (assets != 0) _sendExact(token, receiver, assets);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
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

    function _authenticatedValue() private view returns (bool ok, uint256 value) {
        uint256 authenticated = totalSupply();
        if (authenticated == 0) return (true, 0);
        (bool balanceOk, uint256 physical) = _venueBalance();
        if (!balanceOk || physical < authenticated) return (false, 0);
        return _boundedUint1(venue, IExternalVenue4626.previewRedeem.selector, authenticated);
    }

    function _depositLimit(address receiver) private view returns (bool quoteOk, bool issuanceOpen, uint256 cap) {
        if (receiver == address(0)) return (false, false, 0);
        (quoteOk, cap) = _boundedUint1(venue, IExternalVenue4626.maxDeposit.selector, uint256(uint160(address(this))));
        if (!quoteOk) return (false, false, 0);
        if (totalSupply() == 0) return (true, true, cap);
        (bool valueOk, uint256 value) = _authenticatedValue();
        if (!valueOk) return (false, false, 0);
        return (true, value != 0, cap);
    }

    function _venueBalance() private view returns (bool ok, uint256 balance) {
        return _boundedUint1(venue, IExternalVenue4626.balanceOf.selector, uint256(uint160(address(this))));
    }

    function _measureInnerIncrease(uint256 beforeBalance) private view returns (bool ok, uint256 increase) {
        uint256 afterBalance;
        (ok, afterBalance) = _venueBalance();
        if (!ok || afterBalance <= beforeBalance) return (false, 0);
        return (true, afterBalance - beforeBalance);
    }

    function _measureInnerDecrease(uint256 beforeBalance, uint256 authenticatedMaximum)
        private
        view
        returns (uint256 decrease)
    {
        (bool ok, uint256 afterBalance) = _venueBalance();
        if (!ok || afterBalance >= beforeBalance) revert InvalidInnerShareDelta(authenticatedMaximum, 0);
        decrease = beforeBalance - afterBalance;
        if (decrease > authenticatedMaximum) revert InvalidInnerShareDelta(authenticatedMaximum, decrease);
    }

    function _requireExitParties(address receiver, address owner) private view {
        if (receiver == address(0) || receiver == address(this)) revert InvalidReceiver(receiver);
        if (owner != msg.sender) revert UnauthorizedOwner(msg.sender, owner);
    }

    function _sendExact(IERC20 token, address receiver, uint256 amount) private {
        uint256 childBefore = token.balanceOf(address(this));
        uint256 receiverBefore = token.balanceOf(receiver);
        token.safeTransfer(receiver, amount);
        uint256 childAfter = token.balanceOf(address(this));
        uint256 receiverAfter = token.balanceOf(receiver);
        _requireDecrease(childBefore, childAfter, amount);
        _requireIncrease(receiverBefore, receiverAfter, amount);
    }

    function _requireIncrease(uint256 beforeBalance, uint256 afterBalance, uint256 expected) private pure {
        uint256 actual = afterBalance >= beforeBalance ? afterBalance - beforeBalance : 0;
        if (actual != expected) revert InvalidTerminalAssetDelta(expected, actual);
    }

    function _requireDecrease(uint256 beforeBalance, uint256 afterBalance, uint256 expected) private pure {
        uint256 actual = beforeBalance >= afterBalance ? beforeBalance - afterBalance : 0;
        if (actual != expected) revert InvalidTerminalAssetDelta(expected, actual);
    }

    function _requireDeployed(address target) private view {
        if (target.code.length == 0) revert AddressHasNoCode(target);
    }

    function _boundedUint0(address target, bytes4 selector) private view returns (bool ok, uint256 value) {
        uint32 selectorWord = uint32(selector);
        uint256 returnSize;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, shl(224, selectorWord))
            ok := staticcall(_VIEW_GAS, target, ptr, 4, ptr, 32)
            returnSize := returndatasize()
            value := mload(ptr)
        }
        ok = ok && returnSize == 32;
    }

    function _boundedUint1(address target, bytes4 selector, uint256 argument)
        private
        view
        returns (bool ok, uint256 value)
    {
        uint32 selectorWord = uint32(selector);
        uint256 returnSize;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, shl(224, selectorWord))
            mstore(add(ptr, 4), argument)
            ok := staticcall(_VIEW_GAS, target, ptr, 36, ptr, 32)
            returnSize := returndatasize()
            value := mload(ptr)
        }
        ok = ok && returnSize == 32;
    }
}
