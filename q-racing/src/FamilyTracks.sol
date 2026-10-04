// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "./TrackManager.sol";
import {FlowTracks} from "../script/FlowTracks.sol";
import {WorldFamilyGen} from "./WorldFamilyGen.sol";

/// @title FamilyTracks — the built-in track FAMILIES as public, on-chain content
/// @notice Owner ruling 2026-10-03 (B, research/inverted-ghost.md §12): community
///         and IG-entry worlds get the campaign's probe-gated curriculum, and a
///         fresh-draw probe needs a track FAMILY. This contract makes the
///         campaign's generators (script/FlowTracks.sol — the W1-W4 lesson and
///         Trial families — and src/WorldFamilyGen.sol's W5 delivery / W6 farm
///         families) usable by ANY world author, with no Workshop publishing:
///
///           draw(family, kind, seed)   one draw, registered in TrackManager once
///                                      (cached) — a world RUNG may be a draw
///                                      (WorldRegistry accepts draws as rungs)
///           buildPool(family, kind)    the family's canonical PROBE POOL: the
///                                      first POOL tile-DISTINCT draws from seed
///                                      POOL_SEED0 (the campaign's own probe-pool
///                                      rule, WorldBuilder.PROBE_SEED0 / PROBE_POOL)
///                                      — built once, shared by every world
///
///         Families (family, kind): 1 FLOW {TURNS 0, J1 1, J3 2, GOO 3, TRIAL 4};
///         2 SPEED {SBOOST 11, SSLICK 12, STRIAL 13}; 3 HURDLE {HJ1 5, HJ2 6,
///         HTRIAL 7, HRUN 14, HJUNC 15, HJOG 16, HTRIAL2 17}; 4 CRATE {CJ1 8, CW 9,
///         CTRIAL 10, CRUN 18, CJUNC 19, CJOG 20, CTRIAL2 21} (FlowTracks kinds,
///         drawn exactly as FlowTracks.tiles(kind, seed) — so (FLOW, TURNS, 16) is
///         the W1 TURNS lesson tile for tile); 5 DELIVERY {daily 0, DSLOW 22,
///         DLANE 23, DTRIAL 24} and 6 FARM {daily 0, FFIELD 25, FTRIAL 26}
///         (2026-10-03, the W5 / W6 flow convention, campaign-trials.md §23-§24:
///         kind 0 = WorldFamilyGen.generate(family, seed), the daily-maze family,
///         i.e. a DTRIAL / FTRIAL draw of a hashed seed; the other kinds are
///         FlowTracks.tiles(kind, seed), so (DELIVERY, DSLOW, 0) is the W5 DSLOW
///         lesson tile for tile). Hurdle / crate draws need verb-capable (kind 3) brains;
///         delivery / farm draws need an EVENT_COUNT world with the matching
///         ModeSpec — the gate's probe minimum is then an event count.
///
///         Draws are PUBLIC content: anyone can generate any draw, so a draw has
///         no author (the IG content ledger skips non-Workshop rungs, see
///         InvertedGhost.enroll). Recommended rung seeds are 0..99 (pools start at
///         POOL_SEED0 = 100); a rung whose tiles equal a pool draw is rejected
///         when its world arms the gate (CurriculumLib's tile guard).
contract FamilyTracks {
    uint8 public constant FAM_FLOW = 1;
    uint8 public constant FAM_SPEED = 2;
    uint8 public constant FAM_HURDLE = 3;
    uint8 public constant FAM_CRATE = 4;
    uint8 public constant FAM_DELIVERY = 5;
    uint8 public constant FAM_FARM = 6;
    /// Canonical probe pools: POOL distinct draws from POOL_SEED0, scanning at
    /// most POOL_SCAN seeds (WorldBuilder.PROBE_POOL / PROBE_SEED0 / distinctPool).
    uint256 public constant POOL = 8;
    uint256 public constant POOL_SEED0 = 100;
    uint256 public constant POOL_SCAN = 64;

    TrackManager public immutable tracks;

    struct Draw {
        bool exists;
        uint8 family;
        uint8 kind;
        uint32 seed;
    }

    mapping(bytes32 => uint256) internal _drawPlus1; // keccak(family, kind, seed) => trackId + 1
    mapping(uint256 => Draw) internal _draws;          // trackId => its spec
    mapping(bytes32 => uint256[]) internal _pools;     // keccak(family, kind) => pool track ids

    error BadFamily(uint8 family, uint8 kind);
    error ShortPool(uint8 family, uint8 kind, uint256 got);

    event DrawRegistered(uint256 indexed trackId, uint8 family, uint8 kind, uint32 seed);
    event PoolBuilt(uint8 indexed family, uint8 indexed kind, uint256[] trackIds);

    constructor(TrackManager tm) {
        tracks = tm;
    }

    /// Is (family, kind) a built-in family?
    function validKind(uint8 family, uint8 kind) public pure returns (bool) {
        if (family == FAM_FLOW) return kind <= FlowTracks.KIND_TRIAL;
        if (family == FAM_SPEED) return kind >= FlowTracks.KIND_SBOOST && kind <= FlowTracks.KIND_STRIAL;
        if (family == FAM_HURDLE) {
            return (kind >= FlowTracks.KIND_HJ1 && kind <= FlowTracks.KIND_HTRIAL)
                || (kind >= FlowTracks.KIND_HRUN && kind <= FlowTracks.KIND_HTRIAL2);
        }
        if (family == FAM_CRATE) {
            return (kind >= FlowTracks.KIND_CJ1 && kind <= FlowTracks.KIND_CTRIAL)
                || (kind >= FlowTracks.KIND_CRUN && kind <= FlowTracks.KIND_CTRIAL2);
        }
        // W5 / W6 (2026-10-03, flow convention): kind 0 = the daily family
        // (WorldFamilyGen.generate), plus the campaign's FlowTracks lessons and
        // Trial family (DSLOW / DLANE / DTRIAL, FFIELD / FTRIAL)
        if (family == FAM_DELIVERY) {
            return kind == 0 || (kind >= FlowTracks.KIND_DSLOW && kind <= FlowTracks.KIND_DTRIAL);
        }
        if (family == FAM_FARM) return kind == 0 || kind == FlowTracks.KIND_FFIELD || kind == FlowTracks.KIND_FTRIAL;
        return false;
    }

    /// The tiles of draw (family, kind, seed) — pure, for UIs and tests.
    function tilesOf(uint8 family, uint8 kind, uint32 seed) public pure returns (uint8 w, uint8 h, bytes memory t) {
        if (!validKind(family, kind)) revert BadFamily(family, kind);
        if (family <= FAM_CRATE || kind != 0) return FlowTracks.tiles(kind, seed);
        bool ok;
        (t, w, h, ok) = WorldFamilyGen.generate(family, seed);
    }

    /// The draw's track id, registering it in TrackManager on first use
    /// (permissionless; the first caller pays the gas).
    function draw(uint8 family, uint8 kind, uint32 seed) public returns (uint256 trackId) {
        bytes32 k = keccak256(abi.encodePacked(family, kind, seed));
        uint256 v = _drawPlus1[k];
        if (v != 0) return v - 1;
        (uint8 w, uint8 h, bytes memory t) = tilesOf(family, kind, seed);
        trackId = tracks.addTrack(w, h, t);
        _drawPlus1[k] = trackId + 1;
        _draws[trackId] = Draw(true, family, kind, seed);
        emit DrawRegistered(trackId, family, kind, seed);
    }

    /// Build (once) the canonical probe pool of (family, kind): the first POOL
    /// tile-distinct draws from POOL_SEED0. Permissionless and idempotent.
    function buildPool(uint8 family, uint8 kind) external returns (uint256[] memory ids) {
        uint256[] storage p = _pools[keccak256(abi.encodePacked(family, kind))];
        if (p.length != 0) return p;
        ids = new uint256[](POOL);
        bytes32[] memory seen = new bytes32[](POOL);
        uint256 got;
        for (uint256 s = POOL_SEED0; s < POOL_SEED0 + POOL_SCAN && got < POOL; s++) {
            (uint8 w, uint8 h, bytes memory t) = tilesOf(family, kind, uint32(s));
            bytes32 hsh = keccak256(abi.encodePacked(w, h, t));
            bool dup;
            for (uint256 i; i < got && !dup; i++) dup = seen[i] == hsh;
            if (dup) continue;
            seen[got] = hsh;
            ids[got++] = draw(family, kind, uint32(s));
        }
        // a family with fewer distinct layouts (FLOW J1: 6) keeps what exists
        if (got == 0) revert ShortPool(family, kind, got);
        assembly ("memory-safe") {
            mstore(ids, got)
        }
        for (uint256 i; i < got; i++) p.push(ids[i]);
        emit PoolBuilt(family, kind, ids);
    }

    /// The canonical probe pool of (family, kind) (empty until built).
    function poolOf(uint8 family, uint8 kind) external view returns (uint256[] memory) {
        return _pools[keccak256(abi.encodePacked(family, kind))];
    }

    /// Is `trackId` a family draw (public content, no author)?
    function isDraw(uint256 trackId) external view returns (bool) {
        return _draws[trackId].exists;
    }

    /// A draw's spec (exists == false: not a family draw).
    function drawOf(uint256 trackId) external view returns (bool exists, uint8 family, uint8 kind, uint32 seed) {
        Draw storage d = _draws[trackId];
        return (d.exists, d.family, d.kind, d.seed);
    }

    /// The registered id of draw (family, kind, seed), if any.
    function drawIdOf(uint8 family, uint8 kind, uint32 seed) external view returns (bool registered, uint256 trackId) {
        uint256 v = _drawPlus1[keccak256(abi.encodePacked(family, kind, seed))];
        return (v != 0, v == 0 ? 0 : v - 1);
    }
}
