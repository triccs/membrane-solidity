// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IKeeperExecutionReserveLedger} from "../interfaces/IKeeperExecutionReserveLedger.sol";

/// @notice Paired-token custody for one vault's optional keeper reserve.
/// @dev Direct token donations remain unbooked. Only the bound vault can release
///      tokens after its ledger has recorded an authenticated withdrawal.
contract KeeperExecutionReserveEscrow is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    address public immutable vault;
    IERC20 public immutable pairedAsset;
    IKeeperExecutionReserveLedger public immutable reserveLedger;

    error ZeroAddress();
    error NotVault(address caller);
    error InsufficientBacking(uint256 held, uint256 required);
    error InexactRelease(uint256 expected, uint256 debited, uint256 credited);

    constructor(address vault_, address pairedAsset_, address reserveLedger_) {
        if (
            vault_ == address(0) || pairedAsset_ == address(0) || pairedAsset_.code.length == 0
                || reserveLedger_ == address(0) || reserveLedger_.code.length == 0
        ) revert ZeroAddress();
        vault = vault_;
        pairedAsset = IERC20(pairedAsset_);
        reserveLedger = IKeeperExecutionReserveLedger(reserveLedger_);
    }

    function release(address receiver, uint256 amount) external nonReentrant {
        if (msg.sender != vault) revert NotVault(msg.sender);
        if (receiver == address(0) || receiver == address(this) || amount == 0) revert ZeroAddress();
        IERC20 token = pairedAsset;
        uint256 heldBefore = token.balanceOf(address(this));
        uint256 bookedAfter = reserveLedger.availableNative();
        uint256 requiredBefore = bookedAfter + amount;
        if (heldBefore < requiredBefore) revert InsufficientBacking(heldBefore, requiredBefore);
        uint256 receiverBefore = token.balanceOf(receiver);
        token.safeTransfer(receiver, amount);
        uint256 heldAfter = token.balanceOf(address(this));
        uint256 receiverAfter = token.balanceOf(receiver);
        uint256 debited = heldBefore >= heldAfter ? heldBefore - heldAfter : 0;
        uint256 credited = receiverAfter >= receiverBefore ? receiverAfter - receiverBefore : 0;
        if (debited != amount || credited != amount) revert InexactRelease(amount, debited, credited);
        if (heldAfter < bookedAfter) revert InsufficientBacking(heldAfter, bookedAfter);
    }
}
