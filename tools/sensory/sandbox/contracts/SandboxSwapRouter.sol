// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

// SandboxSwapRouter — a minimal ISwapRouter (Uniswap V3 exactInput) stand-in
// for the sensory sandbox ONLY. On a bare (non-forked) anvil there is no real
// Uniswap, and DeployFullSystem wires the sell-wall's swapRouter to a dead
// placeholder (0xDEAD0517A9) whose exactInput reverts, which bricks the
// liquidation sell-wall lane. This mock is the honest sandbox equivalent of the
// mock oracle pool: it consumes the collateral it is handed and mints CDT
// (tokenOut) to the recipient so a liquidation can COMPLETE and seize
// collateral. NOT a source of price truth — the sell-wall's oracle floor still
// governs amountOutMinimum. Sandbox-only; never deployed to a real network.

interface IERC20Min {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

interface IMintable {
    function mint(address to, uint256 amount) external;
}

contract SandboxSwapRouter {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    // Pull `amountIn` of the path's first token from the caller, then mint the
    // path's last token (CDT) to `recipient`. Mints max(amountOutMinimum,
    // amountIn) so the sell-wall's oracle floor is always satisfied and enough
    // CDT is produced to repay the liquidated debt.
    function exactInput(ExactInputParams calldata p) external returns (uint256 amountOut) {
        address tokenIn = _addr(p.path, 0);
        address tokenOut = _addr(p.path, p.path.length - 20);
        IERC20Min(tokenIn).transferFrom(msg.sender, address(this), p.amountIn);
        amountOut = p.amountOutMinimum > p.amountIn ? p.amountOutMinimum : p.amountIn;
        IMintable(tokenOut).mint(p.recipient, amountOut);
    }

    function _addr(bytes calldata b, uint256 off) internal pure returns (address a) {
        assembly {
            a := shr(96, calldataload(add(b.offset, off)))
        }
    }
}
