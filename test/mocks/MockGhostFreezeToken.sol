// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title  MockGhostFreezeToken
/// @notice Test double for an issuer-freezable ERC20 whose freeze-list ABI is
///         UNKNOWN to the protocol: it exposes NO `isBlacklisted`/
///         `isBlackListed` view, so the `AssetFreezeList` probe reads it as
///         "not frozen" and the ONLY freeze signal is the seizure transfer
///         itself reverting. Also supports blocking a specific RECIPIENT, to
///         exercise the recipient-failure discrimination (which must bubble,
///         never classify as frozen).
/// @dev    PORT NOTE: net-new test harness, no production counterpart.
contract MockGhostFreezeToken is ERC20 {
    mapping(address => bool) public frozenHolder;
    mapping(address => bool) public blockedRecipient;

    error HolderFrozen(address account);
    error RecipientBlocked(address account);

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFrozenHolder(address account, bool v) external {
        frozenHolder[account] = v;
    }

    function setBlockedRecipient(address account, bool v) external {
        blockedRecipient[account] = v;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (frozenHolder[from]) revert HolderFrozen(from);
        if (blockedRecipient[to]) revert RecipientBlocked(to);
        super._update(from, to, value);
    }
}
