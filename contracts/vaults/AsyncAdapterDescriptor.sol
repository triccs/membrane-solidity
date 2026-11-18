// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAsyncAdapterDescriptor} from "../interfaces/IAsyncAdapterDescriptor.sol";
import {IAsyncExitLedger} from "../interfaces/IAsyncExitLedger.sol";

/// @notice Dormant immutable conformance evidence for one asynchronous venue adapter template.
/// @dev This contract has no owner, upgrade path, token custody, or outgoing calls. Capabilities are
///      recorded here rather than queried from the adapter, so mutable adapter self-reporting cannot
///      change the ticket modes accepted by `conforms`.
contract AsyncAdapterDescriptor is IAsyncAdapterDescriptor {
    error ZeroAddress();
    error AddressHasNoCode(address target);
    error InvalidCapabilities(uint8 capabilities);
    error InvalidIntermediateAsset(address intermediateAsset);

    uint8 private constant _VALID_CAPABILITIES = 0x1f;

    address public immutable override adapterTemplate;
    bytes32 public immutable override adapterTemplateCodehash;
    address public immutable override venue;
    address public immutable override terminalAsset;
    address public immutable override intermediateAsset;
    address public immutable override bridgeAsset;
    uint8 public immutable override capabilities;

    constructor(
        address adapterTemplate_,
        address venue_,
        address terminalAsset_,
        address intermediateAsset_,
        address bridgeAsset_,
        uint8 capabilities_
    ) {
        _requireDeployed(adapterTemplate_);
        _requireDeployed(venue_);
        _requireDeployed(terminalAsset_);
        if (intermediateAsset_ != address(0)) _requireDeployed(intermediateAsset_);
        if (bridgeAsset_ != address(0)) _requireDeployed(bridgeAsset_);

        if (capabilities_ == 0 || capabilities_ & ~_VALID_CAPABILITIES != 0) {
            revert InvalidCapabilities(capabilities_);
        }
        if (intermediateAsset_ == terminalAsset_) revert InvalidIntermediateAsset(intermediateAsset_);
        adapterTemplate = adapterTemplate_;
        adapterTemplateCodehash = adapterTemplate_.codehash;
        venue = venue_;
        terminalAsset = terminalAsset_;
        intermediateAsset = intermediateAsset_;
        bridgeAsset = bridgeAsset_;
        capabilities = capabilities_;
    }

    function binding() external view override returns (Binding memory value) {
        value = Binding({
            adapterTemplate: adapterTemplate,
            adapterTemplateCodehash: adapterTemplateCodehash,
            venue: venue,
            terminalAsset: terminalAsset,
            intermediateAsset: intermediateAsset,
            bridgeAsset: bridgeAsset,
            capabilities: capabilities
        });
    }

    function conforms(address candidateTemplate, IAsyncExitLedger.Ticket calldata facts)
        external
        view
        override
        returns (bool)
    {
        return candidateTemplate == adapterTemplate && candidateTemplate.code.length != 0
            && candidateTemplate.codehash == adapterTemplateCodehash && venue.code.length != 0
            && terminalAsset.code.length != 0 && (intermediateAsset == address(0) || intermediateAsset.code.length != 0)
            && (bridgeAsset == address(0) || bridgeAsset.code.length != 0) && facts.capabilities == capabilities
            && facts.venue == venue && facts.terminalAsset == terminalAsset
            && facts.intermediateAsset == intermediateAsset && facts.bridgeAsset == bridgeAsset;
    }

    function _requireDeployed(address target) private view {
        if (target == address(0)) revert ZeroAddress();
        if (target.code.length == 0) revert AddressHasNoCode(target);
    }
}
