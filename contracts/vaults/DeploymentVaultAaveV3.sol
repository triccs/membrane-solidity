// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeploymentVaultBase} from "./DeploymentVaultBase.sol";
import {IAaveV3PoolMinimal} from "../interfaces/IAaveV3PoolMinimal.sol";

/// @title  DeploymentVaultAaveV3
/// @notice DeploymentVault variant supplying into an Aave V3 Pool
///         (§11.8.1). The aToken rebases 1:1 with the underlying, so the
///         venue position is simply `aToken.balanceOf(vault)` and available
///         reserve liquidity is `underlying.balanceOf(aToken)` — both
///         plain ERC-20 reads, no `getReserveData` struct-ABI hazard.
/// @dev    L0: `IAaveV3PoolMinimal` is a hand-declared boundary — pinned
///         selectors (supply/withdraw) + fork conformance are mandatory.
contract DeploymentVaultAaveV3 is DeploymentVaultBase {
    IAaveV3PoolMinimal public pool;
    IERC20 public aToken;

    constructor() {
        _disableInitializers();
    }

    function initialize(CoreParams calldata p, bytes calldata venueData) external initializer {
        __DeploymentVaultBase_init(p);
        (address pool_, address aToken_) = abi.decode(venueData, (address, address));
        if (pool_ == address(0) || aToken_ == address(0)) revert ZeroAddress();
        pool = IAaveV3PoolMinimal(pool_);
        aToken = IERC20(aToken_);
    }

    // =================================================================
    // Venue hooks
    // =================================================================

    function _venueDeposit(uint256 amount) internal override {
        // Aave supply caps / frozen reserves revert — degrade to
        // leave-idle (base balance-deltas the ledger).
        try pool.supply(asset(), amount, address(this), 0) {} catch {}
    }

    function _venueWithdraw(uint256 amount) internal override returns (uint256 received) {
        uint256 liquid = _venueLiquid();
        if (amount > liquid) amount = liquid;
        if (amount == 0) return 0;
        uint256 pre = IERC20(asset()).balanceOf(address(this));
        try pool.withdraw(asset(), amount, address(this)) {} catch {}
        received = IERC20(asset()).balanceOf(address(this)) - pre;
    }

    function _venueLiquid() internal view override returns (uint256) {
        uint256 position = aToken.balanceOf(address(this));
        uint256 reserveLiquidity = IERC20(asset()).balanceOf(address(aToken));
        return position < reserveLiquidity ? position : reserveLiquidity;
    }

    function _venueTotal() internal view override returns (uint256) {
        return aToken.balanceOf(address(this));
    }

    function _venueSpender() internal view override returns (address) {
        return address(pool);
    }

    /// @dev Variant storage gap.
    uint256[48] private __gapVariant;
}
