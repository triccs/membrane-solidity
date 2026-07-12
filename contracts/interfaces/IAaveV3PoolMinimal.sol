// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IAaveV3PoolMinimal
/// @notice Minimal hand-declared surface of the Aave V3 Pool used by
///         `DeploymentVaultAaveV3`.
/// @dev    L0 BOUNDARY: canonical signatures copied verbatim from
///         aave-v3-core `IPool` (Pool V3, e.g. mainnet
///         0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2). MUST be covered by
///         `test_IAaveV3PoolMinimal_AbiMatches` (pinned selectors:
///         supply(address,uint256,address,uint16),
///         withdraw(address,uint256,address)) and a `_ForkConformance` test.
///
///         `getReserveData` is deliberately NOT declared — its large struct
///         is an ABI-drift hazard across Aave minor versions. Available
///         reserve liquidity is read as `underlying.balanceOf(aToken)`
///         instead, and the vault's aToken position as
///         `aToken.balanceOf(vault)` (both plain ERC-20 calls).
interface IAaveV3PoolMinimal {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode)
        external;

    /// @dev `amount == type(uint256).max` withdraws the full balance.
    ///      Returns the amount actually withdrawn.
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
}
