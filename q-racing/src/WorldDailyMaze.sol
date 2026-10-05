// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "./TrackManager.sol";
import {DailyMazeSpec, DailyMazeLib} from "./DailyMazeSpec.sol";
import {WorldMazeGen, ClassMaze} from "./WorldMazeGen.sol";
import {WorldFamilyGen} from "./WorldFamilyGen.sol";

/// @title WorldDailyMaze — rolls each world's daily maze, in the world's style
/// @notice The DailyMaze pattern (src/DailyMaze.sol) for EVERY world: split out
///         of the loops contracts for EIP-170 (the generator + class BFS +
///         aliasing scan are internal libraries, inlined HERE once instead of
///         into WorldLoops and CommunityLoops). One generator serves every world
///         family — the family is data (DailyMazeSpec), not code.
///
///         DETERMINISTIC + SHARED. Candidate seeds are a pure function of
///         (space, worldId, day, attempt), so the maze is identical for every
///         player, reproducible off-chain (previewSeed + WorldMazeGen), and
///         owner-free. Each candidate must (a) place every requested class tile
///         (WorldMazeGen ok), (b) be SOLVABLE by addTrack's own structural BFS
///         (ClassMaze.analyze, run first so a bad candidate is skipped rather
///         than reverting the roll), then the roll keeps the LOWEST-aliasing
///         valid candidate and stops early at <= MAX_ALIAS_PCT (the DailyMaze
///         best-of-several rule). Stored once per (roller, world, day): the first
///         caller pays the gas, every later call is a storage read.
///
///         LIVENESS. If none of the attempts is valid the day is recorded as
///         FAILED and the caller falls back to its legacy daily track (a rung) —
///         a bad spec can never brick a world's daily. The tests measure the
///         valid-roll rate per shipped family.
///
///         KEYED DRAW (owner ruling 2026-10-04). `draw(spec, k)` is the same
///         candidate search with seeds drawSeed(k, attempt), UNSTORED (every
///         call registers a fresh track): WorldLoops draws the daily ghost
///         WAGER's track at settle from the settle key, so it is unknown at
///         commit (research/wager-house-edge.md §7).
///
///         AUTH. Only owner-approved ROLLERS (WorldLoops, CommunityLoops) may
///         roll: storage is namespaced by the roller, and the roller supplies
///         the world's registered spec. Players roll permissionlessly THROUGH a
///         roller (WorldLoops.rollDaily / CommunityLoops.rollDaily or the first
///         claimDaily of the day).
contract WorldDailyMaze {
    uint256 public constant MAX_ALIAS_PCT = 25;   // DailyMaze / Learnability BASE_MAX_ALIAS
    uint256 public constant MAX_ROLL_ATTEMPTS = 6; // DailyMaze.MAX_ROLL_ATTEMPTS
    uint256 internal constant FAILED = type(uint256).max;

    TrackManager public immutable tracks;
    address public owner;
    mapping(address => bool) public rollers;

    /// roller => worldId => day => trackId + 1 (0 = not rolled, FAILED = no valid candidate)
    mapping(address => mapping(uint32 => mapping(uint32 => uint256))) internal rolled;
    /// roller => worldId => day => the kept candidate's aliasing percent
    mapping(address => mapping(uint32 => mapping(uint32 => uint8))) public aliasOf;

    error NotOwner();
    error NotRoller();

    event RollerSet(address indexed roller, bool ok);
    event WorldDailyRolled(
        address indexed roller, uint32 indexed worldId, uint32 indexed day, uint256 trackId, uint8 aliasPct, uint8 attempt
    );
    event WorldDailyFailed(address indexed roller, uint32 indexed worldId, uint32 indexed day);

    constructor(TrackManager tm) {
        tracks = tm;
        owner = msg.sender;
    }

    function setRoller(address r, bool ok) external {
        if (msg.sender != owner) revert NotOwner();
        rollers[r] = ok;
        emit RollerSet(r, ok);
    }

    function today() public view returns (uint32) {
        return uint32(block.timestamp / 1 days);
    }

    /// The candidate seed for (space, world, day, attempt). `space` separates
    /// the campaign (1) and community (2) worldId ranges.
    function previewSeed(uint8 space, uint32 worldId, uint32 day, uint256 attempt) public pure returns (uint32) {
        return uint32(uint256(keccak256(abi.encodePacked("maze-runners-world-daily", space, worldId, day, attempt))));
    }

    /// The stored daily track of (roller, world, day): (rolled, ok, trackId).
    function dailyOf(address roller, uint32 worldId, uint32 day)
        external
        view
        returns (bool isRolled, bool ok, uint256 trackId)
    {
        uint256 v = rolled[roller][worldId][day];
        if (v == 0) return (false, false, 0);
        if (v == FAILED) return (true, false, 0);
        return (true, true, v - 1);
    }

    /// Roll (or read) today's maze for `worldId` under the caller's namespace.
    /// ok == false: no valid candidate today — use the legacy daily track.
    function roll(uint8 space, uint32 worldId, DailyMazeSpec calldata spec) external returns (bool ok, uint256 trackId) {
        if (!rollers[msg.sender]) revert NotRoller();
        uint32 d = today();
        uint256 v = rolled[msg.sender][worldId][d];
        if (v == FAILED) return (false, 0);
        if (v != 0) return (true, v - 1);

        (bool found, bytes memory best, uint8 bw, uint8 bh, uint256 bestAlias, uint8 bestAttempt) =
            _search(spec, bytes32(0), space, worldId, d);
        if (!found) {
            rolled[msg.sender][worldId][d] = FAILED;
            emit WorldDailyFailed(msg.sender, worldId, d);
            return (false, 0);
        }
        trackId = tracks.addTrack(bw, bh, best);
        rolled[msg.sender][worldId][d] = trackId + 1;
        aliasOf[msg.sender][worldId][d] = uint8(bestAlias);
        emit WorldDailyRolled(msg.sender, worldId, d, trackId, uint8(bestAlias), bestAttempt);
        return (true, trackId);
    }

    /// The candidate seed of a KEYED draw (draw): attempt `attempt` of key `k`.
    function drawSeed(bytes32 k, uint256 attempt) public pure returns (uint32) {
        return uint32(uint256(keccak256(abi.encodePacked("maze-runners-wager-draw", k, attempt))));
    }

    /// A FRESH, UNSTORED draw in `spec`'s style keyed by `k` (owner ruling
    /// 2026-10-04: the daily ghost wager's track is drawn at settle from the
    /// settle seed, so it is unknown at commit — WorldLoops.settleDailyWager).
    /// The roll's candidate rule exactly (placed + solvable by addTrack's BFS;
    /// a family keeps its first valid candidate, a maze the lowest-aliasing
    /// one, stopping at <= MAX_ALIAS_PCT), with candidate seeds drawSeed(k, a)
    /// instead of (world, day). ok == false: no valid candidate (the caller
    /// falls back). Rollers only; every call registers a new track.
    function draw(DailyMazeSpec calldata spec, bytes32 k) external returns (bool ok, uint256 trackId) {
        if (!rollers[msg.sender]) revert NotRoller();
        (bool found, bytes memory best, uint8 bw, uint8 bh,,) = _search(spec, k, 0, 0, 0);
        if (!found) return (false, 0);
        return (true, tracks.addTrack(bw, bh, best));
    }

    /// The candidate search shared by roll (k == 0: seeds previewSeed(space,
    /// worldId, d, a)) and draw (seeds drawSeed(k, a)).
    function _search(DailyMazeSpec memory s, bytes32 k, uint8 space, uint32 worldId, uint32 d)
        internal
        pure
        returns (bool found, bytes memory best, uint8 bw, uint8 bh, uint256 bestAlias, uint8 bestAttempt)
    {
        bestAlias = 101;
        uint8 fam = DailyMazeLib.familyOf(s);
        for (uint256 a; a < MAX_ROLL_ATTEMPTS; a++) {
            uint32 seed = k == bytes32(0) ? previewSeed(space, worldId, d, a) : drawSeed(k, a);
            (bytes memory cand, uint8 w, uint8 h, bool placed) =
                fam != 0 ? WorldFamilyGen.generate(fam, seed) : WorldMazeGen.generate(s, seed);
            if (!placed) continue;
            (bool solvable, uint256 al) = ClassMaze.analyze(cand, w, h);
            if (!solvable) continue;
            if (al < bestAlias) {
                bestAlias = al;
                best = cand;
                bw = w;
                bh = h;
                bestAttempt = uint8(a);
            }
            // good enough, stop paying gas. A FAMILY draw keeps its first valid
            // candidate: the family's aliasing is by design (ladders repeat a
            // stride idiom) and was measured as drawn (dailies-difficulty §5).
            if (al <= MAX_ALIAS_PCT || fam != 0) break;
        }
        found = bestAlias != 101;
    }
}
