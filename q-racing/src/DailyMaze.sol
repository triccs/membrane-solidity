// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "./TrackManager.sol";
import {MazeGen, Learnability} from "./MazeGen.sol";

/// @title DailyMaze — rolls the shared daily track.
/// @notice Split out of PocketGP for EIP-170 headroom: MazeGen and Learnability
///         are `internal` libraries, so every byte of the generator and the
///         aliasing check was being inlined into the game contract.
///
///         The maze is derived from the day index alone, so it is identical for
///         everyone and reproducible off-chain. It is verified twice — addTrack
///         proves it is structurally solvable, and aliasPct rejects mazes a
///         4-neighbour learner cannot represent a policy for. Only ~37% of raw
///         seeds clear that bar, so the roll takes the BEST of several seeds
///         rather than the first passing one.
contract DailyMaze {
    uint256 public constant MAX_ALIAS_PCT = 25;
    uint256 public constant MAX_ROLL_ATTEMPTS = 6;

    TrackManager public immutable tracks;
    uint8 public dailyW = 11;
    uint8 public dailyH = 11;
    uint8 public lastDailyAlias;

    /// day => trackId + 1 (0 means "not rolled yet")
    mapping(uint32 => uint256) public dailyTrackOf;

    event DailyRolled(uint32 indexed day, uint256 trackId, uint8 aliasPct);

    constructor(TrackManager tm) { tracks = tm; }

    function today() public view returns (uint32) { return uint32(block.timestamp / 1 days); }

    /// Permissionless — the first caller each day pays the gas, everyone races
    /// the same maze.
    function rollDailyMaze() public returns (uint256 trackId) {
        uint32 d = today();
        uint256 stored = dailyTrackOf[d];
        if (stored != 0) return stored - 1;

        bytes memory tiles;
        uint256 bestAlias = 101;
        for (uint256 attempt; attempt < MAX_ROLL_ATTEMPTS; attempt++) {
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("maze-runners-daily", d, attempt))));
            bytes memory cand = MazeGen.generate(dailyW, dailyH, seed);
            uint256 a = Learnability.aliasPct(cand, dailyW, dailyH);
            if (a < bestAlias) { bestAlias = a; tiles = cand; }
            if (a <= MAX_ALIAS_PCT) break;   // good enough, stop paying gas
        }
        lastDailyAlias = uint8(bestAlias);
        trackId = tracks.addTrack(dailyW, dailyH, tiles);
        dailyTrackOf[d] = trackId + 1;
        emit DailyRolled(d, trackId, uint8(bestAlias));
    }
}
