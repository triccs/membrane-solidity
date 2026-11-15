// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DirectVenueFamilyBindingHash, IDirectVenueFamilyBinding} from "../interfaces/IDirectVenueFamilyBinding.sol";

/// @notice Constructor-bound provenance for one configuration in a direct venue family.
/// @dev The contract stores identity facts only and has no asset or venue execution surface.
contract DirectVenueFamilyBinding is IDirectVenueFamilyBinding {
    error ZeroFamilyId();
    error ZeroFamilyVersion();
    error ZeroCapabilities();
    error ZeroFinalityProfileHash();
    error AddressHasNoCode(address target);

    address public immutable override factory;
    bytes32 public immutable override familyId;
    uint64 public immutable override familyVersion;
    address public immutable override venue;
    address public immutable override terminalAsset;
    address public immutable override intermediateAsset;
    address public immutable override bridgeAsset;
    uint8 public immutable override capabilities;
    bytes32 public immutable override finalityProfileHash;
    bytes32 public immutable override configurationHash;

    constructor(
        bytes32 familyId_,
        uint64 familyVersion_,
        address venue_,
        address terminalAsset_,
        address intermediateAsset_,
        address bridgeAsset_,
        uint8 capabilities_,
        bytes32 finalityProfileHash_
    ) {
        if (familyId_ == bytes32(0)) revert ZeroFamilyId();
        if (familyVersion_ == 0) revert ZeroFamilyVersion();
        if (capabilities_ == 0) revert ZeroCapabilities();
        if (finalityProfileHash_ == bytes32(0)) revert ZeroFinalityProfileHash();
        _requireDeployed(venue_);
        _requireDeployed(terminalAsset_);
        if (intermediateAsset_ != address(0)) _requireDeployed(intermediateAsset_);
        if (bridgeAsset_ != address(0)) _requireDeployed(bridgeAsset_);

        factory = msg.sender;
        familyId = familyId_;
        familyVersion = familyVersion_;
        venue = venue_;
        terminalAsset = terminalAsset_;
        intermediateAsset = intermediateAsset_;
        bridgeAsset = bridgeAsset_;
        capabilities = capabilities_;
        finalityProfileHash = finalityProfileHash_;
        configurationHash = DirectVenueFamilyBindingHash.configurationHash(
            familyId_,
            familyVersion_,
            venue_,
            terminalAsset_,
            intermediateAsset_,
            bridgeAsset_,
            capabilities_,
            finalityProfileHash_
        );
    }

    function binding() external view override returns (Binding memory value) {
        value = Binding({
            factory: factory,
            familyId: familyId,
            familyVersion: familyVersion,
            venue: venue,
            terminalAsset: terminalAsset,
            intermediateAsset: intermediateAsset,
            bridgeAsset: bridgeAsset,
            capabilities: capabilities,
            finalityProfileHash: finalityProfileHash,
            configurationHash: configurationHash
        });
    }

    function conforms(Binding calldata expected) external view override returns (bool) {
        return expected.factory == factory && expected.familyId == familyId && expected.familyVersion == familyVersion
            && expected.venue == venue && expected.terminalAsset == terminalAsset
            && expected.intermediateAsset == intermediateAsset && expected.bridgeAsset == bridgeAsset
            && expected.capabilities == capabilities && expected.finalityProfileHash == finalityProfileHash
            && expected.configurationHash == configurationHash;
    }

    function _requireDeployed(address target) private view {
        if (target.code.length == 0) revert AddressHasNoCode(target);
    }
}
