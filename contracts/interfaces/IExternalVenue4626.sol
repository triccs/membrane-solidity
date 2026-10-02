// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IExternalVenue4626
/// @notice Minimal hand-declared surface of an EXTERNAL (non-vendored)
///         ERC-4626 yield venue that `DeploymentVault4626` deposits into.
/// @dev    L0 BOUNDARY (formal-verification skill): this interface is an
///         UNVERIFIED ASSUMPTION about a contract we do not own. It MUST be
///         covered by the pinned-selector test
///         `test/DeploymentVault/L0Conformance.t.sol::test_IExternalVenue4626_AbiMatches`
///         (canonical signatures copied verbatim from EIP-4626 / the OZ
///         `IERC4626` interface) and, per candidate venue, a
///         `_ForkConformance` test against the live deployment.
///
///         Quote calls through this interface are gas-capped and treated as
///         hints, while every successful token and share movement is measured
///         from balance deltas rather than trusted return values.
interface IExternalVenue4626 {
    // ERC-20 subset (receipt shares)
    function balanceOf(address owner) external view returns (uint256);

    // EIP-4626 subset
    function asset() external view returns (address);
    function convertToShares(uint256 assets) external view returns (uint256 shares);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
    function maxWithdraw(address owner) external view returns (uint256);
    function maxDeposit(address receiver) external view returns (uint256);
    function previewDeposit(uint256 assets) external view returns (uint256 shares);
    function previewWithdraw(uint256 assets) external view returns (uint256 shares);
    function previewRedeem(uint256 shares) external view returns (uint256);
}
