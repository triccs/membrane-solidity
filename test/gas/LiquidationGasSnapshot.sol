// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  Whole-liquidation gas snapshot (Q68)
/// @notice The gas of ONE `Cdp.liquidate` call, end to end, per scenario, as
///         measured by `test/gas/LiquidationGasSnapshot.t.sol` under plain
///         `forge test` (every organ cooled before the call). CI runs that
///         test: a change that raises a number by more than `TOLERANCE_BPS`
///         fails the build. To accept a new number, run
///           forge test --match-path test/gas/LiquidationGasSnapshot.t.sol -vv
///         copy the `GASSNAP|` lines here, and justify the change in the PR.
///         `docs/LIQUIDATION_GAS.md` carries the same table for readers.
library LiquidationGasSnapshot {
    /// @dev A call may cost at most this much more than its snapshot.
    uint256 internal constant TOLERANCE_BPS = 100;
    /// @dev Hard line for ANY single liquidation call: half the EIP-7825
    ///      per-transaction gas cap (16,777,216).
    uint256 internal constant LINE = 8_000_000;

    uint256 internal constant TYPICAL = 2_044_125;
    uint256 internal constant MULTI_SLOT = 2_803_155;
    uint256 internal constant SHARED_PRINCIPAL = 2_341_842;
    uint256 internal constant SMALL_FULL_CLOSE = 1_082_039;
    uint256 internal constant UNDERWATER_CLOSE = 1_043_338;
    uint256 internal constant R55_WORST_CALL = 6_805_313;
}
