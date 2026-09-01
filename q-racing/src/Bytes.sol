// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title BYTES — the race-winnings token.
/// @notice Minimal ERC-20. Replaces the internal `bytesBal` ledger so winnings
///         are a real transferable asset (the role membrane-core's byte-minter
///         played). Only the game contract may mint or burn; there is no owner
///         mint, no cap adjustment, and no pause — the supply is exactly what
///         races have paid out minus what has been staked and lost.
contract Bytes {
    string public constant name = "Maze Runners Bytes";
    string public constant symbol = "BYTES";
    // Whole BYTES only: every game amount is a plain integer, matching the UI and demo exactly.
    uint8 public constant decimals = 0;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    address public immutable game;
    /// Additional contracts allowed to mint/burn (Wagers escrow, etc). The game
    /// is the root authority and the only one that can add them.
    mapping(address => bool) public minters;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    error NotGame();
    error InsufficientBalance();
    error InsufficientAllowance();

    constructor(address game_) { game = game_; }

    modifier onlyGame() { if (msg.sender != game && !minters[msg.sender]) revert NotGame(); _; }

    function setMinter(address m, bool ok) external {
        if (msg.sender != game) revert NotGame();
        minters[m] = ok;
    }

    function mint(address to, uint256 amount) external onlyGame {
        totalSupply += amount;
        unchecked { balanceOf[to] += amount; }
        emit Transfer(address(0), to, amount);
    }

    function burn(address from, uint256 amount) external onlyGame {
        uint256 bal = balanceOf[from];
        if (bal < amount) revert InsufficientBalance();
        unchecked { balanceOf[from] = bal - amount; totalSupply -= amount; }
        emit Transfer(from, address(0), amount);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            if (a < amount) revert InsufficientAllowance();
            unchecked { allowance[from][msg.sender] = a - amount; }
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        uint256 bal = balanceOf[from];
        if (bal < amount) revert InsufficientBalance();
        unchecked { balanceOf[from] = bal - amount; balanceOf[to] += amount; }
        emit Transfer(from, to, amount);
    }
}
