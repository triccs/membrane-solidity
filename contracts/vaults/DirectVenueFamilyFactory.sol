// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DirectVenueFamilyBinding} from "./DirectVenueFamilyBinding.sol";
import {DirectVenueFamilyBindingHash} from "../interfaces/IDirectVenueFamilyBinding.sol";

/// @notice Permissionless deterministic construction for one immutable direct venue family.
/// @dev The family facts are fixed when this factory is constructed. Configuration registration
///      occurs only after successful child construction.
contract DirectVenueFamilyFactory {
    error ZeroFamilyId();
    error ZeroFamilyVersion();
    error ZeroCapabilities();
    error ZeroFinalityProfileHash();
    error BindingAlreadyExists(bytes32 configurationHash, address binding);

    bytes32 public immutable familyId;
    uint64 public immutable familyVersion;
    uint8 public immutable capabilities;
    bytes32 public immutable finalityProfileHash;

    mapping(bytes32 configurationHash => address binding) private _bindingFor;
    mapping(address binding => bytes32 configurationHash) public bindingConfigurationHash;
    mapping(address binding => bytes32 runtimeCodehash) public bindingRuntimeCodehash;
    address[] public allBindings;

    event BindingCreated(
        address indexed binding,
        bytes32 indexed configurationHash,
        address indexed creator,
        address venue,
        address terminalAsset,
        address intermediateAsset,
        address bridgeAsset
    );

    constructor(bytes32 familyId_, uint64 familyVersion_, uint8 capabilities_, bytes32 finalityProfileHash_) {
        if (familyId_ == bytes32(0)) revert ZeroFamilyId();
        if (familyVersion_ == 0) revert ZeroFamilyVersion();
        if (capabilities_ == 0) revert ZeroCapabilities();
        if (finalityProfileHash_ == bytes32(0)) revert ZeroFinalityProfileHash();

        familyId = familyId_;
        familyVersion = familyVersion_;
        capabilities = capabilities_;
        finalityProfileHash = finalityProfileHash_;
    }

    function createBinding(address venue, address terminalAsset, address intermediateAsset, address bridgeAsset)
        external
        returns (address child)
    {
        bytes32 configHash = configurationHash(venue, terminalAsset, intermediateAsset, bridgeAsset);
        address existing = _bindingFor[configHash];
        if (existing != address(0)) revert BindingAlreadyExists(configHash, existing);

        child = address(
            new DirectVenueFamilyBinding{salt: configHash}(
                familyId,
                familyVersion,
                venue,
                terminalAsset,
                intermediateAsset,
                bridgeAsset,
                capabilities,
                finalityProfileHash
            )
        );

        bytes32 runtimeCodehash = child.codehash;
        _bindingFor[configHash] = child;
        bindingConfigurationHash[child] = configHash;
        bindingRuntimeCodehash[child] = runtimeCodehash;
        allBindings.push(child);

        emit BindingCreated(child, configHash, msg.sender, venue, terminalAsset, intermediateAsset, bridgeAsset);
    }

    function predictBinding(address venue, address terminalAsset, address intermediateAsset, address bridgeAsset)
        external
        view
        returns (address predicted)
    {
        bytes32 configHash = configurationHash(venue, terminalAsset, intermediateAsset, bridgeAsset);
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                type(DirectVenueFamilyBinding).creationCode,
                abi.encode(
                    familyId,
                    familyVersion,
                    venue,
                    terminalAsset,
                    intermediateAsset,
                    bridgeAsset,
                    capabilities,
                    finalityProfileHash
                )
            )
        );
        predicted = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), configHash, initCodeHash))))
        );
    }

    function configurationHash(address venue, address terminalAsset, address intermediateAsset, address bridgeAsset)
        public
        view
        returns (bytes32)
    {
        return DirectVenueFamilyBindingHash.configurationHash(
            familyId,
            familyVersion,
            venue,
            terminalAsset,
            intermediateAsset,
            bridgeAsset,
            capabilities,
            finalityProfileHash
        );
    }

    function bindingFor(bytes32 configHash) external view returns (address) {
        return _bindingFor[configHash];
    }

    function isFactoryBinding(address candidate) external view returns (bool) {
        bytes32 configHash = bindingConfigurationHash[candidate];
        bytes32 runtimeCodehash = bindingRuntimeCodehash[candidate];
        return candidate != address(0) && runtimeCodehash != bytes32(0) && _bindingFor[configHash] == candidate
            && candidate.codehash == runtimeCodehash;
    }

    function allBindingsLength() external view returns (uint256) {
        return allBindings.length;
    }
}
