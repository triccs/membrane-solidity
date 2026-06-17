// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title  IUsdcCustody
/// @notice Interface the CDP (attached mode) and the auction winner / protocol
///         (detached mode) use to talk to a per-position USDC custody clone.
/// @dev    PORT NOTE: net-new, no Quint parity.
interface IUsdcCustody {
    // -- attached mode (onlyCdp) --
    function initialize(address cdp_, address usdc_) external;
    function pullIn(address from, uint256 amount) external returns (uint256 credited);
    function pushOut(address to, uint256 amount) external returns (uint256 sent);
    function balance() external view returns (uint256);
    // -- hand-off (onlyCdp) --
    function detach(address newOwner) external;
    // -- detached mode (onlyOwner = the auction winner or the protocol) --
    function claim(address to, uint256 amount) external returns (uint256 sent);
    // -- views --
    function cdp() external view returns (address);
    function usdc() external view returns (IERC20);
    function owner() external view returns (address);
    function detached() external view returns (bool);
}

/// @title  UsdcCustody
/// @notice Per-position USDC vault deployed as an EIP-1167 minimal-proxy clone
///         (OpenZeppelin `Clones`). Each CDP position that deposits a custodied
///         denom (USDC) gets its own clone, so a Circle blacklist freezes only
///         that one position's funds instead of the whole pooled CDP balance.
/// @dev    PORT NOTE: net-new, no Quint parity. Mirrors the safety conventions
///         of `interfaces/IDeployableVenue.sol`: a single trusted caller and
///         balance-delta accounting (the caller never trusts a self-reported
///         amount).
///
///         LIFECYCLE — two modes:
///         - ATTACHED (default): the CDP is the sole controller. It routes
///           deposits (`pullIn`) and withdrawals (`pushOut`) tied to the
///           position. `onlyCdp`-gated.
///         - DETACHED (post blacklist-auction settlement or bad-debt route):
///           ownership is handed to the auction winner (or the protocol
///           treasury when the USDC could not be sold). The owner claims the
///           USDC DIRECTLY from this clone via `claim` — NOT through the CDP.
///           The CDP can no longer move the funds.
///
///         The clone cannot run a constructor (EIP-1167 delegatecalls the
///         implementation's runtime code, so constructor logic never executes
///         in the clone's context) — state is set once via `initialize`.
///
///         The implementation is deliberately MINIMAL and UNPATCHABLE: an
///         already-deployed clone cannot be upgraded, and changing the CDP's
///         `usdcCustodyImpl` only affects clones minted afterwards. Keep this
///         contract small and heavily audited.
contract UsdcCustody is IUsdcCustody {
    using SafeERC20 for IERC20;

    /// @notice The only authorized controller while attached. Set once.
    address public cdp;
    /// @notice The custodied ERC20 (USDC). Set once.
    IERC20 public usdc;
    /// @notice Owner of the funds once detached (auction winner / protocol).
    address public owner;
    /// @notice False while CDP-controlled; true once handed off via `detach`.
    bool public detached;

    bool private _initialized;

    error AlreadyInitialized();
    error NotCdp();
    error NotOwner();
    error AlreadyDetached();
    error NotDetached();
    error ZeroAddress();

    event Initialized(address indexed cdp, address indexed usdc);
    event Detached(address indexed newOwner);
    event PulledIn(address indexed from, uint256 credited);
    event PushedOut(address indexed to, uint256 sent);
    event Claimed(address indexed to, uint256 sent);

    /// @notice Attached-mode gate: only the CDP, and only before hand-off.
    modifier onlyCdp() {
        if (msg.sender != cdp) revert NotCdp();
        if (detached) revert AlreadyDetached();
        _;
    }

    /// @notice Detached-mode gate: only the owner, and only after hand-off.
    modifier onlyOwner() {
        if (!detached) revert NotDetached();
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice One-time init, called by the CDP immediately after `Clones.clone`.
    function initialize(address cdp_, address usdc_) external {
        if (_initialized) revert AlreadyInitialized();
        if (cdp_ == address(0) || usdc_ == address(0)) revert ZeroAddress();
        cdp = cdp_;
        usdc = IERC20(usdc_);
        _initialized = true;
        emit Initialized(cdp_, usdc_);
    }

    /// @notice Pull `amount` USDC from `from` into this clone. Returns the
    ///         balance-delta actually received (not the nominal `amount`).
    /// @dev    The user must approve THIS clone, not the CDP. A blacklisted
    ///         `from` or clone makes the transfer revert and bubble up.
    function pullIn(address from, uint256 amount) external onlyCdp returns (uint256 credited) {
        if (amount == 0) return 0;
        uint256 balBefore = usdc.balanceOf(address(this));
        usdc.safeTransferFrom(from, address(this), amount);
        credited = usdc.balanceOf(address(this)) - balBefore;
        emit PulledIn(from, credited);
    }

    /// @notice Push `amount` USDC from this clone to `to` (attached mode).
    ///         Returns the balance-delta actually sent.
    /// @dev    Reverts if the clone or `to` is blacklisted — that is exactly
    ///         the per-position freeze isolation this design provides.
    function pushOut(address to, uint256 amount) external onlyCdp returns (uint256 sent) {
        if (amount == 0) return 0;
        uint256 balBefore = usdc.balanceOf(address(this));
        usdc.safeTransfer(to, amount);
        sent = balBefore - usdc.balanceOf(address(this));
        emit PushedOut(to, sent);
    }

    /// @notice Hand custody of the frozen USDC to `newOwner` (auction winner
    ///         or protocol treasury) and flip to detached mode. The CDP loses
    ///         all further control. The tokens never move here — they cannot,
    ///         while frozen — only the authority over them does.
    function detach(address newOwner) external onlyCdp {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        detached = true;
        emit Detached(newOwner);
    }

    /// @notice Detached-mode withdrawal: the owner claims `amount` USDC to
    ///         `to`. Reverts while Circle still has the clone blacklisted —
    ///         the owner retries once it is un-frozen. Returns the
    ///         balance-delta actually sent.
    function claim(address to, uint256 amount) external onlyOwner returns (uint256 sent) {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) return 0;
        uint256 balBefore = usdc.balanceOf(address(this));
        usdc.safeTransfer(to, amount);
        sent = balBefore - usdc.balanceOf(address(this));
        emit Claimed(to, sent);
    }

    /// @notice The clone's live USDC balance — the CDP's source of truth for
    ///         reconciling against the position's recorded collateral amount.
    function balance() external view returns (uint256) {
        return usdc.balanceOf(address(this));
    }
}
