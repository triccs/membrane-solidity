// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IRedemptionEngine
/// @notice Transmuter-only lender-liquidity routing seam. Wallet CDT is not a
///         redemption credential; the Transmuter authenticates and burns its
///         internal tranche shares around this call.
interface IRedemptionEngine {
    function servedAsset() external view returns (address);
    function servedAssetDecimals() external view returns (uint8);
    /// @notice Absolute power-of-ten factor; use `servedAssetDecimals` for direction.
    function pairedScale() external view returns (uint256);
    function transmuter() external view returns (address);

    /// @notice Route up to `cdtAmount` of Transmuter-supplied CDT through the
    ///         curator redemption ladder and deliver paired assets to
    ///         `recipient`. Any unserved CDT is returned to the Transmuter in
    ///         the same transaction.
    /// @param minServedOut Native paired-token units.
    /// @return pairedOutNative Paired tokens delivered, in native token units.
    /// @return canonicalServed CDT value consumed, in canonical 18-decimal units.
    /// @return unusedCdt Canonical CDT returned to the Transmuter.
    function routeRedemption(address recipient, uint256 cdtAmount, uint256 minServedOut, uint256 maxVaults)
        external
        returns (uint256 pairedOutNative, uint256 canonicalServed, uint256 unusedCdt);
}

/// @title ITransmuterRedemptionClose
/// @notice Callback used by the immutable RedemptionEngine to close the exact
///         curator-vault exposure that actually served a lender exit.
interface ITransmuterRedemptionClose {
    function recordVaultRedemption(address vault, uint256 amount) external;
}
