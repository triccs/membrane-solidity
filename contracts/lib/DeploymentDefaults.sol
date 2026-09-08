// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  MembraneDeploymentDefaults
/// @notice Single source of truth for deploy-time DEFAULT config values that are
///         baked into contract instantiation, so a deployer does not have to
///         hand-set them via post-deploy setters.
///
/// @dev    These differ from `MembraneConstants` (immutable hard caps that can
///         NEVER be crossed): the values here are STARTING config that
///         governance / the owner can later change through the normal setters
///         (`setResidualDustValue`, `setLiqDebtMinimum`, ...). Centralising them
///         keeps the engine's instantiation and the CDP's deploy params in
///         agreement.
///
///         To add another deployment default: add the constant here, then read
///         it from the relevant `constructor` / `initialize` so it is applied
///         automatically. Keep a one-line rationale on each.
library MembraneDeploymentDefaults {
    // -----------------------------------------------------------------
    // LiquidationEngine — F1 partial-liquidation config
    // -----------------------------------------------------------------

    /// @notice `LiquidationEngine.residualDustValue`. Post-cascade, a position
    ///         whose REMAINING collateral value is at/below this is treated as
    ///         fully liquidated (the position closes and any uncovered debt
    ///         becomes bad debt). This realises the Rust "skip the MBRN sale when
    ///         the position still holds collateral worth >= $1" threshold
    ///         (LE-D-12).
    /// @dev    Credit-VALUE units. The engine compares against
    ///         `_collateralValueTotal` = Σ price·amount / 1e18. With oracle
    ///         prices scaled so 1e18 == $1, this constant is ~$1. If your oracle
    ///         quotes value on a different scale, change this constant (or call
    ///         `setResidualDustValue`) to the equivalent of $1.
    uint256 internal constant RESIDUAL_DUST_VALUE = 1e18;

    /// @notice `LiquidationEngine.liqDebtMinimum`. Floors the PARTIAL repay
    ///         target so a partial liquidation never leaves a position with
    ///         sub-minimum "dust" debt (the Rust `get_repay_quantities`
    ///         debt_minimum branch). 0 disables the floor.
    /// @dev    Credit units (1e18 == 1 CDT ≈ $1) → this default is ~$100. The
    ///         floor is sized so a position's debt comfortably EXCEEDS the
    ///         Ethereum-mainnet gas cost of liquidating it — otherwise the
    ///         keeper fee can't cover gas and tiny positions become
    ///         economically un-liquidatable (bad debt accrues). $100 keeps
    ///         liquidation profitable across normal gas regimes.
    ///         It MUST equal the CDP's `debtMinimum`: deploy the `Cdp` with
    ///         `params.debtMinimum == MembraneDeploymentDefaults.DEBT_MINIMUM`
    ///         (or set both to the same value) so the partial-liquidation floor
    ///         and the CDP's own minimum-debt enforcement agree.
    uint256 internal constant DEBT_MINIMUM = 100e18;

    // -----------------------------------------------------------------
    // Cdp — custody isolation floor
    // -----------------------------------------------------------------

    /// @notice `Cdp`'s per-position custody isolation floor. A position is
    ///         promoted into its own `PositionCustody` clone only once the USD
    ///         value of its collateral reaches this floor; below it the
    ///         (custodied) collateral sits in the shared CDP pool. Demotion
    ///         folds it back into the pool once value falls below the same
    ///         floor. Read by `Cdp._reconcileCustody` (contracts/Cdp.sol).
    /// @dev    Credit-VALUE units — `CdpInternal.collateralValue` returns
    ///         Σ price·amount / 1e18 with the oracle scaled so 1e18 == $1, the
    ///         SAME scale as {DEBT_MINIMUM}. This default is ~$5: the
    ///         owner-approved threshold, evaluated IDENTICALLY in both
    ///         directions (no hysteresis band).
    ///
    ///         WHY A FLOOR AT ALL: without it every dust deposit of a custodied
    ///         denom mints a permanent EIP-1167 clone, and EIP-6780 (Cancun)
    ///         makes SELFDESTRUCT unable to erase a contract created in an
    ///         earlier transaction — so spam deposits would ratchet clone state
    ///         forever with no way to reclaim it. The floor plus the
    ///         `Collateral` free-list bound that growth to the high-water mark
    ///         of concurrently-isolated positions.
    ///
    ///         Sized well BELOW {DEBT_MINIMUM} so any BORROWING position is
    ///         always isolated: a position carrying the $100 minimum debt
    ///         necessarily holds far more than $5 of collateral, so only
    ///         never-borrowed dust is ever left pooled.
    uint256 internal constant CUSTODY_VALUE_FLOOR = 5e18;
}
