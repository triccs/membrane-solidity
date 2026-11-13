// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IFixedRateDebt
/// @notice The Cdp-side hook for fixed-rate (floor-loan) debt: the whole
///         surface a fixed-rate module needs on the frozen core. Implemented
///         by `Cdp` (it INHERITS this interface, so the compiler enforces
///         every selector; `scripts/selector-conformance.json` maps it too).
///
/// @dev    PORT-ONLY (N4): no CosmWasm/Rust analogue. The Rust
///         protocol-priced 1/3/6-month fixed-rate feature was removed from
///         the port on 2026-08-17 and stays removed. This hook has no
///         pricing, no term, no rollover and no cap ledger: the rate comes
///         from the module (a market), the Cdp stores it and accounts for it.
///         Board Q85; design docs/Q85-FLOATING-DEBT-DESIGN.md §5.
///
///         Owner rulings: the Cdp gets the floor-loan hook and lender
///         earnings on fixed-rate debt are built into the Cdp before deploy
///         (2026-11-12, register G12 / G13); "guarantors don't pay the
///         difference… if fixed is ever under floating, it all goes to the
///         normal revenue distributor; if it's ever over, the excess goes to
///         the guarantors" (2026-11-13).
///
///         HOW A MODULE USES IT
///           1. The owner wires the module once (`Cdp.setFixedRateModule`).
///           2. A borrower approves the module as a position operator
///              (`Cdp.setPositionOperator`).
///           3. The module calls `increaseDebtFixed`. The CDT is minted to
///              the position OWNER. The borrower's interest is `fixedRate`
///              for as long as the principal stays in the fixed segment.
///           4. Repayment is the ordinary `Cdp.repay` (anyone may repay any
///              position). When interest is paid in cash, the part that is
///              fixed-over-floating excess is sent to the module as a plain
///              CDT transfer (no callback); `excessPaid` records it per
///              position. The rest goes to the normal revenue distributor.
///           5. At the end of the term the module calls
///              `convertFixedToVariable` (or the loan is repaid).
///
///         THE OPEN CONSEQUENCE (board Q81, not decided here). When floating
///         is above fixed the borrower still pays only the fixed rate and the
///         pool receives less than the floating rate on that debt. The
///         shortfall per position is `max(floatingAccrued − fixedAccrued, 0)`
///         from `fixedRateGapOf`. A module that must cover it sends the CDT
///         to the RevenueDistributor and calls `recordRevenue` (the owner
///         allowlists the module with `setRevenueSource`); nothing more is
///         needed from the Cdp.
interface IFixedRateDebt {
    /// @notice The SET-ONCE module address (zero while unwired).
    function fixedRateModule() external view returns (address);

    /// @notice Mint `amount` CDT against `positionId` at the fixed borrower
    ///         rate `fixedRate` (DECIMAL_FRACTIONAL per year, in
    ///         (0, 1e18]). Module only; the position owner must have approved
    ///         the module as operator. Same solvency, borrow-cap and
    ///         circuit-breaker checks as `increaseDebt`.
    function increaseDebtFixed(uint256 positionId, bytes32 borrowAsset, uint256 amount, uint256 fixedRate) external;

    /// @notice Accrue, then fold every fixed-rate segment of the position
    ///         into its floating segment. Module only.
    function convertFixedToVariable(uint256 positionId) external;

    /// @notice The fixed-versus-floating ledger of a position as of its last
    ///         accrual.
    /// @return fixedPrincipal  principal currently at a fixed rate
    /// @return fixedAccrued    cumulative borrower interest on fixed principal
    /// @return floatingAccrued cumulative interest the same principal accrued
    ///                         against the floating index
    /// @return excessPaid      cumulative CDT sent to the module
    function fixedRateGapOf(uint256 positionId)
        external
        view
        returns (uint256 fixedPrincipal, uint256 fixedAccrued, uint256 floatingAccrued, uint256 excessPaid);
}
