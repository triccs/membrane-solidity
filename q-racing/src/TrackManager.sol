// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TrackManager — Solidity port of membrane-core/contracts/track-manager
/// @notice Stores hand-authored tile grids and computes progress-towards-finish
///         via multi-source BFS from all finish tiles, exactly as the Rust
///         contract does (track-manager/src/contract.rs:60-377).
///
/// Tile byte encoding (packs the Rust TileProperties, types.rs:1678-1691):
///   bit0 = blocks_movement (wall)      bit1 = skip_next_turn (sticky/goo)
///   bit2 = is_finish                   bit3 = is_start
///   high nibble = speed_modifier (1 = normal, 3 = default boost)
import {TileTable} from "./TileTable.sol";

contract TrackManager {
    uint8 internal constant F_WALL = 1;
    uint8 internal constant F_STICKY = 2;
    uint8 internal constant F_FINISH = 4;
    uint8 internal constant F_START = 8;

    /// P2 crate (research/p3-staging.md S1): a smashable obstacle, tile byte
    /// 0xF0 (see QRaceEngine.CRATE for the full rationale — all four flag bits
    /// clear, high nibble 0xF). addTrack needs NO special case: crates are
    /// allowed anywhere road is (no tile-value whitelist exists), and because
    /// bit0 (F_WALL) is clear the reachability BFS below already treats a crate
    /// as PASSABLE. That is the intended semantics — a crate is SMASHABLE, so it
    /// must not block start->finish reachability at authoring time (smashable =>
    /// reachable). Distances/progress therefore count a crate cell as road,
    /// which is what it becomes once smashed at race time.
    uint8 internal constant CRATE = 0xF0;
    /// X-AFF (research/l2-rules-as-data.md, 2026-09-05): the NOVA crate — a
    /// second fireable class, byte 0xF1. Unlike 0xF0 it has bit0 (F_WALL) SET,
    /// so the reachability BFS below would treat it as a wall unless the
    /// affordance predicate is consulted; isFireable makes both crate classes
    /// PASSABLE in the BFS exactly as 0xF0 already is (smashable => reachable).
    /// Byte-exact for existing tracks: 0xF1 is authored nowhere and 0xF0 already
    /// fails `& F_WALL`.
    uint8 internal constant NOVA_CRATE = 0xF1;
    /// L2 step 1: the FIRE-affordance row of the default tile-class table
    /// (TileTable.fireable). Local adapter so every call site is table-routed.
    function isFireable(uint8 b) internal pure returns (bool) { return TileTable.fireable(b); }
    /// MOVEMENT-BLOCKING affordance row (TileTable.movementBlocking): wall-flag
    /// AND-not-fireable, OR jump-only barrier. Replaces the hand-placed
    /// `& F_WALL != 0 && !isFireable` flag-nibble-plus-exclusion the BFS used.
    function movementBlocking(uint8 b) internal pure returns (bool) { return TileTable.movementBlocking(b); }

    /// P3 hurdle (research/p3-staging.md S2, owner 2026-09-05): the JUMPABLE
    /// obstacle — JUMP's own tile, as crates are SHOOT's. Byte 0xE0: all four
    /// flag bits clear (so no flag-driven path fires on it) and high nibble 0xE,
    /// a speed value no authored track uses — it cannot collide with any
    /// canonical tile (wall/goo/finish/start all set a low-nibble bit; boost is
    /// tileSpeed>=3 but isHurdle is a FULL-BYTE check tested before any nibble
    /// interpretation, exactly like isCrate/0xF0). Hurdle cells are
    /// NON-ENTERABLE for movement (wall-like bounce) and observe as WALL, but
    /// the BFS below gains JUMP EDGES over them (A -> over H -> B, collinear),
    /// so a jump-required track VALIDATES and its progress map routes through
    /// the hurdle line. No existing track contains 0xE0, so every existing
    /// track's validation/par/progress bytes are unchanged automatically.
    uint8 internal constant HURDLE = 0xE0;
    /// L2 step 1: the JUMP-affordance (traversable-barrier) row of the default
    /// tile-class table (TileTable.traversable).
    function isHurdle(uint8 b) internal pure returns (bool) { return TileTable.traversable(b); }

    /// Hard ceiling on a track's cell count (w*h). MEASURED basis
    /// (script/GasProbe.s.sol, test/GasCeiling.t.sol): track size is dominated
    /// NOT by the race (a realistic cold 4-car race is ~13M and stays roughly
    /// FLAT — ~9-14M — from 11x11 up to the 255x255 uint8 maximum) but by THIS
    /// function: addTrack's O(cells) multi-source BFS + the SSTORE of the tile,
    /// progress and starts arrays. Measured addTrack cost: 2025 cells -> 9.1M,
    /// 4096 -> 18.1M, 8281 -> 37.4M; it crosses the 24M practical budget (20%
    /// under a 30M block) near ~5,400 cells. 4096 (64x64) keeps publish at 18.1M and a
    /// worst-case race on it at 12.7M — both under 24M with margin — while
    /// admitting every shipped track (tier <=169, daily maze <=441 cells) with
    /// ~9x headroom. NOTE: the 24M RACE budget is threatened only by duel
    /// CONTENTION (clustered starts, duplicate-brain fields), which is
    /// size-independent and NOT bounded here — see the engine's report.
    uint256 public constant MAX_TRACK_CELLS = 4096;

    struct Track {
        uint8 width;
        uint8 height;
        uint16 fastestTickTime; // min BFS distance over start tiles (speed-1 par)
        bytes tiles;            // width*height tile bytes, row-major
        bytes progress;         // width*height u8: max(0, minStartSteps - dist)
        bytes starts;           // (x,y) pairs of start tiles, in scan order
        bool exists;
        bool equidistantStarts; // every start is exactly fastestTickTime from a finish
    }

    address public owner;
    mapping(address => bool) public authors;   // may addTrack (game, workshop)
    uint256 public trackCount;
    mapping(uint256 => Track) internal tracks;

    error NotOwner();
    error BadTrack(string reason);

    constructor() { owner = msg.sender; }

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier onlyAuthoring() { if (msg.sender != owner && !authors[msg.sender]) revert NotOwner(); _; }

    function setAuthor(address a, bool ok) external onlyOwner { authors[a] = ok; }
    /// kept for existing callers/tests
    function setGame(address g) external onlyOwner { authors[g] = true; }

    /// Port of execute_add_track: validate >=1 start & finish, all starts must
    /// reach a finish, then compute distances + progress (contract.rs:60-377).
    function addTrack(uint8 w, uint8 h, bytes memory tiles) public onlyAuthoring returns (uint256 id) {
        uint256 n = uint256(w) * uint256(h);
        if (w < 3 || h < 3 || tiles.length != n) revert BadTrack("dims");
        // Size ceiling: keeps publish (this call) and any race on the track under
        // the 24M gas budget. See MAX_TRACK_CELLS.
        if (n > MAX_TRACK_CELLS) revert BadTrack("track too large");

        // multi-source BFS from every finish tile through non-wall tiles
        uint16[] memory dist = new uint16[](n);
        uint16[] memory queue = new uint16[](n);
        uint256 head; uint256 tail;
        for (uint256 i; i < n; i++) {
            dist[i] = type(uint16).max;
            if (TileTable.isFinish(uint8(tiles[i]))) { dist[i] = 0; queue[tail++] = uint16(i); }
        }
        if (tail == 0) revert BadTrack("no finish");
        while (head < tail) {
            uint256 cur = queue[head++];
            uint256 cx = cur % w; uint256 cy = cur / w;
            uint16 nd = dist[cur] + 1;
            // U D L R, same DIRS order as the engine
            for (uint256 k; k < 4; k++) {
                int256 dx; int256 dy;
                if (k == 0) dy = -1; else if (k == 1) dy = 1; else if (k == 2) dx = -1; else dx = 1;
                int256 nx = int256(cx) + dx; int256 ny = int256(cy) + dy;
                if (nx < 0 || ny < 0 || nx >= int256(uint256(w)) || ny >= int256(uint256(h))) continue;
                uint256 ni = uint256(ny) * w + uint256(nx);
                uint8 nb = uint8(tiles[ni]);
                // P3: a HURDLE is non-enterable (wall-like) for stepping, but a
                // JUMP EDGE crosses it — the collinear cell 2 out is reachable in
                // one tick if it is in-bounds and itself passable. A jump is
                // symmetric over the hurdle, so the reverse traversal this
                // finish-rooted BFS performs is exact. Hurdle-free tracks take
                // neither branch and their dist/progress bytes are unchanged.
                if (isHurdle(nb)) {
                    int256 jx = int256(cx) + dx * 2; int256 jy = int256(cy) + dy * 2;
                    if (jx < 0 || jy < 0 || jx >= int256(uint256(w)) || jy >= int256(uint256(h))) continue;
                    uint256 ji = uint256(jy) * w + uint256(jx);
                    uint8 jb = uint8(tiles[ji]);
                    if (movementBlocking(jb) || dist[ji] != type(uint16).max) continue;
                    dist[ji] = nd;
                    queue[tail++] = uint16(ji);
                    continue;
                }
                // X-AFF: a fireable tile (crate/nova) is passable in the BFS
                // (smashable => reachable); movementBlocking derives that from
                // the affordance bits (fireable => not a movement wall). nb is
                // already known non-hurdle here (the isHurdle branch above
                // consumed it), so this is byte-exact with the old wall check.
                if (movementBlocking(nb) || dist[ni] != type(uint16).max) continue;
                dist[ni] = nd;
                queue[tail++] = uint16(ni);
            }
        }

        // starts: all must reach a finish; fastest = min start distance
        bytes memory startsB;
        uint16 minStart = type(uint16).max;
        uint16 maxStart;
        for (uint256 i; i < n; i++) {
            if (!TileTable.isStart(uint8(tiles[i]))) continue;
            if (dist[i] == type(uint16).max) revert BadTrack("start unreachable");
            if (dist[i] < minStart) minStart = dist[i];
            if (dist[i] > maxStart) maxStart = dist[i];
            startsB = abi.encodePacked(startsB, uint8(i % w), uint8(i / w));
        }
        if (startsB.length == 0) revert BadTrack("no start");

        // progress_towards_finish = max(0, minStart - dist), clamped to u8
        bytes memory prog = new bytes(n);
        for (uint256 i; i < n; i++) {
            uint256 p = (dist[i] == type(uint16).max || dist[i] > minStart) ? 0 : minStart - dist[i];
            prog[i] = bytes1(uint8(p > 255 ? 255 : p));
        }

        id = trackCount++;
        tracks[id] = Track({
            width: w,
            height: h,
            fastestTickTime: minStart,
            tiles: tiles,
            progress: prog,
            starts: startsB,
            exists: true,
            equidistantStarts: maxStart == minStart
        });
    }

    /// True when every start cell sits exactly par from a finish. The engine
    /// gates D13 training-start rotation on this: rotation serves designed
    /// equidistant multi-start tracks; legacy tracks with unequal starts keep
    /// fastest-line (starts[0]) training, whose budgets were searched.
    function equidistantStarts(uint256 id) external view returns (bool) {
        Track storage t = tracks[id];
        require(t.exists, "no track");
        return t.equidistantStarts;
    }

    function getTrack(uint256 id)
        external view
        returns (uint8 w, uint8 h, uint16 fastestTickTime, bytes memory tiles, bytes memory progress, bytes memory starts)
    {
        Track storage t = tracks[id];
        require(t.exists, "no track");
        return (t.width, t.height, t.fastestTickTime, t.tiles, t.progress, t.starts);
    }

    // ---------------------------------------------------------- realm tracks
    /// On-chain realms (research/sensor-abi-v1.md): a realm track is a
    /// CANONICAL track (same tile physics, same BFS/gates via addTrack) plus
    /// a 2-byte-per-cell EXTENSION PLANE — pure author-defined signal that NN
    /// brains sense through the reserved world-channel input columns. Worlds
    /// are data, never code; physics stays engine-owned. Money venues are
    /// owner-configured on canonical tracks only (owner ruling 2026-09-03) —
    /// `isRealm` is the belt-and-braces flag venue config can check.
    mapping(uint256 => bytes) internal extPlanes;
    mapping(uint256 => bool) public isRealm;

    function addRealmTrack(uint8 w, uint8 h, bytes memory tiles, bytes memory extPlane)
        external
        onlyAuthoring
        returns (uint256 id)
    {
        uint256 n = uint256(w) * uint256(h);
        if (extPlane.length != n * 2) revert BadTrack("ext plane dims");
        id = addTrack(w, h, tiles);
        extPlanes[id] = extPlane;
        isRealm[id] = true;
    }

    /// Empty bytes for canonical tracks — the engine treats that as
    /// "no world channels".
    function trackExt(uint256 id) external view returns (bytes memory) {
        return extPlanes[id];
    }
}
