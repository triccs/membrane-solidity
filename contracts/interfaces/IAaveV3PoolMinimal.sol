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
///         is an ABI-drift hazard across Aave minor versions. The vault's
///         aToken position is read as `aToken.balanceOf(vault)`.
///
///         B1 (Aave >= 3.1 virtual accounting): available reserve liquidity
///         is `getVirtualUnderlyingBalance`, NOT `underlying.balanceOf(aToken)`.
///         `withdraw` debits the virtual balance with a CHECKED subtraction
///         (aave-v3-origin `ReserveLogic.updateInterestRatesAndVirtualBalance`),
///         so tokens donated to the aToken raise its balance above anything a
///         withdraw can pay. Every underlying outflow (withdraw, borrow,
///         flashloan, liquidation) debits the virtual balance FIRST, so
///         `underlying.balanceOf(aToken) >= getVirtualUnderlyingBalance` holds
///         and the token-balance read is redundant. Requires Aave >= 3.1: on an
///         older pool the call reverts and the factory's funded probe refuses
///         the instance (fail closed).
///         Pinned additionally: getVirtualUnderlyingBalance(address),
///         getConfiguration(address).
interface IAaveV3PoolMinimal {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode)
        external;

    /// @dev `amount == type(uint256).max` withdraws the full balance.
    ///      Returns the amount actually withdrawn.
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    /// @dev Aave >= 3.1: the reserve's booked (virtual) underlying — the
    ///      ceiling on any single `withdraw`. Returns uint128 on the pool; a
    ///      uint128 ABI-decodes losslessly into this uint256.
    function getVirtualUnderlyingBalance(address asset) external view returns (uint128);

    /// @dev Returns `DataTypes.ReserveConfigurationMap` (`struct { uint256 data; }`).
    ///      A one-word static struct ABI-encodes identically to a bare uint256,
    ///      and the bitmap layout is stable since v3.0: bit 56 = ACTIVE,
    ///      bit 60 = PAUSED (`ReserveConfiguration.sol`). `withdraw` requires
    ///      ACTIVE and not PAUSED (`ValidationLogic.validateWithdraw`).
    function getConfiguration(address asset) external view returns (uint256);
}
