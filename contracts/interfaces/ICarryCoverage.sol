// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  ICarryCoverage
/// @notice Legacy per-vault principal observer implemented by the deployment
///         and curator vaults. Carry zero-rating no longer trusts this surface:
///         Cdp reads protocol-measured principal from CuratorAllocator.
/// @dev    PORT-ONLY (N4): no Rust analogue — the Rust protocol has no
///         zero-rated deployed-debt discount.
interface ICarryCoverage {
    /// @notice CDT-value (WAD, peg-book 1:1 for paired-asset instances) of
    ///         `user`'s DEPLOYED PRINCIPAL in this vault:
    ///         `min(convertToAssets(balanceOf(user)), depositPrincipal(user))`.
    ///         The principal cap means marked-up venue quotes can never
    ///         mint coverage (HP-38b: do not rank on claims).
    function coverageOf(address user) external view returns (uint256);

    /// @notice Per-user cost-basis ledger: deposits add the asset amount,
    ///         withdrawals subtract (floored at zero). Never includes yield.
    function depositPrincipal(address user) external view returns (uint256);
}
