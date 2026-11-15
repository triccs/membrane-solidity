// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

library SynchronousTerminal4626Hash {
    bytes32 internal constant CONFIGURATION_DOMAIN = keccak256("membrane.synchronous-terminal-4626.configuration.v1");

    function configurationHash(
        bytes32 familyId,
        uint64 familyVersion,
        address venue,
        address terminalAsset,
        uint8 capabilities,
        bytes32 finalityProfileHash
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                CONFIGURATION_DOMAIN,
                familyId,
                familyVersion,
                venue,
                terminalAsset,
                address(0),
                address(0),
                capabilities,
                finalityProfileHash
            )
        );
    }
}

/// @notice Immutable provenance and execution surface for a one-layer synchronous ERC-4626 terminal.
interface ISynchronousTerminal4626 is IERC4626 {
    struct Binding {
        address factory;
        bytes32 familyId;
        uint64 familyVersion;
        address venue;
        address terminalAsset;
        address intermediateAsset;
        address bridgeAsset;
        uint8 capabilities;
        bytes32 finalityProfileHash;
        bytes32 configurationHash;
    }

    function factory() external view returns (address);
    function familyId() external view returns (bytes32);
    function familyVersion() external view returns (uint64);
    function venue() external view returns (address);
    function terminalAsset() external view returns (address);
    function intermediateAsset() external pure returns (address);
    function bridgeAsset() external pure returns (address);
    function capabilities() external view returns (uint8);
    function finalityProfileHash() external view returns (bytes32);
    function configurationHash() external view returns (bytes32);
    function authenticatedInnerShares() external view returns (uint256);
    function binding() external view returns (Binding memory);
    function conforms(Binding calldata expected) external view returns (bool);
}
