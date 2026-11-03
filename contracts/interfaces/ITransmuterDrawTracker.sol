// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  ITransmuterDrawTracker
/// @notice Per-vault transmuter draw/retire budget (honey-pot memo HP-23) —
///         implemented INSIDE the Transmuter (W4); this interface is the
///         W2/W4 seam. PORT-ONLY.
///
///         Rules (HP-23, owner-ruled):
///         - `drawn` = cumulative GROSS CDT→USDC taken by the vault. Profits
///           never decrease it.
///         - A vault may retire (USDC→CDT, the gated direction) only up to
///           `drawn` — external-USDC deposits create NO retirement budget
///           (anti-laundering past the issuance guard). Vault-originated
///           retirement within budget is exempt from the global monotone
///           accumulator; the public path keeps the guard + T27's fixed
///           5 bp fee for non-exempt callers.
///         - Draws are capacity-checked at flow time against the registry
///           cap (HP-14: capacity follows borrower routing; nothing
///           reservable).
interface ITransmuterDrawTracker {
    /// @notice CDT→USDC draw for a registered vault (deposit-flow direction,
    ///         HP-12: this is the ONLY way CDT→USDC terminates). Auth:
    ///         listed curator vaults, for themselves.
    function drawForVault(uint256 cdtIn) external returns (uint256 usdcOut);

    /// @notice USDC→CDT retirement within the vault's budget (recalls,
    ///         RepayCdp fulfillment, buffer re-conversion). Reverts if
    ///         retired + amount > drawn.
    function retireForVault(uint256 usdcIn) external returns (uint256 cdtOut);

    /// @notice Fee-free paired→CDT conversion for liquidation-recall value
    ///         above the caller's remaining live draw exposure. Auth: listed
    ///         curator vaults, for themselves. Does not change exposure.
    function convertRecallForVault(uint256 pairedIn) external returns (uint256 cdtOut);

    function drawnOf(address vault) external view returns (uint256);
    function retiredOf(address vault) external view returns (uint256);
    function liveVaultExposure(address vault) external view returns (uint256);

    /// @notice Fixed public swap fee in WAD: 5e14 (5 bp, T27).
    /// @dev Legacy selector retained; utilization and stored usage_fee do not set this rate.
    function currentUtilizationFeeWad() external view returns (uint256);
}
