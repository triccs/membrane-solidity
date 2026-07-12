// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IAggregatorV3
/// @notice Minimal Chainlink AggregatorV3 surface used by `ChainlinkAdapter`.
///         Declared locally so the port carries no external Chainlink import.
interface IAggregatorV3 {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}
