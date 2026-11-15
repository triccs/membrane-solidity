// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

library DirectVenueFamilyBindingHash {
    bytes32 internal constant CONFIGURATION_DOMAIN = keccak256("membrane.direct-venue-family-binding.configuration.v1");

    /// @dev The recognizing factory is deliberately excluded so the hash names the semantic family configuration.
    ///      Canonicality additionally requires the child's factory fact, that factory's mapping, and its runtime hash.
    function configurationHash(
        bytes32 familyId,
        uint64 familyVersion,
        address venue,
        address terminalAsset,
        address intermediateAsset,
        address bridgeAsset,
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
                intermediateAsset,
                bridgeAsset,
                capabilities,
                finalityProfileHash
            )
        );
    }
}

/// @notice Immutable provenance facts for one direct venue-family configuration.
/// @dev This interface describes identity only. It defines no venue execution or asset movement.
interface IDirectVenueFamilyBinding {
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
    function intermediateAsset() external view returns (address);
    function bridgeAsset() external view returns (address);
    function capabilities() external view returns (uint8);
    function finalityProfileHash() external view returns (bytes32);
    function configurationHash() external view returns (bytes32);
    function binding() external view returns (Binding memory);

    /// @notice Compares every immutable provenance fact with an expected binding.
    /// @dev A true result is identity evidence only; the selected factory must also recognize the child.
    function conforms(Binding calldata expected) external view returns (bool);
}
