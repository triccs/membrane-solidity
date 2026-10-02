// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAsyncExitLedger} from "./IAsyncExitLedger.sol";

/// @notice Immutable identity and ticket-fact binding for one asynchronous venue adapter template.
/// @dev The descriptor is evidence only. It never calls an adapter or venue and never custodies assets.
interface IAsyncAdapterDescriptor {
    struct Binding {
        address adapterTemplate;
        bytes32 adapterTemplateCodehash;
        address venue;
        address terminalAsset;
        address intermediateAsset;
        address bridgeAsset;
        uint8 capabilities;
    }

    function adapterTemplate() external view returns (address);
    function adapterTemplateCodehash() external view returns (bytes32);
    function venue() external view returns (address);
    function terminalAsset() external view returns (address);
    function intermediateAsset() external view returns (address);
    function bridgeAsset() external view returns (address);
    function capabilities() external view returns (uint8);
    function binding() external view returns (Binding memory);

    /// @notice Fails closed unless the exact bound template remains deployed with its original code
    ///         and the ledger ticket's immutable adapter facts exactly match this descriptor.
    function conforms(address candidateTemplate, IAsyncExitLedger.Ticket calldata facts) external view returns (bool);
}
