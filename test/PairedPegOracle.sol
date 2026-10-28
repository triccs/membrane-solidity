// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  PairedPegOracle
/// @notice Test oracle for the Transmuter's T25 USDC depeg breaker
///         (`setPairedPriceOracle`). Reads $1 and safe by default, so a
///         fixture that wires it keeps public USDC→CDT open, exactly as it
///         was before T25. Unwired, the breaker is fail-closed.
contract PairedPegOracle {
    uint256 public price = 1e18;
    bool public safe = true;

    function setPrice(uint256 p) external {
        price = p;
    }

    function setSafe(bool s) external {
        safe = s;
    }

    function getPrice(bytes32) external view returns (uint256, uint256) {
        return (price, block.timestamp);
    }

    function isPriceSafe(bytes32) external view returns (bool) {
        return safe;
    }
}
