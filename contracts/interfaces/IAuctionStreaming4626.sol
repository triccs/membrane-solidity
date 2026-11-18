// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

library AuctionStreaming4626Hash {
    bytes32 internal constant CONFIGURATION_DOMAIN = keccak256("membrane.auction-streaming-4626.configuration.v1");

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

/// @notice Immutable controller-scoped ERC-4626 custody for one push-only auction venue.
interface IAuctionStreaming4626 is IERC4626 {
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
    function workEpoch() external view returns (uint256);
    function activeTicketId() external view returns (uint256);
    function activeWorkRoot() external view returns (bytes32);
    function activeAttemptId() external view returns (bytes32);
    function activeRemainingUnits() external view returns (uint256);
    function activeCumulativePaid() external view returns (uint256);
    function activeDeadline() external view returns (uint64);
    function attemptIndex() external view returns (uint256);
    function receiptIndex() external view returns (uint256);
    function stateIndex() external view returns (uint256);
    function inertTerminalBalance() external view returns (uint256);
    function workRootUsed(bytes32 workRoot) external view returns (bool);
    function attemptUsed(bytes32 workRoot, bytes32 attemptId) external view returns (bool);
    function binding() external view returns (Binding memory);
    function conforms(Binding calldata expected) external view returns (bool);

    function startExit(uint256 shares, uint256 reservedPrincipalBasis)
        external
        returns (uint256 ticketId, bytes32 workRoot, bytes32 attemptId, uint256 immediateReceipt, bool terminal);
    function checkpointExit()
        external
        returns (uint256 ticketId, bytes32 workRoot, uint256 terminalReceipt, bool terminal);
    function rekickExit() external returns (uint256 ticketId, bytes32 workRoot, bytes32 newAttemptId);
}
