// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeploymentVaultBase} from "./DeploymentVaultBase.sol";
import {IAaveV3PoolMinimal} from "../interfaces/IAaveV3PoolMinimal.sol";

/// @title  DeploymentVaultAaveV3
/// @notice DeploymentVault variant supplying into an Aave V3 Pool
///         (§11.8.1). The aToken rebases 1:1 with the underlying, so the
///         venue position is simply `aToken.balanceOf(vault)`. Available
///         reserve liquidity is the pool's BOOKED liquidity,
///         `getVirtualUnderlyingBalance(asset)` (Aave >= 3.1), and a
///         paused or inactive reserve is illiquid. No `getReserveData`
///         struct-ABI hazard.
/// @dev    L0: `IAaveV3PoolMinimal` is a hand-declared boundary — pinned
///         selectors (supply/withdraw/getVirtualUnderlyingBalance/
///         getConfiguration) + fork conformance are mandatory.
contract DeploymentVaultAaveV3 is DeploymentVaultBase {
    /// @dev `ReserveConfiguration` bitmap (aave-v3-origin, stable since v3.0).
    uint256 internal constant AAVE_ACTIVE_MASK = 1 << 56;
    uint256 internal constant AAVE_PAUSED_MASK = 1 << 60;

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

    /// @dev B1: what `pool.withdraw` can actually pay, so the recall probe
    ///      (`retrievableCdt`, `maxWithdraw`) and `_venueWithdraw` agree.
    ///      - `withdraw` requires the reserve ACTIVE and not PAUSED
    ///        (`ValidationLogic.validateWithdraw`) ⇒ 0 otherwise.
    ///      - Aave >= 3.1 debits `virtualUnderlyingBalance` with a CHECKED
    ///        subtraction on every withdraw, so that, not
    ///        `underlying.balanceOf(aToken)`, is the ceiling. The token balance
    ///        can only be HIGHER (donations are never booked; every outflow
    ///        debits the virtual balance first), so it is not read: reading it
    ///        let a 1-wei donation lift the probe above the ceiling, the pool
    ///        revert the over-ask, the try/catch return 0, and the LE ban the
    ///        venue after a positive probe.
    ///      Measured on aave-v3-origin bytecode: ~30.4k gas cold, inside
    ///      `EXT_VIEW_GAS` (40k), and no token-proxy read (mainnet USDC's
    ///      proxy made the old formula's balance read the costlier one).
    function _venueLiquid() internal view override returns (uint256) {
        address a = asset();
        uint256 cfg = pool.getConfiguration(a);
        if (cfg & AAVE_ACTIVE_MASK == 0 || cfg & AAVE_PAUSED_MASK != 0) return 0;
        uint256 position = aToken.balanceOf(address(this));
        uint256 booked = pool.getVirtualUnderlyingBalance(a);
        return position < booked ? position : booked;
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
