// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CuratorBondEscrow} from "./CuratorBondEscrow.sol";
import {KeeperExecutionReserveEscrow} from "./KeeperExecutionReserveEscrow.sol";

/// @notice Holds both escrow creation bytecodes outside the CuratorVaultFactory
///         runtime. Each instance is bound to the factory that constructed it.
contract CuratorEscrowDeployer {
    address public immutable factory;

    error NotFactory(address caller);

    constructor() {
        factory = msg.sender;
    }

    function deployBond(address vault, address registry, address pairedAsset, address recoveryLedger)
        external
        returns (address escrow)
    {
        if (msg.sender != factory) revert NotFactory(msg.sender);
        escrow = address(new CuratorBondEscrow(vault, registry, pairedAsset, recoveryLedger));
    }

    function deployKeeper(address vault, address pairedAsset, address reserveLedger) external returns (address escrow) {
        if (msg.sender != factory) revert NotFactory(msg.sender);
        escrow = address(new KeeperExecutionReserveEscrow(vault, pairedAsset, reserveLedger));
    }
}
