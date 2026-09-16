// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.19;

import {Morpho} from "morpho-blue/Morpho.sol";
import {MarketParams} from "morpho-blue/interfaces/IMorpho.sol";
import {IMorphoLiquidateCallback} from "morpho-blue/interfaces/IMorphoCallbacks.sol";
import {ERC20Mock} from "morpho-blue/mocks/ERC20Mock.sol";

/// @notice Gas-measurement-only 1:1 swap stub. Holds loan tokens and, on
/// `swap`, pulls `collateralIn` of collateral token from the caller and pays
/// out `loanOut` of loan token.
/// @dev This is NOT a DEX route and must not be read as one: there is no pool,
/// no curve, no rate lookup, no slippage check and no routing hop. It is
/// exactly TWO ERC20 transfers (a `transferFrom` in, a `transfer` out) on
/// Morpho's own `ERC20Mock`. A real liquidation bot's swap leg — a Uniswap v3
/// exactInput, a 1inch/CoW route, a curve exchange — costs substantially more
/// than this, so `M7_callbackLiquidator` is a LOWER BOUND on the callback
/// shape's cost, isolating Morpho's callback plumbing from swap-venue gas.
contract StubSwap {
    ERC20Mock public immutable COLLATERAL;
    ERC20Mock public immutable LOAN;

    constructor(ERC20Mock collateral_, ERC20Mock loan_) {
        COLLATERAL = collateral_;
        LOAN = loan_;
    }

    function swap(uint256 collateralIn, uint256 loanOut) external {
        COLLATERAL.transferFrom(msg.sender, address(this), collateralIn);
        LOAN.transfer(msg.sender, loanOut);
    }
}

/// @notice Liquidator that holds NO loan tokens up-front. It receives the
/// seized collateral inside `Morpho.liquidate` (the transfer at
/// Morpho.sol's `liquidate`, before the callback fires), swaps that exact
/// amount for loan tokens through `StubSwap` inside `onMorphoLiquidate`, then
/// lets Morpho pull `repaidAssets` back out via `safeTransferFrom` once the
/// callback returns.
/// @dev Used by M7_callbackLiquidator in MorphoLiquidateGas.t.sol to measure
/// the callback-liquidation gas shape (an external liquidator contract with
/// its own external call inside the callback) vs. a plain EOA-style call.
///
/// This contract is deliberately STORAGE-FREE on the measured path. An earlier
/// revision stashed the pending seized amount in a storage slot before calling
/// `liquidate`, which put a zero -> nonzero SSTORE (~22k gas) inside the
/// measurement window and attributed pure harness overhead to Morpho. The
/// amount now round-trips through the `data` bytes that Morpho hands straight
/// back to `onMorphoLiquidate`, which is also what real liquidation bots do.
contract MorphoCallbackLiquidator is IMorphoLiquidateCallback {
    Morpho public immutable MORPHO;
    StubSwap public immutable SWAP;

    constructor(Morpho morpho_, StubSwap swap_, ERC20Mock collateral_, ERC20Mock loan_) {
        MORPHO = morpho_;
        SWAP = swap_;
        // Approved once at construction so the measured liquidation path
        // never pays a fresh-approval SSTORE.
        collateral_.approve(address(swap_), type(uint256).max);
        loan_.approve(address(morpho_), type(uint256).max);
    }

    function liquidate(MarketParams calldata marketParams, address borrower, uint256 seizedAssets) external {
        MORPHO.liquidate(marketParams, borrower, seizedAssets, 0, abi.encode(seizedAssets));
    }

    /// @dev `data` carries the abi-encoded `seizedAssets` this liquidator just
    /// received, so the callback needs no storage of its own. Morpho passes
    /// `data` through verbatim (Morpho.sol: `onMorphoLiquidate(repaidAssets,
    /// data)`), and a non-empty `data` is also what makes Morpho invoke the
    /// callback at all.
    function onMorphoLiquidate(uint256 repaidAssets, bytes calldata data) external {
        require(msg.sender == address(MORPHO), "not morpho");
        uint256 seizedAssets = abi.decode(data, (uint256));
        SWAP.swap(seizedAssets, repaidAssets);
    }
}
