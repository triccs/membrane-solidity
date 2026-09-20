// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.19;

import {Morpho} from "morpho-blue/Morpho.sol";
import {MarketParams} from "morpho-blue/interfaces/IMorpho.sol";
import {ERC20Mock} from "morpho-blue/mocks/ERC20Mock.sol";

/// @notice Gas-measurement-only batch liquidator: loops `Morpho.liquidate`
/// over a list of borrowers in the same market, seizing the same amount of
/// collateral from each. Approves Morpho once at construction time so the
/// measured loop never pays a fresh-approval SSTORE per borrower.
/// @dev Used by M6_batch_N1/N5/N20 in MorphoLiquidateGas.t.sol to measure the
/// marginal cost of an additional liquidation inside one external call.
/// `ERC20Mock` is Morpho's own mock (lib/morpho-blue/src/mocks/ERC20Mock.sol),
/// not a harness-local token: a plain 18-decimal ERC20 with no fee-on-transfer
/// and no transfer hooks.
contract MorphoBatchLiquidator {
    Morpho public immutable MORPHO;

    constructor(Morpho morpho_, ERC20Mock loanToken_) {
        MORPHO = morpho_;
        loanToken_.approve(address(morpho_), type(uint256).max);
    }

    function liquidateMany(MarketParams calldata marketParams, address[] calldata borrowers, uint256 seizedAssets)
        external
    {
        uint256 length = borrowers.length;
        for (uint256 i; i < length; ++i) {
            MORPHO.liquidate(marketParams, borrowers[i], seizedAssets, 0, "");
        }
    }
}
