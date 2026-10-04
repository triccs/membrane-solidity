// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Reserve-liquidity hooks the aToken knobs drive on the pool (mock-only).
interface IMockAaveReserveHooks {
    function noteBorrow(uint256 amount) external;
    function noteRepay(uint256 amount) external;
}

/// @notice Aave-V3-shaped aToken mock. The real aToken rebases 1:1 with the
///         underlying and CUSTODIES the reserve, so the reads
///         `DeploymentVaultAaveV3` relies on are modelled faithfully:
///         `balanceOf(vault)` (the position) and `underlying.balanceOf(this)`
///         (the reserve's ACTUAL token balance — which, since Aave v3.1, can
///         EXCEED the accounted liquidity: a plain transfer here is a
///         donation the pool never books, see `MockAaveV3Pool`).
contract MockAToken {
    IERC20 public immutable underlying;
    address public pool;

    mapping(address => uint256) public balanceOf;
    uint256 public totalSupply;

    constructor(IERC20 underlying_) {
        underlying = underlying_;
    }

    function setPool(address pool_) external {
        pool = pool_;
    }

    // --- pool-only mint/burn/custody ---

    function mint(address to, uint256 amount) external {
        require(msg.sender == pool, "only pool");
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function burn(address from, uint256 amount) external {
        require(msg.sender == pool, "only pool");
        balanceOf[from] -= amount;
        totalSupply -= amount;
    }

    function transferUnderlying(address to, uint256 amount) external {
        require(msg.sender == pool, "only pool");
        underlying.transfer(to, amount);
    }

    // --- knobs ---

    /// @notice Rebase interest onto `holder` (aTokens are 1:1 with the
    ///         underlying). Models a borrower REPAYING that interest through
    ///         the pool, so the pool books it as liquidity. Fund this contract
    ///         with `underlying` first.
    function accrueTo(address holder, uint256 amount) external {
        balanceOf[holder] += amount;
        totalSupply += amount;
        if (pool != address(0)) IMockAaveReserveHooks(pool).noteRepay(amount);
    }

    /// @notice Simulate borrower utilization: underlying leaves the reserve
    ///         (and the pool's booked liquidity) while every aToken position
    ///         stays booked. This is exactly the state the variant's
    ///         `_venueLiquid()` min() must catch.
    function borrowOut(address to, uint256 amount) external {
        underlying.transfer(to, amount);
        if (pool != address(0)) IMockAaveReserveHooks(pool).noteBorrow(amount);
    }
}

/// @notice Aave V3 Pool mock over `IAaveV3PoolMinimal`, with the Aave >= 3.1
///         VIRTUAL ACCOUNTING the real pool enforces: `withdraw` is bounded by
///         `virtualUnderlyingBalance` through a CHECKED subtraction
///         (aave-dao/aave-v3-origin `ReserveLogic.updateInterestRatesAndVirtualBalance`,
///         `reserve.virtualUnderlyingBalance -= liquidityTaken`), NOT by the
///         aToken's token balance. Supply/repay book liquidity; borrow and
///         withdraw debit it; a plain transfer to the aToken books nothing.
///         `getConfiguration` returns the real bitmap bits for ACTIVE (56) and
///         PAUSED (60); `withdraw` enforces them as `validateWithdraw` does.
///         Malice knobs cover the degrade paths the variant swallows with
///         `try/catch` (frozen reserve, supply cap, generic withdraw failure,
///         partial delivery).
contract MockAaveV3Pool {
    MockAToken public immutable aToken;
    IERC20 public immutable underlying;

    uint256 internal constant ACTIVE_MASK = 1 << 56;
    uint256 internal constant PAUSED_MASK = 1 << 60;

    bool public supplyReverts;
    bool public withdrawReverts;
    bool public reservePaused;
    bool public reserveInactive;
    uint256 public supplyCap = type(uint256).max;
    uint256 public deliverBps = 10_000;

    /// @notice Aave >= 3.1 booked liquidity (uint128 on the real pool).
    uint256 public virtualUnderlyingBalance;

    constructor(MockAToken aToken_) {
        aToken = aToken_;
        underlying = aToken_.underlying();
    }

    // --- knobs ---

    function setSupplyReverts(bool v) external {
        supplyReverts = v;
    }

    function setWithdrawReverts(bool v) external {
        withdrawReverts = v;
    }

    function setReservePaused(bool v) external {
        reservePaused = v;
    }

    function setReserveInactive(bool v) external {
        reserveInactive = v;
    }

    function setSupplyCap(uint256 cap) external {
        supplyCap = cap;
    }

    function setDeliverBps(uint256 bps) external {
        deliverBps = bps;
    }

    // --- reserve-liquidity hooks (borrow / repay) ---

    function noteBorrow(uint256 amount) external {
        virtualUnderlyingBalance -= amount;
    }

    function noteRepay(uint256 amount) external {
        virtualUnderlyingBalance += amount;
    }

    // --- IAaveV3PoolMinimal ---

    function supply(address asset, uint256 amount, address onBehalfOf, uint16) external {
        require(!supplyReverts, "frozen");
        require(asset == address(underlying), "asset");
        require(aToken.totalSupply() + amount <= supplyCap, "supply cap");
        underlying.transferFrom(msg.sender, address(aToken), amount);
        virtualUnderlyingBalance += amount;
        aToken.mint(onBehalfOf, amount);
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        require(!withdrawReverts, "withdraw failed");
        require(asset == address(underlying), "asset");
        uint256 bal = aToken.balanceOf(msg.sender);
        if (amount == type(uint256).max) amount = bal;
        // ValidationLogic.validateWithdraw
        require(amount != 0, "InvalidAmount");
        require(amount <= bal, "NotEnoughAvailableUserBalance");
        require(!reserveInactive, "ReserveInactive");
        require(!reservePaused, "ReservePaused");
        // ReserveLogic.updateInterestRatesAndVirtualBalance: checked
        // subtraction — panics when the ask exceeds booked liquidity, even if
        // the aToken holds the tokens (donations).
        virtualUnderlyingBalance -= amount;
        aToken.burn(msg.sender, amount);
        uint256 out = (amount * deliverBps) / 10_000;
        aToken.transferUnderlying(to, out);
        return out;
    }

    function getVirtualUnderlyingBalance(address asset) external view returns (uint128) {
        require(asset == address(underlying), "asset");
        return uint128(virtualUnderlyingBalance);
    }

    function getConfiguration(address asset) external view returns (uint256 data) {
        require(asset == address(underlying), "asset");
        if (!reserveInactive) data |= ACTIVE_MASK;
        if (reservePaused) data |= PAUSED_MASK;
    }
}
