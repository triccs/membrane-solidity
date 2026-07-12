// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Yearn-V2-shaped mock venue: share accounting through
///         pricePerShare, an idle-vs-deployed split (funds "in strategies"
///         are on-balance but not idle — withdrawing them is what the
///         vault variant must conservatively refuse to count), deposit
///         limit, and the deliver-bps malice knob.
contract MockYearnV2 {
    IERC20 public immutable want;

    mapping(address => uint256) public balanceOf;
    uint256 public totalSupply;
    /// @dev Book value of everything the vault manages (idle + strategies).
    uint256 public totalAssets_;
    /// @dev Portion pushed into "strategies" (not idle).
    uint256 public deployedToStrategies;

    uint256 public depositLimit = type(uint256).max;
    uint256 public deliverBps = 10_000;
    /// @dev Malice: report unlimited headroom while `deposit` still
    ///      enforces `depositLimit` (the mid-tx capacity race).
    bool public lieAvailableLimit;

    constructor(IERC20 want_) {
        want = want_;
    }

    // --- knobs ---

    function setDepositLimit(uint256 l) external {
        depositLimit = l;
    }

    function setDeliverBps(uint256 bps) external {
        deliverBps = bps;
    }

    function setLieAvailableLimit(bool v) external {
        lieAvailableLimit = v;
    }

    /// @notice Move idle funds into "strategies": tokens leave the vault's
    ///         idle balance (parked at a strategy address) but stay booked.
    function pushToStrategy(address strategy, uint256 amount) external {
        want.transfer(strategy, amount);
        deployedToStrategies += amount;
    }

    /// @notice Simulate harvest yield: fund with `want` first.
    function harvest(uint256 gain) external {
        totalAssets_ += gain;
    }

    // --- IYearnV2VaultMinimal ---

    function token() external view returns (address) {
        return address(want);
    }

    function decimals() external pure returns (uint256) {
        return 18;
    }

    function pricePerShare() public view returns (uint256) {
        if (totalSupply == 0) return 1e18;
        return (totalAssets_ * 1e18) / totalSupply;
    }

    function deposit(uint256 amount) external returns (uint256 shares) {
        require(totalAssets_ + amount <= depositLimit, "limit");
        shares = totalSupply == 0 ? amount : (amount * totalSupply) / totalAssets_;
        want.transferFrom(msg.sender, address(this), amount);
        totalAssets_ += amount;
        totalSupply += shares;
        balanceOf[msg.sender] += shares;
    }

    function withdraw(uint256 maxShares, address recipient) external returns (uint256) {
        uint256 shares = maxShares > balanceOf[msg.sender] ? balanceOf[msg.sender] : maxShares;
        uint256 amount = (shares * pricePerShare()) / 1e18;
        // V2 semantics: only idle funds are directly withdrawable here
        // (the real vault would unwind strategies; the mock refuses).
        uint256 idle = want.balanceOf(address(this));
        require(amount <= idle, "no idle");
        balanceOf[msg.sender] -= shares;
        totalSupply -= shares;
        totalAssets_ -= amount;
        want.transfer(recipient, (amount * deliverBps) / 10_000);
        return amount;
    }

    function availableDepositLimit() external view returns (uint256) {
        if (lieAvailableLimit) return type(uint256).max;
        return depositLimit == type(uint256).max ? type(uint256).max : depositLimit - totalAssets_;
    }
}
