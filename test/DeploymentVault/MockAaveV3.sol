// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Aave-V3-shaped aToken mock. The real aToken rebases 1:1 with the
///         underlying and CUSTODIES the reserve, so the two reads
///         `DeploymentVaultAaveV3` relies on are modelled faithfully:
///         `balanceOf(vault)` (the position) and `underlying.balanceOf(this)`
///         (available reserve liquidity — what borrowers have NOT drawn).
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
    ///         underlying). Fund this contract with `underlying` first.
    function accrueTo(address holder, uint256 amount) external {
        balanceOf[holder] += amount;
        totalSupply += amount;
    }

    /// @notice Simulate borrower utilization: underlying leaves the reserve
    ///         while every aToken position stays booked. This is exactly the
    ///         state the variant's `_venueLiquid()` min() must catch.
    function borrowOut(address to, uint256 amount) external {
        underlying.transfer(to, amount);
    }
}

/// @notice Aave V3 Pool mock over `IAaveV3PoolMinimal`: supply pulls the
///         underlying into the aToken and mints 1:1; withdraw burns and pays
///         out of the reserve. Malice knobs cover the degrade paths the
///         variant swallows with `try/catch` (frozen reserve, supply cap,
///         paused withdraw, partial delivery).
contract MockAaveV3Pool {
    MockAToken public immutable aToken;
    IERC20 public immutable underlying;

    bool public supplyReverts;
    bool public withdrawReverts;
    uint256 public supplyCap = type(uint256).max;
    uint256 public deliverBps = 10_000;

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

    function setSupplyCap(uint256 cap) external {
        supplyCap = cap;
    }

    function setDeliverBps(uint256 bps) external {
        deliverBps = bps;
    }

    // --- IAaveV3PoolMinimal ---

    function supply(address asset, uint256 amount, address onBehalfOf, uint16) external {
        require(!supplyReverts, "frozen");
        require(asset == address(underlying), "asset");
        require(aToken.totalSupply() + amount <= supplyCap, "supply cap");
        underlying.transferFrom(msg.sender, address(aToken), amount);
        aToken.mint(onBehalfOf, amount);
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        require(!withdrawReverts, "paused");
        require(asset == address(underlying), "asset");
        uint256 bal = aToken.balanceOf(msg.sender);
        if (amount == type(uint256).max || amount > bal) amount = bal;
        aToken.burn(msg.sender, amount);
        uint256 out = (amount * deliverBps) / 10_000;
        aToken.transferUnderlying(to, out);
        return out;
    }
}
