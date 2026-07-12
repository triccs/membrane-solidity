// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneMath} from "../lib/Math.sol";

/// @title  DenomResolver
/// @notice Normalizes a quote-denominated reading to USD. Denomination
///         preference is USD > USDC > USDT. USDC/USDT are treated as $1-par
///         unless a USD price for the quote token is supplied (e.g. a
///         Chainlink USDC/USD or USDT/USD feed), in which case the reading is
///         converted through it.
/// @dev    CDT is never a pricing denomination — collateral always resolves to
///         a USD-class quote. Pure library; no storage, no external calls.
library DenomResolver {
    uint8 internal constant DENOM_USD = 0;
    uint8 internal constant DENOM_USDC = 1;
    uint8 internal constant DENOM_USDT = 2;

    uint256 internal constant ONE = 1e18;

    /// @notice Convert `price` (quoted in `denom`) to USD (1e18).
    /// @param  price         1e18 reading in the quote denomination.
    /// @param  denom         DENOM_USD / DENOM_USDC / DENOM_USDT.
    /// @param  quoteUsdPrice USD price of the quote token (1e18); pass 0 to
    ///                       treat USDC/USDT as exact $1 par.
    function toUsd(uint256 price, uint8 denom, uint256 quoteUsdPrice) internal pure returns (uint256) {
        if (denom == DENOM_USD) return price;
        // USDC / USDT: par unless an explicit quote-USD price is provided.
        if (quoteUsdPrice == 0) return price;
        return MembraneMath.mulRatio(price, quoteUsdPrice, ONE);
    }
}
