// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Morpho Vault V2-shaped ERC-4626 mock, faithful to the two
///         behaviours that matter to a `maxWithdraw`-gated probe
///         (morpho-org/vault-v2 `src/VaultV2.sol`):
///           1. `maxDeposit` / `maxMint` / `maxWithdraw` / `maxRedeem` are
///              hard-coded to 0 ("gross underestimation because being
///              revert-free cannot be guaranteed when calling the gate").
///           2. Deposits and withdrawals WORK: a deposit is allocated to the
///              `liquidityAdapter`; an exit is served from idle first, then
///              by deallocating from the liquidity adapter.
///         Shares are 1:1 with assets (no yield) — the test is about
///         liquidity, not pricing. `liquidityAdapter()` is the V2-only view
///         the admission check keys on.
contract MockMorphoVaultV2 {
    IERC20 public immutable underlying;
    address public immutable liquidityAdapter;

    mapping(address => uint256) public balanceOf;
    uint256 public totalSupply;
    /// @dev Assets parked "in" the liquidity adapter (custodied here).
    uint256 public allocated;

    constructor(IERC20 underlying_) {
        underlying = underlying_;
        liquidityAdapter = address(uint160(uint256(keccak256("morpho.v2.liquidityAdapter"))));
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function convertToAssets(uint256 shares) external pure returns (uint256) {
        return shares;
    }

    function previewRedeem(uint256 shares) external pure returns (uint256) {
        return shares;
    }

    // --- VaultV2: every max* is hard-coded to zero ---

    function maxDeposit(address) external pure returns (uint256) {
        return 0;
    }

    function maxMint(address) external pure returns (uint256) {
        return 0;
    }

    function maxWithdraw(address) external pure returns (uint256) {
        return 0;
    }

    function maxRedeem(address) external pure returns (uint256) {
        return 0;
    }

    // --- VaultV2: entry/exit are live regardless ---

    function deposit(uint256 assets, address onBehalf) external returns (uint256 shares) {
        underlying.transferFrom(msg.sender, address(this), assets);
        allocated += assets; // allocateInternal(liquidityAdapter, ...)
        balanceOf[onBehalf] += assets;
        totalSupply += assets;
        return assets;
    }

    function withdraw(uint256 assets, address receiver, address onBehalf)
        external
        returns (uint256 shares)
    {
        require(msg.sender == onBehalf, "allowance");
        _exit(assets, onBehalf);
        underlying.transfer(receiver, assets);
        return assets;
    }

    function redeem(uint256 shares, address receiver, address onBehalf)
        external
        returns (uint256 assets)
    {
        require(msg.sender == onBehalf, "allowance");
        _exit(shares, onBehalf);
        underlying.transfer(receiver, shares);
        return shares;
    }

    function _exit(uint256 assets, address onBehalf) internal {
        balanceOf[onBehalf] -= assets;
        totalSupply -= assets;
        uint256 idle = underlying.balanceOf(address(this)) - allocated;
        if (assets > idle) allocated -= assets - idle; // deallocateInternal
    }
}
