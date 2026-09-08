// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title Standings — per-tier best-time boards.
/// @notice Split out of PocketGP purely for EIP-170 headroom; the game writes
///         a time here whenever a player improves. One row per player, top 10,
///         kept sorted on insert so reads are free.
contract Standings {
    struct Entry { address who; uint16 steps; }
    uint256 public constant BOARD_SIZE = 10;

    address public owner;
    mapping(address => bool) public writers;
    mapping(uint8 => Entry[]) internal boards;

    /// petId lets the app resolve a pet display name instead of a bare wallet
    /// address on boards/tickers (indexer request). The board itself stays
    /// owner-addressed (one row per wallet); petId is event-only metadata.
    event NewRecord(uint8 indexed tier, address indexed who, uint16 steps, uint256 petId);

    error NotAuthorized();

    constructor() { owner = msg.sender; }
    function setWriter(address w, bool ok) external {
        if (msg.sender != owner) revert NotAuthorized();
        writers[w] = ok;
    }

    function submit(uint8 tier, address who, uint16 steps, uint256 petId) external {
        if (!writers[msg.sender]) revert NotAuthorized();
        Entry[] storage b = boards[tier];
        for (uint256 i; i < b.length; i++) {
            if (b[i].who != who) continue;
            if (b[i].steps <= steps) return;      // keep only their best
            b[i].steps = steps;
            _bubble(b, i);
            emit NewRecord(tier, who, steps, petId);
            return;
        }
        if (b.length < BOARD_SIZE) { b.push(Entry(who, steps)); _bubble(b, b.length - 1); }
        else if (steps < b[b.length - 1].steps) { b[b.length - 1] = Entry(who, steps); _bubble(b, b.length - 1); }
        else return;
        emit NewRecord(tier, who, steps, petId);
    }

    function _bubble(Entry[] storage b, uint256 i) internal {
        while (i > 0 && b[i - 1].steps > b[i].steps) {
            Entry memory t = b[i - 1]; b[i - 1] = b[i]; b[i] = t;
            i--;
        }
    }

    function leaderboard(uint8 tier) external view returns (address[] memory who, uint16[] memory steps) {
        Entry[] storage b = boards[tier];
        who = new address[](b.length);
        steps = new uint16[](b.length);
        for (uint256 i; i < b.length; i++) { who[i] = b[i].who; steps[i] = b[i].steps; }
    }
}
