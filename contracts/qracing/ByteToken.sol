// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title ByteToken — the "BYTE" ERC-20 minted by the Q-Racing mint bridge.
/// @notice Race winnings accrue off-chain and are bridged on-chain by MintClaim.
///         Only a single settable `minter` may mint; the deployer (owner) sets
///         it once to the MintClaim contract. There is no burn and no pause —
///         supply is exactly what vouchers have redeemed.
contract ByteToken is ERC20, Ownable {
    /// The sole address permitted to mint (set once to MintClaim by the owner).
    address public minter;

    event MinterSet(address indexed minter);

    error NotMinter();

    constructor(address initialOwner) ERC20("BYTE", "BYTE") Ownable(initialOwner) {}

    /// @notice Owner sets the minter (MintClaim). Callable again if it must be rotated.
    function setMinter(address minter_) external onlyOwner {
        minter = minter_;
        emit MinterSet(minter_);
    }

    /// @notice Mint `amount` BYTE to `to`. Minter-only.
    function mint(address to, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        _mint(to, amount);
    }
}
