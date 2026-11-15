// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SynchronousTerminal4626Hash} from "../interfaces/ISynchronousTerminal4626.sol";
import {SynchronousTerminal4626} from "./SynchronousTerminal4626.sol";

/// @notice Ownerless permissionless CREATE2 factory for one immutable synchronous-terminal family.
contract SynchronousTerminal4626Factory {
    uint8 private constant _CAPABILITIES = 1;
    bytes32 private constant _FINALITY_PROFILE_HASH = keccak256("membrane.synchronous-terminal.same-call.v1");

    error ZeroFamilyId();
    error ZeroFamilyVersion();
    error TerminalAlreadyExists(bytes32 configurationHash, address terminal);

    bytes32 public immutable familyId;
    uint64 public immutable familyVersion;
    uint8 public immutable capabilities;
    bytes32 public immutable finalityProfileHash;

    mapping(bytes32 configurationHash => address terminal) private _terminalFor;
    mapping(address terminal => bytes32 configurationHash) public terminalConfigurationHash;
    mapping(address terminal => bytes32 runtimeCodehash) public terminalRuntimeCodehash;
    address[] public allTerminals;

    event TerminalCreated(
        address indexed terminal,
        bytes32 indexed configurationHash,
        address indexed creator,
        address venue,
        address terminalAsset
    );

    constructor(bytes32 familyId_, uint64 familyVersion_) {
        if (familyId_ == bytes32(0)) revert ZeroFamilyId();
        if (familyVersion_ == 0) revert ZeroFamilyVersion();
        familyId = familyId_;
        familyVersion = familyVersion_;
        capabilities = _CAPABILITIES;
        finalityProfileHash = _FINALITY_PROFILE_HASH;
    }

    function createTerminal(address venue, address terminalAsset) external returns (address child) {
        bytes32 configHash = configurationHash(venue, terminalAsset);
        address existing = _terminalFor[configHash];
        if (existing != address(0)) revert TerminalAlreadyExists(configHash, existing);

        child = address(
            new SynchronousTerminal4626{salt: configHash}(
                familyId, familyVersion, venue, terminalAsset, capabilities, finalityProfileHash
            )
        );
        bytes32 runtimeCodehash = child.codehash;
        _terminalFor[configHash] = child;
        terminalConfigurationHash[child] = configHash;
        terminalRuntimeCodehash[child] = runtimeCodehash;
        allTerminals.push(child);
        emit TerminalCreated(child, configHash, msg.sender, venue, terminalAsset);
    }

    function predictTerminal(address venue, address terminalAsset) external view returns (address predicted) {
        bytes32 configHash = configurationHash(venue, terminalAsset);
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                type(SynchronousTerminal4626).creationCode,
                abi.encode(familyId, familyVersion, venue, terminalAsset, capabilities, finalityProfileHash)
            )
        );
        predicted = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), configHash, initCodeHash))))
        );
    }

    function configurationHash(address venue, address terminalAsset) public view returns (bytes32) {
        return SynchronousTerminal4626Hash.configurationHash(
            familyId, familyVersion, venue, terminalAsset, capabilities, finalityProfileHash
        );
    }

    function terminalFor(bytes32 configHash) external view returns (address) {
        return _terminalFor[configHash];
    }

    function isFactoryTerminal(address candidate) external view returns (bool) {
        bytes32 configHash = terminalConfigurationHash[candidate];
        bytes32 runtimeCodehash = terminalRuntimeCodehash[candidate];
        return candidate != address(0) && runtimeCodehash != bytes32(0) && _terminalFor[configHash] == candidate
            && candidate.codehash == runtimeCodehash;
    }

    function allTerminalsLength() external view returns (uint256) {
        return allTerminals.length;
    }
}
