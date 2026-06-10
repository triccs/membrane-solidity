// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IUniswapV3Pool
/// @notice Minimal Uniswap V3 pool stub used by `Oracle.sol`'s TWAP path.
///         Declares only `observe(uint32[])` and `slot0()` — the calls the
///         Oracle makes when it queries the cumulative-tick window for TWAP
///         resolution. Reference:
///         https://github.com/Uniswap/v3-core/blob/main/contracts/interfaces/pool/IUniswapV3PoolDerivedState.sol
/// @dev    Per the Oracle port-spec, we deliberately avoid pulling in the
///         full uniswap-v3-core dependency tree. The `tickToPrice`
///         conversion lives inline in `Oracle.sol` (see `_tickToPrice`).
interface IUniswapV3Pool {
    /// @notice Reads cumulative tick observations at each `secondsAgo[i]`.
    /// @dev    `tickCumulatives[1] - tickCumulatives[0]` divided by the
    ///         delta of `secondsAgo` produces an arithmetic-mean tick over
    ///         the observation window — the canonical TWAP formula
    ///         (`OracleLibrary.consult`).
    /// @param  secondsAgos array of "seconds-ago" offsets; for a TWAP over
    ///                     the last `N` seconds, pass `[N, 0]`.
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128);

    /// @notice Returns the most-recent slot0 state, including the spot tick.
    ///         Used as a stale-data fallback signal: when the pool's most
    ///         recent observation is too far in the past for `observe()` to
    ///         resolve a TWAP, the Oracle falls through to the next tier.
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );
}
