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
///         Every call through this interface in the vault is gas-capped +
///         try/catch'd, and every token receipt is balance-delta measured —
///         `previewRedeem`/`maxWithdraw` are treated as hints, never truth.
interface IExternalVenue4626 {
    // ERC-20 subset (receipt shares)
    function balanceOf(address owner) external view returns (uint256);

    // EIP-4626 subset
    function asset() external view returns (address);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function withdraw(uint256 assets, address receiver, address owner)
        external
        returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner)
        external
        returns (uint256 assets);
    function maxWithdraw(address owner) external view returns (uint256);
    function maxDeposit(address receiver) external view returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);
}
