// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Bytes} from "./Bytes.sol";

/// @notice Stand-in for the protocol's CDT (contracts/lib/Tokenfactory.sol
///         MembraneToken) for local anvil runs and tests. CDT is a plain
///         18-decimal ERC20 with no fee-on-transfer or rebasing, so reusing the
///         same minimal implementation is faithful. In a real deployment pass
///         the real CDT address to PocketGP's constructor instead.
contract MockCDT is Bytes {
    // NOTE: MockCDT inherits Bytes, so its decimals() metadata reads 0 (BYTES is
    // whole-unit). CDT amounts remain 18-decimal by convention throughout the
    // game (petPrice = 3e18); this 0-decimals metadata is display-only cosmetics
    // for this test mock and does not affect any CDT arithmetic.
    constructor() Bytes(msg.sender) {}
}
