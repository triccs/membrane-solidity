// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Ethena-StakedUSDeV2-shaped mock: ERC-4626 share accounting PLUS
///         the cooldown regime. Mirrors the real contract's two guards —
///         `cooldownShares` reverts while `cooldownDuration == 0`
///         (`ensureCooldownOn`), and direct `withdraw`/`redeem` revert while
///         `cooldownDuration > 0` (`ensureCooldownOff`) — because the
///         variant's entire liquidity story hangs off exactly those.
contract MockStakedUsde {
    IERC20 public immutable usde;

    mapping(address => uint256) public balanceOf;
    uint256 public totalShares;
    /// @dev Book assets backing the shares (rises on yield accrual).
    uint256 public bookAssets;

    uint24 public cooldownDuration;
    mapping(address => uint256) public coolingOf;
    mapping(address => uint256) public cooldownEnd;

    uint256 public depositCap = type(uint256).max;
    /// @dev Malice: `maxDeposit` reverts (the variant must degrade to 0).
    bool public maxDepositReverts;

    constructor(IERC20 usde_) {
        usde = usde_;
    }

    // --- knobs ---

    function setCooldownDuration(uint24 d) external {
        cooldownDuration = d;
    }

    function setDepositCap(uint256 cap) external {
        depositCap = cap;
    }

    function setMaxDepositReverts(bool v) external {
        maxDepositReverts = v;
    }

    /// @notice Simulate staking yield: fund this contract with USDe first.
    function accrueYield(uint256 amount) external {
        bookAssets += amount;
    }

    // --- IStakedUsdeMinimal / IExternalVenue4626 ---

    function asset() external view returns (address) {
        return address(usde);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        require(bookAssets + assets <= depositCap, "cap");
        shares = (totalShares == 0 || bookAssets == 0)
            ? assets
            : (assets * totalShares) / bookAssets;
        usde.transferFrom(msg.sender, address(this), assets);
        bookAssets += assets;
        totalShares += shares;
        balanceOf[receiver] += shares;
    }

    function withdraw(uint256 assets, address receiver, address owner)
        external
        returns (uint256 shares)
    {
        require(cooldownDuration == 0, "cooldown on");
        shares = (totalShares == 0 || bookAssets == 0)
            ? assets
            : (assets * totalShares + bookAssets - 1) / bookAssets;
        require(balanceOf[owner] >= shares, "shares");
        balanceOf[owner] -= shares;
        totalShares -= shares;
        bookAssets -= assets;
        usde.transfer(receiver, assets);
    }

    function redeem(uint256 shares, address receiver, address owner)
        external
        returns (uint256 assets)
    {
        require(cooldownDuration == 0, "cooldown on");
        assets = totalShares == 0 ? shares : (shares * bookAssets) / totalShares;
        require(balanceOf[owner] >= shares, "shares");
        balanceOf[owner] -= shares;
        totalShares -= shares;
        bookAssets -= assets;
        usde.transfer(receiver, assets);
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        if (cooldownDuration > 0) return 0;
        uint256 held = totalShares == 0 ? 0 : (balanceOf[owner] * bookAssets) / totalShares;
        uint256 real = usde.balanceOf(address(this));
        return held < real ? held : real;
    }

    function maxDeposit(address) external view returns (uint256) {
        require(!maxDepositReverts, "maxDeposit bricked");
        return depositCap == type(uint256).max ? type(uint256).max : depositCap - bookAssets;
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return totalShares == 0 ? shares : (shares * bookAssets) / totalShares;
    }

    // --- cooldown regime ---

    /// @dev `ensureCooldownOn` on the real StakedUSDeV2.
    function cooldownShares(uint256 shares) external returns (uint256 assets) {
        require(cooldownDuration > 0, "cooldown off");
        require(balanceOf[msg.sender] >= shares, "shares");
        assets = totalShares == 0 ? 0 : (shares * bookAssets) / totalShares;
        balanceOf[msg.sender] -= shares;
        totalShares -= shares;
        bookAssets -= assets;
        coolingOf[msg.sender] += assets;
        cooldownEnd[msg.sender] = block.timestamp + cooldownDuration;
    }

    function unstake(address receiver) external {
        uint256 amount = coolingOf[msg.sender];
        require(
            block.timestamp >= cooldownEnd[msg.sender] || cooldownDuration == 0, "still cooling"
        );
        coolingOf[msg.sender] = 0;
        if (amount > 0) usde.transfer(receiver, amount);
    }
}
