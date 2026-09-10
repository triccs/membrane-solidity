// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";

interface IAllocatorCuratorVault is IERC4626 {
    function allocatorRedeem(address user, uint256 shares) external returns (uint256 assets);
    function registry() external view returns (address);
    function cdt() external view returns (address);
    function revenueDistributor() external view returns (address);
}

/// @notice Routes every counted CuratorVault deposit while leaving vault shares
///         with the user. It is the sole writer of the registry's tracked-AUM
///         ledger; vaults may report only observed share burns back to this organ.
contract CuratorAllocator is ReentrancyGuard {
    using SafeERC20 for IERC20;

    ICuratorRegistry public immutable registry;
    address public immutable cdt;
    address public immutable pairedAsset;
    mapping(address => mapping(address => uint256)) public shareOf;
    mapping(address => mapping(address => uint256)) public principalOf;
    mapping(address => uint256) public totalShareOf;

    error ZeroAddress();
    error ZeroAmount();
    error VaultNotListed(address vault);
    error UnauthorizedVault(address caller);
    error ShareBookMismatch(address vault, address user, uint256 book, uint256 live);
    error InsufficientShares(address vault, uint256 held, uint256 requested);
    error ZeroSharesMinted(address vault, uint256 amount);
    error UnsupportedAsset(address asset);
    error InvalidDecimals(address asset, uint8 decimals);
    error RegistryCdtMismatch(address expected, address actual);
    error InvalidVaultWiring(address vault);

    event Allocated(address indexed user, address indexed vault, uint256 amount, uint256 shares);
    event PrincipalDebited(
        address indexed user,
        address indexed vault,
        uint256 shares,
        uint256 actualValue,
        uint256 principalDebited
    );
    event Unwound(
        address indexed user,
        address indexed vault,
        uint256 shares,
        uint256 assets,
        uint256 principalDebited
    );

    constructor(ICuratorRegistry registry_, address cdt_, address pairedAsset_) {
        if (address(registry_) == address(0) || cdt_ == address(0) || pairedAsset_ == address(0)) {
            revert ZeroAddress();
        }
        address registryCdt = address(registry_.cdt());
        if (registryCdt != cdt_) revert RegistryCdtMismatch(cdt_, registryCdt);
        if (IERC20Metadata(cdt_).decimals() != 18) {
            revert InvalidDecimals(cdt_, IERC20Metadata(cdt_).decimals());
        }
        if (IERC20Metadata(pairedAsset_).decimals() != 18) {
            revert InvalidDecimals(pairedAsset_, IERC20Metadata(pairedAsset_).decimals());
        }
        registry = registry_;
        cdt = cdt_;
        pairedAsset = pairedAsset_;
    }

    function allocate(address vault, uint256 amount)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (amount == 0) revert ZeroAmount();
        if (!registry.isListed(vault)) revert VaultNotListed(vault);
        if (
            IAllocatorCuratorVault(vault).registry() != address(registry)
                || IAllocatorCuratorVault(vault).cdt() != cdt
                || IAllocatorCuratorVault(vault).revenueDistributor()
                    != registry.revenueDistributor()
        ) revert InvalidVaultWiring(vault);
        IERC20 assetToken = IERC20(IERC4626(vault).asset());
        address assetAddress = address(assetToken);
        if (assetAddress != cdt && assetAddress != pairedAsset) revert UnsupportedAsset(assetAddress);
        uint256 pre = assetToken.balanceOf(address(this));
        assetToken.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = assetToken.balanceOf(address(this)) - pre;
        if (received == 0) revert ZeroAmount();
        assetToken.forceApprove(vault, received);
        shares = IERC4626(vault).deposit(received, msg.sender);
        assetToken.forceApprove(vault, 0);
        if (shares == 0) revert ZeroSharesMinted(vault, received);
        shareOf[msg.sender][vault] += shares;
        totalShareOf[vault] += shares;
        principalOf[msg.sender][vault] += received;
        registry.creditAum(vault, received);
        emit Allocated(msg.sender, vault, received, shares);
    }

    /// @notice Convenience exit. The vault transfers assets directly to the user
    ///         and calls `onSharesBurned` before burning; this wrapper must remain
    ///         reentrant into that strictly authenticated callback.
    function unwind(address vault, uint256 shares)
        external
        nonReentrant
        returns (uint256 assets)
    {
        if (shares == 0) revert ZeroAmount();
        uint256 held = shareOf[msg.sender][vault];
        if (shares > held) revert InsufficientShares(vault, held, shares);
        uint256 beforePrincipal = principalOf[msg.sender][vault];
        assets = IAllocatorCuratorVault(vault).allocatorRedeem(msg.sender, shares);
        emit Unwound(
            msg.sender,
            vault,
            shares,
            assets,
            beforePrincipal - principalOf[msg.sender][vault]
        );
    }

    /// @dev Intentionally not `nonReentrant`: this callback is required during
    ///      `unwind`. Authentication and effects-before-registry-call make the
    ///      callback closed to arbitrary reentry. Principal follows the share
    ///      fraction burned, independent of `actualValue` (which is retained as
    ///      realized-exit telemetry). This mirrors CuratorVault's local
    ///      `depositPrincipal` debit: ceil toward the charge side, with an exact
    ///      zero on a full burn.
    function onSharesBurned(address user, uint256 shares, uint256 actualValue)
        external
        returns (uint256 principalDebited)
    {
        address vault = msg.sender;
        if (!registry.isListed(vault)) revert UnauthorizedVault(vault);
        uint256 live = IERC4626(vault).balanceOf(user);
        uint256 held = shareOf[user][vault];
        if (held != live) revert ShareBookMismatch(vault, user, held, live);
        if (shares == 0 || shares > live) revert InsufficientShares(vault, live, shares);
        uint256 principal = principalOf[user][vault];
        principalDebited = shares == live
            ? principal
            : Math.mulDiv(principal, shares, live, Math.Rounding.Ceil);
        shareOf[user][vault] = held - shares;
        totalShareOf[vault] -= shares;
        principalOf[user][vault] = principal - principalDebited;
        if (principalDebited != 0) registry.debitAum(vault, principalDebited);
        emit PrincipalDebited(user, vault, shares, actualValue, principalDebited);
    }
}
