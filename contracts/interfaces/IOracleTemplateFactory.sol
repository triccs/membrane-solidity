// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IOracleTemplateFactory
/// @notice Minimal surface the `Oracle` consults to authorise an adapter as an
///         asset price source. Only adapters MINTED by a registered template of
///         the canonical factory pass `isAdapter` — this is the gate that keeps
///         `Oracle.setAdapterSource` from wiring an arbitrary attacker contract
///         as a price source.
interface IOracleTemplateFactory {
    /// @return true iff `adapter` was deployed by this factory through a
    ///         registered template kind.
    function isAdapter(address adapter) external view returns (bool);
}
