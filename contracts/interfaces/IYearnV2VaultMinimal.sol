// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IYearnV2VaultMinimal
/// @notice Minimal hand-declared surface of a Yearn V2 vault used by
///         `DeploymentVaultYearnV2`. Yearn V2 is NOT ERC-4626:
///         `withdraw` is SHARE-denominated, valuation goes through
///         `pricePerShare()` (scaled by `10 ** decimals()`), and the
///         underlying is exposed as `token()`.
/// @dev    L0 BOUNDARY: canonical signatures copied verbatim from the
///         Yearn V2 Vault API v0.4.x (Vyper), e.g. yvUSDC
///         0xa354F35829Ae975e850e23e9615b11Da1B3dC4DE. MUST be covered by
///         `test_IYearnV2VaultMinimal_AbiMatches` (pinned selectors +
///         negative control) and a `_ForkConformance` probe.
///
///         NOTE: Yearn V3 vaults ARE ERC-4626 — plug those into
///         `DeploymentVault4626` (implId "erc4626"); never this interface.
interface IYearnV2VaultMinimal {
    // ERC-20 subset (yv shares)
    function balanceOf(address owner) external view returns (uint256);
    function decimals() external view returns (uint256);

    /// @notice Underlying want token.
    function token() external view returns (address);

    /// @notice Underlying per share, scaled by 10**decimals().
    function pricePerShare() external view returns (uint256);

    /// @notice Deposit `amount` of underlying; returns shares minted.
    function deposit(uint256 amount) external returns (uint256 shares);

    /// @notice SHARE-denominated withdrawal; returns underlying delivered.
    function withdraw(uint256 maxShares, address recipient) external returns (uint256);

    /// @notice Remaining deposit headroom under the vault's depositLimit.
    function availableDepositLimit() external view returns (uint256);
}
