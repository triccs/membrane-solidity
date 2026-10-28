// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @dev Minimal seam to `contracts/UniswapV3SellWallRouter.sol` — the two
///      PERMISSIONLESS surfaces: an oracle quote and the pull-based,
///      oracle-floored token→CDT sale. Both revert when the oracle is unsafe,
///      which callers treat as "no information" — no sale happens and no state
///      moves. Used by LqBidderVault and DeploymentVaultBase.compoundRewards.
interface ISellRouterLite {
    function expectedCdtFor(address tokenIn, uint256 amountIn) external view returns (uint256);
    function sellToCdtFrom(address tokenIn, uint256 amountIn, uint256 minCdtOut) external returns (uint256);
}
