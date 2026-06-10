// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IDeployableVenue
/// @notice External contracts holding a CDP position-owner's CDT can expose
///         this interface so the liquidation engine recalls funds before
///         seizing collateral.
/// @dev    Spec ref: specs/AUTONOMOUS_COLLATERAL.md §11 (deployment vaults).
///         Implements equivalent of Rust DeployableVenue trait
///         (membrane-core/contracts/cdp/src/liquidations.rs:600-689).
///
///         REMEDIATION (Stream 4 / DV-1): The protocol uses BALANCE-DELTA
///         accounting on the receiving side — venues are not trusted to
///         report accurate `actuallyReturned` values; the CDP measures the
///         change in its CDT balance across the call and uses that. The
///         venue MAY charge a fee internally; the caller doesn't enforce
///         delivery of the full `amount`.
interface IDeployableVenue {
    /// @notice Total CDT this venue can return to the protocol for `user`.
    /// @dev    VIEW. Cheap to query. Wrapped in gas-metered try/catch by
    ///         the caller (`LiquidationEngine._step1_5_venueRecall`). The
    ///         LE allots `Cdp.VENUE_VIEW_GAS_LIMIT` for this call and bans
    ///         the venue globally if it reverts or out-of-gases.
    function retrievableCdt(address user) external view returns (uint256);

    /// @notice Return up to `amount` of CDT for `user` to the caller.
    /// @dev    The caller (CDP / LiquidationEngine) measures the actual
    ///         amount transferred via balance-delta — the returned
    ///         `actuallyReturned` value is INFORMATIONAL ONLY and not
    ///         trusted. The venue MAY charge a fee internally; the caller
    ///         doesn't enforce delivery of the full `amount`. A venue that
    ///         accepts the call but transfers zero CDT (silent failure) is
    ///         marked as failed and globally banned for `VENUE_BAN_DURATION`.
    ///
    ///         The LE allots `Cdp.VENUE_CALL_GAS_LIMIT` for this call.
    function repayUserDebt(address user, uint256 amount) external returns (uint256 actuallyReturned);
}
