// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  ICarryCoverage
/// @notice Coverage surface for the carry-spine zero-rating (CS-1,
///         docs/CARRY-SPINE-DESIGN.md §2). Implemented by
///         DeploymentVaultBase; consumed by Cdp._accruePosition via
///         gas-capped try/catch (failure ⇒ coverage 0, the charge side).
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

/// @title  ICanonicalVenueSource
/// @notice Factory surface Cdp uses to decide rate-eligibility of a
///         registered deployment venue (CS-1). Implemented by
///         DeploymentVaultFactory.
interface ICanonicalVenueSource {
    /// @notice TRUE iff `vault` was minted by this factory.
    function isFactoryVault(address vault) external view returns (bool);

    /// @notice TRUE iff `vault`'s (template, venueData) pair is on the
    ///         owner's canonical-target allowlist (retroactive: computed
    ///         from the stored target key, so registering a target
    ///         canonicalizes existing instances of it).
    function canonicalVenue(address vault) external view returns (bool);
}
