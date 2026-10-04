// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IMorphoVaultV2Marker
/// @notice The one Morpho Vault V2 view used to RECOGNISE a V2 vault at venue
///         admission (B2). Never called for its value.
/// @dev    L0 BOUNDARY: signature copied verbatim from morpho-org/vault-v2
///         `src/VaultV2.sol` (`address public liquidityAdapter`). Pinned by
///         `test/DeploymentVault/L0Conformance.t.sol::test_IMorphoVaultV2Marker_AbiMatches`.
///
///         Why V2 is refused: VaultV2 hard-codes `maxDeposit`, `maxMint`,
///         `maxWithdraw` and `maxRedeem` to 0 ("gross underestimation because
///         being revert-free cannot be guaranteed when calling the gate",
///         `VaultV2.sol:698-715`), while `deposit`/`withdraw` work. Every
///         recall and exit probe in this repo is `maxWithdraw`-gated
///         (`DeploymentVault4626._venueLiquid`, `CuratorVault._venueMaxWithdraw`),
///         so a V2 target would accept capital it can never return.
interface IMorphoVaultV2Marker {
    function liquidityAdapter() external view returns (address);
}
