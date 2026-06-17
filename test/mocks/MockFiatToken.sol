// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title  MockFiatToken
/// @notice Test double for Circle's USDC (FiatTokenV2): a standard ERC20 with
///         an admin blacklist whose transfers to/from a blacklisted address
///         revert. Used to exercise the per-position custody-clone isolation
///         and the blacklist auction / bad-debt route.
/// @dev    PORT NOTE: net-new test harness, no production counterpart. `mint`
///         is intentionally open for test convenience.
contract MockFiatToken is ERC20 {
    mapping(address => bool) public isBlacklisted;

    error Blacklisted(address account);

    event Blacklisted_(address indexed account);
    event UnBlacklisted(address indexed account);

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function blacklist(address account) external {
        isBlacklisted[account] = true;
        emit Blacklisted_(account);
    }

    function unBlacklist(address account) external {
        isBlacklisted[account] = false;
        emit UnBlacklisted(account);
    }

    /// @dev OZ v5 routes every transfer/mint/burn through `_update`. Circle
    ///      reverts when either party is blacklisted; mirror that here.
    function _update(address from, address to, uint256 value) internal override {
        if (isBlacklisted[from]) revert Blacklisted(from);
        if (isBlacklisted[to]) revert Blacklisted(to);
        super._update(from, to, value);
    }
}
