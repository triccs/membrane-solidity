// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";
import {DecimalNormalizer} from "./lib/DecimalNormalizer.sol";

interface IAllocatorCuratorVault is IERC4626 {
    function allocatorRedeem(address user, uint256 shares) external returns (uint256 assets);
    function allocatorRecognizeInitialCarry(address user, uint256 pairedAssets, uint256 retainedCdt)
        external
        returns (uint256 shares);
    function registry() external view returns (address);
    function cdt() external view returns (address);
    function revenueDistributor() external view returns (address);
    function drawTracker() external view returns (address);
    function bufferBalance() external view returns (uint256);
    function bufferTargetWad() external view returns (uint256);
}

interface IAllocatorRegistryOwner {
    function owner() external view returns (address);
}

interface IAllocatorTrackedAum {
    function trackedAum(address vault) external view returns (uint256);
}

interface ICdpCuratorAllocationBinding {
    function curatorAllocator() external view returns (address);

    function bindCuratorAllocation(
        uint256 positionId,
        address user,
        address vault,
        address operator
    ) external;

    function syncCuratorPrincipal(uint256 positionId, address user, address vault) external;
}

/// @notice Routes every counted CuratorVault deposit while leaving vault shares
///         with the user. It is the sole writer of the registry's tracked-AUM
///         ledger; vaults may report only observed share burns back to this organ.
contract CuratorAllocator is ReentrancyGuard {
    using SafeERC20 for IERC20;

    ICuratorRegistry public immutable registry;
    address public immutable cdt;
    address public immutable pairedAsset;
    /// @notice Deployment-latched paired-token identity. CuratorVaultFactory
    ///         compares these facts with the canonical Transmuter before it
    ///         permits a later paired-vault creation.
    uint8 public immutable pairedAssetDecimals;
    uint256 public immutable pairedScale;
    address public cdp;
    mapping(address => mapping(address => uint256)) public shareOf;
    mapping(address => mapping(address => uint256)) public principalOf;
    mapping(address => mapping(address => uint256)) public boundPositionOf;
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
    error NotRegistryOwner(address caller);
    error CdpAlreadyWired();
    error CdpNotWired();
    error PositionIdRequired();
    error InvalidCdpWiring(address cdp, address configuredAllocator);
    error PositionBindingMismatch(address user, address vault, uint256 existing, uint256 requested);
    error NotCdp(address caller);
    error CarryAccountingMismatch(uint256 expectedCanonical, uint256 actualCanonical);

    event Allocated(address indexed user, address indexed vault, uint256 amount, uint256 shares);
    event CdpWired(address indexed cdp);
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
    event InitialCarryAllocated(
        address indexed user,
        address indexed vault,
        uint256 pairedAssets,
        uint256 retainedCdt,
        uint256 canonicalPrincipal,
        uint256 shares
    );

    /// @notice Compute the exact configured CDT-buffer split before Cdp moves
    ///         either denomination. Listing and canonical wiring are checked
    ///         here, so a caller-selected contract cannot dictate the split.
    function previewInitialCarrySplit(address vault, uint256 canonicalAmount)
        external
        view
        returns (uint256 retainedCdt, uint256 convertedCdt)
    {
        _requireInitialCarryVault(vault);
        uint256 postAum = IAllocatorTrackedAum(address(registry)).trackedAum(vault) + canonicalAmount;
        uint256 target = Math.mulDiv(postAum, IAllocatorCuratorVault(vault).bufferTargetWad(), 1e18);
        uint256 buffered = IAllocatorCuratorVault(vault).bufferBalance();
        uint256 needed = target > buffered ? target - buffered : 0;
        if (needed > canonicalAmount) needed = canonicalAmount;
        uint256 convertedNative = DecimalNormalizer.fromCanonical(
            canonicalAmount - needed, pairedAssetDecimals, Math.Rounding.Floor
        );
        convertedCdt = DecimalNormalizer.toCanonical(convertedNative, pairedAssetDecimals, Math.Rounding.Floor);
        retainedCdt = canonicalAmount - convertedCdt;
    }

    constructor(ICuratorRegistry registry_, address cdt_, address pairedAsset_) {
        if (address(registry_) == address(0) || cdt_ == address(0) || pairedAsset_ == address(0)) {
            revert ZeroAddress();
        }
        address registryCdt = address(registry_.cdt());
        if (registryCdt != cdt_) revert RegistryCdtMismatch(cdt_, registryCdt);
        if (IERC20Metadata(cdt_).decimals() != 18) {
            revert InvalidDecimals(cdt_, IERC20Metadata(cdt_).decimals());
        }
        uint8 pairedDecimals = IERC20Metadata(pairedAsset_).decimals();
        if (pairedDecimals > 77) revert InvalidDecimals(pairedAsset_, pairedDecimals);
        registry = registry_;
        cdt = cdt_;
        pairedAsset = pairedAsset_;
        pairedAssetDecimals = pairedDecimals;
        pairedScale = DecimalNormalizer.scale(pairedDecimals);
    }

    /// @notice One-shot wiring to the Cdp organ which owns deployment-position
    ///         bindings. The registry owner may perform launch wiring only.
    function setCdp(address cdp_) external {
        if (msg.sender != IAllocatorRegistryOwner(address(registry)).owner()) {
            revert NotRegistryOwner(msg.sender);
        }
        if (cdp_ == address(0)) revert ZeroAddress();
        if (cdp != address(0)) revert CdpAlreadyWired();
        if (cdp_.code.length == 0) revert InvalidCdpWiring(cdp_, address(0));
        address configuredAllocator;
        try ICdpCuratorAllocationBinding(cdp_).curatorAllocator() returns (address configured) {
            configuredAllocator = configured;
        } catch {
            revert InvalidCdpWiring(cdp_, address(0));
        }
        if (configuredAllocator != address(this)) {
            revert InvalidCdpWiring(cdp_, configuredAllocator);
        }
        cdp = cdp_;
        emit CdpWired(cdp_);
    }

    function allocate(address vault, uint256 amount)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (cdp != address(0)) revert PositionIdRequired();
        shares = _allocate(0, msg.sender, msg.sender, vault, amount, false);
    }

    /// @notice Allocate the caller's assets and atomically bind the measured
    ///         principal to one of the caller's Cdp positions.
    function allocate(uint256 positionId, address vault, uint256 amount)
        external
        nonReentrant
        returns (uint256 shares)
    {
        shares = _allocate(positionId, msg.sender, msg.sender, vault, amount, true);
    }

    /// @notice Operator path used by periphery routers. Assets and vault shares
    ///         are pulled from the calling router after its user-facing flow,
    ///         while vault shares and measured principal are attributed to
    ///         `user`. Cdp validates that the caller is the user or an approved
    ///         position operator before accepting the binding.
    function allocateFor(uint256 positionId, address user, address vault, uint256 amount)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (user == address(0)) revert ZeroAddress();
        shares = _allocate(positionId, msg.sender, user, vault, amount, true);
    }

    function _allocate(
        uint256 positionId,
        address payer,
        address user,
        address vault,
        uint256 amount,
        bool bindPosition
    ) internal returns (uint256 shares) {
        if (amount == 0) revert ZeroAmount();
        if (bindPosition && cdp == address(0)) revert CdpNotWired();
        uint256 existingPosition = boundPositionOf[user][vault];
        if (bindPosition && existingPosition != 0 && existingPosition != positionId) {
            revert PositionBindingMismatch(user, vault, existingPosition, positionId);
        }
        if (!registry.isListed(vault)) revert VaultNotListed(vault);
        if (
            IAllocatorCuratorVault(vault).registry() != address(registry)
                || IAllocatorCuratorVault(vault).cdt() != cdt
                || IAllocatorCuratorVault(vault).revenueDistributor()
                    != registry.revenueDistributor()
                || IAllocatorCuratorVault(vault).drawTracker() != registry.transmuter()
        ) revert InvalidVaultWiring(vault);
        IERC20 assetToken = IERC20(IERC4626(vault).asset());
        address assetAddress = address(assetToken);
        if (assetAddress != cdt && assetAddress != pairedAsset) revert UnsupportedAsset(assetAddress);
        uint256 pre = assetToken.balanceOf(address(this));
        assetToken.safeTransferFrom(payer, address(this), amount);
        uint256 received = assetToken.balanceOf(address(this)) - pre;
        if (received == 0) revert ZeroAmount();
        assetToken.forceApprove(vault, received);
        shares = IERC4626(vault).deposit(received, user);
        assetToken.forceApprove(vault, 0);
        if (shares == 0) revert ZeroSharesMinted(vault, received);
        shareOf[user][vault] += shares;
        totalShareOf[vault] += shares;
        uint256 canonicalReceived = assetAddress == cdt
            ? received
            : DecimalNormalizer.toCanonical(received, pairedAssetDecimals, Math.Rounding.Floor);
        principalOf[user][vault] += canonicalReceived;
        registry.creditAum(vault, canonicalReceived);
        if (bindPosition) {
            ICdpCuratorAllocationBinding(cdp).bindCuratorAllocation(
                positionId, user, vault, msg.sender
            );
            boundPositionOf[user][vault] = positionId;
        } else if (existingPosition != 0) {
            ICdpCuratorAllocationBinding(cdp).syncCuratorPrincipal(existingPosition, user, vault);
        }
        emit Allocated(user, vault, received, shares);
    }

    /// @notice Finalize the fixed-destination assets delivered atomically by
    ///         Cdp's fresh-mint carry path. No token is pulled from a user or
    ///         router: the listed vault has already received both denominations.
    function finalizeInitialCarryAllocation(
        uint256 positionId,
        address user,
        address vault,
        uint256 pairedAssets,
        uint256 retainedCdt,
        uint256 canonicalPrincipal
    ) external nonReentrant returns (uint256 shares) {
        if (msg.sender != cdp || cdp == address(0)) revert NotCdp(msg.sender);
        if (user == address(0) || vault == address(0)) revert ZeroAddress();
        if (canonicalPrincipal == 0) revert ZeroAmount();
        uint256 measuredCanonical =
            DecimalNormalizer.toCanonical(pairedAssets, pairedAssetDecimals, Math.Rounding.Floor) + retainedCdt;
        if (measuredCanonical != canonicalPrincipal) {
            revert CarryAccountingMismatch(canonicalPrincipal, measuredCanonical);
        }
        uint256 existingPosition = boundPositionOf[user][vault];
        if (existingPosition != 0 && existingPosition != positionId) {
            revert PositionBindingMismatch(user, vault, existingPosition, positionId);
        }
        _requireInitialCarryVault(vault);

        shares = IAllocatorCuratorVault(vault).allocatorRecognizeInitialCarry(user, pairedAssets, retainedCdt);
        if (shares == 0) revert ZeroSharesMinted(vault, canonicalPrincipal);
        shareOf[user][vault] += shares;
        totalShareOf[vault] += shares;
        principalOf[user][vault] += canonicalPrincipal;
        registry.creditAum(vault, canonicalPrincipal);
        ICdpCuratorAllocationBinding(cdp).bindCuratorAllocation(positionId, user, vault, user);
        boundPositionOf[user][vault] = positionId;
        emit InitialCarryAllocated(
            user, vault, pairedAssets, retainedCdt, canonicalPrincipal, shares
        );
    }

    function _requireInitialCarryVault(address vault) private view {
        if (!registry.isListed(vault)) revert VaultNotListed(vault);
        if (
            IERC4626(vault).asset() != pairedAsset
                || IAllocatorCuratorVault(vault).registry() != address(registry)
                || IAllocatorCuratorVault(vault).cdt() != cdt
                || IAllocatorCuratorVault(vault).revenueDistributor() != registry.revenueDistributor()
                || IAllocatorCuratorVault(vault).drawTracker() != registry.transmuter()
        ) revert InvalidVaultWiring(vault);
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
        uint256 positionId = boundPositionOf[user][vault];
        if (positionId != 0) {
            ICdpCuratorAllocationBinding(cdp).syncCuratorPrincipal(positionId, user, vault);
            if (principalOf[user][vault] == 0) delete boundPositionOf[user][vault];
        }
        emit PrincipalDebited(user, vault, shares, actualValue, principalDebited);
    }
}
