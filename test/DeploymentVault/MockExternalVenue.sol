// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Configurable-malice external ERC-4626 venue for DeploymentVault
///         tests (§11.8 test battery). Every failure mode the vault must
///         survive is a flag here:
///         - reenter-on-hook (deposit/withdraw) against an arbitrary target
///         - gas-grief on views (burns all gas — must be absorbed by the
///           vault's EXT_VIEW_GAS caps)
///         - lie-in-preview (preview ≠ delivered)
///         - partial-withdraw (delivers a fraction)
///         - pause (maxWithdraw = 0 / withdraw reverts)
///         - rug (sends the underlying away)
contract MockExternalVenue {
    IERC20 public immutable underlying;

    mapping(address => uint256) public shareBal;
    uint256 public totalShares;
    /// @dev Book assets ≥/≤ real balance lets tests simulate yield/loss.
    uint256 public bookAssets;

    // --- malice flags ---
    enum ReenterOn {
        None,
        Deposit,
        Withdraw
    }

    ReenterOn public reenterOn;
    address public reenterTarget;
    bytes public reenterData;
    bool public lastReentryReverted;
    bytes public lastReentryReturn;

    bool public gasGriefViews;
    uint256 public previewLieBps = 10_000; // 100% = honest
    uint256 public deliverBps = 10_000; // 100% = full delivery
    bool public paused;
    uint256 public depositCap = type(uint256).max;

    constructor(IERC20 underlying_) {
        underlying = underlying_;
    }

    // --- malice config ---
    function setReenter(ReenterOn when, address target, bytes calldata data) external {
        reenterOn = when;
        reenterTarget = target;
        reenterData = data;
    }

    function setGasGriefViews(bool v) external {
        gasGriefViews = v;
    }

    function setPreviewLieBps(uint256 bps) external {
        previewLieBps = bps;
    }

    function setDeliverBps(uint256 bps) external {
        deliverBps = bps;
    }

    function setPaused(bool v) external {
        paused = v;
    }

    function setDepositCap(uint256 cap) external {
        depositCap = cap;
    }

    /// @notice Simulate venue yield: donate underlying then call this.
    function accrueYield(uint256 amount) external {
        bookAssets += amount;
    }

    /// @notice Simulate venue loss (book + real).
    function rug(address to, uint256 amount) external {
        underlying.transfer(to, amount);
        bookAssets -= amount;
    }

    function _maybeReenter(ReenterOn hook) internal {
        if (reenterOn == hook && reenterTarget != address(0)) {
            (bool ok, bytes memory ret) = reenterTarget.call(reenterData);
            lastReentryReverted = !ok;
            lastReentryReturn = ret;
        }
    }

    function _burnGas() internal view {
        if (gasGriefViews) {
            uint256 x;
            while (true) {
                x = uint256(keccak256(abi.encode(x)));
                if (gasleft() < 100) break;
            }
        }
    }

    // --- IExternalVenue4626 surface ---

    function asset() external view returns (address) {
        return address(underlying);
    }

    function balanceOf(address owner) external view returns (uint256) {
        return shareBal[owner];
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        require(assets <= depositCap, "cap");
        shares = totalShares == 0 || bookAssets == 0
            ? assets
            : (assets * totalShares) / bookAssets;
        underlying.transferFrom(msg.sender, address(this), assets);
        bookAssets += assets;
        totalShares += shares;
        shareBal[receiver] += shares;
        _maybeReenter(ReenterOn.Deposit);
    }

    function withdraw(uint256 assets, address receiver, address owner)
        external
        returns (uint256 shares)
    {
        require(!paused, "paused");
        shares = totalShares == 0 || bookAssets == 0
            ? assets
            : (assets * totalShares + bookAssets - 1) / bookAssets;
        require(shareBal[owner] >= shares, "shares");
        shareBal[owner] -= shares;
        totalShares -= shares;
        bookAssets -= assets;
        _maybeReenter(ReenterOn.Withdraw);
        underlying.transfer(receiver, (assets * deliverBps) / 10_000);
    }

    function redeem(uint256 shares, address receiver, address owner)
        external
        returns (uint256 assets)
    {
        require(!paused, "paused");
        assets = totalShares == 0 ? shares : (shares * bookAssets) / totalShares;
        require(shareBal[owner] >= shares, "shares");
        shareBal[owner] -= shares;
        totalShares -= shares;
        bookAssets -= assets;
        underlying.transfer(receiver, (assets * deliverBps) / 10_000);
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        _burnGas();
        if (paused) return 0;
        uint256 held = totalShares == 0 ? 0 : (shareBal[owner] * bookAssets) / totalShares;
        uint256 real = underlying.balanceOf(address(this));
        return held < real ? held : real;
    }

    function maxDeposit(address) external view returns (uint256) {
        _burnGas();
        return depositCap;
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        _burnGas();
        uint256 honest = totalShares == 0 ? shares : (shares * bookAssets) / totalShares;
        return (honest * previewLieBps) / 10_000;
    }
}
