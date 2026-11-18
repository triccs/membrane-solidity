// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

library IntermediateSettlement4626Hash {
    bytes32 internal constant CONFIGURATION_DOMAIN =
        keccak256("membrane.intermediate-settlement-4626.configuration.v1");

    function configurationHash(
        bytes32 familyId,
        uint64 familyVersion,
        address controller,
        address venue,
        address converter,
        address terminalAsset,
        address intermediateAsset,
        uint8 capabilities,
        bytes32 finalityProfileHash
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                CONFIGURATION_DOMAIN,
                familyId,
                familyVersion,
                controller,
                venue,
                converter,
                terminalAsset,
                intermediateAsset,
                address(0),
                capabilities,
                finalityProfileHash
            )
        );
    }
}

/// @notice Immutable controller-scoped ERC-4626 custody for intermediate-settlement exits.
/// @dev Converter eligibility is limited to later-approved canonical direct, immutable, fixed-policy code.
interface IIntermediateSettlement4626 is IERC4626 {
    struct Binding {
        address factory;
        bytes32 familyId;
        uint64 familyVersion;
        address controller;
        address venue;
        address converter;
        address terminalAsset;
        address intermediateAsset;
        address bridgeAsset;
        address asyncExitLedger;
        uint8 capabilities;
        bytes32 finalityProfileHash;
        bytes32 configurationHash;
        bytes32 venueRuntimeCodehash;
        bytes32 converterRuntimeCodehash;
    }

    function factory() external view returns (address);
    function familyId() external view returns (bytes32);
    function familyVersion() external view returns (uint64);
    function controller() external view returns (address);
    function venue() external view returns (address);
    function converter() external view returns (address);
    function terminalAsset() external view returns (address);
    function intermediateAsset() external view returns (address);
    function bridgeAsset() external pure returns (address);
    function asyncExitLedger() external view returns (address);
    function capabilities() external view returns (uint8);
    function finalityProfileHash() external view returns (bytes32);
    function configurationHash() external view returns (bytes32);
    function venueRuntimeCodehash() external view returns (bytes32);
    function converterRuntimeCodehash() external view returns (bytes32);
    function authenticatedInnerShares() external view returns (uint256);
    function requestEpoch() external view returns (uint256);
    function activeTicketId() external view returns (uint256);
    function activeExternalKey() external view returns (bytes32);
    function activeRequestId() external view returns (uint256);
    function activeRemainingClaim() external view returns (uint256);
    function activeOutstandingIntermediate() external view returns (uint256);
    function nativeTerminal() external view returns (bool);
    function progressIndex() external view returns (uint256);
    function nativeRequestUsed(uint256 requestId) external view returns (bool);
    function binding() external view returns (Binding memory);
    function conforms(Binding calldata expected) external view returns (bool);

    function requestExit(uint256 shares, uint256 reservedPrincipalBasis)
        external
        returns (uint256 ticketId, bytes32 externalKey, uint256 requestId);
    function claimIntermediate()
        external
        returns (uint256 ticketId, uint256 requestId, uint256 intermediateReceipt, bool terminal);
    /// @notice Converts the entire outstanding intermediate balance after native finality.
    /// @dev A fixed all-outstanding conversion prevents permissionless callers from changing floor rounding by partition.
    function convertIntermediate(uint256 units)
        external
        returns (uint256 ticketId, uint256 unitsConsumed, uint256 terminalReceipt, bool settled);
}
