// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IExternalVenue4626} from "./IExternalVenue4626.sol";

/// @title  IStakedUsdeMinimal
/// @notice Minimal hand-declared surface of Ethena's StakedUSDeV2 (sUSDe)
///         used by `DeploymentVaultUSDe`. sUSDe is ERC-4626 PLUS a cooldown
///         regime: while `cooldownDuration() > 0`, direct
///         `withdraw`/`redeem` revert and exits go through
///         `cooldownShares → (wait) → unstake`.
/// @dev    L0 BOUNDARY: canonical signatures copied verbatim from Ethena
///         StakedUSDeV2 (mainnet 0x9D39A5DE30e57443BfF2A8307A4256c8797A3497).
///         MUST be covered by `test_IStakedUsdeMinimal_AbiMatches` and a
///         `_ForkConformance` test.
///
///         Vault behavior under cooldown (§11.8.1): `_venueLiquid()`
///         reports 0 while `cooldownDuration() > 0` — recall degrades to
///         buffer-only, and divest walks the cooldown path via cranks.
interface IStakedUsdeMinimal is IExternalVenue4626 {
    function cooldownDuration() external view returns (uint24);

    /// @notice Start cooldown on `shares`; assets claimable via `unstake`
    ///         after the cooldown elapses.
    function cooldownShares(uint256 shares) external returns (uint256 assets);

    /// @notice Claim cooled-down assets to `receiver`.
    function unstake(address receiver) external;
}
