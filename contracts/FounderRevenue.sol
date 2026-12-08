// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title  FounderRevenue
/// @notice PORT-ONLY (no Rust analogue). Receiving vault for the founder's
///         1% revenue skim (RevenueDistributor STEP D-2.5, active until
///         `founderRevenueExpiry`). The skim is pushed here as CDT via
///         `safeTransfer`; revenue is sent to a CONTRACT rather than an EOA
///         so the founder can layer programmability on top later — v1 is a
///         minimal owned sweep-vault: the owner can withdraw ANY token (and
///         native asset) that lands here.
/// @dev    Deliberately NOT `MembraneAccessControl`: that base requires a
///         distinct governance address and a timelocked `_applyConfigChange`
///         override — the wrong shape for a single-owner personal vault. The
///         protocol's security depends only on this contract's ADDRESS being
///         fixed in RevenueDistributor's immutable config, never on its
///         internals. Ownership is 2-step, mirroring the repo's
///         `proposeOwnerTransfer` / `acceptOwnerTransfer` naming
///         (contracts/lib/AccessControl.sol) rather than OZ Ownable2Step.
///         No `_checkInvariants()` tail — this contract holds no protocol
///         invariants.
/// @notice The one call FounderRevenue makes into the RevenueDistributor.
interface IFounderSkimSwitch {
    function turnOffFounderSkim() external;
}

contract FounderRevenue {
    using SafeERC20 for IERC20;

    /// @notice The founder.
    address public owner;
    /// @notice Pending owner for the 2-step transfer.
    address public pendingOwner;

    error NotOwner();
    error NotPendingOwner();
    error ZeroAddress();
    error NativeTransferFailed();

    event OwnerTransferProposed(address indexed current, address indexed proposed);
    event OwnerTransferAccepted(address indexed previous, address indexed current);
    event TokenWithdrawn(address indexed token, address indexed to, uint256 amount);
    event NativeWithdrawn(address indexed to, uint256 amount);
    event NativeReceived(address indexed from, uint256 amount);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address owner_) {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        emit OwnerTransferAccepted(address(0), owner_);
    }

    receive() external payable {
        emit NativeReceived(msg.sender, msg.value);
    }

    /// @notice Withdraw `amount` of any ERC20 held by this contract.
    function withdrawToken(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
        emit TokenWithdrawn(address(token), to, amount);
    }

    /// @notice Withdraw `amount` of the native asset held by this contract.
    function withdrawNative(address payable to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
        emit NativeWithdrawn(to, amount);
    }

    /// @notice Turn the founder's 1% revenue skim off for good on
    ///         `distributor` (the RevenueDistributor that names this vault
    ///         as its recipient). ONE-WAY: the distributor has no way to
    ///         turn it back on. Owner only.
    function turnOffSkim(IFounderSkimSwitch distributor) external onlyOwner {
        distributor.turnOffFounderSkim();
    }

    /// @notice Propose a new owner. Current owner only; the proposed owner
    ///         must call `acceptOwnerTransfer()` to claim it.
    function proposeOwnerTransfer(address proposed) external onlyOwner {
        if (proposed == address(0)) revert ZeroAddress();
        pendingOwner = proposed;
        emit OwnerTransferProposed(owner, proposed);
    }

    /// @notice Accept a pending owner transfer. Pending-owner only.
    function acceptOwnerTransfer() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        address previous = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnerTransferAccepted(previous, owner);
    }

    /// @notice Cancel a pending owner transfer. Current owner only.
    function cancelOwnerTransfer() external onlyOwner {
        pendingOwner = address(0);
        emit OwnerTransferProposed(owner, address(0));
    }
}
