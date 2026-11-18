// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

library CancellableStreaming4626Hash {
    bytes32 internal constant CONFIGURATION_DOMAIN = keccak256("membrane.cancellable-streaming-4626.configuration.v1");

    function configurationHash(
        bytes32 familyId,
        uint64 familyVersion,
        address controller,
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
                controller,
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

/// @notice Immutable controller-scoped ERC-4626 custody for one cancellable pull-streaming venue.
interface ICancellableStreaming4626 is IERC4626 {
    struct Binding {
        address factory;
        bytes32 familyId;
        uint64 familyVersion;
        address controller;
        address venue;
        address terminalAsset;
        address intermediateAsset;
        address bridgeAsset;
        address asyncExitLedger;
        uint8 capabilities;
        bytes32 finalityProfileHash;
        bytes32 configurationHash;
        bytes32 venueRuntimeCodehash;
    }

    function factory() external view returns (address);
    function familyId() external view returns (bytes32);
    function familyVersion() external view returns (uint64);
    function controller() external view returns (address);
    function venue() external view returns (address);
    function terminalAsset() external view returns (address);
    function intermediateAsset() external pure returns (address);
    function bridgeAsset() external pure returns (address);
    function asyncExitLedger() external view returns (address);
    function capabilities() external view returns (uint8);
    function finalityProfileHash() external view returns (bytes32);
    function configurationHash() external view returns (bytes32);
    function venueRuntimeCodehash() external view returns (bytes32);
    function authenticatedInnerShares() external view returns (uint256);
    function requestEpoch() external view returns (uint256);
    function activeTicketId() external view returns (uint256);
    function activeExternalKey() external view returns (bytes32);
    function activeRequestId() external view returns (uint256);
    function activeRemainingReceiptUnits() external view returns (uint256);
    function progressIndex() external view returns (uint256);
    function nativeRequestUsed(uint256 requestId) external view returns (bool);
    function binding() external view returns (Binding memory);
    function conforms(Binding calldata expected) external view returns (bool);

    function requestExit(uint256 shares, uint256 reservedPrincipalBasis)
        external
        returns (uint256 ticketId, bytes32 externalKey, uint256 requestId);
    function progressExit()
        external
        returns (uint256 ticketId, uint256 requestId, uint256 terminalReceipt, bool terminal);
    function cancelExit() external returns (uint256 ticketId, uint256 requestId, uint256 returnedShares);
}
